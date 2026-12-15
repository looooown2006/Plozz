import Foundation
import MediaTransportLocal

public enum CacheCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case videoPrecache = "视频预缓存"
    case imageCache = "图片缓存"
    case serverCache = "媒体服务器缓存"
    case localMetadata = "本地媒体库与资料"
    case musicArtwork = "音乐封面与歌词"

    public var id: String { rawValue }

    public var directoryName: String? {
        switch self {
        case .videoPrecache: return "VideoPrecache"
        case .imageCache: return "ImageCache"
        case .serverCache: return "ServerCache"
        case .localMetadata: return nil
        case .musicArtwork: return "MusicArtwork"
        }
    }
}

public struct CacheUsageSnapshot: Equatable, Sendable {
    public let videoPrecacheBytes: Int64
    public let imageCacheBytes: Int64
    public let serverCacheBytes: Int64
    public let localMetadataBytes: Int64
    public let musicArtworkBytes: Int64
    public let scannedAt: Date

    public init(
        videoPrecacheBytes: Int64 = 0,
        imageCacheBytes: Int64 = 0,
        serverCacheBytes: Int64 = 0,
        localMetadataBytes: Int64 = 0,
        musicArtworkBytes: Int64 = 0,
        scannedAt: Date = Date()
    ) {
        self.videoPrecacheBytes = max(0, videoPrecacheBytes)
        self.imageCacheBytes = max(0, imageCacheBytes)
        self.serverCacheBytes = max(0, serverCacheBytes)
        self.localMetadataBytes = max(0, localMetadataBytes)
        self.musicArtworkBytes = max(0, musicArtworkBytes)
        self.scannedAt = scannedAt
    }

    public var totalBytes: Int64 {
        videoPrecacheBytes + imageCacheBytes + serverCacheBytes + localMetadataBytes + musicArtworkBytes
    }
}

/// Off-MainActor, cancellable cache size scanner with 30s TTL memoization, in-flight scan coalescing,
/// incremental delta updates on clear, and parallel async category eviction (B081).
public actor CacheManagementService {
    public static let shared = CacheManagementService()

    private let cachesDirectory: URL
    private let localMetadataDirectory: URL
    private let includeSharedURLCache: Bool
    private let ttlSeconds: TimeInterval

    private var cachedSnapshot: CacheUsageSnapshot?
    private var inFlightScanTask: Task<CacheUsageSnapshot, Never>?
    private var scanGeneration: UInt64 = 0

    public init(
        cachesDirectory: URL? = nil,
        localMetadataDirectory: URL? = nil,
        includeSharedURLCache: Bool = true,
        ttlSeconds: TimeInterval = 30.0
    ) {
        self.cachesDirectory = cachesDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.localMetadataDirectory = localMetadataDirectory ?? LocalMediaSourceStore.defaultInboxDirectory
        self.includeSharedURLCache = includeSharedURLCache
        self.ttlSeconds = max(0, ttlSeconds)
    }

    /// Scans all cache categories concurrently off MainActor, returning a memoized result when within TTL
    /// and coalescing concurrent calls to prevent disk scan stampedes.
    public func scanSizes(forceRefresh: Bool = false) async -> CacheUsageSnapshot {
        if !forceRefresh,
           let cached = cachedSnapshot,
           Date().timeIntervalSince(cached.scannedAt) < ttlSeconds {
            return cached
        }

        if !forceRefresh, let activeTask = inFlightScanTask {
            return await activeTask.value
        }

        let cachesDir = cachesDirectory
        let localDir = localMetadataDirectory
        let includeURLCache = includeSharedURLCache
        let fallbackSnapshot = cachedSnapshot

        let task = Task<CacheUsageSnapshot, Never>(priority: .utility) {
            let pairs: [(CacheCategory, Int64)] = await withTaskGroup(of: (CacheCategory, Int64).self) { group in
                for category in CacheCategory.allCases {
                    group.addTask {
                        guard !Task.isCancelled else { return (category, 0) }
                        return (category, Self.scanSingleCategory(
                            category,
                            cachesDir: cachesDir,
                            localDir: localDir,
                            includeURLCache: includeURLCache
                        ))
                    }
                }

                var results: [(CacheCategory, Int64)] = []
                results.reserveCapacity(CacheCategory.allCases.count)
                for await pair in group {
                    results.append(pair)
                }
                return results
            }

            if Task.isCancelled {
                return fallbackSnapshot ?? CacheUsageSnapshot()
            }

            var map: [CacheCategory: Int64] = [:]
            for (cat, bytes) in pairs {
                map[cat] = bytes
            }

            return CacheUsageSnapshot(
                videoPrecacheBytes: map[.videoPrecache] ?? 0,
                imageCacheBytes: map[.imageCache] ?? 0,
                serverCacheBytes: map[.serverCache] ?? 0,
                localMetadataBytes: map[.localMetadata] ?? 0,
                musicArtworkBytes: map[.musicArtwork] ?? 0,
                scannedAt: Date()
            )
        }

        let gen = scanGeneration
        inFlightScanTask = task
        let snapshot = await task.value
        if scanGeneration == gen {
            inFlightScanTask = nil
            if !Task.isCancelled {
                cachedSnapshot = snapshot
            }
        }
        return snapshot
    }

    /// Concurrently clears the requested cache categories off MainActor and incrementally updates
    /// only the affected categories in the cached snapshot instead of re-scanning untouched directories.
    public func clear(categories: Set<CacheCategory>) async -> CacheUsageSnapshot {
        guard !categories.isEmpty else {
            return await scanSizes(forceRefresh: false)
        }
        scanGeneration &+= 1
        inFlightScanTask?.cancel()
        inFlightScanTask = nil

        let cachesDir = cachesDirectory
        let localDir = localMetadataDirectory
        let includeURLCache = includeSharedURLCache

        // Clear URLCache once outside child tasks to avoid shared mutable races (Codex #12).
        if categories.contains(.imageCache) && includeURLCache {
            URLCache.shared.removeAllCachedResponses()
        }

        let rescanned: [(CacheCategory, Int64)] = await withTaskGroup(of: (CacheCategory, Int64).self) { group in
            for category in categories {
                group.addTask {
                    if let dirName = category.directoryName {
                        let target = cachesDir.appendingPathComponent(dirName)
                        try? FileManager.default.removeItem(at: target)
                    }
                    let remaining = Self.scanSingleCategory(
                        category,
                        cachesDir: cachesDir,
                        localDir: localDir,
                        includeURLCache: includeURLCache
                    )
                    return (category, remaining)
                }
            }
            var pairs: [(CacheCategory, Int64)] = []
            pairs.reserveCapacity(categories.count)
            for await pair in group {
                pairs.append(pair)
            }
            return pairs
        }

        if let existing = cachedSnapshot {
            var video = existing.videoPrecacheBytes
            var image = existing.imageCacheBytes
            var server = existing.serverCacheBytes
            var local = existing.localMetadataBytes
            var music = existing.musicArtworkBytes
            for (category, bytes) in rescanned {
                switch category {
                case .videoPrecache: video = bytes
                case .imageCache: image = bytes
                case .serverCache: server = bytes
                case .localMetadata: local = bytes
                case .musicArtwork: music = bytes
                }
            }
            let updated = CacheUsageSnapshot(
                videoPrecacheBytes: video,
                imageCacheBytes: image,
                serverCacheBytes: server,
                localMetadataBytes: local,
                musicArtworkBytes: music,
                scannedAt: Date()
            )
            cachedSnapshot = updated
            return updated
        }

        return await scanSizes(forceRefresh: true)
    }

    /// Clears all disposable caches (preserving user's local media inbox files).
    public func clearAllDisposableCaches() async -> CacheUsageSnapshot {
        await clear(categories: [.videoPrecache, .imageCache, .serverCache, .musicArtwork])
    }

    /// Invalidates the TTL-memoized usage snapshot so the next scan reads fresh sizes.
    public func invalidateCache() {
        scanGeneration &+= 1
        cachedSnapshot = nil
        inFlightScanTask?.cancel()
        inFlightScanTask = nil
    }

    private nonisolated static func scanSingleCategory(
        _ category: CacheCategory,
        cachesDir: URL,
        localDir: URL,
        includeURLCache: Bool
    ) -> Int64 {
        switch category {
        case .videoPrecache:
            return scanDirectorySize(cachesDir.appendingPathComponent("VideoPrecache"))
        case .imageCache:
            let dirBytes = scanDirectorySize(cachesDir.appendingPathComponent("ImageCache"))
            let urlBytes = includeURLCache ? Int64(URLCache.shared.currentDiskUsage) : 0
            return dirBytes + urlBytes
        case .serverCache:
            return scanDirectorySize(cachesDir.appendingPathComponent("ServerCache"))
        case .localMetadata:
            return scanDirectorySize(localDir)
        case .musicArtwork:
            return scanDirectorySize(cachesDir.appendingPathComponent("MusicArtwork"))
        }
    }

    /// Cancellable directory size calculation checking `Task.isCancelled` periodically.
    private nonisolated static func scanDirectorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        let keySet = Set(keys)
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else {
            return 0
        }

        var total: Int64 = 0
        var counter = 0
        for case let fileURL as URL in enumerator {
            counter += 1
            if counter & 0x3F == 0, Task.isCancelled {
                return total
            }
            if let values = try? fileURL.resourceValues(forKeys: keySet),
               values.isRegularFile == true {
                let bytes = values.totalFileAllocatedSize ?? values.fileSize ?? 0
                total += Int64(max(0, bytes))
            }
        }
        return total
    }
}
