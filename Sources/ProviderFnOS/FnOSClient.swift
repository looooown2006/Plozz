import Foundation
import Security

/// Thread-safe box wrapping `UserDefaults` for Swift 6 strict concurrency.
private final class FnOSSendableUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

/// Shared HTTP/2 connection-pooled `URLSession` for fnOS (飞牛影视) servers.
public final class FnOSHTTPPool: Sendable {
    public static let shared = FnOSHTTPPool()

    public let session: URLSession

    public init(maxConnectionsPerHost: Int = 12) {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = max(4, maxConnectionsPerHost)
        config.httpShouldUsePipelining = true
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config)
    }
}

// MARK: - Models (P05: Multi-server, Tracks, Chapters, Pagination)

/// Connected fnOS (飞牛影视 / Trim Media) server account.
public struct FnOSServerAccount: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var displayName: String
    public var baseURL: URL
    public var username: String
    public var createdAt: Date
    public var isDefault: Bool
    public var serverVersion: String?
    public var lastConnectedAt: Date?

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        baseURL: URL,
        username: String,
        createdAt: Date = Date(),
        isDefault: Bool = false,
        serverVersion: String? = nil,
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.baseURL = baseURL
        self.username = username
        self.createdAt = createdAt
        self.isDefault = isDefault
        self.serverVersion = serverVersion
        self.lastConnectedAt = lastConnectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, baseURL, username, createdAt, isDefault, serverVersion, lastConnectedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.baseURL = try c.decode(URL.self, forKey: .baseURL)
        self.username = try c.decode(String.self, forKey: .username)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        self.serverVersion = try c.decodeIfPresent(String.self, forKey: .serverVersion)
        self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }
}

/// Subtitle stream metadata parsed from fnOS playback/media info (P05).
public struct FnOSSubtitleTrack: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let index: Int
    public let language: String?
    public let title: String?
    public let codec: String?
    public let isDefault: Bool
    public let isForced: Bool
    public let isExternal: Bool
    public let downloadURL: URL?

    public init(
        id: String,
        index: Int,
        language: String? = nil,
        title: String? = nil,
        codec: String? = nil,
        isDefault: Bool = false,
        isForced: Bool = false,
        isExternal: Bool = false,
        downloadURL: URL? = nil
    ) {
        self.id = id
        self.index = index
        self.language = language
        self.title = title
        self.codec = codec
        self.isDefault = isDefault
        self.isForced = isForced
        self.isExternal = isExternal
        self.downloadURL = downloadURL
    }
}

/// Audio stream metadata parsed from fnOS playback/media info (P05).
public struct FnOSAudioTrack: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let index: Int
    public let language: String?
    public let title: String?
    public let codec: String?
    public let channels: Int?
    public let channelLayout: String?
    public let bitrate: Int?
    public let sampleRate: Int?
    public let isDefault: Bool
    public let isAtmos: Bool

    public init(
        id: String,
        index: Int,
        language: String? = nil,
        title: String? = nil,
        codec: String? = nil,
        channels: Int? = nil,
        channelLayout: String? = nil,
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        isDefault: Bool = false,
        isAtmos: Bool = false
    ) {
        self.id = id
        self.index = index
        self.language = language
        self.title = title
        self.codec = codec
        self.channels = channels
        self.channelLayout = channelLayout
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.isDefault = isDefault
        self.isAtmos = isAtmos
    }
}

/// Chapter or skip-segment marker parsed from fnOS playback info (P05).
public struct FnOSChapterMarker: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case chapter
        case intro
        case outro
        case recap
    }

    public let id: String
    public let title: String
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval?
    public let kind: Kind

    public init(
        id: String = UUID().uuidString,
        title: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval? = nil,
        kind: Kind = .chapter
    ) {
        self.id = id
        self.title = title
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = endSeconds.map { max(startSeconds, $0) }
        self.kind = kind
    }
}

/// Full playback descriptor including stream URL, auth headers, video specs, tracks, and chapters (P05).
public struct FnOSPlaybackInfo: Codable, Hashable, Sendable {
    public let itemGUID: String
    public let mediaGUID: String?
    public let streamURL: URL
    public let authHeaders: [String: String]
    public let durationSeconds: TimeInterval?
    public let resumeSeconds: TimeInterval?
    public let videoCodec: String?
    public let width: Int?
    public let height: Int?
    public let dynamicRange: String?
    public let audioTracks: [FnOSAudioTrack]
    public let subtitleTracks: [FnOSSubtitleTrack]
    public let chapters: [FnOSChapterMarker]

    public init(
        itemGUID: String,
        mediaGUID: String? = nil,
        streamURL: URL,
        authHeaders: [String: String] = [:],
        durationSeconds: TimeInterval? = nil,
        resumeSeconds: TimeInterval? = nil,
        videoCodec: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        dynamicRange: String? = nil,
        audioTracks: [FnOSAudioTrack] = [],
        subtitleTracks: [FnOSSubtitleTrack] = [],
        chapters: [FnOSChapterMarker] = []
    ) {
        self.itemGUID = itemGUID
        self.mediaGUID = mediaGUID
        self.streamURL = streamURL
        self.authHeaders = authHeaders
        self.durationSeconds = durationSeconds
        self.resumeSeconds = resumeSeconds
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.dynamicRange = dynamicRange
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.chapters = chapters
    }
}

public struct FnOSMediaItem: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let overview: String?
    public let year: Int?
    public let mediaType: String
    public let posterURL: URL?
    public let backdropURL: URL?
    public let durationSeconds: TimeInterval?
    public let resumeSeconds: TimeInterval?
    public let serverID: String?
    public let audioTracks: [FnOSAudioTrack]
    public let subtitleTracks: [FnOSSubtitleTrack]
    public let chapters: [FnOSChapterMarker]

    public init(
        id: String,
        title: String,
        overview: String? = nil,
        year: Int? = nil,
        mediaType: String = "movie",
        posterURL: URL? = nil,
        backdropURL: URL? = nil,
        durationSeconds: TimeInterval? = nil,
        resumeSeconds: TimeInterval? = nil,
        serverID: String? = nil,
        audioTracks: [FnOSAudioTrack] = [],
        subtitleTracks: [FnOSSubtitleTrack] = [],
        chapters: [FnOSChapterMarker] = []
    ) {
        self.id = id
        self.title = title
        self.overview = overview
        self.year = year
        self.mediaType = mediaType
        self.posterURL = posterURL
        self.backdropURL = backdropURL
        self.durationSeconds = durationSeconds
        self.resumeSeconds = resumeSeconds
        self.serverID = serverID
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.chapters = chapters
    }
}

/// Paginated fnOS library response exposing continuation metadata.
public struct FnOSLibraryPage: Hashable, Sendable {
    public let items: [FnOSMediaItem]
    public let page: Int
    public let pageSize: Int
    public let totalCount: Int?
    public let hasMore: Bool

    public init(items: [FnOSMediaItem], page: Int, pageSize: Int, totalCount: Int?, hasMore: Bool) {
        self.items = items
        self.page = page
        self.pageSize = pageSize
        self.totalCount = totalCount
        self.hasMore = hasMore
    }
}

/// Multi-server health probe result (P05).
public struct FnOSServerHealthReport: Hashable, Sendable {
    public let serverID: String
    public let displayName: String
    public let isReachable: Bool
    public let isAuthenticated: Bool
    public let latencyMs: Double?
    public let errorDescription: String?

    public init(
        serverID: String,
        displayName: String,
        isReachable: Bool,
        isAuthenticated: Bool,
        latencyMs: Double? = nil,
        errorDescription: String? = nil
    ) {
        self.serverID = serverID
        self.displayName = displayName
        self.isReachable = isReachable
        self.isAuthenticated = isAuthenticated
        self.latencyMs = latencyMs
        self.errorDescription = errorDescription
    }
}

public enum FnOSError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL
    case insecureRemoteHTTPNotAllowed
    case authenticationFailed
    case serverError(Int)
    case missingStreamURL
    case timeout
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "飞牛服务器地址无效"
        case .insecureRemoteHTTPNotAllowed: return "远程飞牛服务器需使用 HTTPS，或显式允许不安全的 HTTP 连接"
        case .authenticationFailed: return "飞牛账号认证失败，请检查用户名或密码"
        case .serverError(let code): return "飞牛服务器返回错误 (\(code))"
        case .missingStreamURL: return "无法获取飞牛媒体播放地址"
        case .timeout: return "连接飞牛服务器超时"
        case .cancelled: return "飞牛请求已取消"
        }
    }
}

// MARK: - Account Store (Atomic Keychain + Multi-Server Selection)

/// Persists fnOS server configurations and stores session tokens atomically in Keychain.
public actor FnOSAccountStore {
    public static let shared = FnOSAccountStore()

    private let defaultsBox: FnOSSendableUserDefaults
    private let key = "plozz.fnos.accounts.v1"
    private let activeServerKey = "plozz.fnos.activeServerID.v1"
    private let keychainService = "com.thatcube.plozz.fnos.tokens"

    public init(defaults: UserDefaults = .standard) {
        self.defaultsBox = FnOSSendableUserDefaults(defaults)
    }

    public func accounts() -> [FnOSServerAccount] {
        guard let data = defaultsBox.defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([FnOSServerAccount].self, from: data) else {
            return []
        }
        return decoded
    }

    public func account(id: String) -> FnOSServerAccount? {
        accounts().first { $0.id == id }
    }

    public func activeServerID() -> String? {
        if let saved = defaultsBox.defaults.string(forKey: activeServerKey),
           accounts().contains(where: { $0.id == saved }) {
            return saved
        }
        let all = accounts()
        return all.first(where: \.isDefault)?.id ?? all.first?.id
    }

    public func activeAccount() -> FnOSServerAccount? {
        guard let id = activeServerID() else { return nil }
        return account(id: id)
    }

    public func setActiveServer(id: String) {
        var all = accounts()
        guard all.contains(where: { $0.id == id }) else { return }
        for index in all.indices {
            all[index].isDefault = (all[index].id == id)
        }
        if let data = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(data, forKey: key)
        }
        defaultsBox.defaults.set(id, forKey: activeServerKey)
    }

    public func save(account: FnOSServerAccount, token: String) throws {
        var all = accounts()
        var updatedAccount = account
        if all.isEmpty {
            updatedAccount.isDefault = true
        }
        if let idx = all.firstIndex(where: { $0.id == updatedAccount.id }) {
            all[idx] = updatedAccount
        } else {
            all.append(updatedAccount)
        }
        // Encode first, write Keychain atomically BEFORE publishing metadata to UserDefaults.
        let encoded = try JSONEncoder().encode(all)
        try saveToken(token, for: updatedAccount.id)
        defaultsBox.defaults.set(encoded, forKey: key)
        if updatedAccount.isDefault || defaultsBox.defaults.string(forKey: activeServerKey) == nil {
            defaultsBox.defaults.set(updatedAccount.id, forKey: activeServerKey)
        }
    }

    public func updateToken(_ token: String, for accountID: String) throws -> Bool {
        guard account(id: accountID) != nil else { return false }
        try saveToken(token, for: accountID)
        return true
    }

    public func updateServerMetadata(id: String, version: String?, lastConnectedAt: Date = Date()) {
        var all = accounts()
        guard let idx = all.firstIndex(where: { $0.id == id }) else { return }
        all[idx].serverVersion = version ?? all[idx].serverVersion
        all[idx].lastConnectedAt = lastConnectedAt
        if let encoded = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(encoded, forKey: key)
        }
    }

    public func removeAccount(id: String) {
        var all = accounts()
        all.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(data, forKey: key)
        }
        if defaultsBox.defaults.string(forKey: activeServerKey) == id {
            defaultsBox.defaults.set(all.first?.id, forKey: activeServerKey)
        }
        deleteToken(for: id)
    }

    public func token(for accountID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func saveToken(_ token: String, for accountID: String) throws {
        let tokenData = Data(token.utf8)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: tokenData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = tokenData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
            return
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
    }

    private func deleteToken(for accountID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Single-Flight Metadata Deduplicator & Cache

private actor FnOSMetadataCache<Value: Sendable> {
    private struct Entry {
        let value: Value
        let cachedAt: Date
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<Value, Error>] = [:]
    private let ttl: TimeInterval
    private let maxEntries: Int

    init(ttl: TimeInterval = 30, maxEntries: Int = 256) {
        self.ttl = ttl
        self.maxEntries = maxEntries
    }

    func fetch(key: String, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let now = Date()
        if let cached = entries[key], now.timeIntervalSince(cached.cachedAt) < ttl {
            return cached.value
        }
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task<Value, Error> {
            try await operation()
        }
        inFlight[key] = task
        do {
            let value = try await task.value
            if inFlight[key] == task {
                inFlight.removeValue(forKey: key)
            }
            if entries.count >= maxEntries,
               let oldest = entries.min(by: { $0.value.cachedAt < $1.value.cachedAt })?.key {
                entries.removeValue(forKey: oldest)
            }
            entries[key] = Entry(value: value, cachedAt: Date())
            return value
        } catch {
            if inFlight[key] == task {
                inFlight.removeValue(forKey: key)
            }
            throw error
        }
    }

    func invalidateAll() {
        entries.removeAll()
    }
}

// MARK: - FnOS REST API Client

/// REST API client for fnOS (飞牛影视 / Trim Media Server).
///
/// Highlights (P05 + performance):
/// - Shared HTTP/2 connection pooling & exponential-backoff retry on transient 5xx/timeouts.
/// - Single-flight deduplication & short-TTL caching for metadata and playback info fetches.
/// - Parses full audio tracks (incl. Dolby Atmos), subtitle tracks, and chapter/intro/outro markers.
/// - Enforces HTTPS for public internet hosts while allowing HTTP for private LAN / loopback NAS hosts.
public struct FnOSClient: Sendable {
    private let session: URLSession
    private let allowInsecureRemoteHTTP: Bool
    private let maxRetries: Int
    private let playbackCache = FnOSMetadataCache<FnOSPlaybackInfo>(ttl: 30, maxEntries: 128)
    private let itemCache = FnOSMetadataCache<FnOSMediaItem>(ttl: 60, maxEntries: 256)
    private let libraryCache = FnOSMetadataCache<FnOSLibraryPage>(ttl: 20, maxEntries: 64)

    public init(
        session: URLSession = FnOSHTTPPool.shared.session,
        allowInsecureRemoteHTTP: Bool = false,
        maxRetries: Int = 2
    ) {
        self.session = session
        self.allowInsecureRemoteHTTP = allowInsecureRemoteHTTP
        self.maxRetries = max(0, maxRetries)
    }

    public func invalidateCache() async {
        await playbackCache.invalidateAll()
        await itemCache.invalidateAll()
        await libraryCache.invalidateAll()
    }

    /// Signs in against fnOS Trim Media API (`/v/api/v1/login`) and returns the bearer token.
    public func signIn(baseURL: URL, username: String, password: String) async throws -> String {
        let url = try endpointURL(baseURL: baseURL, path: "v/api/v1/login")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "app_name": "trimemedia-ios",
            "username": username,
            "password": password
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await performJSONRequest(request)
        let payload = (json["data"] as? [String: Any]) ?? json
        guard let token = (payload["token"] as? String) ?? (payload["access_token"] as? String),
              !token.isEmpty else {
            throw FnOSError.authenticationFailed
        }
        return token
    }

    /// Fetches a paginated library slice with total count and `hasMore` continuation indicator.
    public func fetchLibraryPage(
        baseURL: URL,
        token: String,
        page: Int = 1,
        pageSize: Int = 50,
        serverID: String? = nil
    ) async throws -> FnOSLibraryPage {
        let safePage = max(1, page)
        let safeSize = max(1, min(200, pageSize))
        let cacheKey = "\(baseURL.absoluteString)|\(token.hashValue)|p\(safePage)|s\(safeSize)|\(serverID ?? "")"
        return try await libraryCache.fetch(key: cacheKey) {
            let url = try self.endpointURL(
                baseURL: baseURL,
                path: "v/api/v1/item/list",
                queryItems: [
                    URLQueryItem(name: "page", value: String(safePage)),
                    URLQueryItem(name: "page_size", value: String(safeSize))
                ]
            )
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(token, forHTTPHeaderField: "Authorization")

            let json = try await self.performJSONRequest(request)
            let payload = (json["data"] as? [String: Any]) ?? json
            let list = (payload["list"] as? [[String: Any]]) ?? []
            let items = self.parseItems(list, baseURL: baseURL, serverID: serverID)
            let total = Self.parseInt(payload["total"] ?? payload["total_count"])
            let hasMore: Bool
            if let total {
                hasMore = (safePage * safeSize) < total && !items.isEmpty
            } else {
                hasMore = items.count >= safeSize
            }
            return FnOSLibraryPage(
                items: items,
                page: safePage,
                pageSize: safeSize,
                totalCount: total,
                hasMore: hasMore
            )
        }
    }

    /// Fetches recently added / library items from fnOS.
    public func fetchLibraryItems(baseURL: URL, token: String, page: Int = 1, pageSize: Int = 50) async throws -> [FnOSMediaItem] {
        try await fetchLibraryPage(baseURL: baseURL, token: token, page: page, pageSize: pageSize).items
    }

    /// Fetches detailed metadata for a single item (deduped & cached).
    public func fetchItemMetadata(
        baseURL: URL,
        token: String,
        itemGUID: String,
        serverID: String? = nil
    ) async throws -> FnOSMediaItem {
        let cacheKey = "\(baseURL.absoluteString)|\(token.hashValue)|\(itemGUID)"
        return try await itemCache.fetch(key: cacheKey) {
            let url = try self.endpointURL(
                baseURL: baseURL,
                path: "v/api/v1/item/detail",
                queryItems: [URLQueryItem(name: "guid", value: itemGUID)]
            )
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(token, forHTTPHeaderField: "Authorization")
            let json = try await self.performJSONRequest(request)
            let payload = (json["data"] as? [String: Any]) ?? json
            guard let item = self.parseItems([payload], baseURL: baseURL, serverID: serverID).first else {
                throw FnOSError.serverError(404)
            }
            return item
        }
    }

    /// Resolves full playback info including stream URL, auth headers, audio/subtitle tracks, and chapters (P05).
    public func resolvePlaybackInfo(
        baseURL: URL,
        token: String,
        itemGUID: String,
        includeTokenInQuery: Bool = true
    ) async throws -> FnOSPlaybackInfo {
        let cacheKey = "\(baseURL.absoluteString)|\(token.hashValue)|\(itemGUID)|q\(includeTokenInQuery)"
        return try await playbackCache.fetch(key: cacheKey) {
            let url = try self.endpointURL(baseURL: baseURL, path: "v/api/v1/play/info")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(token, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["item_guid": itemGUID])

            let json = try await self.performJSONRequest(request)
            let payload = (json["data"] as? [String: Any]) ?? json
            return try self.parsePlaybackInfo(
                payload: payload,
                itemGUID: itemGUID,
                baseURL: baseURL,
                token: token,
                includeTokenInQuery: includeTokenInQuery
            )
        }
    }

    /// Resolves a direct stream URL for playback on fnOS (backwards-compatible entry point).
    public func resolveStreamURL(baseURL: URL, token: String, itemGUID: String) async throws -> URL {
        try await resolvePlaybackInfo(baseURL: baseURL, token: token, itemGUID: itemGUID, includeTokenInQuery: true).streamURL
    }

    /// Reports playback progress back to fnOS.
    public func reportProgress(baseURL: URL, token: String, itemGUID: String, positionSeconds: TimeInterval, durationSeconds: TimeInterval) async {
        guard let url = try? endpointURL(baseURL: baseURL, path: "v/api/v1/play/record") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "item_guid": itemGUID,
            "ts": Int(max(0, positionSeconds)),
            "duration": Int(max(0, durationSeconds))
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: request)
    }

    /// Searches fnOS media library by keyword.
    public func searchItems(baseURL: URL, token: String, keyword: String, limit: Int = 30, serverID: String? = nil) async throws -> [FnOSMediaItem] {
        let url = try endpointURL(
            baseURL: baseURL,
            path: "v/api/v1/search/all",
            queryItems: [
                URLQueryItem(name: "keywords", value: keyword),
                URLQueryItem(name: "limit", value: String(max(1, min(100, limit))))
            ]
        )
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let json = try await performJSONRequest(request)
        let payload = (json["data"] as? [String: Any]) ?? json
        let list = (payload["list"] as? [[String: Any]]) ?? []
        return parseItems(list, baseURL: baseURL, serverID: serverID)
    }

    /// Fetches continue-watching items from fnOS.
    public func fetchContinueWatching(baseURL: URL, token: String, serverID: String? = nil) async throws -> [FnOSMediaItem] {
        let url = try endpointURL(baseURL: baseURL, path: "v/api/v1/play/list")
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(token, forHTTPHeaderField: "Authorization")
        let json = try await performJSONRequest(request)
        let payload = (json["data"] as? [String: Any]) ?? json
        let list = (payload["list"] as? [[String: Any]]) ?? []
        return parseItems(list, baseURL: baseURL, serverID: serverID)
    }

    // MARK: - Networking, retry, & URL policy

    private func performJSONRequest(_ request: URLRequest) async throws -> [String: Any] {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch is CancellationError {
                throw FnOSError.cancelled
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw FnOSError.cancelled
            } catch let urlErr as URLError where urlErr.code == .timedOut {
                if attempt < maxRetries {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt)
                    continue
                }
                throw FnOSError.timeout
            } catch let urlErr as URLError {
                let transient = urlErr.code == .networkConnectionLost || urlErr.code == .cannotConnectToHost
                if transient && attempt < maxRetries {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt)
                    continue
                }
                throw FnOSError.serverError(urlErr.errorCode)
            } catch {
                throw FnOSError.serverError((error as NSError).code)
            }

            do {
                return try Self.decodeJSONResponse(data: data, response: response)
            } catch FnOSError.serverError(let code) where (500...599).contains(code) || code == 429 {
                if attempt < maxRetries {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt)
                    continue
                }
                throw FnOSError.serverError(code)
            }
        }
    }

    private func sleepBackoff(attempt: Int) async throws {
        let ns = UInt64(250_000_000) * UInt64(1 << max(0, attempt - 1))
        do {
            try await Task.sleep(nanoseconds: ns)
        } catch is CancellationError {
            throw FnOSError.cancelled
        }
    }

    private static func decodeJSONResponse(data: Data, response: URLResponse) throws -> [String: Any] {
        guard let http = response as? HTTPURLResponse else {
            throw FnOSError.serverError(0)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw FnOSError.authenticationFailed
        }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FnOSError.serverError(http.statusCode)
        }
        // Check fnOS application-level JSON status code (e.g. HTTP 200 with {"code": 401}).
        if let appCode = parseInt(json["code"]), appCode != 0, appCode != 200 {
            if appCode == 401 || appCode == 403 || appCode == 10001 || appCode == 10002 {
                throw FnOSError.authenticationFailed
            }
            throw FnOSError.serverError(appCode)
        }
        return json
    }

    private func endpointURL(
        baseURL: URL,
        path: String,
        queryItems: [URLQueryItem]? = nil
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw FnOSError.invalidURL
        }
        if scheme == "http" && !allowInsecureRemoteHTTP && !Self.isPrivateOrLocalHost(host) {
            throw FnOSError.insecureRemoteHTTPNotAllowed
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if basePath.isEmpty {
            components.path = "/" + relPath
        } else if relPath.isEmpty {
            components.path = "/" + basePath
        } else {
            components.path = "/" + basePath + "/" + relPath
        }
        components.queryItems = queryItems
        components.fragment = nil
        guard let url = components.url else {
            throw FnOSError.invalidURL
        }
        return url
    }

    public static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower.hasSuffix(".local") || lower.hasSuffix(".lan") {
            return true
        }
        let octets = lower.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 {
            if octets[0] == 10 { return true }
            if octets[0] == 127 { return true }
            if octets[0] == 192 && octets[1] == 168 { return true }
            if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
            if octets[0] == 100 && (64...127).contains(octets[1]) { return true } // Tailscale / CGNAT LAN
        }
        return false
    }

    // MARK: - Track, Chapter, & Item Parsers (P05 + B15)

    private func parsePlaybackInfo(
        payload: [String: Any],
        itemGUID: String,
        baseURL: URL,
        token: String,
        includeTokenInQuery: Bool
    ) throws -> FnOSPlaybackInfo {
        let mediaGUID = (payload["media_guid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let streamURL: URL

        if let mediaGUID {
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            let encodedGUID = mediaGUID.addingPercentEncoding(withAllowedCharacters: allowed) ?? mediaGUID
            let queryItems = includeTokenInQuery ? [URLQueryItem(name: "token", value: token)] : nil
            streamURL = try endpointURL(
                baseURL: baseURL,
                path: "v/api/v1/media/range/\(encodedGUID)",
                queryItems: queryItems
            )
        } else if let direct = payload["stream_url"] as? String, let parsed = URL(string: direct) {
            streamURL = parsed
        } else {
            throw FnOSError.missingStreamURL
        }

        let audioTracks = Self.parseAudioTracks(from: payload)
        let subtitleTracks = parseSubtitleTracks(from: payload, baseURL: baseURL, token: token)
        let chapters = Self.parseChapters(from: payload)

        let videoInfo = (payload["video_info"] as? [String: Any])
            ?? ((payload["video_streams"] as? [[String: Any]])?.first)
            ?? payload

        return FnOSPlaybackInfo(
            itemGUID: itemGUID,
            mediaGUID: mediaGUID,
            streamURL: streamURL,
            authHeaders: ["Authorization": token],
            durationSeconds: Self.parseDouble(payload["duration"]),
            resumeSeconds: Self.parseDouble(payload["ts"] ?? payload["resume_seconds"]),
            videoCodec: (videoInfo["codec"] as? String) ?? (videoInfo["video_codec"] as? String),
            width: Self.parseInt(videoInfo["width"]),
            height: Self.parseInt(videoInfo["height"]),
            dynamicRange: (videoInfo["color_range"] as? String) ?? (videoInfo["hdr"] as? String) ?? (videoInfo["dynamic_range"] as? String),
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            chapters: chapters
        )
    }

    public static func parseAudioTracks(from payload: [String: Any]) -> [FnOSAudioTrack] {
        let rawList = (payload["audio_streams"] as? [[String: Any]])
            ?? (payload["audio_tracks"] as? [[String: Any]])
            ?? (payload["audios"] as? [[String: Any]])
            ?? []
        return rawList.enumerated().map { offset, item in
            let index = parseInt(item["index"] ?? item["stream_index"]) ?? offset
            let id = parseString(item["guid"] ?? item["id"]) ?? "audio-\(index)"
            let title = item["title"] as? String
            let codec = (item["codec"] as? String) ?? (item["codec_name"] as? String)
            let layout = (item["channel_layout"] as? String) ?? (item["layout"] as? String)
            let combined = "\(title ?? "") \(codec ?? "") \(item["profile"] as? String ?? "")".lowercased()
            let isAtmos = (item["is_atmos"] as? Bool) ?? (combined.contains("atmos") || combined.contains("joc"))
            return FnOSAudioTrack(
                id: id,
                index: index,
                language: (item["language"] as? String) ?? (item["lang"] as? String),
                title: title,
                codec: codec,
                channels: parseInt(item["channels"]),
                channelLayout: layout,
                bitrate: parseInt(item["bitrate"] ?? item["bps"]),
                sampleRate: parseInt(item["sample_rate"]),
                isDefault: parseBool(item["is_default"] ?? item["default"]) ?? (offset == 0),
                isAtmos: isAtmos
            )
        }
    }

    private func parseSubtitleTracks(from payload: [String: Any], baseURL: URL, token: String) -> [FnOSSubtitleTrack] {
        let rawList = (payload["subtitle_streams"] as? [[String: Any]])
            ?? (payload["subtitle_tracks"] as? [[String: Any]])
            ?? (payload["subtitles"] as? [[String: Any]])
            ?? []
        return rawList.enumerated().map { offset, item in
            let index = Self.parseInt(item["index"] ?? item["stream_index"]) ?? offset
            let id = Self.parseString(item["guid"] ?? item["id"]) ?? "sub-\(index)"
            let isExternal = Self.parseBool(item["is_external"] ?? item["external"]) ?? (item["url"] != nil || item["file_path"] != nil)
            var dlURL: URL?
            if let urlStr = (item["url"] as? String) ?? (item["download_url"] as? String) {
                if urlStr.hasPrefix("http://") || urlStr.hasPrefix("https://") {
                    dlURL = URL(string: urlStr)
                } else {
                    dlURL = try? endpointURL(baseURL: baseURL, path: urlStr, queryItems: [URLQueryItem(name: "token", value: token)])
                }
            }
            return FnOSSubtitleTrack(
                id: id,
                index: index,
                language: (item["language"] as? String) ?? (item["lang"] as? String),
                title: item["title"] as? String,
                codec: (item["codec"] as? String) ?? (item["format"] as? String),
                isDefault: Self.parseBool(item["is_default"] ?? item["default"]) ?? false,
                isForced: Self.parseBool(item["is_forced"] ?? item["forced"]) ?? false,
                isExternal: isExternal,
                downloadURL: dlURL
            )
        }
    }

    public static func parseChapters(from payload: [String: Any]) -> [FnOSChapterMarker] {
        var markers: [FnOSChapterMarker] = []

        // Parse explicit intro/outro skip markers if present.
        if let introStart = parseDouble(payload["intro_start"] ?? payload["skip_opening_start"]),
           let introEnd = parseDouble(payload["intro_end"] ?? payload["skip_opening_end"]),
           introEnd > introStart {
            markers.append(FnOSChapterMarker(
                id: "intro-\(Int(introStart))",
                title: "片头",
                startSeconds: introStart,
                endSeconds: introEnd,
                kind: .intro
            ))
        }
        if let outroStart = parseDouble(payload["outro_start"] ?? payload["skip_ending_start"]) {
            let outroEnd = parseDouble(payload["outro_end"] ?? payload["skip_ending_end"] ?? payload["duration"])
            markers.append(FnOSChapterMarker(
                id: "outro-\(Int(outroStart))",
                title: "片尾",
                startSeconds: outroStart,
                endSeconds: outroEnd,
                kind: .outro
            ))
        }

        let rawChapters = (payload["chapters"] as? [[String: Any]])
            ?? (payload["chapter_markers"] as? [[String: Any]])
            ?? []
        for (idx, item) in rawChapters.enumerated() {
            guard let start = parseDouble(item["start"] ?? item["start_time"] ?? item["start_seconds"]) else { continue }
            let end = parseDouble(item["end"] ?? item["end_time"] ?? item["end_seconds"])
            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "Chapter \(idx + 1)"
            let lowerTitle = title.lowercased()
            let rawKind = (item["type"] as? String)?.lowercased() ?? ""
            let kind: FnOSChapterMarker.Kind
            if rawKind == "intro" || lowerTitle.contains("intro") || lowerTitle.contains("opening") || lowerTitle.contains("片头") {
                kind = .intro
            } else if rawKind == "outro" || lowerTitle.contains("outro") || lowerTitle.contains("credits") || lowerTitle.contains("ending") || lowerTitle.contains("片尾") {
                kind = .outro
            } else if rawKind == "recap" || lowerTitle.contains("recap") || lowerTitle.contains("回顾") {
                kind = .recap
            } else {
                kind = .chapter
            }
            markers.append(FnOSChapterMarker(
                id: parseString(item["id"]) ?? "chapter-\(idx)",
                title: title,
                startSeconds: start,
                endSeconds: end,
                kind: kind
            ))
        }

        return markers.sorted { $0.startSeconds < $1.startSeconds }
    }

    private func parseItems(_ list: [[String: Any]], baseURL: URL, serverID: String? = nil) -> [FnOSMediaItem] {
        list.compactMap { item -> FnOSMediaItem? in
            guard let id = Self.parseString(item["guid"] ?? item["id"]),
                  let title = (item["title"] as? String) ?? (item["tv_title"] as? String),
                  !id.isEmpty, !title.isEmpty else {
                return nil
            }
            let posterPath = item["poster"] as? String
            let backdropPath = item["backdrop"] as? String
            let year = Self.parseYear(item["release_year"] ?? item["year"] ?? item["release_date"])
            return FnOSMediaItem(
                id: id,
                title: title,
                overview: item["overview"] as? String,
                year: year,
                mediaType: (item["type"] as? String) ?? "movie",
                posterURL: posterPath.flatMap { resolveImageURL(baseURL: baseURL, path: $0) },
                backdropURL: backdropPath.flatMap { resolveImageURL(baseURL: baseURL, path: $0) },
                durationSeconds: Self.parseDouble(item["duration"]),
                resumeSeconds: Self.parseDouble(item["ts"]),
                serverID: serverID,
                audioTracks: Self.parseAudioTracks(from: item),
                subtitleTracks: [],
                chapters: Self.parseChapters(from: item)
            )
        }
    }

    private func resolveImageURL(baseURL: URL, path: String) -> URL? {
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            return URL(string: path)
        }
        if let pathComps = URLComponents(string: path) {
            let cleanPath = pathComps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let joined = cleanPath.isEmpty ? "v/api/v1/sys/img" : "v/api/v1/sys/img/\(cleanPath)"
            return try? endpointURL(baseURL: baseURL, path: joined, queryItems: pathComps.queryItems)
        }
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return try? endpointURL(baseURL: baseURL, path: "v/api/v1/sys/img/\(cleanPath)")
    }

    private static func parseString(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func parseInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func parseDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let n = value as? NSNumber {
            let v = n.doubleValue
            return v.isFinite ? v : nil
        }
        if let s = value as? String, let v = Double(s.trimmingCharacters(in: .whitespaces)), v.isFinite {
            return v
        }
        return nil
    }

    private static func parseBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.intValue != 0 }
        if let s = value as? String {
            let lower = s.lowercased()
            if lower == "true" || lower == "1" { return true }
            if lower == "false" || lower == "0" { return false }
        }
        return nil
    }

    private static func parseYear(_ value: Any?) -> Int? {
        if let year = parseInt(value), (1880...2100).contains(year) {
            return year
        }
        if let dateStr = value as? String, dateStr.count >= 4,
           let prefixYear = Int(dateStr.prefix(4)), (1880...2100).contains(prefixYear) {
            return prefixYear
        }
        return nil
    }
}

// MARK: - Multi-Server Manager (P05)

/// Coordinates parallel library browsing, federated search, continue-watching aggregation,
/// and latency health checks across multiple connected fnOS servers (P05).
public actor FnOSMultiServerManager {
    private let accountStore: FnOSAccountStore
    private let client: FnOSClient

    public init(
        accountStore: FnOSAccountStore = .shared,
        client: FnOSClient = FnOSClient()
    ) {
        self.accountStore = accountStore
        self.client = client
    }

    /// Queries all configured fnOS servers concurrently and aggregates their library pages.
    public func fetchLibrariesAcrossServers(page: Int = 1, pageSize: Int = 50) async -> [String: [FnOSMediaItem]] {
        let accounts = await accountStore.accounts()
        return await withTaskGroup(of: (String, [FnOSMediaItem]).self) { group in
            for account in accounts {
                group.addTask {
                    guard let token = await self.accountStore.token(for: account.id) else {
                        return (account.id, [])
                    }
                    let items = (try? await self.client.fetchLibraryPage(
                        baseURL: account.baseURL,
                        token: token,
                        page: page,
                        pageSize: pageSize,
                        serverID: account.id
                    ).items) ?? []
                    return (account.id, items)
                }
            }
            var result: [String: [FnOSMediaItem]] = [:]
            for await (id, items) in group {
                result[id] = items
            }
            return result
        }
    }

    /// Runs federated keyword search across every connected fnOS server in parallel.
    public func searchAcrossServers(keyword: String, limitPerServer: Int = 20) async -> [FnOSMediaItem] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let accounts = await accountStore.accounts()
        return await withTaskGroup(of: [FnOSMediaItem].self) { group in
            for account in accounts {
                group.addTask {
                    guard let token = await self.accountStore.token(for: account.id) else { return [] }
                    return (try? await self.client.searchItems(
                        baseURL: account.baseURL,
                        token: token,
                        keyword: trimmed,
                        limit: limitPerServer,
                        serverID: account.id
                    )) ?? []
                }
            }
            var combined: [FnOSMediaItem] = []
            for await batch in group {
                combined.append(contentsOf: batch)
            }
            return combined
        }
    }

    /// Probes reachability, authentication validity, and round-trip latency for every saved fnOS server.
    public func probeAllServers() async -> [FnOSServerHealthReport] {
        let accounts = await accountStore.accounts()
        return await withTaskGroup(of: FnOSServerHealthReport.self) { group in
            for account in accounts {
                group.addTask {
                    await self.probeServer(account)
                }
            }
            var reports: [FnOSServerHealthReport] = []
            for await report in group {
                reports.append(report)
            }
            return reports.sorted { ($0.latencyMs ?? .infinity) < ($1.latencyMs ?? .infinity) }
        }
    }

    public func probeServer(_ account: FnOSServerAccount) async -> FnOSServerHealthReport {
        guard let token = await accountStore.token(for: account.id) else {
            return FnOSServerHealthReport(
                serverID: account.id,
                displayName: account.displayName,
                isReachable: false,
                isAuthenticated: false,
                latencyMs: nil,
                errorDescription: "缺少登录令牌"
            )
        }
        let start = Date()
        do {
            _ = try await client.fetchLibraryPage(baseURL: account.baseURL, token: token, page: 1, pageSize: 1, serverID: account.id)
            let elapsedMs = Date().timeIntervalSince(start) * 1000
            await accountStore.updateServerMetadata(id: account.id, version: nil, lastConnectedAt: Date())
            return FnOSServerHealthReport(
                serverID: account.id,
                displayName: account.displayName,
                isReachable: true,
                isAuthenticated: true,
                latencyMs: elapsedMs
            )
        } catch FnOSError.authenticationFailed {
            let elapsedMs = Date().timeIntervalSince(start) * 1000
            return FnOSServerHealthReport(
                serverID: account.id,
                displayName: account.displayName,
                isReachable: true,
                isAuthenticated: false,
                latencyMs: elapsedMs,
                errorDescription: FnOSError.authenticationFailed.errorDescription
            )
        } catch {
            return FnOSServerHealthReport(
                serverID: account.id,
                displayName: account.displayName,
                isReachable: false,
                isAuthenticated: false,
                latencyMs: nil,
                errorDescription: error.localizedDescription
            )
        }
    }
}
