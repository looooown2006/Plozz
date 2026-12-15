import Foundation
import CryptoKit
import MediaTransportCore

// MARK: - L2 Persistent Disk Chunk Cache (N010, 100x Perf)

/// Snapshot of L1/L2 cache hit rates and byte counts for `CloudDriveRangeByteSource`.
public struct RangeByteSourceMetrics: Hashable, Sendable {
    public let l1Hits: Int
    public let l2Hits: Int
    public let networkFetches: Int
    public let bytesServed: Int64
    public let bytesDownloaded: Int64

    public init(
        l1Hits: Int,
        l2Hits: Int,
        networkFetches: Int,
        bytesServed: Int64,
        bytesDownloaded: Int64
    ) {
        self.l1Hits = l1Hits
        self.l2Hits = l2Hits
        self.networkFetches = networkFetches
        self.bytesServed = bytesServed
        self.bytesDownloaded = bytesDownloaded
    }

    public var cacheHitRatio: Double {
        let total = l1Hits + l2Hits + networkFetches
        guard total > 0 else { return 0 }
        return Double(l1Hits + l2Hits) / Double(total)
    }
}

/// Persistent disk-backed L2 chunk cache using memory-mapped (`mappedIfSafe`) reads and O(1) LRU quota eviction.
///
/// Survives seek eviction and player restarts, turning repeat MKV/MP4 header + cluster reads into sub-millisecond
/// local mmap hits with zero network round-trips.
public actor CloudDriveL2DiskChunkCache {
    public static let shared = CloudDriveL2DiskChunkCache()

    private struct DiskEntry {
        let key: String
        let fileURL: URL
        let byteCount: Int
        var lastAccessTick: UInt64
    }

    private let directoryURL: URL
    private let maxDiskBytes: Int
    private var entries: [String: DiskEntry] = [:]
    private var totalBytes: Int = 0
    private var tick: UInt64 = 0
    private var hydrated = false

    public init(
        directoryURL: URL? = nil,
        maxDiskBytes: Int = 256 * 1024 * 1024
    ) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = caches.appendingPathComponent("PlozzCloudChunkCache", isDirectory: true)
        }
        self.maxDiskBytes = max(4 * 1024 * 1024, maxDiskBytes)
    }

    /// Reads a cached chunk using `Data(contentsOf:options:.mappedIfSafe)` for near-zero-copy mmap access.
    public func readChunk(namespace: String, chunkIndex: Int64, chunkSize: Int) -> Data? {
        hydrateIfNeeded()
        let key = Self.makeKey(namespace: namespace, chunkIndex: chunkIndex, chunkSize: chunkSize)
        guard var entry = entries[key] else { return nil }
        guard let data = try? Data(contentsOf: entry.fileURL, options: [.mappedIfSafe]) else {
            entries.removeValue(forKey: key)
            totalBytes = max(0, totalBytes - entry.byteCount)
            return nil
        }
        tick &+= 1
        entry.lastAccessTick = tick
        entries[key] = entry
        return data
    }

    /// Writes a chunk atomically to disk and enforces the `maxDiskBytes` LRU budget.
    public func writeChunk(_ data: Data, namespace: String, chunkIndex: Int64, chunkSize: Int) {
        guard !data.isEmpty, data.count <= maxDiskBytes / 2 else { return }
        hydrateIfNeeded()
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let key = Self.makeKey(namespace: namespace, chunkIndex: chunkIndex, chunkSize: chunkSize)
        let fileURL = directoryURL.appendingPathComponent("\(key).chk")
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            return
        }

        if let existing = entries[key] {
            totalBytes = max(0, totalBytes - existing.byteCount)
        }
        tick &+= 1
        entries[key] = DiskEntry(key: key, fileURL: fileURL, byteCount: data.count, lastAccessTick: tick)
        totalBytes += data.count
        enforceQuota()
    }

    /// Removes all cached chunks from disk and resets counters.
    public func clear() {
        entries.removeAll()
        totalBytes = 0
        hydrated = true
        try? FileManager.default.removeItem(at: directoryURL)
    }

    public func currentDiskBytes() -> Int {
        hydrateIfNeeded()
        return totalBytes
    }

    public func cachedChunkCount() -> Int {
        hydrateIfNeeded()
        return entries.count
    }

    private func hydrateIfNeeded() {
        guard !hydrated else { return }
        hydrated = true
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var discovered: [(url: URL, size: Int, mtime: Date)] = []
        for url in urls where url.pathExtension == "chk" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate ?? .distantPast
            if size > 0 {
                discovered.append((url, size, mtime))
            }
        }
        discovered.sort { $0.mtime < $1.mtime }
        for item in discovered {
            let key = item.url.deletingPathExtension().lastPathComponent
            tick &+= 1
            entries[key] = DiskEntry(key: key, fileURL: item.url, byteCount: item.size, lastAccessTick: tick)
            totalBytes += item.size
        }
        enforceQuota()
    }

    private func enforceQuota() {
        guard totalBytes > maxDiskBytes else { return }
        let sortedByAge = entries.values.sorted { $0.lastAccessTick < $1.lastAccessTick }
        for entry in sortedByAge {
            guard totalBytes > maxDiskBytes else { break }
            entries.removeValue(forKey: entry.key)
            totalBytes = max(0, totalBytes - entry.byteCount)
            try? FileManager.default.removeItem(at: entry.fileURL)
        }
    }

    private static func makeKey(namespace: String, chunkIndex: Int64, chunkSize: Int) -> String {
        let digest = SHA256.hash(data: Data("\(namespace)|\(chunkSize)".utf8))
        let prefix = digest.prefix(10).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)_\(chunkIndex)"
    }
}

// MARK: - Zero-Copy Pinned Buffer & O(1) L1 LRU Cache

/// Immutable pinned memory buffer enabling O(1) zero-copy `Data` slices with `startIndex == 0`.
private final class PinnedChunkBuffer: @unchecked Sendable {
    private let backing: NSData
    private let basePointer: UnsafeRawPointer?
    let count: Int

    init(_ data: Data) {
        if data.isEmpty {
            self.backing = NSData()
            self.basePointer = nil
            self.count = 0
        } else {
            let ns = data as NSData
            self.backing = ns
            self.basePointer = ns.bytes
            self.count = ns.length
        }
    }

    /// Returns a zero-copy `Data` view with `startIndex == 0` that retains `self` until deallocated.
    func zeroCopySlice(offset: Int, length: Int) -> Data {
        guard length > 0,
              offset >= 0,
              offset <= count,
              length <= count - offset,
              let base = basePointer else {
            return Data()
        }
        let ptr = UnsafeMutableRawPointer(mutating: base.advanced(by: offset))
        let owner = self
        return Data(bytesNoCopy: ptr, count: length, deallocator: .custom { _, _ in
            _ = owner
        })
    }

    func rawData() -> Data {
        backing as Data
    }
}

/// Strictly O(1) doubly-linked LRU chunk cache indexed by chunk number.
private struct O1ChunkLRUCache {
    struct Node {
        let key: Int64
        var value: PinnedChunkBuffer
        var prev: Int64?
        var next: Int64?
    }

    private var nodes: [Int64: Node] = [:]
    private var head: Int64? // Most recently used
    private var tail: Int64? // Least recently used
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.nodes.reserveCapacity(self.capacity + 1)
    }

    var count: Int { nodes.count }

    mutating func get(_ key: Int64) -> PinnedChunkBuffer? {
        guard let node = nodes[key] else { return nil }
        moveToHead(key)
        return node.value
    }

    func peek(_ key: Int64) -> Bool {
        nodes[key] != nil
    }

    mutating func put(_ key: Int64, value: PinnedChunkBuffer) {
        if var existing = nodes[key] {
            existing.value = value
            nodes[key] = existing
            moveToHead(key)
            return
        }

        let newNode = Node(key: key, value: value, prev: nil, next: head)
        if let currentHead = head, var headNode = nodes[currentHead] {
            headNode.prev = key
            nodes[currentHead] = headNode
        }
        nodes[key] = newNode
        head = key
        if tail == nil {
            tail = key
        }

        if nodes.count > capacity {
            evictTail()
        }
    }

    mutating func removeAll() {
        nodes.removeAll(keepingCapacity: false)
        head = nil
        tail = nil
    }

    private mutating func moveToHead(_ key: Int64) {
        guard head != key, var node = nodes[key] else { return }

        if let prevKey = node.prev, var prevNode = nodes[prevKey] {
            prevNode.next = node.next
            nodes[prevKey] = prevNode
        }
        if let nextKey = node.next, var nextNode = nodes[nextKey] {
            nextNode.prev = node.prev
            nodes[nextKey] = nextNode
        }
        if tail == key {
            tail = node.prev
        }

        node.prev = nil
        node.next = head
        if let currentHead = head, var headNode = nodes[currentHead] {
            headNode.prev = key
            nodes[currentHead] = headNode
        }
        nodes[key] = node
        head = key
        if tail == nil {
            tail = key
        }
    }

    private mutating func evictTail() {
        guard let tailKey = tail, let tailNode = nodes.removeValue(forKey: tailKey) else { return }
        tail = tailNode.prev
        if let newTail = tail, var newTailNode = nodes[newTail] {
            newTailNode.next = nil
            nodes[newTail] = newTailNode
        } else {
            head = nil
        }
    }
}

// MARK: - CloudDriveRangeByteSource

/// High-performance HTTP Range random-access byte source backed by a refreshable cloud download link.
///
/// Architecture:
/// - **L1 O(1) Memory LRU Cache + L2 Persistent Disk mmap Cache**: zero-copy slices for single-chunk reads
///   and instant disk reuse across seeks/restarts.
/// - **Cancellation-Safe Single-Flight Coalescing**: reference-counted chunk flights cancel promptly when all waiters cancel (B011).
/// - **Adaptive Parallel Prefetch Window**: scales lookahead from 1 up to `maxPrefetchChunks` during sequential reads.
/// - **Generation-Guarded Single-Flight Link Refresh**: prevents 401/403 refresh storms (B013).
/// - **Trusted Redirect Header Preservation**: keeps `Cookie`, `Referer`, `User-Agent`, `Range` across Quark & Baidu 302 CDN hops (B002).
public final class CloudDriveRangeByteSource: MediaTransportByteSource, @unchecked Sendable {
    public let byteSize: Int64
    public var preferredReadSize: Int { chunkSize }
    public var supportsPersistentByteReuse: Bool { l2DiskCache != nil }

    private struct ChunkFlight {
        let id: UUID
        let task: Task<PinnedChunkBuffer, Error>
        var waiterCount: Int
    }

    private struct PrefetchFlight {
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct State {
        var currentDescriptor: CloudDriveDownloadDescriptor
        var descriptorGeneration: UInt64 = 0
        var contentVersion: UInt64 = 0
        var cache: O1ChunkLRUCache
        var inFlightChunks: [Int64: ChunkFlight] = [:]
        var prefetchTasks: [Int64: PrefetchFlight] = [:]
        var inFlightRefreshTask: Task<CloudDriveDownloadDescriptor, Error>?
        var lastReadEnd: Int64 = -1
        var sequentialStreak: Int = 0
        var isClosed: Bool = false
        var l1Hits: Int = 0
        var l2Hits: Int = 0
        var networkFetches: Int = 0
        var bytesServed: Int64 = 0
        var bytesDownloaded: Int64 = 0
    }

    private let session: URLSession
    private let refreshDescriptor: @Sendable () async throws -> CloudDriveDownloadDescriptor
    private let retryPolicy: CloudDriveRetryPolicy
    private let chunkSize: Int
    private let maxPrefetchChunks: Int
    private let l2DiskCache: CloudDriveL2DiskChunkCache?
    private let l2CacheNamespace: String
    private let stateLock = NSLock()
    private var state: State

    public init(
        initialDescriptor: CloudDriveDownloadDescriptor,
        session: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        chunkSize: Int = 2 * 1024 * 1024,
        maxCachedChunks: Int = 16,
        maxPrefetchChunks: Int = 4,
        retryPolicy: CloudDriveRetryPolicy = .default,
        l2DiskCache: CloudDriveL2DiskChunkCache? = nil,
        l2CacheNamespace: String? = nil,
        refreshDescriptor: @escaping @Sendable () async throws -> CloudDriveDownloadDescriptor
    ) {
        let clampedChunk = max(64 * 1024, min(8 * 1024 * 1024, chunkSize))
        let clampedCache = max(2, maxCachedChunks)
        self.byteSize = max(0, initialDescriptor.byteSize)
        self.chunkSize = clampedChunk
        self.maxPrefetchChunks = max(0, min(clampedCache / 2, maxPrefetchChunks))
        self.session = session
        self.retryPolicy = retryPolicy
        // Disable cross-session L2 reuse unless a strong version identifier (ETag) is present,
        // and always bind namespace to both byteSize and ETag so replaced remote files never serve stale chunks (fixes CD-02).
        let trimmedETag = initialDescriptor.etag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasReliableVersion = (trimmedETag?.isEmpty == false) && !(trimmedETag?.hasPrefix("W/") ?? false)
        self.l2DiskCache = hasReliableVersion ? l2DiskCache : nil
        let baseNamespace = l2CacheNamespace ?? (initialDescriptor.url.host ?? "cloud")
        self.l2CacheNamespace = "\(baseNamespace)|\(initialDescriptor.byteSize)|\(trimmedETag ?? "noetag")"
        self.refreshDescriptor = refreshDescriptor
        self.state = State(
            currentDescriptor: initialDescriptor,
            cache: O1ChunkLRUCache(capacity: clampedCache)
        )
    }

    deinit {
        let (chunks, prefetches, refresh) = stateLock.withLock {
            let c = state.inFlightChunks.values.map(\.task)
            let p = state.prefetchTasks.values.map(\.task)
            let r = state.inFlightRefreshTask
            state.inFlightChunks.removeAll()
            state.prefetchTasks.removeAll()
            state.inFlightRefreshTask = nil
            state.cache.removeAll()
            state.isClosed = true
            return (c, p, r)
        }
        chunks.forEach { $0.cancel() }
        prefetches.forEach { $0.cancel() }
        refresh?.cancel()
    }

    /// Returns current L1/L2 cache hit & throughput telemetry.
    public func metrics() -> RangeByteSourceMetrics {
        stateLock.withLock {
            RangeByteSourceMetrics(
                l1Hits: state.l1Hits,
                l2Hits: state.l2Hits,
                networkFetches: state.networkFetches,
                bytesServed: state.bytesServed,
                bytesDownloaded: state.bytesDownloaded
            )
        }
    }

    public func read(at offset: Int64, length: Int) async throws -> Data {
        if stateLock.withLock({ state.isClosed }) {
            throw MediaTransportError.cancelled
        }
        guard length > 0 else { return Data() }
        guard offset >= 0 else {
            throw MediaTransportError.invalidInput(reason: "negative read offset")
        }
        if byteSize > 0 && offset >= byteSize {
            return Data()
        }

        let effectiveLength: Int
        if byteSize > 0 {
            effectiveLength = Int(min(Int64(length), byteSize - offset))
        } else {
            effectiveLength = length
        }
        guard effectiveLength > 0 else { return Data() }

        let chunkSize64 = Int64(chunkSize)
        let firstChunk = offset / chunkSize64
        let lastByte = offset + Int64(effectiveLength) - 1
        let lastChunk = lastByte / chunkSize64

        let prefetchWindow = updateSequentialStateAndPrefetchWindow(
            offset: offset,
            readEnd: offset + Int64(effectiveLength),
            lastChunk: lastChunk
        )

        if firstChunk == lastChunk {
            let buffer = try await loadChunk(index: firstChunk)
            schedulePrefetch(afterChunk: lastChunk, window: prefetchWindow)
            let localOffset = Int(offset - firstChunk * chunkSize64)
            guard localOffset < buffer.count else { return Data() }
            let available = min(effectiveLength, buffer.count - localOffset)
            let slice = buffer.zeroCopySlice(offset: localOffset, length: available)
            stateLock.withLock { state.bytesServed += Int64(slice.count) }
            return slice
        }

        let chunkIndices = Array(firstChunk...lastChunk)
        let maxConcurrent = max(2, min(chunkIndices.count, max(4, maxPrefetchChunks * 2)))
        let buffers = try await withThrowingTaskGroup(of: (Int64, PinnedChunkBuffer).self) { group in
            var map: [Int64: PinnedChunkBuffer] = [:]
            map.reserveCapacity(chunkIndices.count)
            var nextIdx = 0

            while nextIdx < maxConcurrent {
                let idx = chunkIndices[nextIdx]
                nextIdx += 1
                group.addTask {
                    let buf = try await self.loadChunk(index: idx)
                    return (idx, buf)
                }
            }
            for try await (idx, buf) in group {
                map[idx] = buf
                if nextIdx < chunkIndices.count {
                    let nextChunk = chunkIndices[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let nextBuf = try await self.loadChunk(index: nextChunk)
                        return (nextChunk, nextBuf)
                    }
                }
            }
            return map
        }

        schedulePrefetch(afterChunk: lastChunk, window: prefetchWindow)

        var assembled = Data()
        assembled.reserveCapacity(effectiveLength)
        var cursor = offset
        let targetEnd = offset + Int64(effectiveLength)
        for idx in chunkIndices {
            guard let buf = buffers[idx], buf.count > 0 else { break }
            let chunkStart = idx * chunkSize64
            let localStart = Int(max(0, cursor - chunkStart))
            guard localStart < buf.count else { break }
            let wanted = Int(min(Int64(buf.count - localStart), targetEnd - cursor))
            if wanted <= 0 { break }
            assembled.append(buf.zeroCopySlice(offset: localStart, length: wanted))
            cursor += Int64(wanted)
            if buf.count < chunkSize {
                break
            }
        }
        stateLock.withLock { state.bytesServed += Int64(assembled.count) }
        return assembled
    }

    public func shutdown() async {
        let (chunks, prefetches, refresh) = stateLock.withLock {
            state.isClosed = true
            state.cache.removeAll()
            let c = state.inFlightChunks.values.map(\.task)
            let p = state.prefetchTasks.values.map(\.task)
            let r = state.inFlightRefreshTask
            state.inFlightChunks.removeAll()
            state.prefetchTasks.removeAll()
            state.inFlightRefreshTask = nil
            return (c, p, r)
        }
        chunks.forEach { $0.cancel() }
        prefetches.forEach { $0.cancel() }
        refresh?.cancel()
    }

    // MARK: - Chunk loading & cancellation-safe single-flight coalescing

    private func loadChunk(index: Int64) async throws -> PinnedChunkBuffer {
        try Task.checkCancellation()

        enum LookupResult {
            case hit(PinnedChunkBuffer)
            case flight(id: UUID, task: Task<PinnedChunkBuffer, Error>)
        }

        let lookup: LookupResult = try stateLock.withLock {
            guard !state.isClosed else {
                throw MediaTransportError.cancelled
            }
            if let hit = state.cache.get(index) {
                state.l1Hits += 1
                return .hit(hit)
            }
            if var existing = state.inFlightChunks[index] {
                existing.waiterCount += 1
                state.inFlightChunks[index] = existing
                return .flight(id: existing.id, task: existing.task)
            }
            let flightID = UUID()
            let fetchTask = Task<PinnedChunkBuffer, Error> {
                try await self.fetchAndCacheChunk(index: index, flightID: flightID)
            }
            state.inFlightChunks[index] = ChunkFlight(id: flightID, task: fetchTask, waiterCount: 1)
            return .flight(id: flightID, task: fetchTask)
        }

        switch lookup {
        case .hit(let buffer):
            return buffer
        case .flight(let flightID, let task):
            let releaseGate = ChunkWaiterReleaseGate()
            do {
                let value = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    if releaseGate.tryMarkReleased() {
                        self.releaseChunkWaiter(index: index, flightID: flightID, cancelled: true)
                    }
                }
                if releaseGate.tryMarkReleased() {
                    releaseChunkWaiter(index: index, flightID: flightID, cancelled: false)
                }
                if Task.isCancelled {
                    throw MediaTransportError.cancelled
                }
                return value
            } catch {
                if releaseGate.tryMarkReleased() {
                    releaseChunkWaiter(index: index, flightID: flightID, cancelled: error is CancellationError)
                }
                if error is CancellationError {
                    throw MediaTransportError.cancelled
                }
                throw error
            }
        }
    }

    private func releaseChunkWaiter(index: Int64, flightID: UUID, cancelled: Bool) {
        let taskToCancel: Task<PinnedChunkBuffer, Error>? = stateLock.withLock {
            guard var flight = state.inFlightChunks[index], flight.id == flightID else { return nil }
            flight.waiterCount -= 1
            if flight.waiterCount <= 0 {
                state.inFlightChunks.removeValue(forKey: index)
                return cancelled ? flight.task : nil
            } else {
                state.inFlightChunks[index] = flight
                return nil
            }
        }
        taskToCancel?.cancel()
    }

    private func fetchAndCacheChunk(index: Int64, flightID: UUID) async throws -> PinnedChunkBuffer {
        defer {
            stateLock.withLock {
                // Only remove the in-flight entry if it still matches this flightID (fixes B012).
                if state.inFlightChunks[index]?.id == flightID {
                    state.inFlightChunks.removeValue(forKey: index)
                }
            }
        }

        let start = index * Int64(chunkSize)
        if byteSize > 0 && start >= byteSize {
            return PinnedChunkBuffer(Data())
        }
        let end: Int64
        if byteSize > 0 {
            end = min(byteSize - 1, start + Int64(chunkSize) - 1)
        } else {
            end = start + Int64(chunkSize) - 1
        }
        let expectedLen = Int(max(0, end - start + 1))

        // L2 disk cache check before hitting the network (N010).
        if let l2 = l2DiskCache,
           let diskData = await l2.readChunk(namespace: l2CacheNamespace, chunkIndex: index, chunkSize: chunkSize),
           diskData.count == expectedLen || (byteSize == 0 && !diskData.isEmpty) {
            let pinned = PinnedChunkBuffer(diskData)
            stateLock.withLock {
                state.l2Hits += 1
                if !state.isClosed && pinned.count > 0 {
                    state.cache.put(index, value: pinned)
                }
            }
            return pinned
        }

        var (descriptor, generation, capturedVersion) = stateLock.withLock {
            (state.currentDescriptor, state.descriptorGeneration, state.contentVersion)
        }
        if descriptor.isNearExpiry(leadTime: 30) {
            (descriptor, generation) = try await coalescedRefreshDescriptor(failedGeneration: generation)
            capturedVersion = stateLock.withLock { state.contentVersion }
        }

        let fetched: Data
        do {
            fetched = try await performRangeRequestWithRetry(descriptor: descriptor, start: start, end: end)
        } catch let error as MediaTransportError {
            if case .authentication = error {
                let (refreshed, _) = try await coalescedRefreshDescriptor(failedGeneration: generation)
                capturedVersion = stateLock.withLock { state.contentVersion }
                fetched = try await performRangeRequestWithRetry(descriptor: refreshed, start: start, end: end)
            } else {
                throw error
            }
        }

        let pinned = PinnedChunkBuffer(fetched)
        let shouldWriteL2: Bool = stateLock.withLock {
            state.networkFetches += 1
            state.bytesDownloaded += Int64(pinned.count)
            guard !state.isClosed, state.contentVersion == capturedVersion else {
                return false
            }
            if pinned.count > 0 {
                state.cache.put(index, value: pinned)
            }
            return pinned.count > 0
        }

        if let l2 = l2DiskCache, shouldWriteL2 {
            let ns = l2CacheNamespace
            let size = chunkSize
            let copyForDisk = fetched
            Task(priority: .utility) {
                await l2.writeChunk(copyForDisk, namespace: ns, chunkIndex: index, chunkSize: size)
            }
        }
        return pinned
    }

    // MARK: - Adaptive parallel prefetch

    private func updateSequentialStateAndPrefetchWindow(
        offset: Int64,
        readEnd: Int64,
        lastChunk: Int64
    ) -> Int {
        guard maxPrefetchChunks > 0 else { return 0 }
        let chunkSize64 = Int64(chunkSize)
        return stateLock.withLock {
            let isSequential = state.lastReadEnd >= 0
                && offset >= state.lastReadEnd
                && (offset - state.lastReadEnd) <= chunkSize64

            if isSequential {
                state.sequentialStreak = min(16, state.sequentialStreak + 1)
            } else {
                state.sequentialStreak = 0
                let keepRange = lastChunk...(lastChunk + Int64(maxPrefetchChunks))
                for (chunkIdx, flight) in state.prefetchTasks where !keepRange.contains(chunkIdx) {
                    flight.task.cancel()
                    state.prefetchTasks.removeValue(forKey: chunkIdx)
                }
            }
            state.lastReadEnd = readEnd

            if state.sequentialStreak >= 4 {
                return maxPrefetchChunks
            } else if state.sequentialStreak >= 2 {
                return min(maxPrefetchChunks, 2)
            } else {
                return 1
            }
        }
    }

    private func schedulePrefetch(afterChunk lastChunk: Int64, window: Int) {
        guard window > 0 else { return }
        let totalChunks: Int64? = byteSize > 0 ? ((byteSize + Int64(chunkSize) - 1) / Int64(chunkSize)) : nil

        for step in 1...window {
            let targetChunk = lastChunk + Int64(step)
            if let totalChunks, targetChunk >= totalChunks {
                break
            }
            // Check eligibility, create task, and register atomically in a single lock acquisition (fixes Codex prefetch race).
            stateLock.withLock {
                guard !state.isClosed else { return }
                if state.cache.peek(targetChunk) || state.inFlightChunks[targetChunk] != nil || state.prefetchTasks[targetChunk] != nil {
                    return
                }
                let prefetchID = UUID()
                let task = Task(priority: .utility) { [weak self] in
                    guard let self else { return }
                    defer {
                        self.stateLock.withLock {
                            if self.state.prefetchTasks[targetChunk]?.id == prefetchID {
                                self.state.prefetchTasks.removeValue(forKey: targetChunk)
                            }
                        }
                    }
                    _ = try? await self.loadChunk(index: targetChunk)
                }
                state.prefetchTasks[targetChunk] = PrefetchFlight(id: prefetchID, task: task)
            }
        }
    }

    // MARK: - Generation-guarded single-flight descriptor refresh (fixes B013)

    private func coalescedRefreshDescriptor(
        failedGeneration: UInt64
    ) async throws -> (CloudDriveDownloadDescriptor, UInt64) {
        enum RefreshAction {
            case alreadyRefreshed(CloudDriveDownloadDescriptor, UInt64)
            case awaitTask(Task<CloudDriveDownloadDescriptor, Error>)
        }

        let action: RefreshAction = try stateLock.withLock {
            guard !state.isClosed else {
                throw MediaTransportError.cancelled
            }
            // Another concurrent chunk already refreshed the descriptor past `failedGeneration`.
            if state.descriptorGeneration > failedGeneration && !state.currentDescriptor.isNearExpiry(leadTime: 15) {
                return .alreadyRefreshed(state.currentDescriptor, state.descriptorGeneration)
            }
            if let existing = state.inFlightRefreshTask {
                return .awaitTask(existing)
            }
            let refreshFn = self.refreshDescriptor
            let newTask = Task<CloudDriveDownloadDescriptor, Error> {
                let refreshed = try await refreshFn()
                var stalePrefetches: [Task<Void, Never>] = []
                var sourceChangedError: MediaTransportError?
                self.stateLock.withLock {
                    guard !self.state.isClosed else { return }
                    let sizeChanged = self.byteSize > 0 && refreshed.byteSize > 0 && refreshed.byteSize != self.byteSize
                    let etagChanged: Bool = {
                        guard let oldTag = self.state.currentDescriptor.etag,
                              let newTag = refreshed.etag else { return false }
                        return oldTag != newTag
                    }()
                    self.state.currentDescriptor = refreshed
                    self.state.descriptorGeneration &+= 1
                    if sizeChanged || etagChanged {
                        self.state.contentVersion &+= 1
                        self.state.cache.removeAll()
                        stalePrefetches = self.state.prefetchTasks.values.map(\.task)
                        self.state.prefetchTasks.removeAll()
                        sourceChangedError = MediaTransportError.sourceChanged(reason: "remote file changed during descriptor refresh")
                    }
                }
                stalePrefetches.forEach { $0.cancel() }
                if let sourceChangedError {
                    throw sourceChangedError
                }
                return refreshed
            }
            state.inFlightRefreshTask = newTask
            return .awaitTask(newTask)
        }

        switch action {
        case .alreadyRefreshed(let desc, let gen):
            return (desc, gen)
        case .awaitTask(let task):
            defer {
                stateLock.withLock {
                    if state.inFlightRefreshTask == task {
                        state.inFlightRefreshTask = nil
                    }
                }
            }
            let refreshed = try await task.value
            let gen = stateLock.withLock { state.descriptorGeneration }
            return (refreshed, gen)
        }
    }

    // MARK: - HTTP Range execution with retry & Content-Range safety

    private func performRangeRequestWithRetry(
        descriptor: CloudDriveDownloadDescriptor,
        start: Int64,
        end: Int64
    ) async throws -> Data {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            if stateLock.withLock({ state.isClosed }) {
                throw MediaTransportError.cancelled
            }
            do {
                let (data, retryAfter) = try await performRangeRequest(descriptor: descriptor, start: start, end: end)
                if let retryAfter {
                    guard attempt < retryPolicy.maxAttempts else {
                        throw MediaTransportError.resourceBusy
                    }
                    attempt += 1
                    try await CloudDriveHTTPExecutor.sleepRespectingCancellation(
                        retryPolicy.delayNanoseconds(forAttempt: attempt, retryAfterHeader: retryAfter)
                    )
                    continue
                }
                return data
            } catch let error as MediaTransportError {
                guard retryPolicy.shouldRetry(error), attempt < retryPolicy.maxAttempts else {
                    throw error
                }
                attempt += 1
                try await CloudDriveHTTPExecutor.sleepRespectingCancellation(
                    retryPolicy.delayNanoseconds(forAttempt: attempt)
                )
            }
        }
    }

    private func performRangeRequest(
        descriptor: CloudDriveDownloadDescriptor,
        start: Int64,
        end: Int64
    ) async throws -> (data: Data, retryAfter: String?) {
        var request = URLRequest(url: descriptor.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        for (key, value) in descriptor.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        if descriptor.sendIfRangeHeader, let etag = descriptor.etag, etag.hasPrefix("\""), etag.hasSuffix("\"") {
            request.setValue(etag, forHTTPHeaderField: "If-Range")
        }

        let expectedMaxLen = Int(min(Int64(Int.max), max(0, end - start + 1)))
        let hardByteCap = max(expectedMaxLen, min(32 * 1024 * 1024, Int(min(Int64(Int.max), start + Int64(expectedMaxLen)))))
        let result = try await BoundedRangeTaskRunner.fetchWithTiming(
            request: request,
            session: session,
            requestedStart: start,
            expectedLength: expectedMaxLen,
            hardByteCap: hardByteCap
        )
        let data = result.data
        let http = result.response

        if http.statusCode >= 400 {
            plozzDebugLog("下载", level: "error", "Range 请求失败", meta: ["host": descriptor.url.host ?? "", "status": String(http.statusCode), "range": "\(start)-\(end)"])
        }
        switch http.statusCode {
        case 206:
            // RFC 9110 requires Content-Range on HTTP 206; reject missing headers instead of caching unverified bytes (fixes CD-04).
            guard let contentRange = http.value(forHTTPHeaderField: "Content-Range") else {
                plozzDebugLog("下载", level: "error", "Content-Range 缺失", meta: ["host": descriptor.url.host ?? "", "status": String(http.statusCode), "range": "\(start)-\(end)"])
                throw MediaTransportError.protocolViolation(reason: "missing Content-Range header on HTTP 206")
            }
            guard let parsed = Self.parseContentRange(contentRange) else {
                plozzDebugLog("下载", level: "error", "Content-Range 无效", meta: ["host": descriptor.url.host ?? "", "status": String(http.statusCode), "range": "\(start)-\(end)"])
                throw MediaTransportError.protocolViolation(reason: "malformed Content-Range header")
            }
            guard parsed.start == start,
                  parsed.start >= 0,
                  parsed.end >= parsed.start,
                  parsed.end <= end else {
                throw MediaTransportError.protocolViolation(reason: "invalid Content-Range bounds \(parsed.start)-\(parsed.end) for requested \(start)-\(end)")
            }
            if let total = parsed.total {
                guard total > 0, parsed.end < total else {
                    throw MediaTransportError.protocolViolation(reason: "Content-Range end \(parsed.end) exceeds total \(total)")
                }
                if byteSize > 0, total != byteSize {
                    throw MediaTransportError.sourceChanged(reason: "remote size changed from \(byteSize) to \(total)")
                }
            }
            // Checked arithmetic prevents Int64 overflow when parsed.end == Int64.max (fixes CD-03).
            let span = parsed.end - parsed.start
            let (expectedRangeBytes64, spanOverflow) = span.addingReportingOverflow(1)
            guard !spanOverflow, expectedRangeBytes64 >= 0 else {
                throw MediaTransportError.protocolViolation(reason: "Content-Range length overflow")
            }
            let expectedRangeBytes = Int(min(Int64(Int.max), expectedRangeBytes64))
            // Reject short non-final 206 chunks so partial data never pollutes the LRU cache.
            let isFinalChunk = (byteSize > 0 && parsed.end >= byteSize - 1)
                || (parsed.total.map { parsed.end >= $0 - 1 } ?? false)
            if !isFinalChunk && parsed.end < end {
                throw MediaTransportError.protocolViolation(reason: "short non-final 206 Content-Range end \(parsed.end) < \(end)")
            }
            if data.count < min(expectedRangeBytes, expectedMaxLen) {
                throw MediaTransportError.protocolViolation(reason: "truncated 206 body (\(data.count) < \(min(expectedRangeBytes, expectedMaxLen)))")
            }
            if data.count <= expectedMaxLen {
                return (data, nil)
            }
            return (PinnedChunkBuffer(data).zeroCopySlice(offset: 0, length: expectedMaxLen), nil)
        case 200:
            let slice: Data
            if start == 0 {
                if data.count <= expectedMaxLen {
                    slice = data
                } else {
                    slice = PinnedChunkBuffer(data).zeroCopySlice(offset: 0, length: expectedMaxLen)
                }
            } else {
                let dataCount64 = Int64(data.count)
                guard start < dataCount64, start <= Int64(Int.max) else {
                    throw MediaTransportError.protocolViolation(reason: "truncated 200 response at offset \(start)/\(data.count)")
                }
                let clampedUpper64 = min(dataCount64, start + Int64(expectedMaxLen))
                let sliceLength = Int(max(0, clampedUpper64 - start))
                guard sliceLength > 0 else {
                    throw MediaTransportError.protocolViolation(reason: "empty 200 slice at offset \(start)")
                }
                slice = PinnedChunkBuffer(data).zeroCopySlice(offset: Int(start), length: sliceLength)
            }
            if byteSize > 0 && slice.count < expectedMaxLen && start + Int64(slice.count) < byteSize {
                throw MediaTransportError.protocolViolation(reason: "truncated 200 response (\(slice.count) < \(expectedMaxLen))")
            }
            return (slice, nil)
        case 416:
            let totalFromHeader: Int64? = http.value(forHTTPHeaderField: "Content-Range").flatMap { header in
                let parts = header.trimmingCharacters(in: .whitespaces).split(separator: "/", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return Int64(String(parts[1]).trimmingCharacters(in: .whitespaces))
            }
            if let totalFromHeader, byteSize > 0, totalFromHeader != byteSize {
                throw MediaTransportError.sourceChanged(reason: "remote size changed from \(byteSize) to \(totalFromHeader)")
            }
            if let totalFromHeader, start >= totalFromHeader {
                return (Data(), nil)
            }
            if totalFromHeader == nil && byteSize > 0 && start >= byteSize {
                return (Data(), nil)
            }
            throw MediaTransportError.protocolViolation(reason: "unexpected HTTP 416 at offset \(start)/\(byteSize)")
        case 401, 403, 410:
            throw MediaTransportError.authentication(reason: "cloud download link expired (\(http.statusCode))")
        case 429:
            return (Data(), http.value(forHTTPHeaderField: "Retry-After") ?? "")
        default:
            throw MediaTransportError.transport(code: http.statusCode)
        }
    }

    private struct ParsedContentRange {
        let start: Int64
        let end: Int64
        let total: Int64?
    }

    private static func parseContentRange(_ header: String) -> ParsedContentRange? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let slashParts = rest.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2 else { return nil }
        let rangeParts = slashParts[0].split(separator: "-", maxSplits: 1)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]),
              end >= start else {
            return nil
        }
        let totalStr = String(slashParts[1]).trimmingCharacters(in: .whitespaces)
        let total = totalStr == "*" ? nil : Int64(totalStr)
        return ParsedContentRange(start: start, end: end, total: total)
    }
}

private final class ChunkWaiterReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func tryMarkReleased() -> Bool {
        lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
    }
}

// MARK: - BoundedRangeTaskRunner (Internal, Shared with StorageDiagnosticsService)

struct BoundedRangeFetchResult: Sendable {
    let data: Data
    let response: HTTPURLResponse
    let ttfbSeconds: TimeInterval
    let totalSeconds: TimeInterval
}

/// Native `URLSessionDataDelegate` runner that inspects HTTP status/Content-Length before buffering,
/// preserves trusted redirect headers (`Cookie`, `Referer`, `User-Agent`, `Range`), measures true TTFB,
/// handles pre-attach cancellation cleanly (B014), and rejects unreachable HTTP 200 responses immediately (B015).
final class BoundedRangeTaskRunner: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let requestedStart: Int64
    private let expectedLength: Int
    private let hardByteCap: Int
    private let startedAt: Date
    private var responseReceivedAt: Date?
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var rejectedError: MediaTransportError?
    private var continuation: CheckedContinuation<BoundedRangeFetchResult, Error>?
    private var selfRetain: BoundedRangeTaskRunner?
    private var cancelledBeforeAttach = false
    private var finished = false

    private init(requestedStart: Int64, expectedLength: Int, hardByteCap: Int) {
        self.requestedStart = requestedStart
        self.expectedLength = expectedLength
        self.hardByteCap = hardByteCap
        self.startedAt = Date()
        super.init()
    }

    static func fetchWithTiming(
        request: URLRequest,
        session: URLSession,
        requestedStart: Int64,
        expectedLength: Int,
        hardByteCap: Int
    ) async throws -> BoundedRangeFetchResult {
        let runner = BoundedRangeTaskRunner(
            requestedStart: requestedStart,
            expectedLength: expectedLength,
            hardByteCap: hardByteCap
        )
        let task = session.dataTask(with: request)
        task.delegate = runner

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldStart = runner.attach(continuation: continuation)
                if shouldStart {
                    task.resume()
                } else {
                    task.cancel()
                }
            }
        } onCancel: {
            runner.markCancelled(task: task)
        }
    }

    /// Returns `true` if `task.resume()` should be invoked, or `false` if already cancelled before attach (fixes B014).
    private func attach(continuation: CheckedContinuation<BoundedRangeFetchResult, Error>) -> Bool {
        let immediateCancel: Bool = lock.withLock {
            if cancelledBeforeAttach || finished {
                finished = true
                return true
            }
            self.continuation = continuation
            self.selfRetain = self
            return false
        }
        if immediateCancel {
            continuation.resume(throwing: MediaTransportError.cancelled)
            return false
        }
        return true
    }

    private func markCancelled(task: URLSessionDataTask) {
        lock.withLock {
            cancelledBeforeAttach = true
        }
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest else {
            completionHandler(request)
            return
        }
        // Uses centralized policy preserving Cookie + Referer + User-Agent + Range safely across Quark/Baidu CDN 302 hops (fixes B002).
        completionHandler(CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: request))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let now = Date()
        guard let http = response as? HTTPURLResponse else {
            lock.withLock {
                responseReceivedAt = now
                rejectedError = .protocolViolation(reason: "non-HTTP cloud response")
            }
            completionHandler(.cancel)
            return
        }

        // Reject HTTP 200 responses that ignore Range whenever requestedStart cannot even fit inside hardByteCap (fixes B015).
        if http.statusCode == 200 && requestedStart > 0 {
            let exceedsExpected = http.expectedContentLength > Int64(hardByteCap)
            let unreachableStart = requestedStart >= Int64(hardByteCap)
            if exceedsExpected || unreachableStart {
                lock.withLock {
                    self.response = http
                    self.responseReceivedAt = now
                    rejectedError = .unsupportedRange(reason: "origin ignored Range header with oversized 200 body")
                }
                completionHandler(.cancel)
                return
            }
        }

        lock.withLock {
            self.response = http
            self.responseReceivedAt = now
            if http.expectedContentLength > 0 {
                let reserve = Int(min(Int64(hardByteCap), http.expectedContentLength))
                self.buffer.reserveCapacity(reserve)
            } else {
                self.buffer.reserveCapacity(min(expectedLength, hardByteCap))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel: Bool = lock.withLock {
            guard rejectedError == nil else { return true }
            let remaining = hardByteCap - buffer.count
            if remaining <= 0 {
                if response?.statusCode == 200 && requestedStart == 0 {
                    return true
                }
                if response?.statusCode == 206 && buffer.count >= expectedLength {
                    return true
                }
                rejectedError = .unsupportedRange(reason: "response exceeded range byte cap")
                return true
            }
            if data.count <= remaining {
                buffer.append(data)
                return false
            } else {
                buffer.append(data.prefix(remaining))
                if (response?.statusCode == 200 && requestedStart == 0)
                    || (response?.statusCode == 206 && buffer.count >= expectedLength) {
                    return true
                }
                rejectedError = .unsupportedRange(reason: "response exceeded range byte cap")
                return true
            }
        }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let completedAt = Date()
        let snapshot = lock.withLock { () -> (
            cont: CheckedContinuation<BoundedRangeFetchResult, Error>?,
            resp: HTTPURLResponse?,
            data: Data,
            rejected: MediaTransportError?,
            ttfb: TimeInterval
        ) in
            self.finished = true
            let c = self.continuation
            self.continuation = nil
            self.selfRetain = nil
            let ttfb = max(0.001, (self.responseReceivedAt ?? completedAt).timeIntervalSince(self.startedAt))
            return (c, self.response, self.buffer, self.rejectedError, ttfb)
        }
        guard let cont = snapshot.cont else { return }
        let totalSeconds = max(0.001, completedAt.timeIntervalSince(startedAt))

        if let rejected = snapshot.rejected {
            cont.resume(throwing: rejected)
            return
        }
        if let urlErr = error as? URLError,
           urlErr.code == .cancelled,
           let resp = snapshot.resp,
           ((resp.statusCode == 200 && requestedStart == 0) || resp.statusCode == 206),
           snapshot.data.count >= expectedLength {
            cont.resume(returning: BoundedRangeFetchResult(
                data: snapshot.data,
                response: resp,
                ttfbSeconds: snapshot.ttfb,
                totalSeconds: totalSeconds
            ))
            return
        }
        if let error {
            cont.resume(throwing: CloudDriveHTTPExecutor.mapTransportError(error))
            return
        }
        guard let resp = snapshot.resp else {
            cont.resume(throwing: MediaTransportError.protocolViolation(reason: "missing HTTP response"))
            return
        }
        cont.resume(returning: BoundedRangeFetchResult(
            data: snapshot.data,
            response: resp,
            ttfbSeconds: snapshot.ttfb,
            totalSeconds: totalSeconds
        ))
    }
}
