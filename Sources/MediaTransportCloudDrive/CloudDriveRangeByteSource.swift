import Foundation
import MediaTransportCore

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

        // Detach node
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

        // Attach at head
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

/// High-performance HTTP Range random-access byte source backed by a refreshable cloud download link.
///
/// Architecture:
/// - **O(1) LRU Chunk Cache**: fixed-size aligned chunks indexed via dictionary + doubly-linked list
///   eliminating thrashing during MKV/MP4 header + Cues + cluster seeks.
/// - **Zero-Copy Slice Returns**: `PinnedChunkBuffer` returns `Data(bytesNoCopy:)` slices with `startIndex == 0`
///   for single-chunk reads without allocating or copying chunk bytes.
/// - **Single-Flight Coalesced Fetching**: concurrent demand reads and background prefetches targeting
///   the same chunk share a single HTTP Range request.
/// - **Adaptive Parallel Prefetch Window**: scales lookahead from 1 up to `maxPrefetchChunks` (default 4)
///   during sustained sequential reads, resetting immediately to 1 on random seeks.
/// - **Single-Flight Link Auto-Refresh**: coalesces concurrent 401/403/410 or near-expiry `dlink` refreshes.
public final class CloudDriveRangeByteSource: MediaTransportByteSource, @unchecked Sendable {
    public let byteSize: Int64
    public var preferredReadSize: Int { chunkSize }
    public var supportsPersistentByteReuse: Bool { false }

    private struct State {
        var currentDescriptor: CloudDriveDownloadDescriptor
        var cache: O1ChunkLRUCache
        var inFlightChunks: [Int64: Task<PinnedChunkBuffer, Error>] = [:]
        var prefetchTasks: [Int64: Task<Void, Never>] = [:]
        var inFlightRefreshTask: Task<CloudDriveDownloadDescriptor, Error>?
        var lastReadEnd: Int64 = -1
        var sequentialStreak: Int = 0
        var isClosed: Bool = false
    }

    private let session: URLSession
    private let refreshDescriptor: @Sendable () async throws -> CloudDriveDownloadDescriptor
    private let retryPolicy: CloudDriveRetryPolicy
    private let chunkSize: Int
    private let maxPrefetchChunks: Int
    private let stateLock = NSLock()
    private var state: State

    public init(
        initialDescriptor: CloudDriveDownloadDescriptor,
        session: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        chunkSize: Int = 2 * 1024 * 1024,
        maxCachedChunks: Int = 16,
        maxPrefetchChunks: Int = 4,
        retryPolicy: CloudDriveRetryPolicy = .default,
        refreshDescriptor: @escaping @Sendable () async throws -> CloudDriveDownloadDescriptor
    ) {
        let clampedChunk = max(64 * 1024, min(8 * 1024 * 1024, chunkSize))
        let clampedCache = max(2, maxCachedChunks)
        self.byteSize = max(0, initialDescriptor.byteSize)
        self.chunkSize = clampedChunk
        self.maxPrefetchChunks = max(0, min(clampedCache / 2, maxPrefetchChunks))
        self.session = session
        self.retryPolicy = retryPolicy
        self.refreshDescriptor = refreshDescriptor
        self.state = State(
            currentDescriptor: initialDescriptor,
            cache: O1ChunkLRUCache(capacity: clampedCache)
        )
    }

    deinit {
        let (chunks, prefetches, refresh) = stateLock.withLock {
            let c = Array(state.inFlightChunks.values)
            let p = Array(state.prefetchTasks.values)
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

        // Update sequential-read detector & compute adaptive prefetch window.
        let prefetchWindow = updateSequentialStateAndPrefetchWindow(
            offset: offset,
            readEnd: offset + Int64(effectiveLength),
            lastChunk: lastChunk
        )

        // Single-chunk fast path: zero-copy slice directly from O(1) LRU cache or coalesced fetch.
        if firstChunk == lastChunk {
            let buffer = try await loadChunk(index: firstChunk)
            schedulePrefetch(afterChunk: lastChunk, window: prefetchWindow)
            let localOffset = Int(offset - firstChunk * chunkSize64)
            guard localOffset < buffer.count else { return Data() }
            let available = min(effectiveLength, buffer.count - localOffset)
            return buffer.zeroCopySlice(offset: localOffset, length: available)
        }

        // Multi-chunk read: fetch required chunks concurrently via single-flight coalescing.
        let chunkIndices = Array(firstChunk...lastChunk)
        let buffers = try await withThrowingTaskGroup(of: (Int64, PinnedChunkBuffer).self) { group in
            for idx in chunkIndices {
                group.addTask {
                    let buf = try await self.loadChunk(index: idx)
                    return (idx, buf)
                }
            }
            var map: [Int64: PinnedChunkBuffer] = [:]
            map.reserveCapacity(chunkIndices.count)
            for try await (idx, buf) in group {
                map[idx] = buf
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
                break // Reached short/EOF chunk
            }
        }
        return assembled
    }

    public func shutdown() async {
        let (chunks, prefetches, refresh) = stateLock.withLock {
            state.isClosed = true
            state.cache.removeAll()
            let c = Array(state.inFlightChunks.values)
            let p = Array(state.prefetchTasks.values)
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

    // MARK: - Chunk loading & single-flight coalescing

    private func loadChunk(index: Int64) async throws -> PinnedChunkBuffer {
        try Task.checkCancellation()
        let taskOrHit: Result<PinnedChunkBuffer, Task<PinnedChunkBuffer, Error>> = try stateLock.withLock {
            guard !state.isClosed else {
                throw MediaTransportError.cancelled
            }
            if let hit = state.cache.get(index) {
                return .success(hit)
            }
            if let existing = state.inFlightChunks[index] {
                return .failure(existing)
            }
            let fetchTask = Task<PinnedChunkBuffer, Error> {
                try await self.fetchAndCacheChunk(index: index)
            }
            state.inFlightChunks[index] = fetchTask
            return .failure(fetchTask)
        }

        switch taskOrHit {
        case .success(let buffer):
            return buffer
        case .failure(let task):
            do {
                return try await task.value
            } catch is CancellationError {
                throw MediaTransportError.cancelled
            }
        }
    }

    private func fetchAndCacheChunk(index: Int64) async throws -> PinnedChunkBuffer {
        defer {
            stateLock.withLock {
                state.inFlightChunks.removeValue(forKey: index)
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

        var descriptor = stateLock.withLock { state.currentDescriptor }
        if descriptor.isNearExpiry(leadTime: 30) {
            descriptor = try await coalescedRefreshDescriptor()
        }

        let fetched: Data
        do {
            fetched = try await performRangeRequestWithRetry(descriptor: descriptor, start: start, end: end)
        } catch let error as MediaTransportError {
            if case .authentication = error {
                let refreshed = try await coalescedRefreshDescriptor()
                fetched = try await performRangeRequestWithRetry(descriptor: refreshed, start: start, end: end)
            } else {
                throw error
            }
        }

        let pinned = PinnedChunkBuffer(fetched)
        stateLock.withLock {
            if !state.isClosed && pinned.count > 0 {
                state.cache.put(index, value: pinned)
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
                // Random seek detected: reset streak and cancel stale prefetch tasks outside new neighborhood.
                state.sequentialStreak = 0
                let keepRange = lastChunk...(lastChunk + Int64(maxPrefetchChunks))
                for (chunkIdx, task) in state.prefetchTasks where !keepRange.contains(chunkIdx) {
                    task.cancel()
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
            let shouldSpawn: Bool = stateLock.withLock {
                guard !state.isClosed else { return false }
                if state.cache.peek(targetChunk) || state.inFlightChunks[targetChunk] != nil || state.prefetchTasks[targetChunk] != nil {
                    return false
                }
                return true
            }
            guard shouldSpawn else { continue }

            let task = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                defer {
                    self.stateLock.withLock {
                        self.state.prefetchTasks.removeValue(forKey: targetChunk)
                    }
                }
                _ = try? await self.loadChunk(index: targetChunk)
            }
            stateLock.withLock {
                if !state.isClosed {
                    state.prefetchTasks[targetChunk] = task
                } else {
                    task.cancel()
                }
            }
        }
    }

    // MARK: - Single-flight descriptor refresh

    private func coalescedRefreshDescriptor() async throws -> CloudDriveDownloadDescriptor {
        let task: Task<CloudDriveDownloadDescriptor, Error> = try stateLock.withLock {
            guard !state.isClosed else {
                throw MediaTransportError.cancelled
            }
            if let existing = state.inFlightRefreshTask {
                return existing
            }
            let refreshFn = self.refreshDescriptor
            let newTask = Task<CloudDriveDownloadDescriptor, Error> {
                let refreshed = try await refreshFn()
                self.stateLock.withLock {
                    if !self.state.isClosed {
                        self.state.currentDescriptor = refreshed
                    }
                }
                return refreshed
            }
            state.inFlightRefreshTask = newTask
            return newTask
        }

        defer {
            stateLock.withLock {
                if state.inFlightRefreshTask == task {
                    state.inFlightRefreshTask = nil
                }
            }
        }
        return try await task.value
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

        let expectedMaxLen = Int(min(Int64(Int.max), max(0, end - start + 1)))
        // Bound total buffered bytes before response completion to prevent OOM when an origin ignores Range and sends HTTP 200 for a huge movie.
        let hardByteCap = max(expectedMaxLen, min(32 * 1024 * 1024, Int(min(Int64(Int.max), start + Int64(expectedMaxLen)))))
        let (data, http) = try await BoundedRangeTaskRunner.fetch(
            request: request,
            session: session,
            requestedStart: start,
            expectedLength: expectedMaxLen,
            hardByteCap: hardByteCap
        )

        switch http.statusCode {
        case 206:
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let parsed = Self.parseContentRange(contentRange) {
                guard parsed.start == start else {
                    throw MediaTransportError.protocolViolation(reason: "mismatched Content-Range start \(parsed.start) != \(start)")
                }
                if let total = parsed.total, byteSize > 0, total != byteSize {
                    throw MediaTransportError.sourceChanged(reason: "remote size changed from \(byteSize) to \(total)")
                }
                let expectedRangeBytes = Int(min(Int64(Int.max), max(0, parsed.end - parsed.start + 1)))
                if data.count < expectedRangeBytes {
                    throw MediaTransportError.protocolViolation(reason: "truncated 206 body (\(data.count) < \(expectedRangeBytes))")
                }
            }
            if data.count <= expectedMaxLen {
                return (data, nil)
            }
            return (PinnedChunkBuffer(data).zeroCopySlice(offset: 0, length: expectedMaxLen), nil)
        case 200:
            if start == 0 {
                if data.count <= expectedMaxLen {
                    return (data, nil)
                }
                return (PinnedChunkBuffer(data).zeroCopySlice(offset: 0, length: expectedMaxLen), nil)
            }
            let dataCount64 = Int64(data.count)
            guard start < dataCount64 else { return (Data(), nil) }
            let clampedUpper64 = min(dataCount64, start + Int64(expectedMaxLen))
            let sliceLength = Int(max(0, clampedUpper64 - start))
            guard sliceLength > 0, start <= Int64(Int.max) else { return (Data(), nil) }
            return (PinnedChunkBuffer(data).zeroCopySlice(offset: Int(start), length: sliceLength), nil)
        case 416:
            return (Data(), nil)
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
        // Expected format: "bytes <start>-<end>/<total>" or "bytes <start>-<end>/*"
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

/// Native `URLSessionDataDelegate` runner that inspects HTTP status/Content-Length before buffering
/// and aborts oversized HTTP 200 responses immediately so an origin ignoring `Range` can never cause OOM.
private final class BoundedRangeTaskRunner: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let requestedStart: Int64
    private let expectedLength: Int
    private let hardByteCap: Int
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var rejectedError: MediaTransportError?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var selfRetain: BoundedRangeTaskRunner?

    private init(requestedStart: Int64, expectedLength: Int, hardByteCap: Int) {
        self.requestedStart = requestedStart
        self.expectedLength = expectedLength
        self.hardByteCap = hardByteCap
        super.init()
    }

    static func fetch(
        request: URLRequest,
        session: URLSession,
        requestedStart: Int64,
        expectedLength: Int,
        hardByteCap: Int
    ) async throws -> (Data, HTTPURLResponse) {
        let runner = BoundedRangeTaskRunner(
            requestedStart: requestedStart,
            expectedLength: expectedLength,
            hardByteCap: hardByteCap
        )
        let task = session.dataTask(with: request)
        task.delegate = runner

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                runner.attach(continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func attach(continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        lock.withLock {
            self.continuation = continuation
            self.selfRetain = self
        }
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
        var mutated = request
        for header in ["User-Agent", "Referer", "Range", "Accept", "Accept-Encoding"] {
            if let value = original.value(forHTTPHeaderField: header), !value.isEmpty {
                if mutated.value(forHTTPHeaderField: header) == nil || header == "User-Agent" || header == "Referer" {
                    mutated.setValue(value, forHTTPHeaderField: header)
                }
            }
        }
        if let origHost = original.url?.host?.lowercased(),
           let newHost = mutated.url?.host?.lowercased(),
           origHost == newHost,
           let auth = original.value(forHTTPHeaderField: "Authorization"),
           mutated.value(forHTTPHeaderField: "Authorization") == nil {
            mutated.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        completionHandler(mutated)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock {
                rejectedError = .protocolViolation(reason: "non-HTTP cloud response")
            }
            completionHandler(.cancel)
            return
        }

        // Reject unbounded HTTP 200 responses before downloading a multi-gigabyte file into RAM.
        if http.statusCode == 200 && requestedStart > 0 && http.expectedContentLength > Int64(hardByteCap) {
            lock.withLock {
                self.response = http
                rejectedError = .unsupportedRange(reason: "origin ignored Range header with oversized 200 body")
            }
            completionHandler(.cancel)
            return
        }

        lock.withLock {
            self.response = http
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
                    // Already collected the requested prefix starting at 0; stop downloading the rest of the file!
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
                if response?.statusCode == 200 && requestedStart == 0 {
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
        let (cont, resp, data, rejected) = lock.withLock { () -> (CheckedContinuation<(Data, HTTPURLResponse), Error>?, HTTPURLResponse?, Data, MediaTransportError?) in
            let c = self.continuation
            self.continuation = nil
            self.selfRetain = nil
            return (c, self.response, self.buffer, self.rejectedError)
        }
        guard let cont else { return }

        if let rejected {
            cont.resume(throwing: rejected)
            return
        }
        // Intentional early cancel after collecting requested prefix of a 200 response at offset 0.
        if let urlErr = error as? URLError,
           urlErr.code == .cancelled,
           let resp,
           resp.statusCode == 200,
           requestedStart == 0,
           data.count >= expectedLength {
            cont.resume(returning: (data, resp))
            return
        }
        if let error {
            cont.resume(throwing: CloudDriveHTTPExecutor.mapTransportError(error))
            return
        }
        guard let resp else {
            cont.resume(throwing: MediaTransportError.protocolViolation(reason: "missing HTTP response"))
            return
        }
        cont.resume(returning: (data, resp))
    }
}
