import Foundation
import MediaTransportCore

/// Lock-free `ISO8601FormatStyle` parser avoiding per-entry `ISO8601DateFormatter` allocation (fixes B023).
private func parseProviderISO8601Date(_ raw: String?) -> Date? {
    guard let raw, !raw.isEmpty else { return nil }
    if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
        return d
    }
    return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw)
}

private func encodePathSegmentsRFC3986(_ path: String) -> String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let segments = path.split(separator: "/", omittingEmptySubsequences: true).map { segment -> String in
        String(segment).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(segment)
    }
    return segments.isEmpty ? "" : "/" + segments.joined(separator: "/")
}

private func applyExtraHeaders(_ tokens: CloudDriveTokens, to request: inout URLRequest) {
    for (key, value) in tokens.extraHeaders {
        if key.caseInsensitiveCompare("Authorization") == .orderedSame { continue }
        request.setValue(value, forHTTPHeaderField: key)
    }
}

private func nonCredentialHeaders(from extraHeaders: [String: String]) -> [String: String] {
    let blocked: Set<String> = ["authorization", "cookie", "x-plozz-auth-mode"]
    return extraHeaders.filter { !blocked.contains($0.key.lowercased()) }
}

// MARK: - 123 Cloud Drive

/// 123 Cloud Drive (123 云盘) Open API client with cursor pagination, business error checks,
/// O(depth) `CloudDriveFolderTrieCache` auto-populated on `list`, SHA-256 flight keys, and download URL validation.
public struct Cloud123Client: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .cloud123
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let folderTrie: CloudDriveFolderTrieCache
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default,
        folderTrie: CloudDriveFolderTrieCache = CloudDriveFolderTrieCache()
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
        self.folderTrie = folderTrie
    }

    /// Indicates whether `tokens` uses a 123 Pan Web Bearer session captured from in-app web login.
    public static func isWebSessionAuth(_ tokens: CloudDriveTokens) -> Bool {
        tokens.extraHeaders["X-Plozz-Auth-Mode"]?.lowercased() == "web"
    }

    /// Constructs Web Bearer tokens for 123 Pan (captured from in-app web login, requiring no OpenAPI AppKey).
    public static func buildWebSessionTokens(bearerToken: String, cookieHeader: String? = nil) -> CloudDriveTokens {
        var headers: [String: String] = [
            "X-Plozz-Auth-Mode": "web",
            "Platform": "web",
            "App-Version": "3",
            "Referer": "https://www.123pan.com/"
        ]
        if let cookieHeader, !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return CloudDriveTokens(
            accessToken: bearerToken.trimmingCharacters(in: .whitespacesAndNewlines),
            refreshToken: nil,
            expiresAt: nil,
            extraHeaders: headers
        )
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        if Self.isWebSessionAuth(tokens) {
            let url = URL(string: "https://www.123pan.com/b/api/user/info")!
            let json = try await getJSON(url: url, tokens: tokens)
            let data = json["data"] as? [String: Any]
            return (data?["Nickname"] as? String)
                ?? (data?["nickname"] as? String)
                ?? (data?["Passport"] as? String)
                ?? (data?["passport"] as? String)
        }
        let url = URL(string: "https://open-api.123pan.com/api/v1/user/info")!
        let json = try await getJSON(url: url, tokens: tokens)
        let data = json["data"] as? [String: Any]
        return (data?["nickname"] as? String) ?? (data?["passport"] as? String)
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            let parentID = try await self.resolveDirectoryID(
                relativePath: relativePath,
                rootPath: rootPath,
                namespace: ns,
                tokens: tokens
            )
            return try await self.listByParentID(
                parentID,
                baseRelativePath: relativePath,
                parentAbsolutePath: full,
                namespace: ns,
                tokens: tokens
            )
        }
    }

    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return try RemoteFileEntry(relativePath: "root", kind: .directory)
        }
        let parent = parentRelativePath(of: trimmed)
        let items = try await list(relativePath: parent, rootPath: rootPath, tokens: tokens)
        guard let found = items.first(where: { $0.relativePath == trimmed }) else {
            throw MediaTransportError.transport(code: 404)
        }
        return found
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            let entry = try await self.stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
            guard entry.kind == .file, let fileID = entry.stableFileID else {
                throw MediaTransportError.transport(code: 404)
            }
            let downloadURLString: String
            if Self.isWebSessionAuth(tokens) {
                let url = URL(string: "https://www.123pan.com/b/api/file/download_info")!
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 15
                applyExtraHeaders(tokens, to: &request)
                request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
                request.setValue("web", forHTTPHeaderField: "Platform")
                request.setValue("3", forHTTPHeaderField: "App-Version")
                let body: [String: Any] = [
                    "driveId": 0,
                    "fileId": Int64(fileID) ?? 0,
                    "fileName": entry.name,
                    "size": entry.size ?? 0,
                    "etag": (entry.strongETag ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                ]
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
                    request: request,
                    session: self.session,
                    providerName: "123 Pan",
                    retryPolicy: self.retryPolicy
                )
                try Self.validateResponseCode(json)
                guard let data = json["data"] as? [String: Any],
                      let dl = (data["DownloadUrl"] as? String) ?? (data["downloadUrl"] as? String),
                      !dl.isEmpty else {
                    throw MediaTransportError.protocolViolation(reason: "123 Pan web DownloadUrl missing")
                }
                downloadURLString = dl
            } else {
                var comps = URLComponents(string: "https://open-api.123pan.com/api/v1/file/download_info")!
                comps.queryItems = [URLQueryItem(name: "fileId", value: fileID)]
                let json = try await self.getJSON(url: comps.url!, tokens: tokens)
                guard let data = json["data"] as? [String: Any],
                      let dl = data["downloadUrl"] as? String else {
                    throw MediaTransportError.protocolViolation(reason: "123 Pan downloadUrl missing")
                }
                downloadURLString = dl
            }
            let downloadURL = try CloudDriveURLValidator.validateDownloadURL(downloadURLString, provider: "123 Pan")
            var headers = tokens.extraHeaders
            headers.removeValue(forKey: "X-Plozz-Auth-Mode")
            let allowedDomains = ["123pan.com", "123pan.cn", "123684.com", "123865.com", "123912.com"]
            let host = downloadURL.host?.lowercased() ?? ""
            let isHTTPS = downloadURL.scheme?.lowercased() == "https"
            let is123PanHost = allowedDomains.contains { host == $0 || host.hasSuffix("." + $0) }
            if !isHTTPS || !is123PanHost {
                let sensitiveHeaders: Set<String> = ["cookie", "platform", "app-version", "referer", "authorization"]
                headers = headers.filter { !sensitiveHeaders.contains($0.key.lowercased()) }
            }
            return CloudDriveDownloadDescriptor(
                url: downloadURL,
                byteSize: entry.size ?? 0,
                headers: headers,
                expiresAt: Date().addingTimeInterval(3000),
                etag: entry.strongETag
            )
        }
    }

    public func invalidateFolderCache(absolutePath: String? = nil, tokens: CloudDriveTokens? = nil) async {
        if let tokens {
            let ns = CloudDriveCredentialFingerprint.make(for: tokens)
            if let absolutePath {
                await folderTrie.invalidatePrefix(namespace: ns, absolutePath: absolutePath)
            } else {
                await folderTrie.invalidateNamespace(ns)
            }
        } else {
            await folderTrie.removeAll()
        }
    }

    private func resolveDirectoryID(
        relativePath: String,
        rootPath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> String {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        if full == "/" { return "0" }
        if let cached = await folderTrie.folderID(namespace: namespace, absolutePath: full) {
            return cached
        }

        let components = full.split(separator: "/").map(String.init)
        var currentID = "0"
        var startIndex = 0
        var absPrefix = ""

        if let deepest = await folderTrie.deepestCachedPrefix(namespace: namespace, absolutePath: full) {
            startIndex = deepest.matchedCount
            currentID = deepest.folderID
            absPrefix = "/" + components.prefix(startIndex).joined(separator: "/")
        }

        for idx in startIndex..<components.count {
            try Task.checkCancellation()
            let component = components[idx]
            let parentRel = components.prefix(idx).joined(separator: "/")
            let children = try await listByParentID(
                currentID,
                baseRelativePath: parentRel,
                parentAbsolutePath: absPrefix.isEmpty ? "/" : absPrefix,
                namespace: namespace,
                tokens: tokens
            )
            guard let dir = children.first(where: { $0.kind == .directory && $0.name == component }),
                  let nextID = dir.stableFileID else {
                throw MediaTransportError.transport(code: 404)
            }
            absPrefix = absPrefix.isEmpty ? "/\(component)" : "\(absPrefix)/\(component)"
            await folderTrie.set(folderID: nextID, namespace: namespace, absolutePath: absPrefix)
            currentID = nextID
        }
        return currentID
    }

    private func listByParentID(
        _ parentID: String,
        baseRelativePath: String,
        parentAbsolutePath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> [RemoteFileEntry] {
        var collected: [RemoteFileEntry] = []
        var discoveredFolders: [(name: String, folderID: String)] = []
        var lastFileId: Int64?
        var seenCursors: Set<Int64> = []
        let cleanBase = baseRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let webMode = Self.isWebSessionAuth(tokens)
        var page = 1
        for _ in 0..<200 {
            try Task.checkCancellation()
            let json: [String: Any]
            if webMode {
                var comps = URLComponents(string: "https://www.123pan.com/b/api/file/list/new")!
                comps.queryItems = [
                    URLQueryItem(name: "driveId", value: "0"),
                    URLQueryItem(name: "limit", value: "100"),
                    URLQueryItem(name: "Page", value: String(page)),
                    URLQueryItem(name: "orderBy", value: "file_name"),
                    URLQueryItem(name: "orderDirection", value: "asc"),
                    URLQueryItem(name: "trashed", value: "false"),
                    URLQueryItem(name: "parentFileId", value: parentID)
                ]
                json = try await getJSON(url: comps.url!, tokens: tokens)
            } else {
                var comps = URLComponents(string: "https://open-api.123pan.com/api/v2/file/list")!
                var items = [
                    URLQueryItem(name: "parentFileId", value: parentID),
                    URLQueryItem(name: "limit", value: "100")
                ]
                if let lastFileId, lastFileId > 0 {
                    items.append(URLQueryItem(name: "lastFileId", value: String(lastFileId)))
                }
                comps.queryItems = items
                json = try await getJSON(url: comps.url!, tokens: tokens)
            }
            let data = json["data"] as? [String: Any]
            let list = (data?["fileList"] as? [[String: Any]])
                ?? (data?["InfoList"] as? [[String: Any]])
                ?? []

            for item in list {
                guard let name = (item["filename"] as? String) ?? (item["FileName"] as? String), !name.isEmpty else { continue }
                let trashed = (item["trashed"] as? NSNumber)?.intValue ?? ((item["Trashed"] as? NSNumber)?.intValue ?? 0)
                if trashed != 0 { continue }
                let isDir = ((item["type"] as? NSNumber)?.intValue ?? ((item["Type"] as? NSNumber)?.intValue ?? 0)) == 1
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size = isDir ? nil : ((item["size"] as? NSNumber)?.int64Value ?? (item["Size"] as? NSNumber)?.int64Value)
                let fileID = ((item["fileId"] as? NSNumber) ?? (item["FileId"] as? NSNumber)).map { String($0.int64Value) }
                let rawETag = ((item["etag"] as? String) ?? (item["Etag"] as? String))?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let etag = rawETag.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
                let mtime = parseProviderISO8601Date((item["updateAt"] as? String) ?? (item["UpdateAt"] as? String))
                if isDir, let fileID, !fileID.isEmpty {
                    discoveredFolders.append((name: name, folderID: fileID))
                }
                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    stableFileID: fileID,
                    strongETag: etag
                ) {
                    collected.append(entry)
                }
            }

            if webMode {
                let nextValue = data?["Next"]
                let nextVal: String
                if let value = nextValue as? String {
                    nextVal = value
                } else if let value = nextValue as? NSNumber {
                    nextVal = value.stringValue
                } else {
                    nextVal = "-1"
                }
                if nextVal == "-1" || list.isEmpty {
                    break
                }
                page += 1
            } else {
                let nextCursor = (data?["lastFileId"] as? NSNumber)?.int64Value ?? -1
                if nextCursor <= 0 || list.isEmpty || !seenCursors.insert(nextCursor).inserted {
                    break
                }
                lastFileId = nextCursor
            }
        }
        if !discoveredFolders.isEmpty {
            await folderTrie.populateChildren(
                namespace: namespace,
                parentAbsolutePath: parentAbsolutePath,
                children: discoveredFolders
            )
        }
        return collected
    }

    private func getJSON(url: URL, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyExtraHeaders(tokens, to: &request)
        request.setValue(nil, forHTTPHeaderField: "X-Plozz-Auth-Mode")
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        if Self.isWebSessionAuth(tokens) {
            request.setValue("web", forHTTPHeaderField: "Platform")
            request.setValue("3", forHTTPHeaderField: "App-Version")
        } else {
            request.setValue("1", forHTTPHeaderField: "Platform")
        }
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "123 Pan",
            retryPolicy: retryPolicy
        )
        try Self.validateResponseCode(json)
        return json
    }

    private static func validateResponseCode(_ json: [String: Any]) throws {
        if let code = (json["code"] as? NSNumber)?.intValue, code != 0 {
            switch code {
            case 401, 403:
                throw MediaTransportError.authentication(reason: "123 Pan auth error (\(code))")
            case 404:
                throw MediaTransportError.transport(code: 404)
            case 429:
                throw MediaTransportError.resourceBusy
            default:
                throw MediaTransportError.transport(code: code)
            }
        }
    }
}

// MARK: - Guangya Cloud Drive

/// Guangya Cloud Drive (光鸭云盘) Open API client with cursor-loop protection (B024),
/// business error checking, HTTP/2 pooling, retry/backoff, and request coalescing.
public struct GuangyaCloudClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .guangya
    private let session: URLSession
    private let baseURL: URL
    private let retryPolicy: CloudDriveRetryPolicy
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public init(
        baseURL: URL = URL(string: "https://open.guangya.cloud")!,
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.baseURL = baseURL
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let url = baseURL.appendingPathComponent("api/v1/user/profile")
        let json = try await requestJSON(url: url, tokens: tokens)
        let data = (json["data"] as? [String: Any]) ?? json
        return (data["nickname"] as? String) ?? (data["username"] as? String)
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            try await self.performList(full: full, relativePath: relativePath, tokens: tokens)
        }
    }

    private func performList(full: String, relativePath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let cleanBase = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var collected: [RemoteFileEntry] = []
        var nextCursor: String?
        var seenCursors: Set<String> = []
        var page = 1

        for _ in 0..<100 {
            try Task.checkCancellation()
            guard var comps = URLComponents(url: baseURL.appendingPathComponent("api/v1/files/list"), resolvingAgainstBaseURL: false) else {
                throw MediaTransportError.invalidInput(reason: "invalid Guangya list URL")
            }
            var queryItems = [URLQueryItem(name: "path", value: full)]
            if let cursor = nextCursor, !cursor.isEmpty {
                queryItems.append(URLQueryItem(name: "cursor", value: cursor))
            } else if page > 1 {
                queryItems.append(URLQueryItem(name: "page", value: String(page)))
            }
            comps.queryItems = queryItems
            guard let requestURL = comps.url else {
                throw MediaTransportError.invalidInput(reason: "invalid Guangya list URL")
            }

            let json = try await requestJSON(url: requestURL, tokens: tokens)
            let data = (json["data"] as? [String: Any]) ?? json
            let items = (data["items"] as? [[String: Any]]) ?? (data["list"] as? [[String: Any]]) ?? []

            for item in items {
                guard let name = item["name"] as? String, !name.isEmpty else { continue }
                let isDir = (item["is_dir"] as? Bool) ?? ((item["type"] as? String) == "folder")
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
                let id = (item["id"] as? String) ?? (item["file_id"] as? String) ?? (item["id"] as? NSNumber)?.stringValue
                let mtime = parseProviderISO8601Date(item["updated_at"] as? String)
                    ?? (item["mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    stableFileID: id
                ) {
                    collected.append(entry)
                }
            }

            let cursor = (data["next_cursor"] as? String) ?? (data["cursor"] as? String)
            let hasMore = (data["has_more"] as? Bool) ?? false
            // Guard against repeating cursors causing infinite pagination loops (fixes B024).
            if let cursor, !cursor.isEmpty, seenCursors.insert(cursor).inserted {
                nextCursor = cursor
                page += 1
            } else if cursor == nil && hasMore && !items.isEmpty {
                nextCursor = nil
                page += 1
            } else {
                break
            }
        }
        return collected
    }

    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return try RemoteFileEntry(relativePath: "root", kind: .directory)
        }
        let parent = parentRelativePath(of: trimmed)
        let items = try await list(relativePath: parent, rootPath: rootPath, tokens: tokens)
        guard let found = items.first(where: { $0.relativePath == trimmed }) else {
            throw MediaTransportError.transport(code: 404)
        }
        return found
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            let entry = try await self.stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
            guard entry.kind == .file else {
                throw MediaTransportError.transport(code: 404)
            }
            guard var comps = URLComponents(url: self.baseURL.appendingPathComponent("api/v1/files/download"), resolvingAgainstBaseURL: false) else {
                throw MediaTransportError.invalidInput(reason: "invalid Guangya download URL")
            }
            var queryItems = [URLQueryItem(name: "path", value: full)]
            if let fileID = entry.stableFileID, !fileID.isEmpty {
                queryItems.append(URLQueryItem(name: "file_id", value: fileID))
            }
            comps.queryItems = queryItems
            guard let requestURL = comps.url else {
                throw MediaTransportError.invalidInput(reason: "invalid Guangya download URL")
            }
            let json = try await self.requestJSON(url: requestURL, tokens: tokens)
            let data = (json["data"] as? [String: Any]) ?? json
            guard let urlStr = (data["url"] as? String) ?? (data["download_url"] as? String) else {
                throw MediaTransportError.protocolViolation(reason: "Guangya download URL missing")
            }
            let url = try CloudDriveURLValidator.validateDownloadURL(urlStr, provider: "Guangya")
            return CloudDriveDownloadDescriptor(
                url: url,
                byteSize: entry.size ?? 0,
                headers: nonCredentialHeaders(from: tokens.extraHeaders),
                expiresAt: Date().addingTimeInterval(3600),
                etag: entry.strongETag
            )
        }
    }

    private func requestJSON(url: URL, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyExtraHeaders(tokens, to: &request)
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Guangya",
            retryPolicy: retryPolicy
        )
        if let code = (json["code"] as? NSNumber)?.intValue, code != 0, code != 200 {
            switch code {
            case 401, 403:
                throw MediaTransportError.authentication(reason: "Guangya auth error (\(code))")
            case 404:
                throw MediaTransportError.transport(code: 404)
            case 429:
                throw MediaTransportError.resourceBusy
            default:
                throw MediaTransportError.transport(code: code)
            }
        }
        return json
    }
}

// MARK: - Microsoft OneDrive

/// Microsoft OneDrive Graph API client with `@odata.nextLink` pagination, RFC 3986 path escaping,
/// HTTP/2 pooling, retry/backoff, and request coalescing.
public struct OneDriveClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .oneDrive
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let url = URL(string: "https://graph.microsoft.com/v1.0/me")!
        let json = try await getJSON(url: url, tokens: tokens)
        return (json["displayName"] as? String) ?? (json["userPrincipalName"] as? String)
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            try await self.performList(full: full, relativePath: relativePath, tokens: tokens)
        }
    }

    private func performList(full: String, relativePath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        var nextURL: URL?
        if full == "/" {
            nextURL = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root/children?$top=200")
        } else {
            let encoded = encodePathSegmentsRFC3986(full)
            guard let builtURL = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:\(encoded):/children?$top=200") else {
                throw MediaTransportError.invalidInput(reason: "invalid OneDrive path URL")
            }
            nextURL = builtURL
        }

        let cleanBase = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var collected: [RemoteFileEntry] = []
        var seenLinks: Set<String> = []

        for _ in 0..<200 {
            try Task.checkCancellation()
            guard let url = nextURL else { break }
            let json = try await getJSON(url: url, tokens: tokens)
            let values = (json["value"] as? [[String: Any]]) ?? []
            for item in values {
                guard let name = item["name"] as? String, !name.isEmpty else { continue }
                let isDir = item["folder"] != nil
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
                let id = item["id"] as? String
                let mtime = parseProviderISO8601Date(item["lastModifiedDateTime"] as? String)
                let rawETag = (item["eTag"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let etag = rawETag.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    stableFileID: id,
                    strongETag: etag
                ) {
                    collected.append(entry)
                }
            }
            if let nextStr = json["@odata.nextLink"] as? String,
               seenLinks.insert(nextStr).inserted,
               let parsed = URL(string: nextStr),
               Self.isTrustedGraphNextLink(parsed) {
                nextURL = parsed
            } else {
                nextURL = nil
            }
        }
        return collected
    }

    /// Validates OneDrive `@odata.nextLink` targets HTTPS on Microsoft Graph / SharePoint before sending Bearer token.
    private static func isTrustedGraphNextLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "graph.microsoft.com"
            || host.hasSuffix(".graph.microsoft.com")
            || host.hasSuffix(".sharepoint.com")
            || host == "graph.microsoft.us"
            || host == "microsoftgraph.chinacloudapi.cn"
    }

    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let url: URL
        if full == "/" {
            url = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root")!
        } else {
            let encoded = encodePathSegmentsRFC3986(full)
            guard let built = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:\(encoded)") else {
                throw MediaTransportError.invalidInput(reason: "invalid OneDrive item URL")
            }
            url = built
        }
        let item = try await getJSON(url: url, tokens: tokens)
        let isDir = item["folder"] != nil
        let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
        let rel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let mtime = parseProviderISO8601Date(item["lastModifiedDateTime"] as? String)
        let rawETag = (item["eTag"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let etag = rawETag.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
        return try RemoteFileEntry(
            relativePath: rel.isEmpty ? "root" : rel,
            kind: isDir ? .directory : .file,
            size: size,
            modifiedAt: mtime,
            stableFileID: item["id"] as? String,
            strongETag: etag
        )
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            guard full != "/" else {
                throw MediaTransportError.invalidInput(reason: "cannot download OneDrive root directory")
            }
            let encoded = encodePathSegmentsRFC3986(full)
            guard let url = URL(string: "https://graph.microsoft.com/v1.0/me/drive/root:\(encoded)") else {
                throw MediaTransportError.invalidInput(reason: "invalid OneDrive item URL")
            }
            let item = try await self.getJSON(url: url, tokens: tokens)
            guard let downloadStr = item["@microsoft.graph.downloadUrl"] as? String else {
                throw MediaTransportError.protocolViolation(reason: "OneDrive downloadUrl missing")
            }
            let downloadURL = try CloudDriveURLValidator.validateDownloadURL(downloadStr, provider: "OneDrive")
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            let rawETag = (item["eTag"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            let etag = rawETag.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
            return CloudDriveDownloadDescriptor(
                url: downloadURL,
                byteSize: size,
                headers: nonCredentialHeaders(from: tokens.extraHeaders),
                expiresAt: Date().addingTimeInterval(3000),
                etag: etag
            )
        }
    }

    private func getJSON(url: URL, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyExtraHeaders(tokens, to: &request)
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "OneDrive",
            retryPolicy: retryPolicy
        )
        return json
    }
}

// MARK: - Google Drive

/// Google Drive API v3 client with O(depth) `CloudDriveFolderTrieCache` (auto-populated from `list`),
/// targeted single-item `stat()` query (B026), `nextPageToken` pagination, and request coalescing.
public struct GoogleDriveClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .googleDrive
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let folderTrie: CloudDriveFolderTrieCache
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default,
        folderTrie: CloudDriveFolderTrieCache = CloudDriveFolderTrieCache()
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
        self.folderTrie = folderTrie
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress)")!
        let json = try await getJSON(url: url, tokens: tokens)
        let user = json["user"] as? [String: Any]
        return (user?["displayName"] as? String) ?? (user?["emailAddress"] as? String)
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            let folderID = try await self.resolveFolderID(
                relativePath: relativePath,
                rootPath: rootPath,
                namespace: ns,
                tokens: tokens
            )
            return try await self.listChildren(
                folderID: folderID,
                baseRelativePath: relativePath,
                parentAbsolutePath: full,
                namespace: ns,
                tokens: tokens
            )
        }
    }

    /// Targeted single-item Drive query avoiding full-parent pagination on huge folders (fixes B026).
    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return try RemoteFileEntry(relativePath: "root", kind: .directory, stableFileID: "root")
        }
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let parent = parentRelativePath(of: trimmed)
        let parentID = try await resolveFolderID(relativePath: parent, rootPath: rootPath, namespace: ns, tokens: tokens)
        let itemName = String(trimmed.split(separator: "/").last ?? "")
        let escapedParent = Self.escapeDriveQueryLiteral(parentID)
        let escapedName = Self.escapeDriveQueryLiteral(itemName)

        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(
                name: "q",
                value: "'\(escapedParent)' in parents and name = '\(escapedName)' and trashed = false"
            ),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,size,modifiedTime,md5Checksum)"),
            URLQueryItem(name: "pageSize", value: "1")
        ]
        let json = try await getJSON(url: comps.url!, tokens: tokens)
        guard let files = json["files"] as? [[String: Any]], let item = files.first else {
            throw MediaTransportError.transport(code: 404)
        }
        let mime = item["mimeType"] as? String
        let isDir = mime == "application/vnd.google-apps.folder"
        let size: Int64? = isDir ? nil : ((item["size"] as? String).flatMap(Int64.init) ?? (item["size"] as? NSNumber)?.int64Value)
        let mtime = parseProviderISO8601Date(item["modifiedTime"] as? String)
        let rawMD5 = (item["md5Checksum"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let etag = rawMD5.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
        let id = item["id"] as? String
        if isDir, let id, !id.isEmpty {
            let abs = normalizedAbsolutePath(rootPath: rootPath, relativePath: trimmed)
            await folderTrie.set(folderID: id, namespace: ns, absolutePath: abs)
        }
        return try RemoteFileEntry(
            relativePath: trimmed,
            kind: isDir ? .directory : .file,
            size: size,
            modifiedAt: mtime,
            stableFileID: id,
            strongETag: etag,
            mimeType: mime
        )
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            let entry = try await self.stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
            guard entry.kind == .file, let fileID = entry.stableFileID else {
                throw MediaTransportError.transport(code: 404)
            }
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            let encodedID = fileID.addingPercentEncoding(withAllowedCharacters: allowed) ?? fileID
            guard let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(encodedID)?alt=media") else {
                throw MediaTransportError.invalidInput(reason: "invalid Google Drive file URL")
            }
            var headers = tokens.extraHeaders
            headers["Authorization"] = "Bearer \(tokens.accessToken)"
            return CloudDriveDownloadDescriptor(
                url: url,
                byteSize: entry.size ?? 0,
                headers: headers,
                expiresAt: tokens.expiresAt,
                etag: entry.strongETag
            )
        }
    }

    public func invalidateFolderCache(absolutePath: String? = nil, tokens: CloudDriveTokens? = nil) async {
        if let tokens {
            let ns = CloudDriveCredentialFingerprint.make(for: tokens)
            if let absolutePath {
                await folderTrie.invalidatePrefix(namespace: ns, absolutePath: absolutePath)
            } else {
                await folderTrie.invalidateNamespace(ns)
            }
        } else {
            await folderTrie.removeAll()
        }
    }

    /// Resolves folder path segments in O(depth) using the trie cache + targeted `pageSize=1` Drive queries.
    private func resolveFolderID(
        relativePath: String,
        rootPath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> String {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        if full == "/" { return "root" }
        if let cached = await folderTrie.folderID(namespace: namespace, absolutePath: full) {
            return cached
        }

        let parts = full.split(separator: "/").map(String.init)
        var currentID = "root"
        var startIndex = 0
        var absPrefix = ""

        if let deepest = await folderTrie.deepestCachedPrefix(namespace: namespace, absolutePath: full) {
            startIndex = deepest.matchedCount
            currentID = deepest.folderID
            absPrefix = "/" + parts.prefix(startIndex).joined(separator: "/")
        }

        for idx in startIndex..<parts.count {
            try Task.checkCancellation()
            let part = parts[idx]
            absPrefix += "/\(part)"
            let escapedParent = Self.escapeDriveQueryLiteral(currentID)
            let escapedName = Self.escapeDriveQueryLiteral(part)
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            comps.queryItems = [
                URLQueryItem(
                    name: "q",
                    value: "'\(escapedParent)' in parents and name = '\(escapedName)' and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
                ),
                URLQueryItem(name: "fields", value: "files(id,name)"),
                URLQueryItem(name: "pageSize", value: "1")
            ]
            let json = try await getJSON(url: comps.url!, tokens: tokens)
            let files = (json["files"] as? [[String: Any]]) ?? []
            guard let nextID = files.first?["id"] as? String, !nextID.isEmpty else {
                throw MediaTransportError.transport(code: 404)
            }
            await folderTrie.set(folderID: nextID, namespace: namespace, absolutePath: absPrefix)
            currentID = nextID
        }
        return currentID
    }

    private func listChildren(
        folderID: String,
        baseRelativePath: String,
        parentAbsolutePath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> [RemoteFileEntry] {
        var collected: [RemoteFileEntry] = []
        var discoveredFolders: [(name: String, folderID: String)] = []
        var pageToken: String?
        var seenTokens: Set<String> = []
        let cleanBase = baseRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let escapedFolderID = Self.escapeDriveQueryLiteral(folderID)

        for _ in 0..<200 {
            try Task.checkCancellation()
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var queryItems = [
                URLQueryItem(name: "q", value: "'\(escapedFolderID)' in parents and trashed = false"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum)"),
                URLQueryItem(name: "pageSize", value: "1000")
            ]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            comps.queryItems = queryItems

            let json = try await getJSON(url: comps.url!, tokens: tokens)
            let files = (json["files"] as? [[String: Any]]) ?? []
            for item in files {
                guard let name = item["name"] as? String, !name.isEmpty else { continue }
                let mime = item["mimeType"] as? String
                let isDir = mime == "application/vnd.google-apps.folder"
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size: Int64? = isDir ? nil : ((item["size"] as? String).flatMap(Int64.init) ?? (item["size"] as? NSNumber)?.int64Value)
                let mtime = parseProviderISO8601Date(item["modifiedTime"] as? String)
                let rawMD5 = (item["md5Checksum"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let etag = rawMD5.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
                let id = item["id"] as? String
                if isDir, let id, !id.isEmpty {
                    discoveredFolders.append((name: name, folderID: id))
                }
                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    stableFileID: id,
                    strongETag: etag,
                    mimeType: mime
                ) {
                    collected.append(entry)
                }
            }
            if let next = json["nextPageToken"] as? String, !next.isEmpty, seenTokens.insert(next).inserted {
                pageToken = next
            } else {
                break
            }
        }
        if !discoveredFolders.isEmpty {
            await folderTrie.populateChildren(
                namespace: namespace,
                parentAbsolutePath: parentAbsolutePath,
                children: discoveredFolders
            )
        }
        return collected
    }

    private func getJSON(url: URL, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        applyExtraHeaders(tokens, to: &request)
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Google Drive",
            retryPolicy: retryPolicy
        )
        return json
    }

    private static func escapeDriveQueryLiteral(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }
}

// MARK: - Dropbox

/// Dropbox API v2 client with `has_more` + `/files/list_folder/continue` pagination,
/// deleted-entry filtering, root stat support, HTTP/2 pooling, retry/backoff, and request coalescing.
public struct DropboxClient: CloudDriveBackendClient, Sendable {
    public let provider: CloudDriveProvider = .dropbox
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let url = URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!
        let json = try await postJSON(url: url, body: nil, tokens: tokens)
        let name = json["name"] as? [String: Any]
        return (name?["display_name"] as? String) ?? (json["email"] as? String)
    }

    public func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            try await self.performList(full: full, relativePath: relativePath, tokens: tokens)
        }
    }

    private func performList(full: String, relativePath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        let dropboxPath = full == "/" ? "" : full
        let cleanBase = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        var collected: [RemoteFileEntry] = []
        var seenCursors: Set<String> = []
        let maxPages = 200
        var json = try await postJSON(
            url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!,
            body: ["path": dropboxPath, "include_deleted": false],
            tokens: tokens
        )

        for pageIndex in 0..<maxPages {
            try Task.checkCancellation()
            let entries = (json["entries"] as? [[String: Any]]) ?? []
            for item in entries {
                let tag = item[".tag"] as? String
                if tag == "deleted" { continue }
                guard let name = item["name"] as? String, !name.isEmpty else { continue }
                let isDir = tag == "folder"
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
                let mtime = parseProviderISO8601Date(item["server_modified"] as? String)
                let rev = (item["content_hash"] as? String) ?? (item["rev"] as? String)
                let etag = rev.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    stableFileID: item["id"] as? String,
                    strongETag: etag
                ) {
                    collected.append(entry)
                }
            }
            let hasMore = (json["has_more"] as? Bool) ?? false
            guard pageIndex + 1 < maxPages,
                  hasMore,
                  let cursor = json["cursor"] as? String,
                  seenCursors.insert(cursor).inserted else { break }
            json = try await postJSON(
                url: URL(string: "https://api.dropboxapi.com/2/files/list_folder/continue")!,
                body: ["cursor": cursor],
                tokens: tokens
            )
        }
        return collected
    }

    public func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        if full == "/" {
            return try RemoteFileEntry(relativePath: "root", kind: .directory)
        }
        let url = URL(string: "https://api.dropboxapi.com/2/files/get_metadata")!
        let item = try await postJSON(url: url, body: ["path": full], tokens: tokens)
        let isDir = (item[".tag"] as? String) == "folder"
        let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
        let rel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let mtime = parseProviderISO8601Date(item["server_modified"] as? String)
        let rev = (item["content_hash"] as? String) ?? (item["rev"] as? String)
        let etag = rev.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
        return try RemoteFileEntry(
            relativePath: rel.isEmpty ? "root" : rel,
            kind: isDir ? .directory : .file,
            size: size,
            modifiedAt: mtime,
            stableFileID: item["id"] as? String,
            strongETag: etag
        )
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let flightKey = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            guard full != "/" else {
                throw MediaTransportError.invalidInput(reason: "cannot download Dropbox root directory")
            }
            let url = URL(string: "https://api.dropboxapi.com/2/files/get_temporary_link")!
            let json = try await self.postJSON(url: url, body: ["path": full], tokens: tokens)
            guard let linkStr = json["link"] as? String else {
                throw MediaTransportError.protocolViolation(reason: "Dropbox temporary link missing")
            }
            let linkURL = try CloudDriveURLValidator.validateDownloadURL(linkStr, provider: "Dropbox")
            let metadata = json["metadata"] as? [String: Any]
            let size = (metadata?["size"] as? NSNumber)?.int64Value ?? 0
            let rev = (metadata?["content_hash"] as? String) ?? (metadata?["rev"] as? String)
            let etag = rev.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
            return CloudDriveDownloadDescriptor(
                url: linkURL,
                byteSize: size,
                headers: nonCredentialHeaders(from: tokens.extraHeaders),
                expiresAt: Date().addingTimeInterval(3 * 3600),
                etag: etag
            )
        }
    }

    private func postJSON(url: URL, body: [String: Any]?, tokens: CloudDriveTokens) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        applyExtraHeaders(tokens, to: &request)
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
                request: request,
                session: session,
                providerName: "Dropbox",
                retryPolicy: retryPolicy
            )
            return json
        } catch MediaTransportError.transport(code: 409) {
            // Dropbox API v2 uses HTTP 409 for path/not_found errors.
            throw MediaTransportError.transport(code: 404)
        }
    }
}
