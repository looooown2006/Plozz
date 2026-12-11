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
/// Features (P01):
/// - Preserves required `User-Agent: pan.baidu.com` & `Referer: https://pan.baidu.com/disk/home` across redirects.
/// - Parses `dlink` expiry from PCS signed URL parameters for proactive auto-refresh.
/// - Exposes quota and VIP speed-tier metadata (`fetchQuotaAndVIPInfo`).
/// - Shared HTTP/2 connection pooling, unified retry/backoff, and single-flight request coalescing.
public struct BaiduPanClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .baiduPan
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public static let requiredUserAgent = "pan.baidu.com"
    public static let defaultReferer = "https://pan.baidu.com/disk/home"
    private static let maxPaginationPages = 200

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let info = try await fetchUserInfoJSON(tokens: tokens)
        return (info["netdisk_name"] as? String) ?? (info["baidu_name"] as? String)
    }

    /// Fetches storage quota (total/used/free) and VIP speed tier (`free` / `vip` / `svip`) in parallel (P01).
    public func fetchQuotaAndVIPInfo(tokens: CloudDriveTokens) async throws -> BaiduPanQuotaInfo {
        async let uinfoTask = fetchUserInfoJSON(tokens: tokens)
        async let quotaTask = fetchQuotaJSON(tokens: tokens)
        let (uinfo, quota) = try await (uinfoTask, quotaTask)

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
        let flightKey = "\(tokens.accessToken.hashValue)|\(fullDir)"
        return try await listCoalescer.run(key: flightKey) {
            try await self.performList(fullDir: fullDir, rootPath: rootPath, tokens: tokens)
        }
    }

    private func performList(fullDir: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        var start = 0
        let pageSize = 1000
        var collected: [RemoteFileEntry] = []

        for _ in 0..<Self.maxPaginationPages {
            try Task.checkCancellation()
            var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/file")!
            comps.queryItems = [
                URLQueryItem(name: "method", value: "list"),
                URLQueryItem(name: "dir", value: fullDir),
                URLQueryItem(name: "order", value: "name"),
                URLQueryItem(name: "start", value: String(start)),
                URLQueryItem(name: "limit", value: String(pageSize)),
                URLQueryItem(name: "access_token", value: tokens.accessToken)
            ]

            let json = try await performGETJSON(url: comps.url!, tokens: tokens)
            try checkBaiduErrno(json)

            let items = (json["list"] as? [[String: Any]]) ?? []
            for item in items {
                guard let path = item["path"] as? String else { continue }
                let rel = relativePathFromAbsolute(path, rootPath: rootPath)
                guard !rel.isEmpty else { continue }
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
                }
            }

            if items.count < pageSize {
                break
            }
            start += pageSize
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
        let flightKey = "\(tokens.accessToken.hashValue)|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            try await self.performResolveDownload(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
        }
    }

    private func performResolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let entry = try await stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
        guard entry.kind == .file, let fsIDString = entry.stableFileID, let fsID = UInt64(fsIDString) else {
            throw MediaTransportError.transport(code: 404)
        }

        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/multimedia")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "filemetas"),
            URLQueryItem(name: "fsids", value: "[\(fsID)]"),
            URLQueryItem(name: "dlink", value: "1"),
            URLQueryItem(name: "access_token", value: tokens.accessToken)
        ]

        let json = try await performGETJSON(url: comps.url!, tokens: tokens)
        try checkBaiduErrno(json)

        guard let list = json["list"] as? [[String: Any]],
              let meta = list.first,
              let dlink = meta["dlink"] as? String,
              !dlink.isEmpty else {
            throw MediaTransportError.protocolViolation(reason: "Baidu Pan dlink missing")
        }

        // Preserve existing signed query parameters verbatim without re-encoding Baidu's HMAC `sign`.
        let finalURLString = Self.appendAccessTokenPreservingSignature(dlink: dlink, accessToken: tokens.accessToken)
        guard let finalURL = URL(string: finalURLString) else {
            throw MediaTransportError.protocolViolation(reason: "invalid Baidu Pan dlink URL")
        }

        let size = (meta["size"] as? NSNumber)?.int64Value ?? entry.size ?? 0
        var headers = tokens.extraHeaders
        if headers["User-Agent"] == nil || headers["User-Agent"]?.isEmpty == true {
            headers["User-Agent"] = Self.requiredUserAgent
        }
        if headers["Referer"] == nil || headers["Referer"]?.isEmpty == true {
            headers["Referer"] = Self.defaultReferer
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

    private func fetchUserInfoJSON(tokens: CloudDriveTokens) async throws -> [String: Any] {
        var comps = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/nas")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "uinfo"),
            URLQueryItem(name: "access_token", value: tokens.accessToken)
        ]
        let json = try await performGETJSON(url: comps.url!, tokens: tokens)
        try checkBaiduErrno(json)
        return json
    }

    private func fetchQuotaJSON(tokens: CloudDriveTokens) async throws -> [String: Any] {
        var comps = URLComponents(string: "https://pan.baidu.com/api/quota")!
        comps.queryItems = [
            URLQueryItem(name: "checkfree", value: "1"),
            URLQueryItem(name: "checkexpire", value: "1"),
            URLQueryItem(name: "access_token", value: tokens.accessToken)
        ]
        let json = try await performGETJSON(url: comps.url!, tokens: tokens)
        try checkBaiduErrno(json)
        return json
    }

    private func performGETJSON(url: URL, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        for (key, value) in tokens.extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Always enforce Baidu Pan UA & default Referer unless caller explicitly supplied non-empty values.
        if request.value(forHTTPHeaderField: "User-Agent")?.isEmpty != false {
            request.setValue(Self.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Referer")?.isEmpty != false {
            request.setValue(Self.defaultReferer, forHTTPHeaderField: "Referer")
        }
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Baidu Pan",
            retryPolicy: retryPolicy
        )
        return json
    }

    private func checkBaiduErrno(_ json: [String: Any]) throws {
        guard let errno = (json["errno"] as? NSNumber)?.intValue, errno != 0 else { return }
        switch errno {
        case -6, 111, 110, 2:
            throw MediaTransportError.authentication(reason: "Baidu Pan auth error (\(errno))")
        case -9, 31066:
            throw MediaTransportError.transport(code: 404)
        case 31034, 31360:
            throw MediaTransportError.resourceBusy
        default:
            throw MediaTransportError.transport(code: errno)
        }
    }

    /// Appends `access_token` only if absent, preserving original query encoding so PCS `sign` remains valid.
    static func appendAccessTokenPreservingSignature(dlink: String, accessToken: String) -> String {
        if dlink.contains("access_token=") {
            return dlink
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encodedToken = accessToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? accessToken
        let separator = dlink.contains("?") ? "&" : "?"
        return "\(dlink)\(separator)access_token=\(encodedToken)"
    }

    /// Infers exact PCS `dlink` expiration time from `expires` or `time` query parameters (standard TTL is 8h).
    static func inferDLinkExpiry(from url: URL, now: Date = Date()) -> Date {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            let map = Dictionary(items.compactMap { item in item.value.map { (item.name.lowercased(), $0) } }, uniquingKeysWith: { first, _ in first })
            if let expiresStr = map["expires"] ?? map["expire"], let ts = TimeInterval(expiresStr), ts > 1_000_000_000 {
                // Subtract 5 minutes safety buffer to auto-refresh proactively before hard expiry.
                return Date(timeIntervalSince1970: ts - 300)
            }
            if let timeStr = map["time"], let issuedAt = TimeInterval(timeStr), issuedAt > 1_000_000_000 {
                // Baidu PCS dlink expires 8 hours after `time`; refresh at 7.5 hours.
                return Date(timeIntervalSince1970: issuedAt + (7.5 * 3600))
            }
        }
        // Conservative fallback when URL carries no timestamp.
        return now.addingTimeInterval(6 * 3600)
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
