import CoreGraphics
import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// Bounded LRU image cache using `CGImageSource` downsampling, adjacent-2 prefetching,
/// and automatic memory-warning eviction for `PhotoGalleryViewer`.
public actor PhotoGalleryImageCache {
    public static let shared = PhotoGalleryImageCache()

    private struct CacheKey: Hashable, Sendable {
        let url: URL
        let maxPixelSize: Int
    }

    private struct CacheEntry: Sendable {
        let image: CGImage
        let estimatedBytes: Int
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private var entries: [CacheKey: CacheEntry] = [:]
    private var lruOrder: [CacheKey] = []
    private var currentBytes: Int = 0
    private var inFlightPrefetches: [URL: Task<Void, Never>] = [:]
    private nonisolated let memoryObserver: MemoryWarningObserver?

    public init(maxEntries: Int = 24, maxBytes: Int = 64 * 1024 * 1024, observeMemoryWarnings: Bool = true) {
        self.maxEntries = max(4, maxEntries)
        self.maxBytes = max(4 * 1024 * 1024, maxBytes)
        if observeMemoryWarnings {
            let observer = MemoryWarningObserver()
            self.memoryObserver = observer
            Task { [weak self] in
                await self?.bindMemoryObserver(observer)
            }
        } else {
            self.memoryObserver = nil
        }
    }

    private func bindMemoryObserver(_ observer: MemoryWarningObserver) {
        observer.onWarning = { [weak self] in
            Task { [weak self] in
                await self?.evictAll()
            }
        }
    }

    /// Loads or returns a cached `CGImageSource`-downsampled image for `url`.
    public func loadDownsampledImage(from url: URL, maxPixelSize: Int = 1600) async -> CGImage? {
        let clampedPixels = max(64, min(4096, maxPixelSize))
        let key = CacheKey(url: url, maxPixelSize: clampedPixels)
        if let hit = entries[key] {
            touchLRU(key)
            return hit.image
        }

        let decoded: CGImage?
        if url.isFileURL {
            decoded = Self.downsampleFile(at: url, maxPixelSize: clampedPixels)
        } else {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return nil }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    return nil
                }
                decoded = Self.downsampleData(data, maxPixelSize: clampedPixels)
            } catch {
                return nil
            }
        }

        guard !Task.isCancelled, let image = decoded else { return nil }
        insert(image: image, for: key)
        return image
    }

    /// Prefetches adjacent-2 images (`index - 2 ... index + 2`) and cancels stale out-of-window prefetches.
    public func prefetchAdjacent(urls: [URL], around index: Int, maxPixelSize: Int = 1600) {
        let offsets = [-2, -1, 1, 2]
        let neighborURLs: [URL] = offsets.compactMap { delta in
            let idx = index + delta
            return urls.indices.contains(idx) ? urls[idx] : nil
        }
        var keepSet = Set(neighborURLs)
        if urls.indices.contains(index) {
            keepSet.insert(urls[index])
        }

        // Cancel prefetch tasks outside the active window.
        for (url, task) in inFlightPrefetches where !keepSet.contains(url) {
            task.cancel()
            inFlightPrefetches.removeValue(forKey: url)
        }

        for url in neighborURLs {
            let key = CacheKey(url: url, maxPixelSize: max(64, min(4096, maxPixelSize)))
            guard entries[key] == nil, inFlightPrefetches[url] == nil else { continue }
            inFlightPrefetches[url] = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await self.loadDownsampledImage(from: url, maxPixelSize: maxPixelSize)
                await self.clearInFlight(url: url)
            }
        }
    }

    /// Cancels all active prefetch tasks (e.g., when gallery dismisses).
    public func cancelAllPrefetches() {
        for task in inFlightPrefetches.values {
            task.cancel()
        }
        inFlightPrefetches.removeAll()
    }

    /// Evicts all cached images immediately (called automatically on system memory warnings).
    public func evictAll() {
        cancelAllPrefetches()
        entries.removeAll()
        lruOrder.removeAll()
        currentBytes = 0
    }

    public func cachedCount() -> Int {
        entries.count
    }

    private func clearInFlight(url: URL) {
        inFlightPrefetches.removeValue(forKey: url)
    }

    private func insert(image: CGImage, for key: CacheKey) {
        let bytes = max(1, image.bytesPerRow * image.height)
        if let existing = entries[key] {
            currentBytes = max(0, currentBytes - existing.estimatedBytes)
            lruOrder.removeAll { $0 == key }
        }
        entries[key] = CacheEntry(image: image, estimatedBytes: bytes)
        lruOrder.append(key)
        currentBytes += bytes

        while (entries.count > maxEntries || currentBytes > maxBytes), !lruOrder.isEmpty {
            let oldest = lruOrder.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                currentBytes = max(0, currentBytes - removed.estimatedBytes)
            }
        }
    }

    private func touchLRU(_ key: CacheKey) {
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
            lruOrder.append(key)
        }
    }

    /// Downsamples raw image data using ImageIO without decoding the full bitmap into RAM.
    public nonisolated static func downsampleData(_ data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Downsamples a local image file directly from disk using ImageIO.
    public nonisolated static func downsampleFile(at url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func createThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private final class MemoryWarningObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var _onWarning: (@Sendable () -> Void)?
    private var token: NSObjectProtocol?

    var onWarning: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onWarning
        }
        set {
            lock.lock()
            _onWarning = newValue
            lock.unlock()
        }
    }

    init() {
        #if canImport(UIKit)
        token = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onWarning?()
        }
        #endif
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
