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

/// Off-MainActor, cancellable cache size scanner with TTL memoization and concurrent category cleanup.
public actor CacheManagementService {
    public static let shared = CacheManagementService()

    private let cachesDirectory: URL
    private let localMetadataDirectory: URL
    private let includeSharedURLCache: Bool
    private let ttlSeconds: TimeInterval

    private var cachedSnapshot: CacheUsageSnapshot?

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

    /// Scans all cache categories concurrently off MainActor, returning a memoized result when within TTL.
    public func scanSizes(forceRefresh: Bool = false) async -> CacheUsageSnapshot {
        if !forceRefresh,
           let cached = cachedSnapshot,
           Date().timeIntervalSince(cached.scannedAt) < ttlSeconds {
            return cached
        }

        let cachesDir = cachesDirectory
        let localDir = localMetadataDirectory
        let includeURLCache = includeSharedURLCache

        let pairs: [(CacheCategory, Int64)] = await withTaskGroup(of: (CacheCategory, Int64).self) { group in
            for category in CacheCategory.allCases {
                group.addTask {
                    guard !Task.isCancelled else { return (category, 0) }
                    switch category {
                    case .videoPrecache:
                        return (category, Self.scanDirectorySize(cachesDir.appendingPathComponent("VideoPrecache")))
                    case .imageCache:
                        let dirBytes = Self.scanDirectorySize(cachesDir.appendingPathComponent("ImageCache"))
                        let urlBytes = includeURLCache ? Int64(URLCache.shared.currentDiskUsage) : 0
                        return (category, dirBytes + urlBytes)
                    case .serverCache:
                        return (category, Self.scanDirectorySize(cachesDir.appendingPathComponent("ServerCache")))
                    case .localMetadata:
                        return (category, Self.scanDirectorySize(localDir))
                    case .musicArtwork:
                        return (category, Self.scanDirectorySize(cachesDir.appendingPathComponent("MusicArtwork")))
                    }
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
            return cachedSnapshot ?? CacheUsageSnapshot()
        }

        var map: [CacheCategory: Int64] = [:]
        for (cat, bytes) in pairs {
            map[cat] = bytes
        }

        let snapshot = CacheUsageSnapshot(
            videoPrecacheBytes: map[.videoPrecache] ?? 0,
            imageCacheBytes: map[.imageCache] ?? 0,
            serverCacheBytes: map[.serverCache] ?? 0,
            localMetadataBytes: map[.localMetadata] ?? 0,
            musicArtworkBytes: map[.musicArtwork] ?? 0,
            scannedAt: Date()
        )
        cachedSnapshot = snapshot
        return snapshot
    }

    /// Concurrently clears the requested cache categories off MainActor and returns an updated snapshot.
    public func clear(categories: Set<CacheCategory>) async -> CacheUsageSnapshot {
        let cachesDir = cachesDirectory
        let includeURLCache = includeSharedURLCache

        await withTaskGroup(of: Void.self) { group in
            for category in categories {
                group.addTask {
                    if category == .imageCache && includeURLCache {
                        URLCache.shared.removeAllCachedResponses()
                    }
                    if let dirName = category.directoryName {
                        let target = cachesDir.appendingPathComponent(dirName)
                        try? FileManager.default.removeItem(at: target)
                    }
                }
            }
        }

        cachedSnapshot = nil
        return await scanSizes(forceRefresh: true)
    }

    /// Clears all disposable caches (preserving user's local media inbox files).
    public func clearAllDisposableCaches() async -> CacheUsageSnapshot {
        await clear(categories: [.videoPrecache, .imageCache, .serverCache, .musicArtwork])
    }

    /// Invalidates the TTL-memoized usage snapshot so the next scan reads fresh sizes.
    public func invalidateCache() {
        cachedSnapshot = nil
    }

    /// Cancellable directory size calculation checking `Task.isCancelled` periodically.
    private nonisolated static func scanDirectorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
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
            if let values = try? fileURL.resourceValues(forKeys: Set(keys)),
               values.isRegularFile == true,
               let fileSize = values.fileSize {
                total += Int64(fileSize)
            }
        }
        return total
    }
}
