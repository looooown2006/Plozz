import CoreGraphics
import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// Cached EXIF orientation and pixel metadata extracted alongside downsampled thumbnails.
public struct PhotoImageMetadata: Equatable, Hashable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let exifOrientation: Int
    public let colorModel: String?
    public let cameraModel: String?
    public let capturedDateString: String?

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        exifOrientation: Int = 1,
        colorModel: String? = nil,
        cameraModel: String? = nil,
        capturedDateString: String? = nil
    ) {
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
        self.exifOrientation = exifOrientation
        self.colorModel = colorModel
        self.cameraModel = cameraModel
        self.capturedDateString = capturedDateString
    }

    public var resolutionLabel: String {
        guard pixelWidth > 0, pixelHeight > 0 else { return "未知分辨率" }
        return "\(pixelWidth) × \(pixelHeight)"
    }
}

/// Bounded O(1) LRU image cache with off-actor concurrent decode queue, in-flight request coalescing,
/// `CGImageSource` downsampling, EXIF orientation & metadata caching, adjacent-2 prefetching,
/// and automatic memory-warning eviction for `PhotoGalleryViewer` and browser thumbnails (B080).
public actor PhotoGalleryImageCache {
    public static let shared = PhotoGalleryImageCache()

    private struct HeaderPair: Hashable, Sendable {
        let name: String
        let value: String
    }

    private struct CacheKey: Hashable, Sendable {
        let url: URL
        let maxPixelSize: Int
        let authHeaders: [HeaderPair]

        init(url: URL, maxPixelSize: Int, httpHeaders: [String: String] = [:]) {
            self.url = url
            self.maxPixelSize = maxPixelSize
            if httpHeaders.isEmpty {
                self.authHeaders = []
            } else {
                // Canonicalize lowercased sorted headers so distinct Authorization/Cookie contexts never collide (fixes PM-02).
                self.authHeaders = httpHeaders
                    .map { HeaderPair(name: $0.key.lowercased(), value: $0.value) }
                    .sorted { lhs, rhs in
                        lhs.name == rhs.name ? lhs.value < rhs.value : lhs.name < rhs.name
                    }
            }
        }
    }

    private final class LRUNode {
        let key: CacheKey
        var image: CGImage
        var estimatedBytes: Int
        var metadata: PhotoImageMetadata?
        // Weak back-pointer breaks doubly-linked retain cycles on evictAll()/deinit (fixes PM-01).
        weak var prev: LRUNode?
        var next: LRUNode?

        init(key: CacheKey, image: CGImage, estimatedBytes: Int, metadata: PhotoImageMetadata?) {
            self.key = key
            self.image = image
            self.estimatedBytes = estimatedBytes
            self.metadata = metadata
        }
    }

    private struct DecodedResult: Sendable {
        let image: CGImage?
        let metadata: PhotoImageMetadata?
    }

    private let maxEntries: Int
    private let maxBytes: Int
    private let maxConcurrentDecodes: Int

    // O(1) hash map + doubly linked list (head = most recently used, tail = least recently used)
    private var nodeByKey: [CacheKey: LRUNode] = [:]
    private var metadataByURL: [URL: PhotoImageMetadata] = [:]
    private var head: LRUNode?
    private var tail: LRUNode?
    private var currentBytes: Int = 0

    // Request coalescing & prefetch management
    private var inFlightLoads: [CacheKey: Task<DecodedResult, Never>] = [:]
    private var inFlightPrefetches: [CacheKey: Task<Void, Never>] = [:]
    private var cacheGeneration: UInt64 = 0

    // Cooperative concurrency limiter for off-actor ImageIO decode queue
    private var activeDecodeCount: Int = 0
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []

    private nonisolated let memoryObserver: MemoryWarningObserver?

    public init(
        maxEntries: Int = 48,
        maxBytes: Int = 96 * 1024 * 1024,
        maxConcurrentDecodes: Int = 4,
        observeMemoryWarnings: Bool = true
    ) {
        self.maxEntries = max(4, maxEntries)
        self.maxBytes = max(4 * 1024 * 1024, maxBytes)
        self.maxConcurrentDecodes = max(1, min(8, maxConcurrentDecodes))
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

    /// Returns cached image synchronously inside the actor in O(1) without network/disk I/O.
    public func cachedImage(
        for url: URL,
        maxPixelSize: Int = 1600,
        httpHeaders: [String: String] = [:]
    ) -> CGImage? {
        let key = CacheKey(url: url, maxPixelSize: max(64, min(4096, maxPixelSize)), httpHeaders: httpHeaders)
        guard let node = nodeByKey[key] else { return nil }
        moveToHead(node)
        return node.image
    }

    /// Returns cached EXIF orientation & pixel metadata for `url` in O(1) when available.
    public func cachedMetadata(for url: URL) -> PhotoImageMetadata? {
        metadataByURL[url]
    }

    /// Loads or returns a cached `CGImageSource`-downsampled image for `url` using an off-actor
    /// bounded concurrent decode queue with duplicate in-flight coalescing.
    public func loadDownsampledImage(
        from url: URL,
        maxPixelSize: Int = 1600,
        httpHeaders: [String: String] = [:]
    ) async -> CGImage? {
        let clampedPixels = max(64, min(4096, maxPixelSize))
        let key = CacheKey(url: url, maxPixelSize: clampedPixels, httpHeaders: httpHeaders)
        if let hit = nodeByKey[key] {
            moveToHead(hit)
            return hit.image
        }

        // Coalesce concurrent requests for the exact same URL + pixel budget + auth headers.
        if let existingTask = inFlightLoads[key] {
            let result = await existingTask.value
            return result.image
        }

        let startGeneration = cacheGeneration
        let decodeTask = Task<DecodedResult, Never>(priority: .userInitiated) { [weak self] in
            guard let self else { return DecodedResult(image: nil, metadata: nil) }
            await self.acquireDecodeSlot()
            defer {
                Task { await self.releaseDecodeSlot() }
            }
            guard !Task.isCancelled else { return DecodedResult(image: nil, metadata: nil) }
            return await Self.fetchAndDecodeOffActor(
                url: url,
                maxPixelSize: clampedPixels,
                httpHeaders: httpHeaders
            )
        }
        inFlightLoads[key] = decodeTask

        let decoded = await decodeTask.value
        // Guard cacheGeneration BEFORE removing inFlightLoads or inserting so evictAll() cannot be undone by stale decodes (fixes PM-03).
        guard startGeneration == cacheGeneration else { return nil }
        inFlightLoads.removeValue(forKey: key)

        guard !Task.isCancelled, let image = decoded.image else { return nil }
        insert(image: image, metadata: decoded.metadata, for: key)
        return image
    }

    /// Prefetches adjacent-2 images (`index - 2 ... index + 2`) and cancels stale out-of-window prefetches.
    public func prefetchAdjacent(
        urls: [URL],
        around index: Int,
        maxPixelSize: Int = 1600,
        httpHeaders: [String: String] = [:]
    ) {
        let clampedPixels = max(64, min(4096, maxPixelSize))
        let offsets = [-1, 1, -2, 2]
        let neighborURLs: [URL] = offsets.compactMap { delta in
            let idx = index + delta
            return urls.indices.contains(idx) ? urls[idx] : nil
        }
        var keepKeys = Set(neighborURLs.map { CacheKey(url: $0, maxPixelSize: clampedPixels, httpHeaders: httpHeaders) })
        if urls.indices.contains(index) {
            keepKeys.insert(CacheKey(url: urls[index], maxPixelSize: clampedPixels, httpHeaders: httpHeaders))
        }

        // Snapshot keys before mutating dictionary to avoid concurrent-mutation traps (Codex #3).
        let stalePrefetches = Array(inFlightPrefetches.filter { !keepKeys.contains($0.key) })
        for (prefetchKey, task) in stalePrefetches {
            task.cancel()
            inFlightPrefetches.removeValue(forKey: prefetchKey)
        }

        for url in neighborURLs {
            let key = CacheKey(url: url, maxPixelSize: clampedPixels, httpHeaders: httpHeaders)
            guard nodeByKey[key] == nil, inFlightPrefetches[key] == nil else { continue }
            inFlightPrefetches[key] = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await self.loadDownsampledImage(
                    from: url,
                    maxPixelSize: clampedPixels,
                    httpHeaders: httpHeaders
                )
                await self.clearInFlightPrefetch(key: key)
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
        cacheGeneration &+= 1
        cancelAllPrefetches()
        for task in inFlightLoads.values {
            task.cancel()
        }
        inFlightLoads.removeAll()
        nodeByKey.removeAll()
        metadataByURL.removeAll()
        head = nil
        tail = nil
        currentBytes = 0
    }

    public func cachedCount() -> Int {
        nodeByKey.count
    }

    public func currentMemoryBytes() -> Int {
        currentBytes
    }

    // MARK: - Decode Concurrency Limiter

    private func acquireDecodeSlot() async {
        if activeDecodeCount < maxConcurrentDecodes {
            activeDecodeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            decodeWaiters.append(continuation)
        }
    }

    private func releaseDecodeSlot() {
        if !decodeWaiters.isEmpty {
            let next = decodeWaiters.removeFirst()
            next.resume()
        } else {
            activeDecodeCount = max(0, activeDecodeCount - 1)
        }
    }

    private func clearInFlightPrefetch(key: CacheKey) {
        inFlightPrefetches.removeValue(forKey: key)
    }

    // MARK: - O(1) Doubly-Linked LRU

    private func insert(image: CGImage, metadata: PhotoImageMetadata?, for key: CacheKey) {
        let bytes = max(1, image.bytesPerRow * image.height)
        if let metadata {
            metadataByURL[key.url] = metadata
        }
        if let existing = nodeByKey[key] {
            currentBytes = max(0, currentBytes - existing.estimatedBytes)
            existing.image = image
            existing.estimatedBytes = bytes
            existing.metadata = metadata ?? existing.metadata
            currentBytes += bytes
            moveToHead(existing)
        } else {
            let node = LRUNode(key: key, image: image, estimatedBytes: bytes, metadata: metadata)
            nodeByKey[key] = node
            attachToHead(node)
            currentBytes += bytes
        }

        while (nodeByKey.count > maxEntries || currentBytes > maxBytes), let oldest = tail {
            detach(oldest)
            nodeByKey.removeValue(forKey: oldest.key)
            currentBytes = max(0, currentBytes - oldest.estimatedBytes)
        }
    }

    private func attachToHead(_ node: LRUNode) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func detach(_ node: LRUNode) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }

    private func moveToHead(_ node: LRUNode) {
        guard head !== node else { return }
        detach(node)
        attachToHead(node)
    }

    // MARK: - Off-Actor Decoding & Metadata

    private nonisolated static func fetchAndDecodeOffActor(
        url: URL,
        maxPixelSize: Int,
        httpHeaders: [String: String]
    ) async -> DecodedResult {
        if url.isFileURL {
            return await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                    return DecodedResult(image: nil, metadata: nil)
                }
                let meta = extractMetadata(from: source)
                let image = createThumbnail(from: source, maxPixelSize: maxPixelSize)
                return DecodedResult(image: image, metadata: meta)
            }.value
        }

        do {
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            request.timeoutInterval = 20
            for (header, value) in httpHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return DecodedResult(image: nil, metadata: nil) }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return DecodedResult(image: nil, metadata: nil)
            }
            return await Task.detached(priority: .userInitiated) {
                let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                    return DecodedResult(image: nil, metadata: nil)
                }
                let meta = extractMetadata(from: source)
                let image = createThumbnail(from: source, maxPixelSize: maxPixelSize)
                return DecodedResult(image: image, metadata: meta)
            }.value
        } catch {
            return DecodedResult(image: nil, metadata: nil)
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

    /// Extracts EXIF orientation and dimensions from raw image data without decoding pixels.
    public nonisolated static func extractMetadata(fromData data: Data) -> PhotoImageMetadata? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return extractMetadata(from: source)
    }

    private nonisolated static func extractMetadata(from source: CGImageSource) -> PhotoImageMetadata? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let colorModel = props[kCGImagePropertyColorModel] as? String
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let cameraModel = tiff?[kCGImagePropertyTIFFModel] as? String
        let capturedDate = exif?[kCGImagePropertyExifDateTimeOriginal] as? String
        return PhotoImageMetadata(
            pixelWidth: width,
            pixelHeight: height,
            exifOrientation: orientation,
            colorModel: colorModel,
            cameraModel: cameraModel,
            capturedDateString: capturedDate
        )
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
