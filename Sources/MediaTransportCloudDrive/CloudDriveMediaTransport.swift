import Foundation
import CoreModels
import MediaTransportCore

/// Coalesces rotating-token refreshes across filesystem instances for one account.
internal actor CloudDriveRefreshCoordinator {
    static let shared = CloudDriveRefreshCoordinator()

    private var inFlightTasks: [String: Task<CloudDriveTokens, Error>] = [:]

    func refresh<AccountID: Hashable & Sendable>(
        accountID: AccountID,
        provider: CloudDriveProvider,
        store: CloudDriveAccountStore,
        oauth: CloudDriveOAuthClient,
        fallbackConfig: CloudDriveOAuthConfig?,
        failedAccessToken: String? = nil
    ) async throws -> CloudDriveTokens {
        let key = "\(ObjectIdentifier(store))|\(String(describing: accountID))"
        if let existingTask = inFlightTasks[key] {
            return try await existingTask.value
        }

        // Register task synchronously before any `await` to eliminate actor re-entrancy races.
        let task = Task<CloudDriveTokens, Error> {
            guard let latest = await store.tokens(for: accountID) else {
                throw MediaTransportError.authentication(reason: "cloud drive credentials missing")
            }
            if let failedAccessToken,
               latest.accessToken != failedAccessToken,
               !latest.isExpired {
                return latest
            }
            let refreshed = try await oauth.refreshToken(
                provider: provider,
                currentTokens: latest,
                fallbackConfig: fallbackConfig
            )
            let saved = try await store.saveTokensIfAccountExists(refreshed, for: accountID)
            guard saved else {
                throw MediaTransportError.authentication(reason: "cloud account was removed during token refresh")
            }
            return refreshed
        }
        inFlightTasks[key] = task
        defer {
            if inFlightTasks[key] == task {
                inFlightTasks[key] = nil
            }
        }
        return try await task.value
    }
}

/// Unified `MediaTransportFileSystem` backed by any `CloudDriveBackendClient` (including Quark Pan).
///
/// Performance & reliability features:
/// - **Stale-While-Revalidate Directory Cache** with **O(1) Prefix Invalidation** and **O(1) `stat()` index** (B009).
/// - **Monotonic Cache Generation Guard** preventing stale in-flight fetches from repopulating invalidated dirs (B007).
/// - **Single-Flight Request Coalescing** deduplicating concurrent `list(relativePath:)` calls.
/// - **Single-Flight Token Auto-Refresh & Retry** with failed-token deduplication (B008) & cookie-auth support.
/// - **Shared HTTP/2 Connection Pool** + optional persistent L2 disk chunk cache for instant seek reuse.
public actor CloudDriveMediaFileSystem: MediaTransportFileSystem {
    private struct CachedDirectory {
        let entries: [RemoteFileEntry]
        let entriesByRelativePath: [String: RemoteFileEntry]
        let cachedAt: Date

        init(entries: [RemoteFileEntry], cachedAt: Date) {
            self.entries = entries
            var map: [String: RemoteFileEntry] = [:]
            map.reserveCapacity(entries.count)
            for entry in entries {
                map[entry.relativePath] = entry
            }
            self.entriesByRelativePath = map
            self.cachedAt = cachedAt
        }
    }

    private let account: CloudDriveAccount
    private let client: any CloudDriveBackendClient
    private let accountStore: CloudDriveAccountStore
    private let oauthClient: CloudDriveOAuthClient
    private let urlSession: URLSession
    private let l2ChunkCache: CloudDriveL2DiskChunkCache?
    private let cacheTTL: TimeInterval
    private let staleTTL: TimeInterval
    private let maxCachedDirectories: Int

    private var directoryCache: [String: CachedDirectory] = [:]
    /// Inverted ancestor-prefix index mapping every normalized directory prefix -> cached keys under it for O(1) prefix invalidation.
    private var keysByPrefix: [String: Set<String>] = [:]
    private var inFlightListTasks: [String: Task<[RemoteFileEntry], Error>] = [:]
    private var backgroundRevalidations: Set<String> = []
    private var cacheGeneration: UInt64 = 0

    public init(
        account: CloudDriveAccount,
        client: any CloudDriveBackendClient,
        accountStore: CloudDriveAccountStore = .shared,
        oauthClient: CloudDriveOAuthClient = CloudDriveOAuthClient(),
        urlSession: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        l2ChunkCache: CloudDriveL2DiskChunkCache? = nil,
        cacheTTL: TimeInterval = 60,
        staleTTL: TimeInterval = 300,
        maxCachedDirectories: Int = 256
    ) {
        self.account = account
        self.client = client
        self.accountStore = accountStore
        self.oauthClient = oauthClient
        self.urlSession = urlSession
        self.l2ChunkCache = l2ChunkCache
        self.cacheTTL = max(1, cacheTTL)
        self.staleTTL = max(cacheTTL, staleTTL)
        self.maxCachedDirectories = max(16, maxCachedDirectories)
    }

    /// Invalidates all cached directories and detaches any pre-invalidation in-flight list tasks.
    public func invalidateCache() {
        cacheGeneration &+= 1
        directoryCache.removeAll()
        keysByPrefix.removeAll()
        inFlightListTasks.removeAll()
    }

    /// O(1) amortized prefix invalidation: removes only cached keys equal to or beneath `prefix`
    /// and detaches matching pre-invalidation in-flight list tasks.
    public func invalidateCache(prefix: String) {
        cacheGeneration &+= 1
        let normalized = Self.normalizeKey(prefix)
        if normalized.isEmpty {
            directoryCache.removeAll()
            keysByPrefix.removeAll()
            inFlightListTasks.removeAll()
            return
        }
        for key in Array(inFlightListTasks.keys) {
            if key == normalized || key.hasPrefix(normalized + "/") {
                inFlightListTasks.removeValue(forKey: key)
            }
        }
        guard let affectedKeys = keysByPrefix.removeValue(forKey: normalized) else {
            return
        }
        for key in affectedKeys {
            directoryCache.removeValue(forKey: key)
            for ancestor in Self.ancestorPrefixes(of: key) where ancestor != normalized {
                keysByPrefix[ancestor]?.remove(key)
                if keysByPrefix[ancestor]?.isEmpty == true {
                    keysByPrefix.removeValue(forKey: ancestor)
                }
            }
        }
    }

    public func validate() async throws {
        try await withAutoRefresh { tokens in
            _ = try await self.client.fetchUserDisplayName(tokens: tokens)
        }
    }

    public func probe() async throws -> MediaTransportProbe {
        try await validate()
        let capabilities = try MediaTransportCapabilities(
            supportsList: true,
            supportsStat: true,
            supportsBoundedWholeFileRead: true,
            byteRangeBehavior: .randomAccess,
            maximumBoundedWholeFileReadBytes: 16 * 1024 * 1024,
            consistency: .changeDetecting
        )
        return MediaTransportProbe(capabilities: capabilities)
    }

    public func list(relativePath: String) async throws -> [RemoteFileEntry] {
        let key = Self.normalizeKey(relativePath)
        let now = Date()

        if let cached = directoryCache[key] {
            let age = now.timeIntervalSince(cached.cachedAt)
            if age < cacheTTL {
                return cached.entries
            }
            if age < staleTTL {
                // Stale-while-revalidate: serve immediately and refresh in background once.
                triggerBackgroundRevalidation(for: key)
                return cached.entries
            }
        }

        return try await fetchAndCacheDirectory(key: key)
    }

    public func stat(relativePath: String) async throws -> RemoteFileEntry {
        let trimmed = Self.normalizeKey(relativePath)
        let parent = parentRelativePath(of: trimmed)
        let now = Date()
        // O(1) dictionary lookup inside cached parent directory (fixes B009).
        if !trimmed.isEmpty,
           let cached = directoryCache[parent],
           now.timeIntervalSince(cached.cachedAt) < staleTTL,
           let match = cached.entriesByRelativePath[trimmed] {
            if now.timeIntervalSince(cached.cachedAt) >= cacheTTL {
                triggerBackgroundRevalidation(for: parent)
            }
            return match
        }
        return try await withAutoRefresh { tokens in
            try await self.client.stat(relativePath: trimmed, rootPath: self.account.rootPath, tokens: tokens)
        }
    }

    /// Resolves a direct download descriptor using the single-flight auto-refresh token path (fixes stale-token playback).
    public func resolveDownload(relativePath: String) async throws -> CloudDriveDownloadDescriptor {
        try await withAutoRefresh { tokens in
            try await self.client.resolveDownload(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: tokens
            )
        }
    }

    /// Recursively computes file/folder counts and total bytes under `relativePath` (P02).
    public func directoryStats(relativePath: String = "", maxDepth: Int = 8) async throws -> CloudDriveDirectoryStats {
        try await withAutoRefresh { tokens in
            try await self.client.directoryStats(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: tokens,
                maxDepth: maxDepth
            )
        }
    }

    public func readSmallFile(relativePath: String, maximumBytes: Int) async throws -> Data {
        guard maximumBytes > 0 else { return Data() }
        let descriptor = try await resolveDownload(relativePath: relativePath)
        let readLength: Int
        if descriptor.byteSize > 0 {
            readLength = Int(min(descriptor.byteSize, Int64(maximumBytes)))
        } else {
            readLength = maximumBytes
        }
        guard readLength > 0 else { return Data() }

        // Use withAutoRefresh instead of unconditional forceRefresh so cookie/manual-token accounts
        // (e.g. Quark Pan) can seamlessly re-resolve expired CDN links without requiring an OAuth refreshToken (fixes B008).
        let source = CloudDriveRangeByteSource(
            initialDescriptor: descriptor,
            session: urlSession,
            chunkSize: min(readLength, 2 * 1024 * 1024),
            maxCachedChunks: 2,
            maxPrefetchChunks: 0,
            l2DiskCache: nil
        ) { [self] in
            try await self.resolveDownload(relativePath: relativePath)
        }
        do {
            let data = try await source.read(at: 0, length: readLength)
            await source.shutdown()
            return data
        } catch {
            await source.shutdown()
            throw error
        }
    }

    public func openSource(for locator: NetworkFileLocator) async throws -> MediaTransportSourceLease {
        let relativePath = locator.relativePath
        let descriptor = try await resolveDownload(relativePath: relativePath)
        let cacheKey = "\(account.id)::\(Self.normalizeKey(relativePath))"
        let source = CloudDriveRangeByteSource(
            initialDescriptor: descriptor,
            session: urlSession,
            l2DiskCache: l2ChunkCache,
            l2CacheNamespace: cacheKey
        ) { [self] in
            try await self.resolveDownload(relativePath: relativePath)
        }
        return MediaTransportSourceLease(source: source)
    }

    // MARK: - Cache & coalescing internals

    private func fetchAndCacheDirectory(key: String) async throws -> [RemoteFileEntry] {
        if let existing = inFlightListTasks[key] {
            return try await existing.value
        }

        let startGeneration = cacheGeneration
        let task = Task<[RemoteFileEntry], Error> {
            try await self.withAutoRefresh { tokens in
                try await self.client.list(relativePath: key, rootPath: self.account.rootPath, tokens: tokens)
            }
        }
        inFlightListTasks[key] = task

        do {
            let entries = try await task.value
            if inFlightListTasks[key] == task {
                inFlightListTasks.removeValue(forKey: key)
            }
            // Only cache if no cache invalidation occurred while this request was in flight (fixes B007).
            if cacheGeneration == startGeneration {
                storeCachedDirectory(key: key, entries: entries)
            }
            return entries
        } catch {
            if inFlightListTasks[key] == task {
                inFlightListTasks.removeValue(forKey: key)
            }
            throw error
        }
    }

    private func triggerBackgroundRevalidation(for key: String) {
        guard !backgroundRevalidations.contains(key), inFlightListTasks[key] == nil else { return }
        backgroundRevalidations.insert(key)
        // Capture [weak self] so background revalidation never retains a torn-down filesystem (fixes B010).
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = try? await self.fetchAndCacheDirectory(key: key)
            await self.finishBackgroundRevalidation(for: key)
        }
    }

    private func finishBackgroundRevalidation(for key: String) {
        backgroundRevalidations.remove(key)
    }

    private func storeCachedDirectory(key: String, entries: [RemoteFileEntry]) {
        let now = Date()
        // Only evict when inserting a brand-new key at capacity (never evict unrelated entries on overwrite).
        if directoryCache[key] == nil && directoryCache.count >= maxCachedDirectories {
            let expiredKeys = directoryCache.compactMap { k, v in
                now.timeIntervalSince(v.cachedAt) >= staleTTL ? k : nil
            }
            for expired in expiredKeys {
                evictSingleCachedKey(expired)
            }
            while directoryCache.count >= maxCachedDirectories,
                  let oldestKey = directoryCache.min(by: { $0.value.cachedAt < $1.value.cachedAt })?.key {
                evictSingleCachedKey(oldestKey)
            }
        }
        directoryCache[key] = CachedDirectory(entries: entries, cachedAt: now)
        for prefix in Self.ancestorPrefixes(of: key) {
            keysByPrefix[prefix, default: []].insert(key)
        }
    }

    private func evictSingleCachedKey(_ key: String) {
        directoryCache.removeValue(forKey: key)
        for ancestor in Self.ancestorPrefixes(of: key) {
            keysByPrefix[ancestor]?.remove(key)
            if keysByPrefix[ancestor]?.isEmpty == true {
                keysByPrefix.removeValue(forKey: ancestor)
            }
        }
    }

    private static func normalizeKey(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .joined(separator: "/")
    }

    /// Returns all ancestor prefixes including `key` itself (e.g. `"a/b/c"` -> `["", "a", "a/b", "a/b/c"]`).
    private static func ancestorPrefixes(of key: String) -> [String] {
        guard !key.isEmpty else { return [""] }
        let parts = key.split(separator: "/")
        var result: [String] = []
        result.reserveCapacity(parts.count + 1)
        result.append("")
        var current = ""
        for part in parts {
            current = current.isEmpty ? String(part) : "\(current)/\(part)"
            result.append(current)
        }
        return result
    }

    // MARK: - Token refresh & auto-retry

    private func withAutoRefresh<T: Sendable>(
        _ operation: @Sendable (CloudDriveTokens) async throws -> T
    ) async throws -> T {
        let tokens = try await validTokens(forceRefresh: false, failedAccessToken: nil)
        do {
            return try await operation(tokens)
        } catch let originalError as MediaTransportError {
            guard case .authentication = originalError else { throw originalError }
            let refreshed: CloudDriveTokens
            do {
                refreshed = try await validTokens(forceRefresh: true, failedAccessToken: tokens.accessToken)
            } catch let refreshError as MediaTransportError {
                if case .authentication(let reason) = refreshError,
                   reason.contains("refresh token unavailable") {
                    throw originalError
                }
                throw refreshError
            } catch {
                throw error
            }
            return try await operation(refreshed)
        }
    }

    private func validTokens(forceRefresh: Bool = false, failedAccessToken: String? = nil) async throws -> CloudDriveTokens {
        guard let current = await accountStore.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "cloud drive credentials missing")
        }

        // If another caller already refreshed the token away from `failedAccessToken`, reuse it instead of double-refreshing (fixes B008).
        if forceRefresh,
           let failedAccessToken,
           current.accessToken != failedAccessToken,
           !current.isExpired {
            return current
        }

        if !forceRefresh && !current.isExpired {
            return current
        }

        return try await CloudDriveRefreshCoordinator.shared.refresh(
            accountID: account.id,
            provider: account.provider,
            store: accountStore,
            oauth: oauthClient,
            fallbackConfig: CloudDriveOAuthConfig.fromBundle(provider: account.provider),
            failedAccessToken: forceRefresh ? failedAccessToken : nil
        )
    }
}

/// Factory for creating backend clients per `CloudDriveProvider`.
public enum CloudDriveClientFactory {
    public static func makeClient(
        for provider: CloudDriveProvider,
        session: URLSession = CloudDriveHTTPPool.shared.apiSession
    ) -> any CloudDriveBackendClient {
        switch provider {
        case .baiduPan: return BaiduPanClient(session: session)
        case .quarkPan: return QuarkPanClient(session: session)
        case .cloud123: return Cloud123Client(session: session)
        case .guangya: return GuangyaCloudClient(session: session)
        case .oneDrive: return OneDriveClient(session: session)
        case .googleDrive: return GoogleDriveClient(session: session)
        case .dropbox: return DropboxClient(session: session)
        }
    }
}

/// Full `MediaTransportSession` & `MediaTransportConnection` conformance for cloud drives.
public final class CloudDriveTransportSession: MediaTransportSession, @unchecked Sendable {
    public let key: MediaTransportSessionKey
    public let fileSystem: any MediaTransportFileSystem
    private let lock = NSLock()
    private var closed = false

    public init(key: MediaTransportSessionKey, fileSystem: any MediaTransportFileSystem) {
        self.key = key
        self.fileSystem = fileSystem
    }

    public func isHealthy() async -> Bool {
        lock.withLock { !closed }
    }

    public func shutdown() async {
        lock.withLock { closed = true }
        if let cloudFS = fileSystem as? CloudDriveMediaFileSystem {
            await cloudFS.invalidateCache()
        }
    }
}

public struct CloudDriveMediaTransportAdapter: MediaTransportAdapter, Sendable {
    public let provider: CloudDriveProvider
    public var transportIdentifier: String { provider.transportIdentifier }
    private let accountStore: CloudDriveAccountStore

    public init(
        provider: CloudDriveProvider,
        accountStore: CloudDriveAccountStore = .shared
    ) {
        self.provider = provider
        self.accountStore = accountStore
    }

    public func connect(for key: MediaTransportSessionKey) async throws -> any MediaTransportSession {
        guard let account = await accountStore.account(id: key.accountID) else {
            throw MediaTransportError.authentication(reason: "cloud account not found")
        }
        let client = CloudDriveClientFactory.makeClient(for: provider)
        let fs = CloudDriveMediaFileSystem(
            account: account,
            client: client,
            accountStore: accountStore,
            l2ChunkCache: CloudDriveL2DiskChunkCache.shared
        )
        return CloudDriveTransportSession(key: key, fileSystem: fs)
    }
}
