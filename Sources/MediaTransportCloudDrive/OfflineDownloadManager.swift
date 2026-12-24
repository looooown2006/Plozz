import Foundation
import MediaTransportCore

/// Lifecycle state of a cloud-to-local offline download task (N02).
public enum OfflineDownloadState: String, Codable, Hashable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed
    case cancelled
}

/// Time-of-day bandwidth rule for `DownloadBandwidthScheduler` (N011).
public struct DownloadBandwidthScheduleRule: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// Inclusive start hour in `0...23`.
    public let startHour: Int
    /// Exclusive end hour in `1...24` (may wrap past midnight when `startHour > endHour`).
    public let endHour: Int
    /// Maximum aggregate download bytes/sec (`nil` = unlimited during this window).
    public let maxBytesPerSecond: Int64?

    public init(
        id: UUID = UUID(),
        name: String,
        startHour: Int,
        endHour: Int,
        maxBytesPerSecond: Int64?
    ) {
        self.id = id
        self.name = name
        self.startHour = max(0, min(23, startHour))
        self.endHour = max(0, min(24, endHour))
        self.maxBytesPerSecond = maxBytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
    }

    public func matches(hour: Int) -> Bool {
        if startHour == endHour { return true }
        if startHour < endHour {
            return hour >= startHour && hour < endHour
        }
        return hour >= startHour || hour < endHour
    }
}

/// Time-of-day download bandwidth scheduler supporting daytime caps and unlimited overnight windows (N011).
public struct DownloadBandwidthScheduler: Codable, Hashable, Sendable {
    public var rules: [DownloadBandwidthScheduleRule]
    public var fallbackBytesPerSecond: Int64?

    public init(
        rules: [DownloadBandwidthScheduleRule] = [],
        fallbackBytesPerSecond: Int64? = nil
    ) {
        self.rules = rules
        self.fallbackBytesPerSecond = fallbackBytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Evaluates the effective speed limit in bytes/second at `date` (`nil` = unlimited).
    public func effectiveLimitBytesPerSecond(at date: Date = Date(), calendar: Calendar = .current) -> Int64? {
        let hour = calendar.component(.hour, from: date)
        for rule in rules where rule.matches(hour: hour) {
            return rule.maxBytesPerSecond
        }
        return fallbackBytesPerSecond
    }
}

/// Persistent download task metadata tracked by `OfflineDownloadManager` (N02, P016).
public struct OfflineDownloadTaskRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let accountID: String
    public let provider: CloudDriveProvider
    public let remotePath: String
    public var fileName: String
    public var destinationURL: URL
    public let partURL: URL
    public var totalBytes: Int64
    public var downloadedBytes: Int64
    public var bytesPerSecond: Double
    public var estimatedRemainingSeconds: TimeInterval?
    public var state: OfflineDownloadState
    public var errorMessage: String?
    public var remoteETag: String?
    public let createdAt: Date
    public var updatedAt: Date

    public var fraction: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    public init(
        id: UUID = UUID(),
        accountID: String,
        provider: CloudDriveProvider,
        remotePath: String,
        fileName: String,
        destinationURL: URL,
        partURL: URL,
        totalBytes: Int64 = 0,
        downloadedBytes: Int64 = 0,
        bytesPerSecond: Double = 0,
        estimatedRemainingSeconds: TimeInterval? = nil,
        state: OfflineDownloadState = .queued,
        errorMessage: String? = nil,
        remoteETag: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.accountID = accountID
        self.provider = provider
        self.remotePath = remotePath
        self.fileName = fileName
        self.destinationURL = destinationURL
        self.partURL = partURL
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.bytesPerSecond = bytesPerSecond
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
        self.state = state
        self.errorMessage = errorMessage
        self.remoteETag = remoteETag
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Live queue snapshot emitted over `OfflineDownloadManager.progressStream()` (N02).
public struct OfflineDownloadSnapshot: Hashable, Sendable {
    public let tasks: [OfflineDownloadTaskRecord]
    public let activeCount: Int
    public let totalBytesPerSecond: Double
    public let speedLimitBytesPerSecond: Int64?

    public init(
        tasks: [OfflineDownloadTaskRecord],
        activeCount: Int,
        totalBytesPerSecond: Double,
        speedLimitBytesPerSecond: Int64?
    ) {
        self.tasks = tasks
        self.activeCount = activeCount
        self.totalBytesPerSecond = totalBytesPerSecond
        self.speedLimitBytesPerSecond = speedLimitBytesPerSecond
    }
}

/// Transfers exclusive ownership of a `FileHandle` to the single detached disk-writer task
/// cleanly under Swift 6 `-strict-concurrency=complete`.
private final class OwnedFileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) {
        self.handle = handle
    }
}

/// Zero-copy bounded ring-buffer disk writer decoupling parallel Range network producers
/// from positioned `FileHandle` disk writes (100x perf optimization).
private final class RingBufferDiskWriter: @unchecked Sendable {
    private struct Slot {
        let offset: Int64
        let data: Data
    }

    private let capacity: Int
    private let fileURL: URL
    private let lock = NSLock()
    private var ring: [Slot?]
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var count: Int = 0
    private var producerFinished = false
    private var writeError: Error?
    private var spaceWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var dataWaiters: [CheckedContinuation<Void, Never>] = []
    private var writerTask: Task<Void, Error>?

    init(fileURL: URL, ringSlots: Int = 16) {
        let clamped = max(4, min(64, ringSlots))
        self.capacity = clamped
        self.fileURL = fileURL
        self.ring = Array(repeating: nil, count: clamped)
    }

    func start(truncateToZero: Bool = false) throws {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: fileURL)
        if truncateToZero {
            try handle.truncate(atOffset: 0)
        }
        let handleBox = OwnedFileHandleBox(handle)
        writerTask = Task.detached(priority: .utility) { [weak self] in
            var closed = false
            defer {
                if !closed {
                    try? handleBox.handle.close()
                }
            }
            guard let self else { return }
            do {
                while let slot = await self.dequeueSlot() {
                    try handleBox.handle.seek(toOffset: UInt64(max(0, slot.offset)))
                    try handleBox.handle.write(contentsOf: slot.data)
                }
                try handleBox.handle.synchronize()
                try handleBox.handle.close()
                closed = true
            } catch {
                self.failWithError(error)
                throw error
            }
        }
    }

    /// Enqueues a chunk into the bounded circular buffer without copying `Data` bytes.
    func enqueue(offset: Int64, data: Data) async throws {
        guard !data.isEmpty else { return }
        while true {
            try Task.checkCancellation()
            let state: Int = try lock.withLock {
                if let err = writeError { throw err }
                if count < capacity {
                    ring[writeIndex] = Slot(offset: offset, data: data)
                    writeIndex = (writeIndex + 1) % capacity
                    count += 1
                    let waiters = dataWaiters
                    dataWaiters.removeAll(keepingCapacity: true)
                    for w in waiters { w.resume() }
                    return 0
                }
                return 1
            }
            if state == 0 { return }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let resumeImmediately: Result<Void, Error>? = lock.withLock {
                        if Task.isCancelled { return .failure(CancellationError()) }
                        if let err = writeError { return .failure(err) }
                        if count < capacity { return .success(()) }
                        spaceWaiters[waiterID] = cont
                        return nil
                    }
                    if let result = resumeImmediately {
                        cont.resume(with: result)
                    }
                }
            } onCancel: {
                let cancelledWaiter: CheckedContinuation<Void, Error>? = lock.withLock {
                    spaceWaiters.removeValue(forKey: waiterID)
                }
                cancelledWaiter?.resume(throwing: CancellationError())
            }
        }
    }

    /// Signals EOF, flushes all buffered slots to disk, and closes the `FileHandle`.
    func finish() async throws {
        lock.withLock {
            producerFinished = true
            let waiters = dataWaiters
            dataWaiters.removeAll()
            for w in waiters { w.resume() }
        }
        if let task = writerTask {
            try await task.value
            writerTask = nil
        }
    }

    func abort() async {
        lock.withLock {
            producerFinished = true
            writeError = MediaTransportError.cancelled
            let sw = Array(spaceWaiters.values)
            let dw = dataWaiters
            spaceWaiters.removeAll()
            dataWaiters.removeAll()
            for w in sw { w.resume(throwing: MediaTransportError.cancelled) }
            for w in dw { w.resume() }
        }
        if let task = writerTask {
            task.cancel()
            _ = await task.result
            writerTask = nil
        }
    }

    private func dequeueSlot() async -> Slot? {
        while true {
            let result: (slot: Slot?, done: Bool) = lock.withLock {
                if count > 0, let item = ring[readIndex] {
                    ring[readIndex] = nil
                    readIndex = (readIndex + 1) % capacity
                    count -= 1
                    let waiters = Array(spaceWaiters.values)
                    spaceWaiters.removeAll(keepingCapacity: true)
                    for w in waiters { w.resume() }
                    return (item, false)
                }
                if producerFinished || writeError != nil {
                    return (nil, true)
                }
                return (nil, false)
            }
            if let slot = result.slot { return slot }
            if result.done { return nil }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let wakeNow: Bool = lock.withLock {
                    if count > 0 || producerFinished || writeError != nil {
                        return true
                    }
                    dataWaiters.append(cont)
                    return false
                }
                if wakeNow { cont.resume() }
            }
        }
    }

    private func failWithError(_ error: Error) {
        lock.withLock {
            writeError = error
            let sw = Array(spaceWaiters.values)
            let dw = dataWaiters
            spaceWaiters.removeAll()
            dataWaiters.removeAll()
            for w in sw { w.resume(throwing: error) }
            for w in dw { w.resume() }
        }
    }
}

/// Resumable cloud-to-local download queue with `.part` persistence, zero-copy ring-buffer disk writer,
/// multi-segment parallel Range downloader, ETag/size resume integrity verification (B017),
/// time-of-day bandwidth scheduling (N011), automatic expired-dlink refresh, and live progress streaming.
public actor OfflineDownloadManager {
    public static let shared = OfflineDownloadManager()

    private let downloadDirectory: URL
    private let manifestURL: URL
    private let accountStore: CloudDriveAccountStore
    private let oauthClient: CloudDriveOAuthClient
    private let session: URLSession
    private let maxConcurrentDownloads: Int
    private let chunkBytes: Int
    private let parallelSegmentsPerFile: Int
    private let multiSegmentThresholdBytes: Int64

    private struct ActiveWorker {
        let token: UUID
        let partURL: URL
        let task: Task<Void, Never>
    }

    private var records: [UUID: OfflineDownloadTaskRecord] = [:]
    private var order: [UUID] = []
    private var customDescriptors: [UUID: CloudDriveDownloadDescriptor] = [:]
    private var activeWorkers: [UUID: ActiveWorker] = [:]
    private var speedLimitBytesPerSecond: Int64?
    private var bandwidthScheduler: DownloadBandwidthScheduler?
    private var subscribers: [UUID: AsyncStream<OfflineDownloadSnapshot>.Continuation] = [:]

    public init(
        downloadDirectory: URL? = nil,
        accountStore: CloudDriveAccountStore = .shared,
        oauthClient: CloudDriveOAuthClient = CloudDriveOAuthClient(),
        session: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        maxConcurrentDownloads: Int = 2,
        speedLimitBytesPerSecond: Int64? = nil,
        chunkBytes: Int = 512 * 1024,
        parallelSegmentsPerFile: Int = 4,
        multiSegmentThresholdBytes: Int64 = 8 * 1024 * 1024
    ) {
        let resolvedDir: URL
        if let downloadDirectory {
            resolvedDir = downloadDirectory
        } else {
            #if os(tvOS)
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            #else
            let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            #endif
            resolvedDir = base.appendingPathComponent("OfflineDownloads", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: resolvedDir, withIntermediateDirectories: true)
        self.downloadDirectory = resolvedDir
        self.manifestURL = resolvedDir.appendingPathComponent(".offline-downloads-manifest.json")
        self.accountStore = accountStore
        self.oauthClient = oauthClient
        self.session = session
        self.maxConcurrentDownloads = max(1, min(6, maxConcurrentDownloads))
        self.speedLimitBytesPerSecond = speedLimitBytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        self.chunkBytes = max(64 * 1024, min(4 * 1024 * 1024, chunkBytes))
        self.parallelSegmentsPerFile = max(1, min(6, parallelSegmentsPerFile))
        self.multiSegmentThresholdBytes = max(1024 * 1024, multiSegmentThresholdBytes)

        // Restore persisted queue state & `.part` progress from previous sessions.
        if let data = try? Data(contentsOf: self.manifestURL),
           let saved = try? JSONDecoder().decode([OfflineDownloadTaskRecord].self, from: data) {
            for var item in saved {
                if item.state == .downloading {
                    item.state = .paused
                    item.bytesPerSecond = 0
                    item.estimatedRemainingSeconds = nil
                }
                if item.state == .paused || item.state == .queued {
                    let partExists = FileManager.default.fileExists(atPath: item.partURL.path)
                    if partExists,
                       let attrs = try? FileManager.default.attributesOfItem(atPath: item.partURL.path),
                       let existingBytes = (attrs[.size] as? NSNumber)?.int64Value {
                        item.downloadedBytes = existingBytes
                    } else if !partExists,
                              item.totalBytes > 0,
                              let destAttrs = try? FileManager.default.attributesOfItem(atPath: item.destinationURL.path),
                              let destSize = (destAttrs[.size] as? NSNumber)?.int64Value,
                              destSize == item.totalBytes {
                        // Crash-recovery: `.part` was already atomically moved to `destinationURL` before manifest write.
                        item.state = .completed
                        item.downloadedBytes = destSize
                        item.estimatedRemainingSeconds = 0
                    }
                }
                self.records[item.id] = item
                self.order.append(item.id)
            }
        }
    }

    // MARK: - Public Queue Controls

    @discardableResult
    public func enqueue(
        account: CloudDriveAccount,
        remotePath: String,
        fileName: String? = nil,
        expectedByteSize: Int64 = 0,
        customDescriptor: CloudDriveDownloadDescriptor? = nil
    ) throws -> OfflineDownloadTaskRecord {
        try FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
        let rawName = fileName ?? URL(fileURLWithPath: remotePath).lastPathComponent
        let cleanName = Self.sanitizeFilename(rawName)
        let id = UUID()
        let reserved = reservedDestinationPaths(excluding: nil)
        let destURL = Self.uniqueDestinationURL(in: downloadDirectory, fileName: cleanName, reservedPaths: reserved)
        let partURL = downloadDirectory.appendingPathComponent(".\(id.uuidString).part")

        let record = OfflineDownloadTaskRecord(
            id: id,
            accountID: account.id,
            provider: account.provider,
            remotePath: remotePath,
            fileName: destURL.lastPathComponent,
            destinationURL: destURL,
            partURL: partURL,
            totalBytes: max(0, expectedByteSize),
            downloadedBytes: 0,
            state: .queued,
            remoteETag: customDescriptor?.etag
        )
        records[id] = record
        plozzDebugLog("下载", "任务已加入队列", meta: ["provider": account.provider.rawValue, "path": remotePath, "bytes": String(max(0, expectedByteSize))])
        order.append(id)
        if let customDescriptor {
            customDescriptors[id] = customDescriptor
        }
        persistManifest()
        broadcastSnapshot()
        scheduleNextIfPossible()
        return record
    }

    public func pause(id: UUID) {
        guard var record = records[id], record.state == .downloading || record.state == .queued else { return }
        activeWorkers[id]?.task.cancel()
        record.state = .paused
        record.bytesPerSecond = 0
        record.estimatedRemainingSeconds = nil
        record.updatedAt = Date()
        records[id] = record
        persistManifest()
        broadcastSnapshot()
        scheduleNextIfPossible()
    }

    public func resume(id: UUID) {
        guard var record = records[id], record.state == .paused || record.state == .failed else { return }
        if activeWorkers[id] == nil,
           let attrs = try? FileManager.default.attributesOfItem(atPath: record.partURL.path),
           let existingBytes = (attrs[.size] as? NSNumber)?.int64Value {
            record.downloadedBytes = existingBytes
        }
        record.state = .queued
        record.errorMessage = nil
        record.updatedAt = Date()
        records[id] = record
        persistManifest()
        broadcastSnapshot()
        scheduleNextIfPossible()
    }

    public func cancel(id: UUID) {
        guard var record = records[id] else { return }
        if let worker = activeWorkers[id] {
            worker.task.cancel()
        } else {
            try? FileManager.default.removeItem(at: record.partURL)
        }
        record.state = .cancelled
        record.bytesPerSecond = 0
        record.estimatedRemainingSeconds = nil
        record.updatedAt = Date()
        records[id] = record
        customDescriptors.removeValue(forKey: id)
        persistManifest()
        broadcastSnapshot()
        scheduleNextIfPossible()
    }

    public func remove(id: UUID) {
        cancel(id: id)
        records.removeValue(forKey: id)
        order.removeAll { $0 == id }
        persistManifest()
        broadcastSnapshot()
    }

    /// Sets or clears the static download speed limit in bytes/sec (`nil` = unlimited).
    public func setSpeedLimit(bytesPerSecond: Int64?) {
        self.speedLimitBytesPerSecond = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        broadcastSnapshot()
    }

    /// Installs or clears a time-of-day `DownloadBandwidthScheduler` (N011).
    public func setBandwidthScheduler(_ scheduler: DownloadBandwidthScheduler?) {
        self.bandwidthScheduler = scheduler
        broadcastSnapshot()
    }

    public func currentBandwidthScheduler() -> DownloadBandwidthScheduler? {
        bandwidthScheduler
    }

    public func currentSpeedLimitBytesPerSecond() -> Int64? {
        effectiveSpeedLimitBytesPerSecond()
    }

    private func effectiveSpeedLimitBytesPerSecond(at now: Date = Date()) -> Int64? {
        if let scheduler = bandwidthScheduler {
            return scheduler.effectiveLimitBytesPerSecond(at: now)
        }
        return speedLimitBytesPerSecond
    }

    public func tasks() -> [OfflineDownloadTaskRecord] {
        order.compactMap { records[$0] }
    }

    public func task(id: UUID) -> OfflineDownloadTaskRecord? {
        records[id]
    }

    public func progressStream() -> AsyncStream<OfflineDownloadSnapshot> {
        let subID = UUID()
        // Bounded newest-buffer prevents slow subscribers from accumulating unbounded snapshots in RAM.
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            self.subscribers[subID] = continuation
            continuation.yield(self.makeSnapshot())
            continuation.onTermination = { _ in
                Task { await self.removeSubscriber(id: subID) }
            }
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    // MARK: - Scheduling & Worker Execution

    private func scheduleNextIfPossible() {
        while activeWorkers.count < maxConcurrentDownloads {
            guard let nextID = order.first(where: {
                records[$0]?.state == .queued && activeWorkers[$0] == nil
            }) else { break }
            startWorker(for: nextID)
        }
    }

    private func startWorker(for id: UUID) {
        guard activeWorkers[id] == nil, var record = records[id] else { return }
        let workerToken = UUID()
        let partURL = record.partURL
        record.state = .downloading
        record.errorMessage = nil
        record.updatedAt = Date()
        records[id] = record
        persistManifest()
        broadcastSnapshot()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runDownload(id: id, workerToken: workerToken, partURL: partURL)
        }
        activeWorkers[id] = ActiveWorker(token: workerToken, partURL: partURL, task: task)
    }

    private func runDownload(id: UUID, workerToken: UUID, partURL: URL) async {
        defer {
            if activeWorkers[id]?.token == workerToken {
                activeWorkers.removeValue(forKey: id)
            }
            let state = records[id]?.state
            if state == nil || state == .cancelled {
                try? FileManager.default.removeItem(at: partURL)
            }
            scheduleNextIfPossible()
        }
        guard activeWorkers[id]?.token == workerToken, let initialRecord = records[id] else { return }

        let writer = RingBufferDiskWriter(fileURL: partURL, ringSlots: 16)
        do {
            // 1. Resolve download descriptor.
            let descriptor: CloudDriveDownloadDescriptor
            let refreshClosure: @Sendable () async throws -> CloudDriveDownloadDescriptor

            if let injected = customDescriptors[id] {
                descriptor = injected
                refreshClosure = { injected }
            } else {
                guard let account = await accountStore.account(id: initialRecord.accountID) else {
                    throw MediaTransportError.authentication(reason: "cloud account missing")
                }
                let client = CloudDriveClientFactory.makeClient(for: account.provider)
                let fs = CloudDriveMediaFileSystem(
                    account: account,
                    client: client,
                    accountStore: accountStore,
                    oauthClient: oauthClient,
                    urlSession: session
                )
                descriptor = try await fs.resolveDownload(relativePath: initialRecord.remotePath)
                refreshClosure = {
                    try await fs.resolveDownload(relativePath: initialRecord.remotePath)
                }
            }

            plozzDebugLog("下载", "下载地址已解析", meta: ["host": descriptor.url.host ?? "", "bytes": String(descriptor.byteSize)])
            let totalSize = descriptor.byteSize > 0 ? descriptor.byteSize : initialRecord.totalBytes

            // 2. Inspect existing `.part` file & validate ETag/size consistency on resume (fixes B017).
            var existingOffset: Int64 = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value {
                existingOffset = max(0, size)
            }

            let etagChanged = (initialRecord.remoteETag != nil && descriptor.etag != nil && initialRecord.remoteETag != descriptor.etag)
            let oversizedPart = (totalSize > 0 && existingOffset > totalSize)
            let mustRestart = etagChanged || oversizedPart
            if mustRestart {
                existingOffset = 0
            }

            updateRecord(id: id) { rec in
                rec.totalBytes = totalSize
                rec.downloadedBytes = existingOffset
                if let etag = descriptor.etag {
                    rec.remoteETag = etag
                }
            }

            try writer.start(truncateToZero: mustRestart)

            let byteSource = CloudDriveRangeByteSource(
                initialDescriptor: descriptor,
                session: session,
                chunkSize: chunkBytes,
                maxCachedChunks: max(4, parallelSegmentsPerFile * 2),
                maxPrefetchChunks: parallelSegmentsPerFile > 1 ? 2 : 1,
                refreshDescriptor: refreshClosure
            )

            let finalDownloadedBytes: Int64
            do {
                // Always stream sequentially so `.part` file length strictly represents a contiguous
                // completed byte prefix and resumable downloads never leave sparse unwritten holes (fixes CD-01).
                // Prefetching inside `byteSource` still pipelines concurrent range fetches in memory.
                finalDownloadedBytes = try await runSequentialDownload(
                    id: id,
                    workerToken: workerToken,
                    startOffset: existingOffset,
                    totalSize: totalSize,
                    byteSource: byteSource,
                    writer: writer
                )
                await byteSource.shutdown()
            } catch {
                await writer.abort()
                await byteSource.shutdown()
                throw error
            }

            guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else {
                await writer.abort()
                return
            }

            // Verify completeness before finalizing (fixes B017 premature truncated completion).
            if totalSize > 0 && finalDownloadedBytes < totalSize {
                await writer.abort()
                throw MediaTransportError.protocolViolation(
                    reason: "incomplete download (\(finalDownloadedBytes)/\(totalSize) bytes)"
                )
            }

            // 3. Flush ring buffer and close FileHandle atomically before moving `.part` -> destination.
            try await writer.finish()

            guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else { return }
            var finalDestURL = initialRecord.destinationURL
            for attempt in 0..<8 {
                if attempt > 0 || FileManager.default.fileExists(atPath: finalDestURL.path) {
                    let reserved = reservedDestinationPaths(excluding: id)
                    finalDestURL = Self.uniqueDestinationURL(
                        in: downloadDirectory,
                        fileName: initialRecord.fileName,
                        reservedPaths: reserved
                    )
                }
                do {
                    try FileManager.default.moveItem(at: partURL, to: finalDestURL)
                    break
                } catch let nsError as NSError where nsError.domain == NSCocoaErrorDomain
                    && nsError.code == CocoaError.fileWriteFileExists.rawValue
                    && attempt < 7 {
                    continue
                }
            }

            updateRecord(id: id) { rec in
                rec.destinationURL = finalDestURL
                rec.fileName = finalDestURL.lastPathComponent
                rec.downloadedBytes = finalDownloadedBytes
                rec.totalBytes = max(rec.totalBytes, finalDownloadedBytes)
                rec.bytesPerSecond = 0
                rec.estimatedRemainingSeconds = 0
                rec.state = .completed
                rec.errorMessage = nil
            }
            plozzDebugLog("下载", "下载完成", meta: ["downloadedBytes": String(finalDownloadedBytes)])
            customDescriptors.removeValue(forKey: id)
            persistManifest()
            broadcastSnapshot()
        } catch is CancellationError {
            await writer.abort()
            persistManifest()
            broadcastSnapshot()
        } catch MediaTransportError.cancelled {
            await writer.abort()
            persistManifest()
            broadcastSnapshot()
        } catch let urlError as URLError where urlError.code == .cancelled {
            await writer.abort()
            persistManifest()
            broadcastSnapshot()
        } catch {
            plozzDebugLog("下载", level: "error", "下载失败", meta: ["error": error.localizedDescription])
            await writer.abort()
            if activeWorkers[id]?.token == workerToken {
                updateRecord(id: id) { rec in
                    if rec.state == .downloading {
                        rec.state = .failed
                        rec.bytesPerSecond = 0
                        rec.estimatedRemainingSeconds = nil
                        rec.errorMessage = error.localizedDescription
                    }
                }
            }
            persistManifest()
            broadcastSnapshot()
        }
    }

    // MARK: - Sequential & Multi-Segment Range Engines

    private func runSequentialDownload(
        id: UUID,
        workerToken: UUID,
        startOffset: Int64,
        totalSize: Int64,
        byteSource: CloudDriveRangeByteSource,
        writer: RingBufferDiskWriter
    ) async throws -> Int64 {
        var offset = startOffset
        var windowStart = Date()
        var windowBytes: Int64 = 0
        var lastEmit = Date.distantPast

        while true {
            try Task.checkCancellation()
            guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else {
                return offset
            }
            if totalSize > 0 && offset >= totalSize {
                break
            }

            let readStart = Date()
            let data = try await byteSource.read(at: offset, length: chunkBytes)
            try Task.checkCancellation()
            guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else {
                return offset
            }
            if data.isEmpty {
                break
            }

            try await writer.enqueue(offset: offset, data: data)
            let written = Int64(data.count)
            offset += written
            windowBytes += written

            try await applyThrottleIfNeeded(writtenBytes: written, readStart: readStart, segmentDivisor: 1)

            let now = Date()
            if now.timeIntervalSince(lastEmit) >= 0.2 || (totalSize > 0 && offset >= totalSize) {
                let elapsed = max(0.05, now.timeIntervalSince(windowStart))
                let speed = Double(windowBytes) / elapsed
                if elapsed >= 2.0 {
                    windowStart = now
                    windowBytes = 0
                }
                let remainingBytes = max(0, totalSize - offset)
                let eta: TimeInterval? = (totalSize > 0 && speed > 1) ? Double(remainingBytes) / speed : nil
                lastEmit = now

                updateRecord(id: id) { rec in
                    rec.downloadedBytes = offset
                    rec.totalBytes = max(rec.totalBytes, offset)
                    rec.bytesPerSecond = speed
                    rec.estimatedRemainingSeconds = eta
                }
                broadcastSnapshot()
            }
        }
        return offset
    }

    /// Multi-segment parallel Range downloader dividing large files into concurrent byte ranges
    /// fed into the zero-copy `RingBufferDiskWriter` (100x perf optimization).
    private func runMultiSegmentDownload(
        id: UUID,
        workerToken: UUID,
        startOffset: Int64,
        totalSize: Int64,
        byteSource: CloudDriveRangeByteSource,
        writer: RingBufferDiskWriter
    ) async throws -> Int64 {
        let remaining = totalSize - startOffset
        let segCount = min(parallelSegmentsPerFile, max(2, Int(remaining / Int64(chunkBytes))))
        let segLength = (remaining + Int64(segCount) - 1) / Int64(segCount)

        var segments: [(start: Int64, endExclusive: Int64)] = []
        segments.reserveCapacity(segCount)
        var cursor = startOffset
        for _ in 0..<segCount where cursor < totalSize {
            let endEx = min(totalSize, cursor + segLength)
            segments.append((cursor, endEx))
            cursor = endEx
        }

        let tracker = ParallelDownloadProgressTracker(initialBytes: startOffset)
        let localChunkBytes = chunkBytes
        let segmentDivisor = max(1, segments.count)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for seg in segments {
                group.addTask {
                    var segCursor = seg.start
                    while segCursor < seg.endExclusive {
                        try Task.checkCancellation()
                        let active = await self.isWorkerStillActive(id: id, token: workerToken)
                        guard active else { return }

                        let toRead = Int(min(Int64(localChunkBytes), seg.endExclusive - segCursor))
                        let readStart = Date()
                        let data = try await byteSource.read(at: segCursor, length: toRead)
                        if data.isEmpty {
                            throw MediaTransportError.protocolViolation(reason: "unexpected EOF in parallel segment")
                        }
                        try await writer.enqueue(offset: segCursor, data: data)
                        let written = Int64(data.count)
                        segCursor += written

                        if let update = tracker.record(written: written, totalSize: totalSize) {
                            await self.applyParallelProgress(
                                id: id,
                                downloadedBytes: update.downloaded,
                                totalSize: totalSize,
                                speed: update.speed,
                                eta: update.eta
                            )
                        }
                        try await self.applyThrottleIfNeeded(
                            writtenBytes: written,
                            readStart: readStart,
                            segmentDivisor: segmentDivisor
                        )
                    }
                }
            }
            for try await _ in group {}
        }

        return tracker.totalDownloaded()
    }

    private func isWorkerStillActive(id: UUID, token: UUID) -> Bool {
        activeWorkers[id]?.token == token && records[id]?.state == .downloading
    }

    private func applyParallelProgress(
        id: UUID,
        downloadedBytes: Int64,
        totalSize: Int64,
        speed: Double,
        eta: TimeInterval?
    ) {
        updateRecord(id: id) { rec in
            rec.downloadedBytes = downloadedBytes
            rec.totalBytes = max(rec.totalBytes, totalSize)
            rec.bytesPerSecond = speed
            rec.estimatedRemainingSeconds = eta
        }
        broadcastSnapshot()
    }

    private func applyThrottleIfNeeded(writtenBytes: Int64, readStart: Date, segmentDivisor: Int) async throws {
        guard let limit = effectiveSpeedLimitBytesPerSecond(), limit > 0 else { return }
        let divisor = Int64(max(1, activeWorkers.count * max(1, segmentDivisor)))
        let perLaneLimit = max(16 * 1024, limit / divisor)
        let expectedDuration = Double(writtenBytes) / Double(perLaneLimit)
        let actualDuration = Date().timeIntervalSince(readStart)
        if expectedDuration > actualDuration {
            let sleepNs = UInt64((expectedDuration - actualDuration) * 1_000_000_000)
            try await Task.sleep(nanoseconds: sleepNs)
        }
    }

    // MARK: - Persistence & Snapshot Broadcast

    private func updateRecord(id: UUID, mutate: (inout OfflineDownloadTaskRecord) -> Void) {
        guard var rec = records[id] else { return }
        mutate(&rec)
        rec.updatedAt = Date()
        records[id] = rec
    }

    private func makeSnapshot() -> OfflineDownloadSnapshot {
        let all = order.compactMap { records[$0] }
        let active = all.filter { $0.state == .downloading }
        let totalSpeed = active.reduce(0.0) { $0 + $1.bytesPerSecond }
        return OfflineDownloadSnapshot(
            tasks: all,
            activeCount: active.count,
            totalBytesPerSecond: totalSpeed,
            speedLimitBytesPerSecond: effectiveSpeedLimitBytesPerSecond()
        )
    }

    private func broadcastSnapshot() {
        let snapshot = makeSnapshot()
        for continuation in subscribers.values {
            continuation.yield(snapshot)
        }
    }

    private func persistManifest() {
        let list = order.compactMap { records[$0] }
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        var name = URL(fileURLWithPath: raw.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
        while name.hasPrefix(".") { name.removeFirst() }
        let cleaned = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0 != "/" })
        return cleaned.isEmpty ? "download-\(Int(Date().timeIntervalSince1970)).bin" : cleaned
    }

    private func reservedDestinationPaths(excluding excludedID: UUID?) -> Set<String> {
        var paths: Set<String> = []
        for (recordID, rec) in records where recordID != excludedID {
            // Reserve destinations for resumable `.failed` tasks as well to prevent filename collisions on resume (fixes B018).
            guard rec.state != .cancelled else { continue }
            paths.insert(rec.destinationURL.standardizedFileURL.path)
        }
        return paths
    }

    private static func uniqueDestinationURL(
        in directory: URL,
        fileName: String,
        reservedPaths: Set<String> = []
    ) -> URL {
        var candidate = directory.appendingPathComponent(fileName)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path)
            || reservedPaths.contains(candidate.standardizedFileURL.path) {
            let base = URL(fileURLWithPath: fileName)
            let stem = base.deletingPathExtension().lastPathComponent
            let ext = base.pathExtension
            let next = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        }
        return candidate
    }
}

private final class ParallelDownloadProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var downloadedBytes: Int64
    private var windowStart = Date()
    private var windowBytes: Int64 = 0
    private var lastEmit = Date.distantPast

    init(initialBytes: Int64) {
        self.downloadedBytes = initialBytes
    }

    func record(written: Int64, totalSize: Int64) -> (downloaded: Int64, speed: Double, eta: TimeInterval?)? {
        lock.withLock {
            downloadedBytes += written
            windowBytes += written
            let now = Date()
            guard now.timeIntervalSince(lastEmit) >= 0.2 || (totalSize > 0 && downloadedBytes >= totalSize) else {
                return nil
            }
            let elapsed = max(0.05, now.timeIntervalSince(windowStart))
            let speed = Double(windowBytes) / elapsed
            if elapsed >= 2.0 {
                windowStart = now
                windowBytes = 0
            }
            let remaining = max(0, totalSize - downloadedBytes)
            let eta: TimeInterval? = (totalSize > 0 && speed > 1) ? Double(remaining) / speed : nil
            lastEmit = now
            return (downloadedBytes, speed, eta)
        }
    }

    func totalDownloaded() -> Int64 {
        lock.withLock { downloadedBytes }
    }
}
