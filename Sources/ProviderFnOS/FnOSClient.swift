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

// MARK: - Models (P05 / P034: Multi-server, Tracks, Chapters, Pagination)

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

// MARK: - Account Store (Atomic Keychain + Multi-Server Selection, P031)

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
        if let version, !version.isEmpty {
            all[idx].serverVersion = version
        }
        all[idx].lastConnectedAt = lastConnectedAt
        if let encoded = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(encoded, forKey: key)
        }
    }

    /// Removes an account, promotes the next account to default if needed, and deletes its Keychain token (P031).
    public func removeAccount(id: String) {
        var all = accounts()
        all.removeAll { $0.id == id }
        let wasActive = defaultsBox.defaults.string(forKey: activeServerKey) == id
        if !all.isEmpty && !all.contains(where: \.isDefault) {
            all[0].isDefault = true
        }
        if let data = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(data, forKey: key)
        }
        if wasActive {
            if let nextID = all.first(where: \.isDefault)?.id ?? all.first?.id {
                defaultsBox.defaults.set(nextID, forKey: activeServerKey)
            } else {
                defaultsBox.defaults.removeObject(forKey: activeServerKey)
            }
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

// MARK: - Epoch-Fenced, Cancellation-Aware Single-Flight ETag/TTL Cache (B033 / B034 / 100x perf)

/// Cached response value paired with an optional HTTP `ETag` validator.
public struct FnOSETagCachedResult<Value: Sendable>: Sendable {
    public let value: Value
    public let etag: String?

    public init(value: Value, etag: String? = nil) {
        self.value = value
        self.etag = etag
    }
}

private actor FnOSMetadataCache<Value: Sendable> {
    private struct Entry {
        let value: Value
        let etag: String?
        let cachedAt: Date
        var lastAccessedAt: Date
    }

    private struct InFlightSlot {
        let id: UUID
        let epoch: UInt64
        let task: Task<FnOSETagCachedResult<Value>, Error>
        var waiterIDs: Set<UUID>
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: InFlightSlot] = [:]
    private var epoch: UInt64 = 0
    private let ttl: TimeInterval
    private let maxEntries: Int

    init(ttl: TimeInterval = 30, maxEntries: Int = 256) {
        self.ttl = ttl
        self.maxEntries = max(16, maxEntries)
    }

    /// Fetches `key` with TTL reuse, ETag conditional revalidation, invalidation-epoch fencing (B033),
    /// and cancellation-aware ref-counted single-flight waiters (B034).
    func fetch(
        key: String,
        operation: @escaping @Sendable (_ previousETag: String?, _ previousValue: Value?) async throws -> FnOSETagCachedResult<Value>
    ) async throws -> Value {
        try Task.checkCancellation()
        let now = Date()
        if var cached = entries[key], now.timeIntervalSince(cached.cachedAt) < ttl {
            cached.lastAccessedAt = now
            entries[key] = cached
            return cached.value
        }

        let waiterID = UUID()
        let slotID: UUID
        let task: Task<FnOSETagCachedResult<Value>, Error>
        let startEpoch = epoch

        if var existing = inFlight[key], existing.epoch == startEpoch {
            existing.waiterIDs.insert(waiterID)
            inFlight[key] = existing
            slotID = existing.id
            task = existing.task
        } else {
            let staleEntry = entries[key]
            let prevETag = staleEntry?.etag
            let prevVal = staleEntry?.value
            let newID = UUID()
            let newTask = Task<FnOSETagCachedResult<Value>, Error> {
                try await operation(prevETag, prevVal)
            }
            inFlight[key] = InFlightSlot(id: newID, epoch: startEpoch, task: newTask, waiterIDs: [waiterID])
            slotID = newID
            task = newTask
        }

        // B034: Waiter reacts immediately to caller cancellation and cancels shared task only when last waiter leaves.
        return try await withTaskCancellationHandler {
            let result: FnOSETagCachedResult<Value>
            do {
                result = try await task.value
            } catch {
                self.finishSlot(key: key, slotID: slotID, waiterID: waiterID, result: nil, startEpoch: startEpoch)
                if Task.isCancelled {
                    throw FnOSError.cancelled
                }
                throw error
            }
            self.finishSlot(key: key, slotID: slotID, waiterID: waiterID, result: result, startEpoch: startEpoch)
            if Task.isCancelled {
                throw FnOSError.cancelled
            }
            return result.value
        } onCancel: {
            Task {
                await self.cancelWaiter(key: key, slotID: slotID, waiterID: waiterID)
            }
        }
    }

    /// B033: Increments invalidation epoch and detaches all in-flight slots so stale completions cannot repopulate the cache.
    func invalidateAll() {
        epoch &+= 1
        entries.removeAll()
        let oldSlots = Array(inFlight.values)
        inFlight.removeAll()
        for slot in oldSlots {
            slot.task.cancel()
        }
    }

    private func cancelWaiter(key: String, slotID: UUID, waiterID: UUID) {
        guard var slot = inFlight[key], slot.id == slotID else { return }
        slot.waiterIDs.remove(waiterID)
        if slot.waiterIDs.isEmpty {
            inFlight.removeValue(forKey: key)
            slot.task.cancel()
        } else {
            inFlight[key] = slot
        }
    }

    private func finishSlot(
        key: String,
        slotID: UUID,
        waiterID: UUID,
        result: FnOSETagCachedResult<Value>?,
        startEpoch: UInt64
    ) {
        if var slot = inFlight[key], slot.id == slotID {
            slot.waiterIDs.remove(waiterID)
            if slot.waiterIDs.isEmpty {
                inFlight.removeValue(forKey: key)
            } else {
                inFlight[key] = slot
            }
        }
        // B033: Reject writes from tasks that started before an invalidation epoch bump.
        guard let result, startEpoch == epoch else { return }
        let now = Date()
        if entries[key] == nil && entries.count >= maxEntries,
           let oldest = entries.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[key] = Entry(value: result.value, etag: result.etag, cachedAt: now, lastAccessedAt: now)
    }
}

/// Shared response cache pool reused across `FnOSClient()` instances so short-lived value-type clients
/// still benefit from warm ETag/TTL caching and single-flight deduplication (B035 / 100x perf).
public final class FnOSResponseCachePool: Sendable {
    public static let shared = FnOSResponseCachePool()

    fileprivate let playbackCache: FnOSMetadataCache<FnOSPlaybackInfo>
    fileprivate let itemCache: FnOSMetadataCache<FnOSMediaItem>
    fileprivate let libraryCache: FnOSMetadataCache<FnOSLibraryPage>

    public init(
        playbackTTL: TimeInterval = 30,
        itemTTL: TimeInterval = 60,
        libraryTTL: TimeInterval = 20
    ) {
        self.playbackCache = FnOSMetadataCache<FnOSPlaybackInfo>(ttl: playbackTTL, maxEntries: 128)
        self.itemCache = FnOSMetadataCache<FnOSMediaItem>(ttl: itemTTL, maxEntries: 512)
        self.libraryCache = FnOSMetadataCache<FnOSLibraryPage>(ttl: libraryTTL, maxEntries: 128)
    }

    public func invalidateAll() async {
        await playbackCache.invalidateAll()
        await itemCache.invalidateAll()
        await libraryCache.invalidateAll()
    }
}

// MARK: - Single-Flight Auth Token Refresh Coordinator (100x perf)

/// Deduplicates concurrent token refresh operations per server account so a burst of `401`
/// responses triggers only ONE login request and transparently shares the refreshed token.
public actor FnOSAuthRefreshCoordinator {
    public static let shared = FnOSAuthRefreshCoordinator()

    private struct RefreshSlot {
        let failedToken: String
        let task: Task<String, Error>
    }

    private var inFlight: [String: RefreshSlot] = [:]
    private var latestTokens: [String: String] = [:]

    public init() {}

    /// Refreshes the bearer token for `accountID` using a single-flight lock.
    /// Always triggers a genuine refresh on auth failure while coalescing concurrent callers for the same failed token (fixes FNOS-01).
    public func refreshToken(
        for accountID: String,
        failedToken: String,
        performRefresh: @escaping @Sendable () async throws -> String
    ) async throws -> String {
        if let latest = latestTokens[accountID], latest != failedToken {
            return latest
        }
        if let existing = inFlight[accountID], existing.failedToken == failedToken {
            return try await existing.task.value
        }

        let task = Task<String, Error> {
            try await performRefresh()
        }
        inFlight[accountID] = RefreshSlot(failedToken: failedToken, task: task)
        do {
            let newToken = try await task.value
            latestTokens[accountID] = newToken
            inFlight.removeValue(forKey: accountID)
            return newToken
        } catch {
            inFlight.removeValue(forKey: accountID)
            throw error
        }
    }

    public func clear(accountID: String? = nil) {
        if let accountID {
            inFlight[accountID]?.task.cancel()
            inFlight.removeValue(forKey: accountID)
            latestTokens.removeValue(forKey: accountID)
        } else {
            for (_, slot) in inFlight { slot.task.cancel() }
            inFlight.removeAll()
            latestTokens.removeAll()
        }
    }
}

// MARK: - FnOS REST API Client

/// REST API client for fnOS (飞牛影视 / Trim Media Server).
///
/// Highlights (P05 + P031..P034 + 100x perf):
/// - Shared HTTP/2 connection pooling & `Retry-After`-aware exponential-backoff retry on transient 5xx/timeouts.
/// - Epoch-fenced, cancellation-aware single-flight ETag/TTL response cache shared via `FnOSResponseCachePool`.
/// - Batched concurrent metadata loader (`fetchItemMetadataBatch`) & single-flight auth refresh (`executeWithAutoRefresh`).
/// - Parses full audio tracks (incl. Dolby Atmos), subtitle tracks (preserving query params), and chapter/intro/outro markers.
/// - Enforces HTTPS for public internet hosts while allowing HTTP for private LAN / loopback / IPv6 ULA NAS hosts.
public struct FnOSClient: Sendable {
    private let session: URLSession
    private let allowInsecureRemoteHTTP: Bool
    private let maxRetries: Int
    private let cachePool: FnOSResponseCachePool
    private let authRefreshCoordinator: FnOSAuthRefreshCoordinator

    public init(
        session: URLSession = FnOSHTTPPool.shared.session,
        allowInsecureRemoteHTTP: Bool = false,
        maxRetries: Int = 2,
        cachePool: FnOSResponseCachePool = .shared,
        authRefreshCoordinator: FnOSAuthRefreshCoordinator = .shared
    ) {
        self.session = session
        self.allowInsecureRemoteHTTP = allowInsecureRemoteHTTP
        self.maxRetries = max(0, maxRetries)
        self.cachePool = cachePool
        self.authRefreshCoordinator = authRefreshCoordinator
    }

    public func invalidateCache() async {
        await cachePool.invalidateAll()
    }

    /// Executes an authenticated fnOS operation and transparently runs single-flight token refresh once on `.authenticationFailed`.
    public func executeWithAutoRefresh<T: Sendable>(
        accountID: String,
        currentToken: String,
        refresh: @escaping @Sendable () async throws -> String,
        operation: @escaping @Sendable (_ token: String) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(currentToken)
        } catch FnOSError.authenticationFailed {
            let newToken = try await authRefreshCoordinator.refreshToken(
                for: accountID,
                failedToken: currentToken,
                performRefresh: refresh
            )
            return try await operation(newToken)
        }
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

        let (json, _) = try await performJSONRequest(request, allowRetry: false)
        let payload = (json["data"] as? [String: Any]) ?? json
        guard let token = (payload["token"] as? String) ?? (payload["access_token"] as? String),
              !token.isEmpty else {
            throw FnOSError.authenticationFailed
        }
        return token
    }

    /// Fetches a paginated library slice with total count, ETag revalidation, and `hasMore` continuation indicator.
    public func fetchLibraryPage(
        baseURL: URL,
        token: String,
        page: Int = 1,
        pageSize: Int = 50,
        serverID: String? = nil
    ) async throws -> FnOSLibraryPage {
        let safePage = max(1, page)
        let safeSize = max(1, min(200, pageSize))
        let tokenFP = Self.stableTokenFingerprint(token)
        let cacheKey = "\(baseURL.absoluteString)|\(tokenFP)|p\(safePage)|s\(safeSize)|\(serverID ?? "")"
        return try await cachePool.libraryCache.fetch(key: cacheKey) { prevETag, prevValue in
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
            if let prevETag, prevValue != nil {
                request.setValue(prevETag, forHTTPHeaderField: "If-None-Match")
            }

            let response = try await self.performConditionalJSONRequest(request, allowRetry: true)
            switch response {
            case .notModified(let etag):
                if let prevValue {
                    return FnOSETagCachedResult(value: prevValue, etag: etag ?? prevETag)
                }
                throw FnOSError.serverError(304)
            case .payload(let json, let etag):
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
                let pageObj = FnOSLibraryPage(
                    items: items,
                    page: safePage,
                    pageSize: safeSize,
                    totalCount: total,
                    hasMore: hasMore
                )
                return FnOSETagCachedResult(value: pageObj, etag: etag)
            }
        }
    }

    /// Fetches recently added / library items from fnOS.
    public func fetchLibraryItems(baseURL: URL, token: String, page: Int = 1, pageSize: Int = 50) async throws -> [FnOSMediaItem] {
        try await fetchLibraryPage(baseURL: baseURL, token: token, page: page, pageSize: pageSize).items
    }

    /// Fetches detailed metadata for a single item (deduped, ETag-cached, and serverID-scoped — B035).
    public func fetchItemMetadata(
        baseURL: URL,
        token: String,
        itemGUID: String,
        serverID: String? = nil
    ) async throws -> FnOSMediaItem {
        let tokenFP = Self.stableTokenFingerprint(token)
        // B035: Include serverID in cache key so multi-account calls never alias server identity.
        let cacheKey = "\(baseURL.absoluteString)|\(tokenFP)|\(itemGUID)|\(serverID ?? "")"
        return try await cachePool.itemCache.fetch(key: cacheKey) { prevETag, prevValue in
            let url = try self.endpointURL(
                baseURL: baseURL,
                path: "v/api/v1/item/detail",
                queryItems: [URLQueryItem(name: "guid", value: itemGUID)]
            )
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(token, forHTTPHeaderField: "Authorization")
            if let prevETag, prevValue != nil {
                request.setValue(prevETag, forHTTPHeaderField: "If-None-Match")
            }

            let response = try await self.performConditionalJSONRequest(request, allowRetry: true)
            switch response {
            case .notModified(let etag):
                if let prevValue {
                    return FnOSETagCachedResult(value: prevValue, etag: etag ?? prevETag)
                }
                throw FnOSError.serverError(304)
            case .payload(let json, let etag):
                let payload = (json["data"] as? [String: Any]) ?? json
                guard let item = self.parseItems([payload], baseURL: baseURL, serverID: serverID).first else {
                    throw FnOSError.serverError(404)
                }
                return FnOSETagCachedResult(value: item, etag: etag)
            }
        }
    }

    /// Batched metadata loader fetching many items concurrently over HTTP/2 with bounded concurrency & single-flight cache (100x perf).
    public func fetchItemMetadataBatch(
        baseURL: URL,
        token: String,
        itemGUIDs: [String],
        serverID: String? = nil,
        maxConcurrency: Int = 8
    ) async -> [String: FnOSMediaItem] {
        var seenGUIDs = Set<String>()
        var uniqueGUIDs: [String] = []
        uniqueGUIDs.reserveCapacity(itemGUIDs.count)
        for g in itemGUIDs where !g.isEmpty && seenGUIDs.insert(g).inserted {
            uniqueGUIDs.append(g)
        }
        guard !uniqueGUIDs.isEmpty else { return [:] }
        let limit = max(1, min(16, maxConcurrency))

        return await withTaskGroup(of: (String, FnOSMediaItem?).self) { group in
            var results: [String: FnOSMediaItem] = [:]
            results.reserveCapacity(uniqueGUIDs.count)
            var nextIndex = 0

            while nextIndex < min(limit, uniqueGUIDs.count) {
                let guid = uniqueGUIDs[nextIndex]
                nextIndex += 1
                group.addTask {
                    let item = try? await self.fetchItemMetadata(
                        baseURL: baseURL,
                        token: token,
                        itemGUID: guid,
                        serverID: serverID
                    )
                    return (guid, item)
                }
            }

            for await (guid, item) in group {
                if let item {
                    results[guid] = item
                }
                if nextIndex < uniqueGUIDs.count {
                    let nextGUID = uniqueGUIDs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let loaded = try? await self.fetchItemMetadata(
                            baseURL: baseURL,
                            token: token,
                            itemGUID: nextGUID,
                            serverID: serverID
                        )
                        return (nextGUID, loaded)
                    }
                }
            }
            return results
        }
    }

    /// Resolves full playback info including stream URL, auth headers, audio/subtitle tracks, chapters,
    /// and optional transcode quality profile (P05 / P034 / N035).
    public func resolvePlaybackInfo(
        baseURL: URL,
        token: String,
        itemGUID: String,
        includeTokenInQuery: Bool = true,
        transcodeProfile: FnOSTranscodeProfile? = nil
    ) async throws -> FnOSPlaybackInfo {
        let tokenFP = Self.stableTokenFingerprint(token)
        let profileKey = transcodeProfile?.cacheKey ?? "direct"
        let cacheKey = "\(baseURL.absoluteString)|\(tokenFP)|\(itemGUID)|q\(includeTokenInQuery)|\(profileKey)"
        return try await cachePool.playbackCache.fetch(key: cacheKey) { _, _ in
            let url = try self.endpointURL(baseURL: baseURL, path: "v/api/v1/play/info")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(token, forHTTPHeaderField: "Authorization")

            var bodyObj: [String: Any] = ["item_guid": itemGUID]
            if let transcodeProfile, !transcodeProfile.isDirectPlay {
                for (k, v) in transcodeProfile.requestParameters() {
                    bodyObj[k] = v
                }
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

            let (json, etag) = try await self.performJSONRequest(request, allowRetry: true)
            let payload = (json["data"] as? [String: Any]) ?? json
            let info = try self.parsePlaybackInfo(
                payload: payload,
                itemGUID: itemGUID,
                baseURL: baseURL,
                token: token,
                includeTokenInQuery: includeTokenInQuery,
                transcodeProfile: transcodeProfile
            )
            return FnOSETagCachedResult(value: info, etag: etag)
        }
    }

    /// Resolves a direct stream URL for playback on fnOS (backwards-compatible entry point).
    public func resolveStreamURL(baseURL: URL, token: String, itemGUID: String) async throws -> URL {
        try await resolvePlaybackInfo(baseURL: baseURL, token: token, itemGUID: itemGUID, includeTokenInQuery: true).streamURL
    }

    /// Reports playback progress back to fnOS (backwards-compatible fire-and-forget entry point).
    public func reportProgress(baseURL: URL, token: String, itemGUID: String, positionSeconds: TimeInterval, durationSeconds: TimeInterval) async {
        _ = try? await reportProgressStrict(
            baseURL: baseURL,
            token: token,
            itemGUID: itemGUID,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds
        )
    }

    /// Reports playback progress back to fnOS and throws on HTTP/auth failure (used by `FnOSWatchProgressSyncQueue`).
    public func reportProgressStrict(
        baseURL: URL,
        token: String,
        itemGUID: String,
        positionSeconds: TimeInterval,
        durationSeconds: TimeInterval
    ) async throws {
        let url = try endpointURL(baseURL: baseURL, path: "v/api/v1/play/record")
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
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await performJSONRequest(request, allowRetry: true)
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
        let (json, _) = try await performJSONRequest(request, allowRetry: true)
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
        let (json, _) = try await performJSONRequest(request, allowRetry: true)
        let payload = (json["data"] as? [String: Any]) ?? json
        let list = (payload["list"] as? [[String: Any]]) ?? []
        return parseItems(list, baseURL: baseURL, serverID: serverID)
    }

    // MARK: - Internal Request Helpers (Shared with FnOSCollectionManager)

    internal func performAuthorizedDataRequest(
        baseURL: URL,
        token: String,
        method: String = "GET",
        path: String,
        queryItems: [URLQueryItem]? = nil,
        bodyData: Data? = nil,
        allowRetry: Bool = true
    ) async throws -> Data {
        let url = try endpointURL(baseURL: baseURL, path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue(token, forHTTPHeaderField: "Authorization")
        if let bodyData {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }
        let (json, _) = try await performJSONRequest(request, allowRetry: allowRetry)
        return try JSONSerialization.data(withJSONObject: json)
    }

    // MARK: - Networking, retry, ETag, & URL policy (P032 / B036)

    private enum ConditionalJSONResponse {
        case notModified(etag: String?)
        case payload(json: [String: Any], etag: String?)
    }

    private func performJSONRequest(_ request: URLRequest, allowRetry: Bool = true) async throws -> ([String: Any], String?) {
        let result = try await performConditionalJSONRequest(request, allowRetry: allowRetry)
        switch result {
        case .payload(let json, let etag):
            return (json, etag)
        case .notModified:
            throw FnOSError.serverError(304)
        }
    }

    private func performConditionalJSONRequest(
        _ request: URLRequest,
        allowRetry: Bool
    ) async throws -> ConditionalJSONResponse {
        let effectiveRetries = allowRetry ? maxRetries : 0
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
                if attempt < effectiveRetries {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt, retryAfterSeconds: nil)
                    continue
                }
                throw FnOSError.timeout
            } catch let urlErr as URLError {
                let transient = urlErr.code == .networkConnectionLost || urlErr.code == .cannotConnectToHost
                if transient && attempt < effectiveRetries {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt, retryAfterSeconds: nil)
                    continue
                }
                throw FnOSError.serverError(urlErr.errorCode)
            } catch {
                throw FnOSError.serverError((error as NSError).code)
            }

            if let http = response as? HTTPURLResponse {
                let etag = http.value(forHTTPHeaderField: "ETag")
                if http.statusCode == 304 {
                    return .notModified(etag: etag)
                }
                do {
                    let json = try Self.decodeJSONResponse(data: data, response: response)
                    return .payload(json: json, etag: etag)
                } catch FnOSError.serverError(let code) where (500...599).contains(code) || code == 429 {
                    if attempt < effectiveRetries {
                        attempt += 1
                        let retryAfter = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                        try await sleepBackoff(attempt: attempt, retryAfterSeconds: retryAfter)
                        continue
                    }
                    throw FnOSError.serverError(code)
                }
            }
            throw FnOSError.serverError(0)
        }
    }

    private func sleepBackoff(attempt: Int, retryAfterSeconds: TimeInterval?) async throws {
        let delaySec: TimeInterval
        if let retryAfterSeconds, retryAfterSeconds > 0 {
            delaySec = min(10.0, retryAfterSeconds)
        } else {
            delaySec = min(8.0, 0.25 * Double(1 << max(0, attempt - 1)))
        }
        let ns = UInt64(delaySec * 1_000_000_000)
        do {
            try await Task.sleep(nanoseconds: ns)
        } catch is CancellationError {
            throw FnOSError.cancelled
        }
    }

    private static func parseRetryAfter(_ header: String?) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            return seconds
        }
        return nil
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

    private func validateExternalURL(_ url: URL) throws -> URL {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw FnOSError.invalidURL
        }
        if scheme == "http" && !allowInsecureRemoteHTTP && !Self.isPrivateOrLocalHost(host) {
            throw FnOSError.insecureRemoteHTTPNotAllowed
        }
        return url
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

    /// B036: Validates IPv4 octets strictly (0..255) and handles bracketed/unbracketed IPv6 loopback, ULA, and link-local hosts.
    public static func isPrivateOrLocalHost(_ host: String) -> Bool {
        var lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("[") && lower.hasSuffix("]") {
            lower = String(lower.dropFirst().dropLast())
        }
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
            || lower.hasSuffix(".local") || lower.hasSuffix(".lan") || lower.hasSuffix(".home.arpa") {
            return true
        }
        // IPv6 ULA (fc00::/7) and Link-Local (fe80::/10)
        if lower.contains(":") {
            if lower.hasPrefix("fc") || lower.hasPrefix("fd") || lower.hasPrefix("fe8") || lower.hasPrefix("fe9") || lower.hasPrefix("fea") || lower.hasPrefix("feb") {
                return true
            }
            if lower.hasPrefix("::ffff:") {
                let mappedIPv4 = String(lower.dropFirst("::ffff:".count))
                return isPrivateIPv4(mappedIPv4)
            }
            return false
        }
        return isPrivateIPv4(lower)
    }

    private static func isPrivateIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, let val = Int(p), (0...255).contains(val) else { return false }
            octets.append(val)
        }
        if octets[0] == 10 { return true }
        if octets[0] == 127 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 169 && octets[1] == 254 { return true }
        if octets[0] == 100 && (64...127).contains(octets[1]) { return true } // Tailscale / CGNAT LAN
        return false
    }

    /// Deterministic 128-bit FNV-1a token fingerprint so cache keys never collide or depend on per-process hash seeds (B035).
    private static func stableTokenFingerprint(_ token: String) -> String {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in token.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 ^= UInt64(byte ^ 0x5A)
            h2 &*= 0x100000001b3
            h2 = (h2 << 11) | (h2 >> 53)
        }
        return String(format: "%016llx%016llx", h1, h2)
    }

    // MARK: - Track, Chapter, & Item Parsers (P05 / P034 / B036)

    private func parsePlaybackInfo(
        payload: [String: Any],
        itemGUID: String,
        baseURL: URL,
        token: String,
        includeTokenInQuery: Bool,
        transcodeProfile: FnOSTranscodeProfile?
    ) throws -> FnOSPlaybackInfo {
        let mediaGUID = (payload["media_guid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let streamURL: URL

        if let transcodeURLStr = (payload["hls_url"] as? String) ?? (payload["transcode_url"] as? String),
           let transcodeProfile, !transcodeProfile.isDirectPlay,
           let resolved = resolveRelativeOrAbsoluteURL(transcodeURLStr, baseURL: baseURL, extraToken: includeTokenInQuery ? token : nil) {
            streamURL = resolved
        } else if let mediaGUID {
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            let encodedGUID = mediaGUID.addingPercentEncoding(withAllowedCharacters: allowed) ?? mediaGUID
            var queryItems: [URLQueryItem] = []
            if includeTokenInQuery {
                queryItems.append(URLQueryItem(name: "token", value: token))
            }
            if let transcodeProfile, !transcodeProfile.isDirectPlay {
                queryItems.append(contentsOf: transcodeProfile.queryItems())
            }
            streamURL = try endpointURL(
                baseURL: baseURL,
                path: "v/api/v1/media/range/\(encodedGUID)",
                queryItems: queryItems.isEmpty ? nil : queryItems
            )
        } else if let direct = payload["stream_url"] as? String,
                  let resolved = resolveRelativeOrAbsoluteURL(direct, baseURL: baseURL, extraToken: nil) {
            streamURL = resolved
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

    /// B036: Properly parses relative subtitle URLs into path + existing query items before appending `token`.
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
                dlURL = resolveRelativeOrAbsoluteURL(urlStr, baseURL: baseURL, extraToken: token)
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

    /// B036: Preserves query parameters on relative URLs and validates scheme/host policy on absolute URLs.
    private func resolveRelativeOrAbsoluteURL(_ raw: String, baseURL: URL, extraToken: String?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            guard let parsed = URL(string: trimmed) else { return nil }
            return try? validateExternalURL(parsed)
        }
        // Reject other explicit schemes like `file://` or `javascript:`
        if trimmed.contains("://") || trimmed.lowercased().hasPrefix("javascript:") {
            return nil
        }
        guard let relComps = URLComponents(string: trimmed) else {
            let query = extraToken.map { [URLQueryItem(name: "token", value: $0)] }
            return try? endpointURL(baseURL: baseURL, path: trimmed, queryItems: query)
        }
        var items = relComps.queryItems ?? []
        if let extraToken, !items.contains(where: { $0.name == "token" }) {
            items.append(URLQueryItem(name: "token", value: extraToken))
        }
        return try? endpointURL(
            baseURL: baseURL,
            path: relComps.path,
            queryItems: items.isEmpty ? nil : items
        )
    }

    public static func parseChapters(from payload: [String: Any]) -> [FnOSChapterMarker] {
        var markers: [FnOSChapterMarker] = []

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
        let lower = path.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let parsed = URL(string: path) else { return nil }
            return try? validateExternalURL(parsed)
        }
        if path.contains("://") { return nil }
        if let pathComps = URLComponents(string: path) {
            let cleanPath = pathComps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let joined = cleanPath.isEmpty ? "v/api/v1/sys/img" : "v/api/v1/sys/img/\(cleanPath)"
            return try? endpointURL(baseURL: baseURL, path: joined, queryItems: pathComps.queryItems)
        }
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return try? endpointURL(baseURL: baseURL, path: "v/api/v1/sys/img/\(cleanPath)")
    }

    internal static func parseString(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    internal static func parseInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    internal static func parseDouble(_ value: Any?) -> Double? {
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

    internal static func parseBool(_ value: Any?) -> Bool? {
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

// MARK: - Multi-Server Manager (P05 / P033)

/// Coordinates parallel library browsing, federated search, continue-watching aggregation,
/// and latency health checks across multiple connected fnOS servers (P05 / P033).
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

    /// Aggregates continue-watching queues across every connected fnOS server concurrently (P033).
    public func fetchContinueWatchingAcrossServers() async -> [FnOSMediaItem] {
        let accounts = await accountStore.accounts()
        return await withTaskGroup(of: [FnOSMediaItem].self) { group in
            for account in accounts {
                group.addTask {
                    guard let token = await self.accountStore.token(for: account.id) else { return [] }
                    return (try? await self.client.fetchContinueWatching(
                        baseURL: account.baseURL,
                        token: token,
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
