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

/// Persistent download task metadata tracked by `OfflineDownloadManager` (N02).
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

/// Resumable cloud-to-local download queue with `.part` persistence, pause/resume/cancel,
/// token-bucket speed throttling, automatic expired-dlink refresh, and live progress streaming (N02).
public actor OfflineDownloadManager {
    public static let shared = OfflineDownloadManager()

    private let downloadDirectory: URL
    private let manifestURL: URL
    private let accountStore: CloudDriveAccountStore
    private let oauthClient: CloudDriveOAuthClient
    private let session: URLSession
    private let maxConcurrentDownloads: Int
    private let chunkBytes: Int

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
    private var subscribers: [UUID: AsyncStream<OfflineDownloadSnapshot>.Continuation] = [:]

    public init(
        downloadDirectory: URL? = nil,
        accountStore: CloudDriveAccountStore = .shared,
        oauthClient: CloudDriveOAuthClient = CloudDriveOAuthClient(),
        session: URLSession = CloudDriveHTTPPool.shared.streamingSession,
        maxConcurrentDownloads: Int = 2,
        speedLimitBytesPerSecond: Int64? = nil,
        chunkBytes: Int = 512 * 1024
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
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: item.partURL.path),
                       let existingBytes = (attrs[.size] as? NSNumber)?.int64Value {
                        item.downloadedBytes = existingBytes
                    }
                }
                self.records[item.id] = item
                self.order.append(item.id)
            }
        }
    }

    // MARK: - Public Queue Controls

    /// Enqueues a cloud file for resumable offline download into `downloadDirectory`.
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
            state: .queued
        )
        records[id] = record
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
        // Cancel the in-flight worker but keep its activeWorkers entry until its defer confirms exit,
        // preventing an immediate resume() from spawning a concurrent writer on the same `.part` file.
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
            // Let the exiting worker remove `.part` in its defer after closing FileHandle.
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

    /// Sets or clears the global download speed limit in bytes/sec (nil = unlimited).
    public func setSpeedLimit(bytesPerSecond: Int64?) {
        self.speedLimitBytesPerSecond = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        broadcastSnapshot()
    }

    public func currentSpeedLimitBytesPerSecond() -> Int64? {
        speedLimitBytesPerSecond
    }

    public func tasks() -> [OfflineDownloadTaskRecord] {
        order.compactMap { records[$0] }
    }

    public func task(id: UUID) -> OfflineDownloadTaskRecord? {
        records[id]
    }

    /// Returns a live `AsyncStream` emitting queue & throughput snapshots as downloads progress.
    public func progressStream() -> AsyncStream<OfflineDownloadSnapshot> {
        let subID = UUID()
        return AsyncStream { continuation in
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

        do {
            // 1. Resolve download descriptor (supports direct test injection or live accountStore lookup).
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

            let totalSize = descriptor.byteSize > 0 ? descriptor.byteSize : initialRecord.totalBytes
            updateRecord(id: id) { rec in
                rec.totalBytes = totalSize
            }

            // 2. Open or resume `.part` file at exact persisted byte offset.
            if !FileManager.default.fileExists(atPath: partURL.path) {
                FileManager.default.createFile(atPath: partURL.path, contents: nil)
            }
            let handle = try FileHandle(forUpdating: partURL)
            defer { try? handle.close() }

            var offset = Int64(try handle.seekToEnd())
            updateRecord(id: id) { rec in
                rec.downloadedBytes = offset
            }

            // 3. Stream chunks via CloudDriveRangeByteSource (auto-refreshes expired dlinks + preserves UA/Referer).
            let byteSource = CloudDriveRangeByteSource(
                initialDescriptor: descriptor,
                session: session,
                chunkSize: chunkBytes,
                maxCachedChunks: 4,
                maxPrefetchChunks: 1,
                refreshDescriptor: refreshClosure
            )

            var windowStart = Date()
            var windowBytes: Int64 = 0
            var lastEmit = Date.distantPast

            do {
                while true {
                    try Task.checkCancellation()
                    guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else {
                        await byteSource.shutdown()
                        return
                    }
                    if totalSize > 0 && offset >= totalSize {
                        break
                    }

                    let readStart = Date()
                    let data = try await byteSource.read(at: offset, length: chunkBytes)
                    try Task.checkCancellation()
                    guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else {
                        await byteSource.shutdown()
                        return
                    }
                    if data.isEmpty {
                        break
                    }

                    try handle.write(contentsOf: data)
                    let written = Int64(data.count)
                    offset += written
                    windowBytes += written

                    // Token-bucket speed throttling (divides global limit evenly across active workers).
                    if let limit = speedLimitBytesPerSecond, limit > 0 {
                        let perWorkerLimit = max(16 * 1024, limit / Int64(max(1, activeWorkers.count)))
                        let expectedDuration = Double(written) / Double(perWorkerLimit)
                        let actualDuration = Date().timeIntervalSince(readStart)
                        if expectedDuration > actualDuration {
                            let sleepNs = UInt64((expectedDuration - actualDuration) * 1_000_000_000)
                            try await Task.sleep(nanoseconds: sleepNs)
                        }
                    }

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
                await byteSource.shutdown()
            } catch {
                await byteSource.shutdown()
                throw error
            }

            // 4. Finalize atomic move from `.part` to final destination URL.
            try handle.synchronize()
            try handle.close()

            guard activeWorkers[id]?.token == workerToken, records[id]?.state == .downloading else { return }
            var finalDestURL = initialRecord.destinationURL
            if FileManager.default.fileExists(atPath: finalDestURL.path) {
                let reserved = reservedDestinationPaths(excluding: id)
                finalDestURL = Self.uniqueDestinationURL(
                    in: downloadDirectory,
                    fileName: initialRecord.fileName,
                    reservedPaths: reserved
                )
            }
            try FileManager.default.moveItem(at: partURL, to: finalDestURL)

            updateRecord(id: id) { rec in
                rec.destinationURL = finalDestURL
                rec.fileName = finalDestURL.lastPathComponent
                rec.downloadedBytes = offset
                rec.totalBytes = max(rec.totalBytes, offset)
                rec.bytesPerSecond = 0
                rec.estimatedRemainingSeconds = 0
                rec.state = .completed
                rec.errorMessage = nil
            }
            customDescriptors.removeValue(forKey: id)
            persistManifest()
            broadcastSnapshot()
        } catch is CancellationError {
            // Pause or cancel already updated the task state.
            persistManifest()
            broadcastSnapshot()
        } catch MediaTransportError.cancelled {
            persistManifest()
            broadcastSnapshot()
        } catch {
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
            speedLimitBytesPerSecond: speedLimitBytesPerSecond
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
            guard rec.state != .cancelled && rec.state != .failed else { continue }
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
