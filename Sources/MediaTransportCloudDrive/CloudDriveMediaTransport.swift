import Foundation
import CoreModels
import MediaTransportCore

/// Unified `MediaTransportFileSystem` backed by any `CloudDriveBackendClient`.
///
/// Performance & reliability features:
/// - **Stale-While-Revalidate Directory Cache** with **O(1) Prefix Invalidation** via inverted ancestor index.
/// - **Single-Flight Request Coalescing** deduplicating concurrent `list(relativePath:)` calls.
/// - **Single-Flight Token Auto-Refresh & Retry** transparently recovering from HTTP 401 token expiry.
/// - **Shared HTTP/2 Connection Pool** for metadata & streaming.
public actor CloudDriveMediaFileSystem: MediaTransportFileSystem {
    private struct CachedDirectory {
        let entries: [RemoteFileEntry]
        let cachedAt: Date
    }

    private let account: CloudDriveAccount
    private let client: any CloudDriveBackendClient
    private let accountStore: CloudDriveAccountStore
    private let oauthClient: CloudDriveOAuthClient
    private let urlSession: URLSession
    private let cacheTTL: TimeInterval
    private let staleTTL: TimeInterval
    private let maxCachedDirectories: Int

    private var directoryCache: [String: CachedDirectory] = [:]
    /// Inverted ancestor-prefix index mapping every normalized directory prefix -> cached keys under it for O(1) prefix invalidation.
    private var keysByPrefix: [String: Set<String>] = [:]
    private var inFlightListTasks: [String: Task<[RemoteFileEntry], Error>] = [:]
    private var backgroundRevalidations: Set<String> = []
    private var inFlightRefreshTask: Task<CloudDriveTokens, Error>?

    public init(
        account: CloudDriveAccount,
        client: any CloudDriveBackendClient,
        accountStore: CloudDriveAccountStore = .shared,
        oauthClient: CloudDriveOAuthClient = CloudDriveOAuthClient(),
        urlSession: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        cacheTTL: TimeInterval = 60,
        staleTTL: TimeInterval = 300,
        maxCachedDirectories: Int = 256
    ) {
        self.account = account
        self.client = client
        self.accountStore = accountStore
        self.oauthClient = oauthClient
        self.urlSession = urlSession
        self.cacheTTL = max(1, cacheTTL)
        self.staleTTL = max(cacheTTL, staleTTL)
        self.maxCachedDirectories = max(16, maxCachedDirectories)
    }

    /// Invalidates all cached directories.
    public func invalidateCache() {
        directoryCache.removeAll()
        keysByPrefix.removeAll()
    }

    /// O(1) amortized prefix invalidation: removes only cached keys equal to or beneath `prefix`.
    public func invalidateCache(prefix: String) {
        let normalized = Self.normalizeKey(prefix)
        if normalized.isEmpty {
            invalidateCache()
            return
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
        if !trimmed.isEmpty,
           let cached = directoryCache[parent],
           Date().timeIntervalSince(cached.cachedAt) < staleTTL,
           let match = cached.entries.first(where: { $0.relativePath == trimmed }) {
            if Date().timeIntervalSince(cached.cachedAt) >= cacheTTL {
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
        let descriptor = try await withAutoRefresh { tokens in
            try await self.client.resolveDownload(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: tokens
            )
        }
        let readLength: Int
        if descriptor.byteSize > 0 {
            readLength = Int(min(descriptor.byteSize, Int64(maximumBytes)))
        } else {
            readLength = maximumBytes
        }
        guard readLength > 0 else { return Data() }

        let source = CloudDriveRangeByteSource(
            initialDescriptor: descriptor,
            session: urlSession,
            chunkSize: min(readLength, 2 * 1024 * 1024),
            maxCachedChunks: 2,
            maxPrefetchChunks: 0
        ) { [self] in
            let freshTokens = try await self.validTokens(forceRefresh: true)
            return try await self.client.resolveDownload(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: freshTokens
            )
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
        let descriptor = try await withAutoRefresh { tokens in
            try await self.client.resolveDownload(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: tokens
            )
        }
        let source = CloudDriveRangeByteSource(
            initialDescriptor: descriptor,
            session: urlSession
        ) { [self] in
            let freshTokens = try await self.validTokens(forceRefresh: true)
            return try await self.client.resolveDownload(
                relativePath: relativePath,
                rootPath: self.account.rootPath,
                tokens: freshTokens
            )
        }
        return MediaTransportSourceLease(source: source)
    }

    // MARK: - Cache & coalescing internals

    private func fetchAndCacheDirectory(key: String) async throws -> [RemoteFileEntry] {
        if let existing = inFlightListTasks[key] {
            return try await existing.value
        }

        let task = Task<[RemoteFileEntry], Error> {
            let entries = try await self.withAutoRefresh { tokens in
                try await self.client.list(relativePath: key, rootPath: self.account.rootPath, tokens: tokens)
            }
            return entries
        }
        inFlightListTasks[key] = task

        do {
            let entries = try await task.value
            if inFlightListTasks[key] == task {
                inFlightListTasks.removeValue(forKey: key)
            }
            storeCachedDirectory(key: key, entries: entries)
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
        Task(priority: .utility) {
            defer { self.finishBackgroundRevalidation(for: key) }
            _ = try? await self.fetchAndCacheDirectory(key: key)
        }
    }

    private func finishBackgroundRevalidation(for key: String) {
        backgroundRevalidations.remove(key)
    }

    private func storeCachedDirectory(key: String, entries: [RemoteFileEntry]) {
        let now = Date()
        // Prune expired entries and enforce bounded memory retention (maxCachedDirectories).
        if directoryCache.count >= maxCachedDirectories {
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

    /// Returns all non-empty ancestor prefixes including `key` itself (e.g. `"a/b/c"` -> `["a", "a/b", "a/b/c"]`).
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
        let tokens = try await validTokens(forceRefresh: false)
        do {
            return try await operation(tokens)
        } catch let error as MediaTransportError {
            guard case .authentication = error else { throw error }
            let refreshed = try await validTokens(forceRefresh: true)
            return try await operation(refreshed)
        }
    }

    private func validTokens(forceRefresh: Bool = false) async throws -> CloudDriveTokens {
        if let existingTask = inFlightRefreshTask {
            return try await existingTask.value
        }

        guard let current = await accountStore.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "cloud drive credentials missing")
        }
        if !forceRefresh && !current.isExpired {
            return current
        }

        if let existingTask = inFlightRefreshTask {
            return try await existingTask.value
        }

        let provider = account.provider
        let accountID = account.id
        let oauthClient = self.oauthClient
        let accountStore = self.accountStore

        let refreshTask = Task<CloudDriveTokens, Error> {
            let refreshed = try await oauthClient.refreshToken(
                provider: provider,
                currentTokens: current,
                fallbackConfig: CloudDriveOAuthConfig.fromBundle(provider: provider)
            )
            // Conditional save prevents resurrecting deleted accounts in Keychain.
            let saved = try await accountStore.saveTokensIfAccountExists(refreshed, for: accountID)
            guard saved else {
                throw MediaTransportError.authentication(reason: "cloud account was removed during token refresh")
            }
            return refreshed
        }
        inFlightRefreshTask = refreshTask
        defer {
            if inFlightRefreshTask == refreshTask {
                inFlightRefreshTask = nil
            }
        }
        return try await refreshTask.value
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
        let fs = CloudDriveMediaFileSystem(account: account, client: client, accountStore: accountStore)
        return CloudDriveTransportSession(key: key, fileSystem: fs)
    }
}
