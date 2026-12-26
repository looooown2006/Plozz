import Foundation
import MediaTransportCore

/// Protocol implemented by each cloud storage REST backend.
public protocol CloudDriveBackendClient: Sendable {
    var provider: CloudDriveProvider { get }
    func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String?
    func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry]
    func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry
    func resolveDownload(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> CloudDriveDownloadDescriptor
}

public extension CloudDriveBackendClient {
    /// Recursively counts files, directories, and total bytes under `relativePath` (P02).
    func directoryStats(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens,
        maxDepth: Int = 8,
        maxConcurrency: Int = 4
    ) async throws -> CloudDriveDirectoryStats {
        try await CloudDriveDirectoryCounter.count(
            client: self,
            relativePath: relativePath,
            rootPath: rootPath,
            tokens: tokens,
            maxDepth: maxDepth,
            maxConcurrency: maxConcurrency
        )
    }
}

/// Baidu Netdisk (百度网盘) Open API v2 client (`pan.baidu.com/rest/2.0/xpan/*`).
///
/// Features (P01, P011):
/// - Preserves required `User-Agent: pan.baidu.com` & `Referer: https://pan.baidu.com/disk/home` across redirects.
/// - Parses `dlink` expiry from PCS signed URL parameters for proactive auto-refresh.
/// - Exposes quota and VIP speed-tier metadata (`fetchQuotaAndVIPInfo`).
/// - Cryptographic SHA-256 credential fingerprinting for flight keys (B020), download URL validation (B021),
///   and URL-fragment-safe token appending (B025).
public struct BaiduPanClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .baiduPan
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public static let requiredUserAgent = "pan.baidu.com"
    public static let webBrowserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    public static let defaultReferer = "https://pan.baidu.com/disk/home"
    private static let maxPaginationPages = 200

    /// Indicates whether `tokens` uses Web Cookie authentication (`BDUSS`/`STOKEN`) captured from in-app web login.
    public static func isWebCookieAuth(_ tokens: CloudDriveTokens) -> Bool {
        if tokens.extraHeaders["X-Plozz-Auth-Mode"]?.lowercased() == "cookie" {
            return true
        }
        let hasCookie = BaiduPanShareService.hasWebTransferCookies(in: tokens)
        if hasCookie && (tokens.accessToken.isEmpty || tokens.accessToken.uppercased().contains("BDUSS=")) {
            return true
        }
        return false
    }

    /// Constructs canonical Web Cookie tokens for Baidu Pan while optionally preserving extra headers/expiry.
    public static func buildCookieTokens(
        cookieHeader: String,
        preservingHeaders: [String: String] = [:],
        expiresAt: Date? = nil
    ) -> CloudDriveTokens {
        let trimmed = cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        var mergedHeaders = preservingHeaders
        for existingKey in Array(mergedHeaders.keys) where existingKey.caseInsensitiveCompare("Cookie") == .orderedSame {
            mergedHeaders.removeValue(forKey: existingKey)
        }
        mergedHeaders["Cookie"] = trimmed
        if mergedHeaders["Referer"]?.isEmpty != false {
            mergedHeaders["Referer"] = defaultReferer
        }
        if mergedHeaders["User-Agent"]?.isEmpty != false {
            mergedHeaders["User-Agent"] = webBrowserUserAgent
        }
        mergedHeaders["X-Plozz-Auth-Mode"] = "cookie"
        return CloudDriveTokens(
            accessToken: trimmed,
            refreshToken: nil,
            expiresAt: expiresAt,
            extraHeaders: mergedHeaders
        )
    }

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        if Self.isWebCookieAuth(tokens) {
            let url = URL(string: "https://pan.baidu.com/api/loginStatus?clienttype=0&app_id=250528&web=1&channel=chunlei")!
            let json = try await performGETJSON(url: url, tokens: tokens, useWebUA: true)
            do {
                try checkBaiduErrno(json)
            } catch {
                let errno = (json["errno"] as? NSNumber)?.intValue ?? 0
                plozzDebugLog("网盘", level: "error", "百度用户信息读取失败", meta: ["errno": String(errno)])
                throw error
            }
            if let info = json["login_info"] as? [String: Any] {
                if let username = info["username"] as? String, !username.isEmpty { return username }
                if let uk = (info["uk"] as? NSNumber)?.stringValue, !uk.isEmpty { return "百度用户 \(uk)" }
            }
            return nil
        }
        let info = try await fetchUserInfoJSON(tokens: tokens)
        return (info["netdisk_name"] as? String) ?? (info["baidu_name"] as? String)
    }

    /// Fetches storage quota (total/used/free) and VIP speed tier (`free` / `vip` / `svip`) in parallel (P01).
    public func fetchQuotaAndVIPInfo(tokens: CloudDriveTokens) async throws -> BaiduPanQuotaInfo {
        if Self.isWebCookieAuth(tokens) {
            let statusURL = URL(string: "https://pan.baidu.com/api/loginStatus?clienttype=0&app_id=250528&web=1&channel=chunlei")!
            let quotaURL = URL(string: "https://pan.baidu.com/api/quota?checkfree=1&checkexpire=1&channel=chunlei&web=1&app_id=250528&clienttype=0")!
            async let statusTask = performGETJSON(url: statusURL, tokens: tokens, useWebUA: true)
            async let quotaTask = performGETJSON(url: quotaURL, tokens: tokens, useWebUA: true)
            let (statusJSON, quota) = try await (statusTask, quotaTask)
            try checkBaiduErrno(statusJSON)
            try checkBaiduErrno(quota)

            let info = statusJSON["login_info"] as? [String: Any]
            let vipRaw = (info?["vip_type"] as? NSNumber)?.intValue ?? 0
            let vipTier = BaiduPanVIPTier(rawValue: vipRaw) ?? (vipRaw >= 2 ? .svip : (vipRaw == 1 ? .vip : .free))
            let total = (quota["total"] as? NSNumber)?.int64Value ?? 0
            let used = (quota["used"] as? NSNumber)?.int64Value ?? 0
            let free = (quota["free"] as? NSNumber)?.int64Value ?? max(0, total - used)
            let expired = ((quota["expire"] as? NSNumber)?.intValue ?? 0) != 0
            let userName = info?["username"] as? String

            return BaiduPanQuotaInfo(
                totalBytes: total,
                usedBytes: used,
                freeBytes: free,
                vipTier: vipTier,
                isQuotaExpired: expired,
                userName: userName
            )
        }

        async let uinfoDataTask = fetchUserInfoData(tokens: tokens)
        async let quotaDataTask = fetchQuotaData(tokens: tokens)
        let (uinfoData, quotaData) = try await (uinfoDataTask, quotaDataTask)

        guard let uinfo = try? JSONSerialization.jsonObject(with: uinfoData) as? [String: Any],
              let quota = try? JSONSerialization.jsonObject(with: quotaData) as? [String: Any] else {
            throw MediaTransportError.protocolViolation(reason: "invalid JSON from Baidu Pan")
        }
        try checkBaiduErrno(uinfo)
        try checkBaiduErrno(quota)

        let vipRaw = (uinfo["vip_type"] as? NSNumber)?.intValue ?? 0
        let vipTier = BaiduPanVIPTier(rawValue: vipRaw) ?? (vipRaw >= 2 ? .svip : (vipRaw == 1 ? .vip : .free))
        let total = (quota["total"] as? NSNumber)?.int64Value ?? 0
        let used = (quota["used"] as? NSNumber)?.int64Value ?? 0
        let free = (quota["free"] as? NSNumber)?.int64Value ?? max(0, total - used)
        let expired = ((quota["expire"] as? NSNumber)?.intValue ?? 0) != 0
        let userName = (uinfo["netdisk_name"] as? String) ?? (uinfo["baidu_name"] as? String)

        return BaiduPanQuotaInfo(
            totalBytes: total,
            usedBytes: used,
            freeBytes: free,
            vipTier: vipTier,
            isQuotaExpired: expired,
            userName: userName
        )
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let fullDir = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(fullDir)"
        return try await listCoalescer.run(key: flightKey) {
            try await self.performList(fullDir: fullDir, rootPath: rootPath, tokens: tokens)
        }
    }

    private func performList(fullDir: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        var activeTokens = tokens
        let cookieMode = Self.isWebCookieAuth(activeTokens)
        if cookieMode {
            let cookieDict = CloudDriveCookieAuthHelper.parseCookieDictionary(BaiduPanShareService.extractCookieHeader(from: activeTokens))
            if cookieDict["STOKEN"]?.isEmpty != false {
                activeTokens = await ensureWebSessionSTOKEN(tokens: activeTokens)
            }
        }
        var cachedBDSToken: String?
        var didAttemptSTOKENRecovery = false
        var start = 0
        var page = 1
        let pageSize = 1000
        var collected: [RemoteFileEntry] = []
        var seenPaths: Set<String> = []

        for _ in 0..<Self.maxPaginationPages {
            try Task.checkCancellation()
            var json: [String: Any]
            if cookieMode {
                func makeListURL(bdstoken: String?) -> URL {
                    var comps = URLComponents(string: "https://pan.baidu.com/api/list")!
                    var items = [
                        URLQueryItem(name: "dir", value: fullDir),
                        URLQueryItem(name: "order", value: "name"),
                        URLQueryItem(name: "desc", value: "0"),
                        URLQueryItem(name: "showempty", value: "0"),
                        URLQueryItem(name: "web", value: "1"),
                        URLQueryItem(name: "page", value: String(page)),
                        URLQueryItem(name: "num", value: String(pageSize)),
                        URLQueryItem(name: "channel", value: "chunlei"),
                        URLQueryItem(name: "app_id", value: "250528"),
                        URLQueryItem(name: "clienttype", value: "0")
                    ]
                    if let bdstoken, !bdstoken.isEmpty {
                        items.append(URLQueryItem(name: "bdstoken", value: bdstoken))
                    }
                    comps.queryItems = items
                    return comps.url!
                }
                json = try await performGETJSON(url: makeListURL(bdstoken: cachedBDSToken), tokens: activeTokens, useWebUA: true)
                if let errno = (json["errno"] as? NSNumber)?.intValue, errno == -6, !didAttemptSTOKENRecovery {
                    didAttemptSTOKENRecovery = true
                    let recovered = await ensureWebSessionSTOKEN(tokens: activeTokens, force: true)
                    if BaiduPanShareService.extractCookieHeader(from: recovered) != BaiduPanShareService.extractCookieHeader(from: activeTokens) {
                        activeTokens = recovered
                        json = try await performGETJSON(url: makeListURL(bdstoken: cachedBDSToken), tokens: activeTokens, useWebUA: true)
                    }
                }
                if let errno = (json["errno"] as? NSNumber)?.intValue, errno == 2, cachedBDSToken == nil {
                    let cookieHeader = BaiduPanShareService.extractCookieHeader(from: activeTokens)
                    if !cookieHeader.isEmpty,
                       let token = try? await BaiduPanShareService(session: session, retryPolicy: retryPolicy).fetchBDSToken(cookieHeader: cookieHeader),
                       !token.isEmpty {
                        cachedBDSToken = token
                        json = try await performGETJSON(url: makeListURL(bdstoken: token), tokens: activeTokens, useWebUA: true)
                    }
                }
            } else {
                var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/file")!
                comps.queryItems = [
                    URLQueryItem(name: "method", value: "list"),
                    URLQueryItem(name: "dir", value: fullDir),
                    URLQueryItem(name: "order", value: "name"),
                    URLQueryItem(name: "start", value: String(start)),
                    URLQueryItem(name: "limit", value: String(pageSize)),
                    URLQueryItem(name: "access_token", value: activeTokens.accessToken)
                ]
                json = try await performGETJSON(url: comps.url!, tokens: activeTokens)
            }
            if let errno = (json["errno"] as? NSNumber)?.intValue, errno != 0 {
                let rawCookie = BaiduPanShareService.extractCookieHeader(from: activeTokens).uppercased()
                plozzDebugLog("网盘", level: "error", "百度目录读取失败", meta: [
                    "dir": fullDir,
                    "errno": String(errno),
                    "cookieMode": String(cookieMode),
                    "hasBDUSS": String(rawCookie.contains("BDUSS=")),
                    "hasSTOKEN": String(rawCookie.contains("STOKEN="))
                ])
            }
            try checkBaiduErrno(json)

            let items = (json["list"] as? [[String: Any]]) ?? []
            var addedThisPage = 0
            for item in items {
                guard let path = item["path"] as? String else { continue }
                let rel = relativePathFromAbsolute(path, rootPath: rootPath)
                guard !rel.isEmpty, seenPaths.insert(rel).inserted else { continue }
                let isDir = ((item["isdir"] as? NSNumber)?.intValue ?? 0) == 1
                let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
                let fsID = (item["fs_id"] as? NSNumber).map { String($0.uint64Value) }
                let mtime = (item["server_mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                let ctime = (item["server_ctime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                let rawMD5 = (item["md5"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let etag = rawMD5.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }

                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    createdAt: ctime,
                    stableFileID: fsID,
                    strongETag: etag
                ) {
                    collected.append(entry)
                    addedThisPage += 1
                }
            }

            if items.isEmpty || addedThisPage == 0 || (cookieMode && items.count < 100) || (!cookieMode && items.count < pageSize) {
                break
            }
            start += items.count
            page += 1
        }

        return collected
    }

    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return try RemoteFileEntry(relativePath: "root", kind: .directory)
        }
        let parent = parentRelativePath(of: trimmed)
        let siblings = try await list(relativePath: parent, rootPath: rootPath, tokens: tokens)
        if let match = siblings.first(where: { $0.relativePath == trimmed }) {
            return match
        }
        throw MediaTransportError.transport(code: 404)
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            try await self.performResolveDownload(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
        }
    }

    private func performResolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let effectiveTokens = await ensureWebSessionSTOKEN(tokens: tokens)
        let entry = try await stat(relativePath: relativePath, rootPath: rootPath, tokens: effectiveTokens)
        guard entry.kind == .file, let fsIDString = entry.stableFileID, let fsID = UInt64(fsIDString) else {
            throw MediaTransportError.transport(code: 404)
        }

        let cookieMode = Self.isWebCookieAuth(effectiveTokens)
        let dlink: String
        let size: Int64

        if cookieMode {
            let fullPath = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
            var fileMetas = URLComponents(string: "https://pan.baidu.com/api/filemetas")!
            fileMetas.queryItems = [
                URLQueryItem(name: "fsids", value: "[\(fsID)]"),
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "thumb", value: "0"),
                URLQueryItem(name: "extra", value: "0"),
                URLQueryItem(name: "needmedia", value: "1"),
                URLQueryItem(name: "detail", value: "1"),
                URLQueryItem(name: "channel", value: "chunlei"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "app_id", value: "250528"),
                URLQueryItem(name: "clienttype", value: "0")
            ]

            var mediaInfo = URLComponents(string: "https://pan.baidu.com/api/mediainfo")!
            mediaInfo.queryItems = [
                URLQueryItem(name: "type", value: "VideoURL"),
                URLQueryItem(name: "path", value: fullPath),
                URLQueryItem(name: "fs_id", value: "\(fsID)"),
                URLQueryItem(name: "devuid", value: "0%1"),
                URLQueryItem(name: "clienttype", value: "1"),
                URLQueryItem(name: "channel", value: "android_15_25010PN30C_bd-netdisk_1523a"),
                URLQueryItem(name: "nom3u8", value: "1"),
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "media", value: "1"),
                URLQueryItem(name: "origin", value: "dlna")
            ]

            var resolved: (dlink: String, size: Int64)?
            let probeRetry = CloudDriveRetryPolicy(maxAttempts: 0)
            for (endpoint, useWebUA) in [(fileMetas, true), (mediaInfo, false)] {
                try Task.checkCancellation()
                do {
                    let json = try await performGETJSON(
                        url: endpoint.url!,
                        tokens: effectiveTokens,
                        useWebUA: useWebUA,
                        timeoutOverride: 8,
                        retryPolicyOverride: probeRetry
                    )
                    try checkBaiduErrno(json)
                    let meta = (json["info"] as? [[String: Any]])?.first
                        ?? (json["list"] as? [[String: Any]])?.first
                        ?? (json["info"] as? [String: Any])
                    let candidate = (meta?["dlink"] as? String)
                        ?? (json["dlink"] as? String)
                        ?? (meta?["video_url"] as? String)
                    guard let candidate, !candidate.isEmpty else {
                        plozzDebugLog("播放", level: "error", "百度直链接口未返回 dlink", meta: ["path": endpoint.path, "file": relativePath])
                        continue
                    }
                    _ = try CloudDriveURLValidator.validateDownloadURL(candidate, provider: "Baidu Pan")
                    let resolvedSize = (meta?["size"] as? NSNumber)?.int64Value ?? entry.size ?? 0
                    resolved = (candidate, resolvedSize)
                    break
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                        throw error
                    }
                    plozzDebugLog("播放", level: "error", "百度直链探测失败", meta: [
                        "path": endpoint.path,
                        "file": relativePath,
                        "error": error.localizedDescription
                    ])
                    if let transportError = error as? MediaTransportError,
                       case .authentication = transportError {
                        throw error
                    }
                }
            }

            try Task.checkCancellation()
            if let resolved {
                dlink = resolved.dlink
                size = resolved.size
            } else {
                // Fallback to legacy PCS download endpoint when web filemetas/mediainfo yields sign errors (e.g. 31362).
                var pcs = URLComponents(string: "https://d.pcs.baidu.com/rest/2.0/pcs/file")!
                pcs.queryItems = [
                    URLQueryItem(name: "method", value: "download"),
                    URLQueryItem(name: "app_id", value: "250528"),
                    URLQueryItem(name: "path", value: fullPath)
                ]
                dlink = pcs.url!.absoluteString
                size = entry.size ?? 0
                plozzDebugLog("播放", "百度回退 PCS 下载直链", meta: ["file": relativePath])
            }
        } else {
            var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
            comps.queryItems = [
                URLQueryItem(name: "method", value: "filemetas"),
                URLQueryItem(name: "fsids", value: "[\(fsID)]"),
                URLQueryItem(name: "dlink", value: "1"),
                URLQueryItem(name: "access_token", value: effectiveTokens.accessToken)
            ]
            let json = try await performGETJSON(url: comps.url!, tokens: effectiveTokens)
            try checkBaiduErrno(json)

            let metaList = (json["info"] as? [[String: Any]]) ?? (json["list"] as? [[String: Any]]) ?? []
            guard let meta = metaList.first,
                  let candidate = meta["dlink"] as? String,
                  !candidate.isEmpty else {
                throw MediaTransportError.protocolViolation(reason: "Baidu Pan dlink missing")
            }
            dlink = candidate
            size = (meta["size"] as? NSNumber)?.int64Value ?? entry.size ?? 0
        }

        // Validate dlink scheme/host BEFORE appending access_token to avoid leaking credentials into malformed URLs.
        let validatedBase = try CloudDriveURLValidator.validateDownloadURL(dlink, provider: "Baidu Pan")
        let finalURL: URL
        if cookieMode {
            finalURL = validatedBase
        } else {
            let finalURLString = Self.appendAccessTokenPreservingSignature(dlink: dlink, accessToken: effectiveTokens.accessToken)
            finalURL = try CloudDriveURLValidator.validateDownloadURL(finalURLString, provider: "Baidu Pan")
        }

        var headers = effectiveTokens.extraHeaders
        headers.removeValue(forKey: "X-Plozz-Auth-Mode")
        headers["User-Agent"] = Self.requiredUserAgent
        if headers["Referer"] == nil || headers["Referer"]?.isEmpty == true {
            headers["Referer"] = Self.defaultReferer
        }
        if cookieMode && (headers["Cookie"]?.isEmpty ?? true) {
            let cookie = BaiduPanShareService.extractCookieHeader(from: effectiveTokens)
            if !cookie.isEmpty {
                headers["Cookie"] = cookie
            }
        }

        let expiresAt = Self.inferDLinkExpiry(from: finalURL)

        return CloudDriveDownloadDescriptor(
            url: finalURL,
            byteSize: size,
            headers: headers,
            expiresAt: expiresAt,
            etag: entry.strongETag
        )
    }

    private func fetchUserInfoData(tokens: CloudDriveTokens) async throws -> Data {
        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/nas")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "uinfo"),
            URLQueryItem(name: "access_token", value: tokens.accessToken)
        ]
        return try await performGETData(url: comps.url!, tokens: tokens)
    }

    private func fetchQuotaData(tokens: CloudDriveTokens) async throws -> Data {
        var comps = URLComponents(string: "https://pan.baidu.com/api/quota")!
        comps.queryItems = [
            URLQueryItem(name: "checkfree", value: "1"),
            URLQueryItem(name: "checkexpire", value: "1"),
            URLQueryItem(name: "access_token", value: tokens.accessToken)
        ]
        return try await performGETData(url: comps.url!, tokens: tokens)
    }

    private func fetchUserInfoJSON(tokens: CloudDriveTokens) async throws -> [String: Any] {
        let data = try await fetchUserInfoData(tokens: tokens)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaTransportError.protocolViolation(reason: "invalid JSON from Baidu Pan")
        }
        try checkBaiduErrno(json)
        return json
    }

    /// Attempts to mint/refresh `pan.baidu.com` `STOKEN` via `https://pan.baidu.com/disk/home` when only `BDUSS` is stored.
    public func ensureWebSessionSTOKEN(tokens: CloudDriveTokens, force: Bool = false) async -> CloudDriveTokens {
        guard Self.isWebCookieAuth(tokens) else { return tokens }
        let existingCookie = BaiduPanShareService.extractCookieHeader(from: tokens)
        guard !existingCookie.isEmpty else { return tokens }
        let cookieDict = CloudDriveCookieAuthHelper.parseCookieDictionary(existingCookie)
        if !force, cookieDict["STOKEN"]?.isEmpty == false {
            return tokens
        }
        var request = URLRequest(url: URL(string: "https://pan.baidu.com/disk/home")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue(existingCookie, forHTTPHeaderField: "Cookie")
        request.setValue(Self.webBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.defaultReferer, forHTTPHeaderField: "Referer")

        let hopCollector = BaiduRedirectCookieCollector(initialCookieHeader: existingCookie)
        let config = session.configuration.copy() as? URLSessionConfiguration ?? URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let hopSession = URLSession(configuration: config, delegate: hopCollector, delegateQueue: nil)
        defer { hopSession.finishTasksAndInvalidate() }

        guard let (_, response) = try? await hopSession.data(for: request),
              let http = response as? HTTPURLResponse else {
            return tokens
        }
        hopCollector.collect(from: http, url: http.url ?? request.url!)
        let mergedCookie = hopCollector.cookieHeader()
        guard !mergedCookie.isEmpty, mergedCookie != existingCookie else {
            return tokens
        }
        return Self.buildCookieTokens(cookieHeader: mergedCookie)
    }

    private func performGETData(
        url: URL,
        tokens: CloudDriveTokens,
        useWebUA: Bool = false,
        timeoutOverride: TimeInterval? = nil,
        retryPolicyOverride: CloudDriveRetryPolicy? = nil
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutOverride ?? 15
        for (key, value) in tokens.extraHeaders where key != "X-Plozz-Auth-Mode" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if Self.isWebCookieAuth(tokens), request.value(forHTTPHeaderField: "Cookie")?.isEmpty != false {
            let cookie = BaiduPanShareService.extractCookieHeader(from: tokens)
            if !cookie.isEmpty {
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        }
        if useWebUA {
            request.setValue(Self.webBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        } else if request.value(forHTTPHeaderField: "User-Agent")?.isEmpty != false || Self.isWebCookieAuth(tokens) {
            request.setValue(Self.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Referer")?.isEmpty != false {
            request.setValue(Self.defaultReferer, forHTTPHeaderField: "Referer")
        }
        let (data, _) = try await CloudDriveHTTPExecutor.performData(
            request: request,
            session: session,
            providerName: "Baidu Pan",
            retryPolicy: retryPolicyOverride ?? retryPolicy
        )
        return data
    }

    private func performGETJSON(
        url: URL,
        tokens: CloudDriveTokens,
        useWebUA: Bool = false,
        timeoutOverride: TimeInterval? = nil,
        retryPolicyOverride: CloudDriveRetryPolicy? = nil
    ) async throws -> [String: Any] {
        let data = try await performGETData(
            url: url,
            tokens: tokens,
            useWebUA: useWebUA,
            timeoutOverride: timeoutOverride,
            retryPolicyOverride: retryPolicyOverride
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaTransportError.protocolViolation(reason: "invalid JSON from Baidu Pan")
        }
        return json
    }

    private func checkBaiduErrno(_ json: [String: Any]) throws {
        guard let errno = (json["errno"] as? NSNumber)?.intValue, errno != 0 else { return }
        switch errno {
        case -6, 111, 110:
            throw MediaTransportError.authentication(reason: "百度网盘登录已过期，请重新一键登录")
        case 2:
            throw MediaTransportError.protocolViolation(reason: "百度网盘参数错误 (errno 2)")
        case -9, 31066:
            throw MediaTransportError.transport(code: 404)
        case 31034, 31360:
            throw MediaTransportError.resourceBusy
        default:
            throw MediaTransportError.transport(code: errno)
        }
    }

    /// Appends `access_token` only if absent, preserving original query encoding AND URL fragment (fixes B025).
    static func appendAccessTokenPreservingSignature(dlink: String, accessToken: String) -> String {
        let baseAndFragment = dlink.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let base = String(baseAndFragment[0])
        let fragment = baseAndFragment.count > 1 ? "#\(baseAndFragment[1])" : ""
        if base.contains("?access_token=") || base.contains("&access_token=") {
            return dlink
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encodedToken = accessToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? accessToken
        let separator = base.contains("?") ? "&" : "?"
        return "\(base)\(separator)access_token=\(encodedToken)\(fragment)"
    }

    /// Infers exact PCS `dlink` expiration time from `expires` or `time` query parameters (standard TTL is 8h).
    static func inferDLinkExpiry(from url: URL, now: Date = Date()) -> Date {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            let map = Dictionary(items.compactMap { item in item.value.map { (item.name.lowercased(), $0) } }, uniquingKeysWith: { first, _ in first })
            if let expiresStr = map["expires"] ?? map["expire"], let ts = TimeInterval(expiresStr), ts > 1_000_000_000 {
                return Date(timeIntervalSince1970: ts - 300)
            }
            if let timeStr = map["time"], let issuedAt = TimeInterval(timeStr), issuedAt > 1_000_000_000 {
                return Date(timeIntervalSince1970: issuedAt + (7.5 * 3600))
            }
        }
        return now.addingTimeInterval(6 * 3600)
    }

    /// Creates a directory on Baidu Pan via Open API `xpan/file?method=create` (`isdir=1`).
    public func createFolder(
        name: String,
        parentRelativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/"), !cleanName.contains("\\"), !cleanName.contains("\0"), cleanName != ".", cleanName != ".." else {
            throw MediaTransportError.invalidInput(reason: "invalid folder name")
        }
        let parentRel = parentRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let newRel = parentRel.isEmpty ? cleanName : "\(parentRel)/\(cleanName)"
        let absPath = normalizedAbsolutePath(rootPath: rootPath, relativePath: newRel)

        let cookieMode = Self.isWebCookieAuth(tokens)
        let requestURL: URL
        if cookieMode {
            var comps = URLComponents(string: "https://pan.baidu.com/api/create")!
            comps.queryItems = [
                URLQueryItem(name: "a", value: "commit"),
                URLQueryItem(name: "channel", value: "chunlei"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "app_id", value: "250528"),
                URLQueryItem(name: "clienttype", value: "0")
            ]
            requestURL = comps.url!
        } else {
            var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/file")!
            comps.queryItems = [
                URLQueryItem(name: "method", value: "create"),
                URLQueryItem(name: "access_token", value: tokens.accessToken)
            ]
            requestURL = comps.url!
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (key, value) in tokens.extraHeaders where key != "X-Plozz-Auth-Mode" {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if cookieMode, request.value(forHTTPHeaderField: "Cookie")?.isEmpty != false {
            let cookie = BaiduPanShareService.extractCookieHeader(from: tokens)
            if !cookie.isEmpty {
                request.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        }
        if cookieMode {
            request.setValue(Self.webBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        } else if request.value(forHTTPHeaderField: "User-Agent")?.isEmpty != false {
            request.setValue(Self.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Referer")?.isEmpty != false {
            request.setValue(Self.defaultReferer, forHTTPHeaderField: "Referer")
        }
        var bodyComponents = URLComponents()
        if cookieMode {
            bodyComponents.queryItems = [
                URLQueryItem(name: "path", value: absPath),
                URLQueryItem(name: "size", value: "0"),
                URLQueryItem(name: "isdir", value: "1"),
                URLQueryItem(name: "block_list", value: "[]"),
                URLQueryItem(name: "rtype", value: "0")
            ]
        } else {
            bodyComponents.queryItems = [
                URLQueryItem(name: "path", value: absPath),
                URLQueryItem(name: "size", value: "0"),
                URLQueryItem(name: "isdir", value: "1"),
                URLQueryItem(name: "rtype", value: "0")
            ]
        }
        request.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)

        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Baidu Pan",
            retryPolicy: retryPolicy
        )
        // errno -8 means directory already exists; treat as success.
        if let errno = (json["errno"] as? NSNumber)?.intValue, errno != 0, errno != -8 {
            try checkBaiduErrno(json)
        }
        let fsID = (json["fs_id"] as? NSNumber).map { String($0.uint64Value) }
        return try RemoteFileEntry(
            relativePath: newRel,
            kind: .directory,
            modifiedAt: Date(),
            stableFileID: fsID
        )
    }

    /// Ensures nested directory segments exist on Baidu Pan, creating missing levels in order.
    public func ensureFolderPath(
        relativePath: String,
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> String {
        guard !relativePath.contains("\0") else { throw MediaTransportError.invalidInput(reason: "invalid folder path") }
        let rawSegments = relativePath.split(separator: "/").map(String.init)
        guard rawSegments.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
            throw MediaTransportError.invalidInput(reason: "invalid folder path")
        }
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        guard full != "/" else { return "/" }
        let segments = full.split(separator: "/").map(String.init)
        var built = ""
        for segment in segments {
            try Task.checkCancellation()
            _ = try await createFolder(
                name: segment,
                parentRelativePath: built,
                rootPath: "/",
                tokens: tokens
            )
            built = built.isEmpty ? segment : "\(built)/\(segment)"
        }
        return full
    }
}

// MARK: - Baidu Pan Share Transfer Service

/// Parsed Baidu Pan share link (`pan.baidu.com/s/1xxx` or `pan.baidu.com/share/init?surl=xxx`).
public struct BaiduPanParsedShare: Codable, Hashable, Sendable {
    public let surl: String
    public let passcode: String?
    public let normalizedURL: URL

    public init(surl: String, passcode: String? = nil, normalizedURL: URL) {
        self.surl = surl
        self.passcode = passcode
        self.normalizedURL = normalizedURL
    }
}

/// Result of a Baidu Pan share transfer operation.
public struct BaiduPanShareTransferResult: Codable, Hashable, Sendable {
    public let destinationPath: String
    public let transferredCount: Int
    public let message: String?

    public init(destinationPath: String, transferredCount: Int, message: String? = nil) {
        self.destinationPath = destinationPath
        self.transferredCount = transferredCount
        self.message = message
    }
}

/// Share-link parser and Cookie-session transfer service for Baidu Pan (`pan.baidu.com`).
public struct BaiduPanShareService: Sendable {
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let client: BaiduPanClient

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default,
        client: BaiduPanClient = BaiduPanClient()
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
        self.client = client
    }

    /// Parses a Baidu Pan share URL and optional extraction code.
    public static func parseShareLink(_ rawInput: String) -> BaiduPanParsedShare? {
        guard let parsed = ShareLinkImportParser.parse(rawInput),
              parsed.provider == .baiduPan,
              let shareID = parsed.shareID, !shareID.isEmpty else {
            return nil
        }
        let cleanSurl = shareID.hasPrefix("1") && shareID.count > 10 ? String(shareID.dropFirst()) : shareID
        return BaiduPanParsedShare(
            surl: cleanSurl,
            passcode: parsed.extractionCode,
            normalizedURL: parsed.normalizedURL
        )
    }

    /// Indicates whether `tokens` contains web-session cookies (`BDUSS`/`STOKEN`) required for silent share transfer.
    public static func hasWebTransferCookies(in tokens: CloudDriveTokens) -> Bool {
        let cookie = extractCookieHeader(from: tokens).uppercased()
        return cookie.contains("BDUSS=")
    }

    /// Transfers all root entries of a Baidu Pan share link into `toRelativePath` when web cookies are present.
    public func transferShare(
        shareInput: String,
        toRelativePath: String,
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> BaiduPanShareTransferResult {
        guard let parsed = Self.parseShareLink(shareInput) else {
            throw MediaTransportError.invalidInput(reason: "unrecognized Baidu Pan share link")
        }
        var cookieHeader = Self.extractCookieHeader(from: tokens)
        guard cookieHeader.uppercased().contains("BDUSS=") else {
            throw MediaTransportError.authentication(reason: "百度网盘静默转存需要账号包含 Cookie（BDUSS/STOKEN），当前仅 OAuth 凭证")
        }

        // 1. Verify extraction code if present and collect BDCLND cookie.
        if let pwd = parsed.passcode, !pwd.isEmpty {
            var verifyComponents = URLComponents(string: "https://pan.baidu.com/share/verify")!
            verifyComponents.queryItems = [
                URLQueryItem(name: "surl", value: parsed.surl),
                URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970 * 1_000))),
                URLQueryItem(name: "channel", value: "chunlei"), URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "app_id", value: "250528"), URLQueryItem(name: "clienttype", value: "0")
            ]
            let verifyURL = verifyComponents.url!
            var verifyReq = URLRequest(url: verifyURL)
            verifyReq.httpMethod = "POST"
            verifyReq.timeoutInterval = 15
            verifyReq.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            verifyReq.setValue("https://pan.baidu.com/share/init?surl=\(parsed.surl)", forHTTPHeaderField: "Referer")
            verifyReq.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
            verifyReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            let encodedPwd = pwd.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pwd
            verifyReq.httpBody = "pwd=\(encodedPwd)&vcode=&vcode_str=".data(using: .utf8)

            let (verifyData, verifyResp) = try await session.data(for: verifyReq)
            if let httpResp = verifyResp as? HTTPURLResponse {
                var fields: [String: String] = [:]
                for (key, value) in httpResp.allHeaderFields {
                    if let keyString = key as? String {
                        fields[keyString] = String(describing: value)
                    }
                }
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: verifyURL) where cookie.name == "BDCLND" {
                    cookieHeader = Self.mergeCookie(cookieHeader, adding: "BDCLND=\(cookie.value)")
                }
            }
            if let verifyJSON = try? JSONSerialization.jsonObject(with: verifyData) as? [String: Any] {
                if let randsk = verifyJSON["randsk"] as? String, !randsk.isEmpty {
                    let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
                    let encoded = randsk.contains("%") ? randsk : (randsk.addingPercentEncoding(withAllowedCharacters: safe) ?? randsk)
                    cookieHeader = Self.mergeCookie(cookieHeader, adding: "BDCLND=\(encoded)")
                }
                if let errno = (verifyJSON["errno"] as? NSNumber)?.intValue, errno != 0 {
                    plozzDebugLog("转存", level: "error", "百度提取码验证失败", meta: ["errno": String(errno)])
                    throw MediaTransportError.authentication(reason: Self.transferErrorMessage(errno))
                }
            }
        }
        if let pwd = parsed.passcode, !pwd.isEmpty { plozzDebugLog("转存", "百度分享验证完成", meta: ["hasPasscode": "true", "hasBDCLND": String(cookieHeader.contains("BDCLND="))]) }

        // 2. Fetch paginated share root listing to obtain shareid, uk, and all fs_id entries.
        var shareID: String?
        var uk: String?
        var fsIDs: [UInt64] = []
        var seenFSIDs: Set<UInt64> = []
        let pageSize = 100
        let maxSharePages = 200
        var reachedEnd = false
        for page in 1...maxSharePages {
            var listComps = URLComponents(string: "https://pan.baidu.com/share/list")!
            listComps.queryItems = [
                URLQueryItem(name: "shorturl", value: parsed.surl),
                URLQueryItem(name: "root", value: "1"),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "num", value: String(pageSize)),
                URLQueryItem(name: "order", value: "name"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "app_id", value: "250528"),
                URLQueryItem(name: "channel", value: "chunlei"),
                URLQueryItem(name: "clienttype", value: "0")
            ]
            var listReq = URLRequest(url: listComps.url!)
            listReq.httpMethod = "GET"
            listReq.timeoutInterval = 15
            listReq.setValue("https://pan.baidu.com/s/1\(parsed.surl)", forHTTPHeaderField: "Referer")
            listReq.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
            listReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")

            let (listJSON, _) = try await CloudDriveHTTPExecutor.performJSON(
                request: listReq,
                session: session,
                providerName: "Baidu Pan Share",
                retryPolicy: retryPolicy
            )
            if let errno = (listJSON["errno"] as? NSNumber)?.intValue, errno != 0 {
                plozzDebugLog("转存", level: "error", "百度分享列表读取失败", meta: ["errno": String(errno)])
                if errno == -9, let showMsg = listJSON["show_msg"] as? String, showMsg.contains("提取码") {
                    throw MediaTransportError.authentication(reason: "需要提取码或提取码验证失败，请核对提取码 (errno -9)")
                }
                throw MediaTransportError.protocolViolation(reason: Self.transferErrorMessage(errno))
            }
            if shareID == nil {
                shareID = (listJSON["share_id"] as? NSNumber)?.stringValue ?? (listJSON["share_id"] as? String) ?? (listJSON["shareid"] as? NSNumber)?.stringValue ?? (listJSON["shareid"] as? String)
            }
            if uk == nil {
                uk = (listJSON["uk"] as? NSNumber)?.stringValue ?? (listJSON["uk"] as? String) ?? (listJSON["share_uk"] as? NSNumber)?.stringValue ?? (listJSON["share_uk"] as? String)
            }
            let pageItems = (listJSON["list"] as? [[String: Any]]) ?? []
            var addedThisPage = 0
            for entry in pageItems {
                if let id = (entry["fs_id"] as? NSNumber)?.uint64Value, seenFSIDs.insert(id).inserted {
                    fsIDs.append(id)
                    addedThisPage += 1
                }
            }
            if pageItems.count < pageSize || addedThisPage == 0 {
                reachedEnd = true
                break
            }
        }
        if !reachedEnd {
            throw MediaTransportError.protocolViolation(reason: "分享根目录文件数量过多（超过 \(maxSharePages * pageSize) 项），请打开分享链接分批转存")
        }
        if shareID == nil || uk == nil || fsIDs.isEmpty {
            var pageRequest = URLRequest(url: URL(string: "https://pan.baidu.com/s/1\(parsed.surl)")!)
            pageRequest.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            pageRequest.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
            plozzDebugLog("转存", "读取百度分享页元数据")
            let (pageData, _) = try await session.data(for: pageRequest)
            let page = String(decoding: pageData, as: UTF8.self)
            let parsedHTML = Self.parseShareHTMLMetadata(from: page)
            shareID = shareID ?? parsedHTML.shareID
            uk = uk ?? parsedHTML.uk
            for id in parsedHTML.fsIDs where seenFSIDs.insert(id).inserted {
                fsIDs.append(id)
            }
        }
        guard let shareID, let uk else {
            plozzDebugLog("转存", level: "error", "百度分享元数据缺失")
            throw MediaTransportError.protocolViolation(reason: "Baidu Pan share metadata missing share_id/uk")
        }
        guard !fsIDs.isEmpty else {
            throw MediaTransportError.transport(code: 404)
        }

        // 3. Fetch bdstoken.
        let bdstoken = try await fetchBDSToken(cookieHeader: cookieHeader)

        // 4. Ensure destination directory exists (non-fatal if already present or web create returns quirk).
        let destAbsPath = normalizedAbsolutePath(rootPath: rootPath, relativePath: toRelativePath)
        do {
            _ = try await client.ensureFolderPath(relativePath: toRelativePath, rootPath: rootPath, tokens: tokens)
        } catch {
            plozzDebugLog("转存", level: "warn", "百度目标目录预处理告警", meta: ["path": destAbsPath, "error": error.localizedDescription])
        }

        // 5. Execute share/transfer.
        var transferComps = URLComponents(string: "https://pan.baidu.com/share/transfer")!
        transferComps.queryItems = [
            URLQueryItem(name: "shareid", value: shareID),
            URLQueryItem(name: "from", value: uk),
            URLQueryItem(name: "ondup", value: "newcopy"),
            URLQueryItem(name: "async", value: "1"),
            URLQueryItem(name: "channel", value: "chunlei"),
            URLQueryItem(name: "web", value: "1"),
            URLQueryItem(name: "app_id", value: "250528"),
            URLQueryItem(name: "bdstoken", value: bdstoken),
            URLQueryItem(name: "clienttype", value: "0")
        ]
        var transferReq = URLRequest(url: transferComps.url!)
        transferReq.httpMethod = "POST"
        transferReq.timeoutInterval = 20
        transferReq.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        transferReq.setValue("https://pan.baidu.com/s/1\(parsed.surl)", forHTTPHeaderField: "Referer")
        transferReq.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        transferReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")

        let fsidArrayStr = "[" + fsIDs.map(String.init).joined(separator: ",") + "]"
        let formAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encodedFSIDs = fsidArrayStr.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? fsidArrayStr
        let encodedPath = destAbsPath.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? destAbsPath
        transferReq.httpBody = "fsidlist=\(encodedFSIDs)&path=\(encodedPath)".data(using: .utf8)

        let (transferJSON, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: transferReq,
            session: session,
            providerName: "Baidu Pan Transfer",
            retryPolicy: retryPolicy
        )
        if let errno = (transferJSON["errno"] as? NSNumber)?.intValue, errno != 0 {
            plozzDebugLog("转存", level: "error", "百度转存失败", meta: ["errno": String(errno), "items": String(fsIDs.count)])
            throw MediaTransportError.protocolViolation(reason: Self.transferErrorMessage(errno))
        }
        var succeededCount = fsIDs.count
        let taskID = (transferJSON["taskid"] as? NSNumber)?.stringValue ?? (transferJSON["taskid"] as? String)
        if let taskID, !taskID.isEmpty {
            succeededCount = try await pollShareTask(
                taskID: taskID,
                referer: "https://pan.baidu.com/s/1\(parsed.surl)",
                cookieHeader: cookieHeader,
                fallbackCount: fsIDs.count
            )
        }
        plozzDebugLog("转存", "百度转存完成", meta: ["items": String(succeededCount)])

        return BaiduPanShareTransferResult(
            destinationPath: destAbsPath,
            transferredCount: succeededCount,
            message: "已转存 \(succeededCount) 项到 \(destAbsPath)"
        )
    }

    private func pollShareTask(
        taskID: String,
        referer: String,
        cookieHeader: String,
        fallbackCount: Int
    ) async throws -> Int {
        for _ in 0..<15 {
            try Task.checkCancellation()
            var comps = URLComponents(string: "https://pan.baidu.com/share/taskquery")!
            comps.queryItems = [
                URLQueryItem(name: "taskid", value: taskID),
                URLQueryItem(name: "channel", value: "chunlei"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "app_id", value: "250528"),
                URLQueryItem(name: "clienttype", value: "0")
            ]
            var req = URLRequest(url: comps.url!)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue(referer, forHTTPHeaderField: "Referer")
            req.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
                request: req,
                session: session,
                providerName: "Baidu Pan Task",
                retryPolicy: retryPolicy
            )
            let errno = (json["errno"] as? NSNumber)?.intValue ?? 0
            if errno != 0 {
                throw MediaTransportError.protocolViolation(reason: Self.transferErrorMessage(errno))
            }
            let status = (json["status"] as? String)?.lowercased() ?? ""
            if status == "success" || status == "done" {
                if let list = (json["list"] as? [[String: Any]]) ?? ((json["extra"] as? [String: Any])?["list"] as? [[String: Any]]),
                   !list.isEmpty {
                    let okCount = list.filter { (($0["errno"] as? NSNumber)?.intValue ?? 0) == 0 }.count
                    if okCount == 0 {
                        let firstErrno = (list.first?["errno"] as? NSNumber)?.intValue ?? -1
                        throw MediaTransportError.protocolViolation(reason: Self.transferErrorMessage(firstErrno))
                    }
                    return okCount
                }
                return fallbackCount
            }
            if status == "failed" || status == "fail" {
                let taskErrno = (json["task_errno"] as? NSNumber)?.intValue ?? -1
                throw MediaTransportError.protocolViolation(reason: Self.transferErrorMessage(taskErrno))
            }
            try await CloudDriveHTTPExecutor.sleepRespectingCancellation(500_000_000)
        }
        return fallbackCount
    }

    private static func transferErrorMessage(_ errno: Int) -> String {
        switch errno {
        case 12: return "文件已存在或转存超限"
        case -9: return "分享链接已失效"
        case -6, 111: return "登录凭证过期或缺少 STOKEN，请重新一键登录"
        case -62, -12: return "提取码错误"
        case 2: return "参数错误或需要重新验证提取码"
        default: return "百度网盘转存失败（错误码：\(errno)）"
        }
    }

    func fetchBDSToken(cookieHeader: String) async throws -> String {
        let url = URL(string: "https://pan.baidu.com/api/gettemplatevariable?fields=%5B%22bdstoken%22%5D")!
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("https://pan.baidu.com/disk/home", forHTTPHeaderField: "Referer")
        req.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: req,
            session: session,
            providerName: "Baidu Pan Token",
            retryPolicy: retryPolicy
        )
        if let result = json["result"] as? [String: Any],
           let token = result["bdstoken"] as? String, !token.isEmpty {
            return token
        }
        return ""
    }

    private static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    /// Extracts `shareid`, `share_uk`/`uk`, and embedded `file_list` `fs_id` values from Baidu share HTML (`locals.mset(...)`).
    internal static func parseShareHTMLMetadata(from html: String) -> (shareID: String?, uk: String?, fsIDs: [UInt64]) {
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else {
                return nil
            }
            return String(html[range])
        }

        var shareID: String?
        var uk: String?
        var fsIDs: [UInt64] = []
        var seen: Set<UInt64> = []

        if let markerRange = html.range(of: "locals.mset("),
           let jsonStart = html[markerRange.upperBound...].firstIndex(of: "{") {
            var depth = 0
            var inString = false
            var escaped = false
            var jsonEnd: String.Index?
            var idx = jsonStart
            while idx < html.endIndex {
                let ch = html[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" && inString {
                    escaped = true
                } else if ch == "\"" {
                    inString.toggle()
                } else if !inString {
                    if ch == "{" {
                        depth += 1
                    } else if ch == "}" {
                        depth -= 1
                        if depth == 0 {
                            jsonEnd = idx
                            break
                        }
                    }
                }
                idx = html.index(after: idx)
            }
            if let jsonEnd,
               let data = String(html[jsonStart...jsonEnd]).data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                shareID = (obj["shareid"] as? NSNumber)?.stringValue
                    ?? (obj["shareid"] as? String)
                    ?? (obj["share_id"] as? NSNumber)?.stringValue
                    ?? (obj["share_id"] as? String)
                uk = (obj["share_uk"] as? NSNumber)?.stringValue
                    ?? (obj["share_uk"] as? String)
                    ?? (obj["uk"] as? NSNumber)?.stringValue
                    ?? (obj["uk"] as? String)

                let rawFiles: [[String: Any]]
                if let direct = obj["file_list"] as? [[String: Any]] {
                    rawFiles = direct
                } else if let wrapper = obj["file_list"] as? [String: Any],
                          let nested = wrapper["list"] as? [[String: Any]] {
                    rawFiles = nested
                } else {
                    rawFiles = []
                }
                for entry in rawFiles {
                    if let num = (entry["fs_id"] as? NSNumber)?.uint64Value, seen.insert(num).inserted {
                        fsIDs.append(num)
                    } else if let str = entry["fs_id"] as? String,
                              let num = UInt64(str), seen.insert(num).inserted {
                        fsIDs.append(num)
                    }
                }
            }
        }

        shareID = shareID ?? capture(#""(?:shareid|share_id)"\s*:\s*"?(\d+)"?"#)
        uk = uk ?? capture(#""(?:share_uk|uk)"\s*:\s*"?(\d+)"?"#)
        return (shareID, uk, fsIDs)
    }

    static func extractCookieHeader(from tokens: CloudDriveTokens) -> String {
        if let c = tokens.extraHeaders["Cookie"] ?? tokens.extraHeaders["cookie"], !c.isEmpty {
            return c
        }
        if tokens.accessToken.uppercased().contains("BDUSS=") {
            return tokens.accessToken
        }
        return ""
    }

    private static func extractCookiePair(named name: String, from setCookieHeader: String) -> String? {
        let parts = setCookieHeader.components(separatedBy: ";")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("\(name)=") {
                return trimmed
            }
            if let range = trimmed.range(of: "\(name)=") {
                let candidate = String(trimmed[range.lowerBound...])
                return candidate.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func mergeCookie(_ existing: String, adding pair: String) -> String {
        let key = pair.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
        var segments = existing
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && (key.isEmpty || !$0.hasPrefix("\(key)=")) }
        segments.append(pair)
        return segments.joined(separator: "; ")
    }
}

func normalizedAbsolutePath(rootPath: String, relativePath: String) -> String {
    func cleanSegments(_ raw: String) -> [String] {
        raw.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .compactMap { segment -> String? in
                let s = String(segment)
                if s == "." || s == ".." || s.contains("\0") { return nil }
                return s
            }
    }
    let rootSegments = cleanSegments(rootPath)
    let relSegments = cleanSegments(relativePath)
    let combined = rootSegments + relSegments
    return combined.isEmpty ? "/" : "/" + combined.joined(separator: "/")
}

func relativePathFromAbsolute(_ absolutePath: String, rootPath: String) -> String {
    let cleanRoot = normalizedAbsolutePath(rootPath: rootPath, relativePath: "")
    let normalizedAbs = normalizedAbsolutePath(rootPath: absolutePath, relativePath: "")
    if cleanRoot == "/" {
        return normalizedAbs.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    if normalizedAbs == cleanRoot {
        return ""
    }
    let prefixWithSlash = cleanRoot + "/"
    if normalizedAbs.hasPrefix(prefixWithSlash) {
        return String(normalizedAbs.dropFirst(prefixWithSlash.count))
    }
    return normalizedAbs.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
}

func parentRelativePath(of relativePath: String) -> String {
    let parts = relativePath.split(separator: "/")
    guard parts.count > 1 else { return "" }
    return parts.dropLast().joined(separator: "/")
}

private final class BaiduRedirectCookieCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: HTTPCookie] = [:]

    init(initialCookieHeader: String) {
        super.init()
        let initial = CloudDriveCookieAuthHelper.parseCookieDictionary(initialCookieHeader)
        for (name, value) in initial where !name.isEmpty && !value.isEmpty {
            if let cookie = HTTPCookie(properties: [
                .domain: ".pan.baidu.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]) {
                entries[Self.entryKey(for: cookie)] = cookie
            }
        }
    }

    func collect(from response: HTTPURLResponse, url: URL) {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "baidu.com" || host.hasSuffix(".baidu.com") else {
            return
        }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let keyString = key as? String {
                fields[keyString] = String(describing: value)
            }
        }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !parsed.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for cookie in parsed where !cookie.name.isEmpty && !cookie.value.isEmpty {
            let domain = cookie.domain.lowercased()
            guard Self.hostMatches(host, cookieDomain: domain) else { continue }
            entries[Self.entryKey(for: cookie)] = cookie
        }
    }

    func cookieHeader(for targetURL: URL = URL(string: "https://pan.baidu.com/disk/home")!) -> String {
        guard targetURL.scheme?.lowercased() == "https",
              let host = targetURL.host?.lowercased(),
              host == "baidu.com" || host.hasSuffix(".baidu.com") else {
            return ""
        }
        let path = targetURL.path.isEmpty ? "/" : targetURL.path
        lock.lock()
        defer { lock.unlock() }

        var selected: [String: (cookie: HTTPCookie, domainLen: Int, pathLen: Int)] = [:]
        for cookie in entries.values {
            guard Self.hostMatches(host, cookieDomain: cookie.domain.lowercased()) else { continue }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            guard path == cookiePath || cookiePath == "/" || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/") else {
                continue
            }
            let domainLen = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).count
            let pathLen = cookiePath.count
            if let current = selected[cookie.name] {
                if domainLen > current.domainLen || (domainLen == current.domainLen && pathLen >= current.pathLen) {
                    selected[cookie.name] = (cookie, domainLen, pathLen)
                }
            } else {
                selected[cookie.name] = (cookie, domainLen, pathLen)
            }
        }
        return selected.keys.sorted().compactMap { key in
            selected[key].map { "\(key)=\($0.cookie.value)" }
        }.joined(separator: "; ")
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        collect(from: response, url: response.url ?? request.url ?? URL(string: "https://pan.baidu.com/disk/home")!)
        let original = task.originalRequest ?? request
        var mutated = CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: request)
        if let targetURL = mutated.url,
           targetURL.scheme?.lowercased() == "https" {
            let header = cookieHeader(for: targetURL)
            if !header.isEmpty {
                mutated.setValue(header, forHTTPHeaderField: "Cookie")
            } else {
                mutated.setValue(nil, forHTTPHeaderField: "Cookie")
            }
        } else {
            mutated.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(mutated)
    }

    private static func entryKey(for cookie: HTTPCookie) -> String {
        "\(cookie.name.lowercased())|\(cookie.domain.lowercased())|\(cookie.path)"
    }

    private static func hostMatches(_ host: String, cookieDomain: String) -> Bool {
        let cleanDomain = cookieDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleanDomain.isEmpty else { return false }
        guard cleanDomain == "baidu.com" || cleanDomain.hasSuffix(".baidu.com") else { return false }
        if cookieDomain.hasPrefix(".") {
            return host == cleanDomain || host.hasSuffix(".\(cleanDomain)")
        }
        return host == cleanDomain || host.hasSuffix(".\(cleanDomain)")
    }
}
