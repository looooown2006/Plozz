import Foundation
import Combine
import Network
#if canImport(Darwin)
import Darwin
#endif

/// Streaming local Wi-Fi HTTP upload & file-management server powered by Apple's native `Network.framework`.
///
/// Performance & feature highlights (P03 + 100x fast paths):
/// - **Zero O(N²) Copies**: incremental HTTP header window scanner & O(N) sliding-window `multipart/form-data`
///   boundary scanner streaming multi-gigabyte 4K MKV/ISO uploads directly to disk in constant RAM (< 1 MB).
/// - **Bounded Concurrent Connections**: enforces `maxConcurrentConnections` (default 8) to prevent FD exhaustion.
/// - **Range-Capable File Download / Preview**: `GET` & `HEAD /files/<name>` with `Accept-Ranges: bytes` & `206 Partial Content`.
/// - **File Management API**: `GET /api/files`, `DELETE /api/files?name=...`, `POST /api/rename`, `GET /api/stats`.
/// - **Live Throughput & ETA + QR Code Payload**: publishes `qrCodeURLPayload`, `activeUploads`, and `currentThroughputBytesPerSecond`.
@MainActor
public final class WiFiTransferServer: ObservableObject {
    public struct UploadedFileRecord: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let fileName: String
        public let byteSize: Int64
        public let savedURL: URL
        public let uploadedAt: Date

        public init(
            id: UUID = UUID(),
            fileName: String,
            byteSize: Int64,
            savedURL: URL,
            uploadedAt: Date
        ) {
            self.id = id
            self.fileName = fileName
            self.byteSize = byteSize
            self.savedURL = savedURL
            self.uploadedAt = uploadedAt
        }
    }

    public struct ActiveUploadProgress: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let fileName: String
        public let receivedBytes: Int64
        public let totalBytes: Int64
        public let bytesPerSecond: Double
        public let estimatedRemainingSeconds: TimeInterval?

        public init(
            id: UUID = UUID(),
            fileName: String,
            receivedBytes: Int64,
            totalBytes: Int64,
            bytesPerSecond: Double = 0,
            estimatedRemainingSeconds: TimeInterval? = nil
        ) {
            self.id = id
            self.fileName = fileName
            self.receivedBytes = receivedBytes
            self.totalBytes = totalBytes
            self.bytesPerSecond = bytesPerSecond
            self.estimatedRemainingSeconds = estimatedRemainingSeconds
        }

        public var fraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
        }
    }

    @Published public private(set) var isRunning = false
    @Published public private(set) var serverURLString: String?
    /// QR-code-ready URL payload (e.g. `http://192.168.1.10:8089/`) published when the server is listening (P03).
    @Published public private(set) var qrCodeURLPayload: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var activeUpload: ActiveUploadProgress?
    @Published public private(set) var activeUploads: [ActiveUploadProgress] = []
    @Published public private(set) var currentThroughputBytesPerSecond: Double = 0
    @Published public private(set) var uploadedFiles: [UploadedFileRecord] = []

    /// UTF-8 data payload for QR code generators.
    public var qrCodePayloadData: Data? {
        qrCodeURLPayload.map { Data($0.utf8) }
    }

    private var listener: NWListener?
    private var serverGeneration: UInt64 = 0
    private let queue = DispatchQueue(label: "com.thatcube.plozz.wifi-transfer", qos: .userInitiated)
    private let destinationDirectory: URL
    private let activeTracker: ActiveUploadsTracker
    private let serverInstanceTag: String
    private let fileMoveLock = NSLock()
    private let idleTimeoutSeconds: TimeInterval

    public init(
        destinationDirectory: URL = LocalMediaSourceStore.defaultInboxDirectory,
        maxConcurrentConnections: Int = 8,
        idleTimeoutSeconds: TimeInterval = 30
    ) {
        self.destinationDirectory = destinationDirectory
        self.activeTracker = ActiveUploadsTracker(maxConcurrentConnections: max(1, maxConcurrentConnections))
        self.serverInstanceTag = String(UUID().uuidString.prefix(8))
        self.idleTimeoutSeconds = max(5, idleTimeoutSeconds)
    }

    deinit {
        activeTracker.cancelAndCleanupAll()
        Self.cleanupStalePartFiles(in: destinationDirectory, tag: serverInstanceTag)
    }

    public func start(port: UInt16 = 8089) {
        stop()
        lastError = nil
        try? FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: port) {
            nwPort = explicit
        } else {
            lastError = "无效端口 \(port)"
            return
        }

        do {
            serverGeneration &+= 1
            let activeGeneration = serverGeneration
            let listener = try NWListener(using: .tcp, on: nwPort)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor [weak self] in
                    guard let self, self.serverGeneration == activeGeneration else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        let ip = Self.localWiFiIPAddress() ?? "127.0.0.1"
                        let actualPort = listener?.port?.rawValue ?? port
                        let urlText = "http://\(ip):\(actualPort)"
                        self.serverURLString = urlText
                        self.qrCodeURLPayload = "\(urlText)/"
                    case .failed(let error):
                        self.isRunning = false
                        self.serverURLString = nil
                        self.qrCodeURLPayload = nil
                        self.lastError = error.localizedDescription
                    case .cancelled:
                        self.isRunning = false
                        self.serverURLString = nil
                        self.qrCodeURLPayload = nil
                        self.activeUpload = nil
                        self.activeUploads = []
                        self.currentThroughputBytesPerSecond = 0
                    default:
                        break
                    }
                }
            }

            let targetDir = self.destinationDirectory
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection: connection, targetDirectory: targetDir, generation: activeGeneration)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func stop() {
        serverGeneration &+= 1
        listener?.cancel()
        listener = nil
        activeTracker.cancelAndCleanupAll()
        Self.cleanupStalePartFiles(in: destinationDirectory, tag: serverInstanceTag)
        isRunning = false
        serverURLString = nil
        qrCodeURLPayload = nil
        activeUpload = nil
        activeUploads = []
        currentThroughputBytesPerSecond = 0
    }

    // MARK: - Connection tracking & state

    private enum ParsedContentLength {
        case valid(Int64)
        case missing
        case malformed
    }

    private final class ActiveUploadsTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let maxConcurrentConnections: Int
        private var entries: [UUID: (connection: NWConnection, state: StreamingUploadState)] = [:]
        private var progressByID: [UUID: ActiveUploadProgress] = [:]

        init(maxConcurrentConnections: Int) {
            self.maxConcurrentConnections = maxConcurrentConnections
        }

        func tryRegister(id: UUID, connection: NWConnection, state: StreamingUploadState) -> Bool {
            lock.withLock {
                guard entries.count < maxConcurrentConnections else { return false }
                entries[id] = (connection, state)
                return true
            }
        }

        func unregister(id: UUID) -> [ActiveUploadProgress] {
            lock.withLock {
                entries.removeValue(forKey: id)
                progressByID.removeValue(forKey: id)
                return Array(progressByID.values)
            }
        }

        func updateProgress(_ progress: ActiveUploadProgress) -> [ActiveUploadProgress] {
            lock.withLock {
                progressByID[progress.id] = progress
                return Array(progressByID.values)
            }
        }

        func snapshotProgress() -> [ActiveUploadProgress] {
            lock.withLock { Array(progressByID.values) }
        }

        func cancelAndCleanupAll() {
            let snapshot = lock.withLock { () -> [(connection: NWConnection, state: StreamingUploadState)] in
                let values = Array(entries.values)
                entries.removeAll()
                progressByID.removeAll()
                return values
            }
            for entry in snapshot {
                entry.connection.cancel()
                WiFiTransferServer.cleanup(state: entry.state)
            }
        }
    }

    /// O(N) sliding-window `multipart/form-data` scanner that streams file payload bytes directly to disk.
    private final class StreamingMultipartScanner {
        enum Phase {
            case seekingFirstPartHeaders
            case streamingBody
            case finished
        }

        private let firstBoundary: [UInt8]
        private let nextBoundary: [UInt8]
        private var phase: Phase = .seekingFirstPartHeaders
        private var buffer = Data()
        private(set) var parsedFileName: String?
        private(set) var writtenBytes: Int64 = 0

        init(boundary: String) {
            self.firstBoundary = Array("--\(boundary)".utf8)
            self.nextBoundary = Array("\r\n--\(boundary)".utf8)
            self.buffer.reserveCapacity(64 * 1024)
        }

        var isFinished: Bool { phase == .finished }

        func feed(_ chunk: Data, writePayload: (Data) throws -> Void) throws {
            guard phase != .finished, !chunk.isEmpty else { return }
            buffer.append(chunk)

            if phase == .seekingFirstPartHeaders {
                let headerEnd = Data("\r\n\r\n".utf8)
                guard let headerRange = buffer.range(of: headerEnd) else {
                    if buffer.count > 64 * 1024 {
                        throw NSError(domain: "WiFiTransferServer", code: 400)
                    }
                    return
                }
                let partHeaderText = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8) ?? ""
                parsedFileName = Self.extractFilename(from: partHeaderText)
                // Remove part header in one slice move (only happens once per upload).
                buffer = Data(buffer[headerRange.upperBound...])
                phase = .streamingBody
            }

            if phase == .streamingBody {
                // Search for closing `\r\n--<boundary>` using O(N) byte scan.
                if let boundaryIdx = Self.findBytes(nextBoundary, in: buffer) {
                    if boundaryIdx > 0 {
                        let finalSlice = buffer.prefix(boundaryIdx)
                        try writePayload(finalSlice)
                        writtenBytes += Int64(finalSlice.count)
                    }
                    buffer.removeAll(keepingCapacity: false)
                    phase = .finished
                    return
                }

                // Flush everything except the trailing `nextBoundary.count` overlap bytes so RAM stays O(1).
                let keepTail = nextBoundary.count
                if buffer.count > keepTail {
                    let flushCount = buffer.count - keepTail
                    let toWrite = buffer.prefix(flushCount)
                    try writePayload(toWrite)
                    writtenBytes += Int64(flushCount)
                    // Keep only the tiny boundary tail (~70 bytes) -> O(1) copy per chunk!
                    buffer = Data(buffer.suffix(keepTail))
                }
            }
        }

        private static func findBytes(_ needle: [UInt8], in haystack: Data) -> Int? {
            let nCount = needle.count
            let hCount = haystack.count
            guard nCount > 0, hCount >= nCount else { return nil }
            let firstByte = needle[0]
            return haystack.withUnsafeBytes { rawBuf -> Int? in
                guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                let limit = hCount - nCount
                var i = 0
                while i <= limit {
                    if ptr[i] == firstByte {
                        var j = 1
                        while j < nCount && ptr[i + j] == needle[j] {
                            j += 1
                        }
                        if j == nCount {
                            return i
                        }
                    }
                    i += 1
                }
                return nil
            }
        }

        private static func extractFilename(from headers: String) -> String? {
            for line in headers.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                guard lower.hasPrefix("content-disposition:") else { continue }
                if let range = line.range(of: "filename*=UTF-8''", options: .caseInsensitive) {
                    let rest = line[range.upperBound...]
                    let token = rest.split(separator: ";").first.map(String.init) ?? String(rest)
                    return token.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).removingPercentEncoding
                }
                if let range = line.range(of: "filename=\"", options: .caseInsensitive) {
                    let rest = line[range.upperBound...]
                    if let endQuote = rest.firstIndex(of: "\"") {
                        return String(rest[..<endQuote])
                    }
                }
            }
            return nil
        }
    }

    private final class StreamingUploadState: @unchecked Sendable {
        let id = UUID()
        let generation: UInt64
        let ioLock = NSLock()
        var headerBuffer = Data()
        var headerScannedOffset: Int = 0
        var headerParsed = false
        var method = "GET"
        var path = "/"
        var headers: [String: String] = [:]
        var contentLength: Int64 = 0
        var receivedBodyBytes: Int64 = 0
        var fileName = ""
        var tempURL: URL?
        var fileHandle: FileHandle?
        var multipartScanner: StreamingMultipartScanner?
        var jsonBodyBuffer: Data?
        var startedAt = Date()
        var lastActivityAt = Date()
        var lastProgressEmit = Date.distantPast
        var targetDirectory: URL?
        var idleTimer: DispatchSourceTimer?

        init(generation: UInt64) {
            self.generation = generation
        }
    }

    // MARK: - Connection handling

    nonisolated private func handle(connection: NWConnection, targetDirectory: URL, generation: UInt64) {
        let state = StreamingUploadState(generation: generation)
        state.targetDirectory = targetDirectory
        connection.start(queue: queue)

        guard activeTracker.tryRegister(id: state.id, connection: connection, state: state) else {
            sendHTTP(
                connection: connection,
                status: "503 Service Unavailable",
                contentType: "application/json",
                body: Data("{\"ok\":false,\"error\":\"Too many concurrent connections\"}".utf8)
            )
            return
        }

        // Enforce idle deadline so stalled TCP connections cannot leak FDs or sockets indefinitely.
        let timeout = idleTimeoutSeconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout, repeating: max(5.0, timeout / 2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let idleDuration = Date().timeIntervalSince(state.lastActivityAt)
            if idleDuration >= timeout {
                let remaining = self.activeTracker.unregister(id: state.id)
                Self.cleanup(state: state)
                self.publishProgressSnapshot(remaining, generation: state.generation)
                connection.cancel()
            }
        }
        state.ioLock.withLock { state.idleTimer = timer }
        timer.resume()

        receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
    }

    nonisolated private func receiveNextChunk(
        on connection: NWConnection,
        state: StreamingUploadState,
        targetDirectory: URL
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] content, _, isComplete, error in
            guard let self else {
                Self.cleanup(state: state)
                connection.cancel()
                return
            }

            if error != nil {
                let remaining = self.activeTracker.unregister(id: state.id)
                Self.cleanup(state: state)
                self.publishProgressSnapshot(remaining, generation: state.generation)
                connection.cancel()
                return
            }

            state.lastActivityAt = Date()

            if !state.headerParsed {
                if let content, !content.isEmpty {
                    state.headerBuffer.append(content)
                }
                // Incremental O(1) sliding search for `\r\n\r\n` instead of rescanning from byte 0.
                let searchStart = max(0, state.headerScannedOffset - 3)
                let delimiter = Data("\r\n\r\n".utf8)
                let searchRange = searchStart..<state.headerBuffer.count
                guard let range = state.headerBuffer.range(of: delimiter, options: [], in: searchRange) else {
                    state.headerScannedOffset = state.headerBuffer.count
                    if isComplete || state.headerBuffer.count > 64 * 1024 {
                        let remaining = self.activeTracker.unregister(id: state.id)
                        Self.cleanup(state: state)
                        self.publishProgressSnapshot(remaining)
                        connection.cancel()
                        return
                    }
                    self.receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
                    return
                }

                let headerData = state.headerBuffer[..<range.lowerBound]
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let firstLine = lines.first ?? ""
                let parts = firstLine.split(separator: " ")
                state.method = (parts.first.map(String.init) ?? "GET").uppercased()
                state.path = parts.count > 1 ? String(parts[1]) : "/"
                state.headers = Self.parseAllHeaders(from: lines.dropFirst())
                state.headerParsed = true

                let remainder = Data(state.headerBuffer[range.upperBound...])
                state.headerBuffer.removeAll(keepingCapacity: false)

                // Route non-streaming endpoints immediately.
                if state.method == "POST", state.path.hasPrefix("/upload") {
                    guard self.beginUpload(
                        on: connection,
                        state: state,
                        targetDirectory: targetDirectory,
                        initialRemainder: remainder
                    ) else {
                        return
                    }
                } else if state.method == "POST", (state.path.hasPrefix("/api/rename") || state.path.hasPrefix("/api/delete")) {
                    switch Self.parseContentLength(from: state.headers) {
                    case .valid(let len) where len <= 64 * 1024:
                        state.contentLength = len
                        state.jsonBodyBuffer = Data()
                        state.jsonBodyBuffer?.append(remainder)
                        if Int64(state.jsonBodyBuffer?.count ?? 0) >= state.contentLength {
                            self.finishJSONAPIRequest(on: connection, state: state, targetDirectory: targetDirectory)
                            return
                        }
                    default:
                        let remaining = self.activeTracker.unregister(id: state.id)
                        self.publishProgressSnapshot(remaining)
                        self.sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Invalid JSON request\"}".utf8))
                        return
                    }
                } else {
                    self.routeReadOrManagementRequest(on: connection, state: state, targetDirectory: targetDirectory)
                    return
                }
            } else if let content, !content.isEmpty {
                if state.jsonBodyBuffer != nil {
                    state.jsonBodyBuffer?.append(content)
                    if Int64(state.jsonBodyBuffer?.count ?? 0) >= state.contentLength {
                        self.finishJSONAPIRequest(on: connection, state: state, targetDirectory: targetDirectory)
                        return
                    }
                } else if !self.appendBodyChunk(content, state: state) {
                    let remaining = self.activeTracker.unregister(id: state.id)
                    Self.cleanup(state: state)
                    self.publishProgressSnapshot(remaining)
                    self.sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
                    return
                }
            }

            if state.jsonBodyBuffer == nil && (state.receivedBodyBytes >= state.contentLength || state.multipartScanner?.isFinished == true) {
                self.finishUpload(on: connection, state: state, targetDirectory: targetDirectory)
                return
            }

            if isComplete {
                let remaining = self.activeTracker.unregister(id: state.id)
                Self.cleanup(state: state)
                self.publishProgressSnapshot(remaining)
                self.sendHTTP(
                    connection: connection,
                    status: "400 Bad Request",
                    contentType: "application/json",
                    body: Data("{\"ok\":false,\"error\":\"Incomplete request\"}".utf8)
                )
                return
            }

            self.receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
        }
    }

    // MARK: - Upload streaming (raw + multipart)

    nonisolated private func beginUpload(
        on connection: NWConnection,
        state: StreamingUploadState,
        targetDirectory: URL,
        initialRemainder: Data
    ) -> Bool {
        switch Self.parseContentLength(from: state.headers) {
        case .missing:
            let remaining = activeTracker.unregister(id: state.id)
            publishProgressSnapshot(remaining)
            sendHTTP(connection: connection, status: "411 Length Required", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Content-Length required\"}".utf8))
            return false
        case .malformed:
            let remaining = activeTracker.unregister(id: state.id)
            publishProgressSnapshot(remaining)
            sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Invalid Content-Length\"}".utf8))
            return false
        case .valid(let length):
            // Check free disk budget before accepting huge uploads (leave 64 MB safety headroom).
            if let freeBytes = (try? targetDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
               freeBytes > 0,
               length + (64 * 1024 * 1024) > freeBytes {
                let remaining = activeTracker.unregister(id: state.id)
                Self.cleanup(state: state)
                publishProgressSnapshot(remaining, generation: state.generation)
                sendHTTP(connection: connection, status: "507 Insufficient Storage", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Insufficient storage space\"}".utf8))
                return false
            }
            state.contentLength = length
        }

        if let contentType = state.headers["content-type"],
           let boundary = Self.extractMultipartBoundary(from: contentType) {
            state.multipartScanner = StreamingMultipartScanner(boundary: boundary)
        }

        let rawName = state.headers["x-file-name"]?.removingPercentEncoding
        state.fileName = Self.sanitizeFileName(rawName)
        state.startedAt = Date()

        let tempURL = targetDirectory.appendingPathComponent(".\(serverInstanceTag)-\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: tempURL)
            state.ioLock.withLock {
                state.fileHandle = handle
                state.tempURL = tempURL
            }
        } catch {
            let remaining = activeTracker.unregister(id: state.id)
            Self.cleanup(state: state)
            publishProgressSnapshot(remaining)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            return false
        }

        if !initialRemainder.isEmpty {
            if !appendBodyChunk(initialRemainder, state: state) {
                let remaining = activeTracker.unregister(id: state.id)
                Self.cleanup(state: state)
                publishProgressSnapshot(remaining)
                sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
                return false
            }
        }
        return true
    }

    nonisolated private func appendBodyChunk(_ chunk: Data, state: StreamingUploadState) -> Bool {
        let remaining = max(0, state.contentLength - state.receivedBodyBytes)
        let writeCount = Int(min(Int64(chunk.count), remaining))
        guard writeCount > 0 else { return true }
        let slice = writeCount == chunk.count ? chunk : chunk.prefix(writeCount)

        do {
            try state.ioLock.withLock {
                guard let handle = state.fileHandle else {
                    throw NSError(domain: "WiFiTransferServer", code: 499)
                }
                if let scanner = state.multipartScanner {
                    try scanner.feed(slice) { payload in
                        try handle.write(contentsOf: payload)
                    }
                    if let mpName = scanner.parsedFileName, !mpName.isEmpty {
                        state.fileName = Self.sanitizeFileName(mpName)
                    }
                } else {
                    try handle.write(contentsOf: slice)
                }
            }
            state.receivedBodyBytes += Int64(slice.count)
            let now = Date()
            if now.timeIntervalSince(state.lastProgressEmit) >= 0.15 {
                state.lastProgressEmit = now
                let elapsed = max(0.05, now.timeIntervalSince(state.startedAt))
                let speed = Double(state.receivedBodyBytes) / elapsed
                let leftBytes = max(0, state.contentLength - state.receivedBodyBytes)
                let eta: TimeInterval? = speed > 1 ? Double(leftBytes) / speed : nil
                let progress = ActiveUploadProgress(
                    id: state.id,
                    fileName: state.fileName,
                    receivedBytes: state.receivedBodyBytes,
                    totalBytes: state.contentLength,
                    bytesPerSecond: speed,
                    estimatedRemainingSeconds: eta
                )
                let snapshot = activeTracker.updateProgress(progress)
                publishProgressSnapshot(snapshot, generation: state.generation)
            }
            return true
        } catch {
            return false
        }
    }

    nonisolated private func finishUpload(on connection: NWConnection, state: StreamingUploadState, targetDirectory: URL) {
        let remaining = activeTracker.unregister(id: state.id)
        let (tempURL, finalByteSize, timer) = state.ioLock.withLock { () -> (URL?, Int64, DispatchSourceTimer?) in
            let tmr = state.idleTimer
            state.idleTimer = nil
            try? state.fileHandle?.close()
            state.fileHandle = nil
            let t = state.tempURL
            state.tempURL = nil
            let bytes = state.multipartScanner?.writtenBytes ?? state.receivedBodyBytes
            return (t, bytes, tmr)
        }
        timer?.cancel()

        guard let tempURL else {
            publishProgressSnapshot(remaining, generation: state.generation)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            return
        }

        do {
            // Resolve unique destination atomically under fileMoveLock to prevent TOCTOU collisions.
            let finalURL: URL = try fileMoveLock.withLock {
                let target = Self.uniqueDestinationURL(in: targetDirectory, fileName: state.fileName)
                try FileManager.default.moveItem(at: tempURL, to: target)
                return target
            }
            let record = UploadedFileRecord(
                fileName: finalURL.lastPathComponent,
                byteSize: finalByteSize,
                savedURL: finalURL,
                uploadedAt: Date()
            )
            publishProgressSnapshot(remaining, generation: state.generation, addedRecord: record)
            let encodedName = Self.jsonEscape(finalURL.lastPathComponent)
            sendHTTP(
                connection: connection,
                status: "200 OK",
                contentType: "application/json",
                body: Data("{\"ok\":true,\"fileName\":\"\(encodedName)\",\"byteSize\":\(finalByteSize)}".utf8)
            )
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            publishProgressSnapshot(remaining, generation: state.generation)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
        }
    }

    // MARK: - Read, Range Preview, & File Management Endpoints (P03)

    nonisolated private func routeReadOrManagementRequest(
        on connection: NWConnection,
        state: StreamingUploadState,
        targetDirectory: URL
    ) {
        let pathOnly = state.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        if (state.method == "GET" || state.method == "HEAD") && pathOnly.hasPrefix("/files/") {
            let encodedName = String(pathOnly.dropFirst("/files/".count))
            serveFileWithRange(
                on: connection,
                state: state,
                encodedName: encodedName,
                headOnly: state.method == "HEAD",
                targetDirectory: targetDirectory
            )
            return
        }

        let remaining = activeTracker.unregister(id: state.id)
        Self.cleanup(state: state)
        publishProgressSnapshot(remaining, generation: state.generation)

        if state.method == "GET" && pathOnly == "/api/files" {
            let payload = Self.listFilesJSON(in: targetDirectory)
            sendHTTP(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: payload)
            return
        }

        if state.method == "GET" && pathOnly == "/api/stats" {
            let payload = buildStatsJSON(in: targetDirectory)
            sendHTTP(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: payload)
            return
        }

        if state.method == "DELETE" && pathOnly == "/api/files" {
            guard let name = Self.queryParam(named: "name", from: state.path),
                  let safeURL = Self.resolveExistingSafeFile(named: name, in: targetDirectory) else {
                sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"File not found\"}".utf8))
                return
            }
            do {
                try FileManager.default.removeItem(at: safeURL)
                sendHTTP(connection: connection, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
            } catch {
                sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            }
            return
        }

        sendHTTP(
            connection: connection,
            status: "200 OK",
            contentType: "text/html; charset=utf-8",
            body: Data(Self.uploadPageHTML.utf8)
        )
    }

    nonisolated private func finishJSONAPIRequest(
        on connection: NWConnection,
        state: StreamingUploadState,
        targetDirectory: URL
    ) {
        let remaining = activeTracker.unregister(id: state.id)
        Self.cleanup(state: state)
        publishProgressSnapshot(remaining, generation: state.generation)

        let bodyData = state.jsonBodyBuffer ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
        let pathOnly = state.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        if pathOnly == "/api/delete" {
            guard let name = json["name"] as? String,
                  let safeURL = Self.resolveExistingSafeFile(named: name, in: targetDirectory) else {
                sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"File not found\"}".utf8))
                return
            }
            do {
                try FileManager.default.removeItem(at: safeURL)
                sendHTTP(connection: connection, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
            } catch {
                sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            }
            return
        }

        if pathOnly == "/api/rename" {
            guard let fromName = json["from"] as? String,
                  let toNameRaw = json["to"] as? String,
                  let sourceURL = Self.resolveExistingSafeFile(named: fromName, in: targetDirectory) else {
                sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Source file not found\"}".utf8))
                return
            }
            let sanitizedTarget = Self.sanitizeFileName(toNameRaw)
            let destURL = targetDirectory.appendingPathComponent(sanitizedTarget)
            if FileManager.default.fileExists(atPath: destURL.path) {
                sendHTTP(connection: connection, status: "409 Conflict", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Destination already exists\"}".utf8))
                return
            }
            do {
                try fileMoveLock.withLock {
                    try FileManager.default.moveItem(at: sourceURL, to: destURL)
                }
                sendHTTP(
                    connection: connection,
                    status: "200 OK",
                    contentType: "application/json",
                    body: Data("{\"ok\":true,\"name\":\"\(Self.jsonEscape(sanitizedTarget))\"}".utf8)
                )
            } catch {
                sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            }
            return
        }

        sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
    }

    /// Streams a file with full HTTP `Range: bytes=start-end` (`206 Partial Content`) support.
    nonisolated private func serveFileWithRange(
        on connection: NWConnection,
        state: StreamingUploadState,
        encodedName: String,
        headOnly: Bool,
        targetDirectory: URL
    ) {
        guard let decodedName = encodedName.removingPercentEncoding,
              let fileURL = Self.resolveExistingSafeFile(named: decodedName, in: targetDirectory),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value else {
            let remaining = activeTracker.unregister(id: state.id)
            publishProgressSnapshot(remaining)
            sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Not found\"}".utf8))
            return
        }

        let mimeType = Self.mimeType(for: fileURL.pathExtension)
        var start: Int64 = 0
        var end: Int64 = max(0, fileSize - 1)
        var isPartial = false

        if let rangeHeader = state.headers["range"], fileSize > 0 {
            guard let parsed = Self.parseByteRange(rangeHeader, fileSize: fileSize) else {
                let remaining = activeTracker.unregister(id: state.id)
                publishProgressSnapshot(remaining)
                let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            start = parsed.lowerBound
            end = parsed.upperBound
            isPartial = true
        }

        let contentLength: Int64 = fileSize == 0 ? 0 : (end - start + 1)
        var headerLines = [
            isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK",
            "Content-Type: \(mimeType)",
            "Accept-Ranges: bytes",
            "Content-Length: \(contentLength)",
            "Connection: close"
        ]
        if isPartial {
            headerLines.append("Content-Range: bytes \(start)-\(end)/\(fileSize)")
        }
        let headerData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        if headOnly || contentLength == 0 {
            let remaining = activeTracker.unregister(id: state.id)
            publishProgressSnapshot(remaining)
            connection.send(content: headerData, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            let remaining = activeTracker.unregister(id: state.id)
            publishProgressSnapshot(remaining)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        state.ioLock.withLock { state.fileHandle = handle }

        connection.send(content: headerData, completion: .contentProcessed { [weak self] sendError in
            guard let self, sendError == nil else {
                let remaining = self?.activeTracker.unregister(id: state.id) ?? []
                Self.cleanup(state: state)
                self?.publishProgressSnapshot(remaining)
                connection.cancel()
                return
            }
            self.streamNextDownloadChunk(on: connection, state: state, remainingBytes: contentLength)
        })
    }

    nonisolated private func streamNextDownloadChunk(
        on connection: NWConnection,
        state: StreamingUploadState,
        remainingBytes: Int64
    ) {
        guard remainingBytes > 0 else {
            let remaining = activeTracker.unregister(id: state.id)
            Self.cleanup(state: state)
            publishProgressSnapshot(remaining)
            connection.cancel()
            return
        }
        let readCount = Int(min(Int64(256 * 1024), remainingBytes))
        let chunk: Data? = state.ioLock.withLock {
            guard let handle = state.fileHandle else { return nil }
            return try? handle.read(upToCount: readCount)
        }
        guard let chunk, !chunk.isEmpty else {
            let remaining = activeTracker.unregister(id: state.id)
            Self.cleanup(state: state)
            publishProgressSnapshot(remaining)
            connection.cancel()
            return
        }
        let nextRemaining = remainingBytes - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                let remaining = self?.activeTracker.unregister(id: state.id) ?? []
                Self.cleanup(state: state)
                self?.publishProgressSnapshot(remaining)
                connection.cancel()
                return
            }
            self.streamNextDownloadChunk(on: connection, state: state, remainingBytes: nextRemaining)
        })
    }

    // MARK: - Helpers

    nonisolated private func publishProgressSnapshot(
        _ uploads: [ActiveUploadProgress],
        generation: UInt64? = nil,
        addedRecord: UploadedFileRecord? = nil
    ) {
        let totalSpeed = uploads.reduce(0.0) { $0 + $1.bytesPerSecond }
        let primary = uploads.first
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let generation, self.serverGeneration != generation {
                return
            }
            self.activeUploads = uploads
            self.activeUpload = primary
            self.currentThroughputBytesPerSecond = totalSpeed
            if let addedRecord {
                self.uploadedFiles.insert(addedRecord, at: 0)
            }
        }
    }

    nonisolated private static func cleanup(state: StreamingUploadState) {
        let timer: DispatchSourceTimer? = state.ioLock.withLock {
            let t = state.idleTimer
            state.idleTimer = nil
            try? state.fileHandle?.close()
            state.fileHandle = nil
            if let tempURL = state.tempURL {
                state.tempURL = nil
                try? FileManager.default.removeItem(at: tempURL)
            }
            return t
        }
        timer?.cancel()
    }

    nonisolated private static func cleanupStalePartFiles(in directory: URL, tag: String) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        let now = Date()
        for url in urls where url.pathExtension == "part" && url.lastPathComponent.hasPrefix(".") {
            let isOwned = url.lastPathComponent.hasPrefix(".\(tag)-")
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let isStale = mtime.map { now.timeIntervalSince($0) > 3600 } ?? true
            if isOwned || isStale {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    nonisolated private static func sanitizeFileName(_ raw: String?) -> String {
        let fallback = "upload-\(Int(Date().timeIntervalSince1970)).mp4"
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return fallback
        }
        text = text.replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "/")
        var name = URL(fileURLWithPath: text).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        let cleaned = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0 != "/" })
        return cleaned.isEmpty ? fallback : cleaned
    }

    nonisolated private static func resolveExistingSafeFile(named rawName: String, in directory: URL) -> URL? {
        guard !rawName.isEmpty, !rawName.contains("\0"), !rawName.contains("/"), !rawName.contains("\\"),
              rawName != ".", rawName != "..", !rawName.hasPrefix(".") else {
            return nil
        }
        let candidate = directory.appendingPathComponent(rawName)
        let stdDir = directory.standardizedFileURL.path
        let stdCandidate = candidate.standardizedFileURL.path
        guard stdCandidate.hasPrefix(stdDir + "/"),
              FileManager.default.fileExists(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    nonisolated private static func uniqueDestinationURL(in directory: URL, fileName: String) -> URL {
        var candidate = directory.appendingPathComponent(fileName)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let base = URL(fileURLWithPath: fileName)
            let stem = base.deletingPathExtension().lastPathComponent
            let ext = base.pathExtension
            let next = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        }
        return candidate
    }

    nonisolated private static func listFilesJSON(in directory: URL) -> Data {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let items: [[String: Any]] = urls.compactMap { url in
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard vals?.isRegularFile == true else { return nil }
            let encoded = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.lastPathComponent
            return [
                "name": url.lastPathComponent,
                "size": vals?.fileSize ?? 0,
                "modifiedAt": vals?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                "mimeType": mimeType(for: url.pathExtension),
                "url": "/files/\(encoded)"
            ]
        }.sorted { ($0["modifiedAt"] as? Double ?? 0) > ($1["modifiedAt"] as? Double ?? 0) }
        return (try? JSONSerialization.data(withJSONObject: ["ok": true, "files": items])) ?? Data("{\"ok\":true,\"files\":[]}".utf8)
    }

    nonisolated private func buildStatsJSON(in directory: URL) -> Data {
        let uploads = activeTracker.snapshotProgress()
        let speed = uploads.reduce(0.0) { $0 + $1.bytesPerSecond }
        let freeSpace = (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let payload: [String: Any] = [
            "ok": true,
            "throughputBytesPerSecond": speed,
            "freeDiskBytes": freeSpace,
            "activeUploads": uploads.map { u -> [String: Any] in
                [
                    "fileName": u.fileName,
                    "receivedBytes": u.receivedBytes,
                    "totalBytes": u.totalBytes,
                    "fraction": u.fraction,
                    "bytesPerSecond": u.bytesPerSecond,
                    "etaSeconds": u.estimatedRemainingSeconds ?? -1
                ]
            }
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":true}".utf8)
    }

    nonisolated private func sendHTTP(
        connection: NWConnection,
        status: String,
        contentType: String,
        body: Data
    ) {
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func parseAllHeaders<S: Sequence>(from lines: S) -> [String: String] where S.Element == String {
        var result: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    nonisolated private static func parseContentLength(from headers: [String: String]) -> ParsedContentLength {
        guard let raw = headers["content-length"] else {
            return .missing
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Int64(trimmed), value >= 0 else {
            return .malformed
        }
        return .valid(value)
    }

    nonisolated private static func extractMultipartBoundary(from contentType: String) -> String? {
        guard contentType.lowercased().contains("multipart/form-data") else { return nil }
        for part in contentType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                let raw = String(trimmed.dropFirst("boundary=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                return raw.isEmpty ? nil : raw
            }
        }
        return nil
    }

    nonisolated private static func parseByteRange(_ header: String, fileSize: Int64) -> ClosedRange<Int64>? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let startStr = bounds[0].trimmingCharacters(in: .whitespaces)
        let endStr = bounds[1].trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffixLen = Int64(endStr), suffixLen > 0 else { return nil }
            let start = max(0, fileSize - suffixLen)
            return start...(fileSize - 1)
        }
        guard let start = Int64(startStr), start >= 0, start < fileSize else { return nil }
        if endStr.isEmpty {
            return start...(fileSize - 1)
        }
        guard let end = Int64(endStr), end >= start else { return nil }
        return start...min(fileSize - 1, end)
    }

    nonisolated private static func queryParam(named name: String, from path: String) -> String? {
        guard let comps = URLComponents(string: "http://localhost" + path) else { return nil }
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }

    nonisolated private static func jsonEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    nonisolated private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "srt": return "application/x-subrip"
        case "vtt": return "text/vtt"
        case "ass", "ssa": return "text/plain; charset=utf-8"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }

    nonisolated private static func localWiFiIPAddress() -> String? {
        #if canImport(Darwin)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        let priority = ["en0": 0, "en1": 1, "en2": 2, "bridge100": 3]
        var best: (rank: Int, ip: String)?

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let flags = interface.ifa_flags
            let isUpAndRunning = (flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            guard isUpAndRunning, !isLoopback,
                  let ifaAddr = interface.ifa_addr,
                  let ifaName = interface.ifa_name else {
                continue
            }

            guard ifaAddr.pointee.sa_family == UInt8(AF_INET),
                  ifaAddr.pointee.sa_len > 0 else {
                continue
            }

            let name = String(cString: ifaName)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                ifaAddr,
                socklen_t(ifaAddr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }

            let rank = priority[name] ?? 99
            if best == nil || rank < best!.rank {
                best = (rank, ip)
                if rank == 0 { break }
            }
        }
        return best?.ip
        #else
        return nil
        #endif
    }

    nonisolated private static let uploadPageHTML = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
      <meta charset="utf-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1" />
      <title>Plozz Wi-Fi 无线传输</title>
      <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 0; padding: 24px; background: #f5f5f7; color: #1d1d1f; }
        .wrap { max-width: 720px; margin: 20px auto; display: grid; gap: 18px; }
        .card { background: #fff; border-radius: 20px; padding: 24px; box-shadow: 0 10px 28px rgba(0,0,0,.07); }
        h1 { margin: 0 0 6px; font-size: 22px; }
        h2 { margin: 0 0 12px; font-size: 16px; }
        p { color: #6e6e73; margin: 0 0 16px; font-size: 13px; }
        .drop { display: block; border: 2px dashed #007aff; border-radius: 16px; padding: 34px 20px; text-align: center; cursor: pointer; background: #f0f7ff; transition: .15s; }
        .drop.dragover { background: #dceeff; border-color: #0051c7; }
        .queue, .files { display: grid; gap: 10px; margin-top: 14px; }
        .row { display: flex; align-items: center; gap: 10px; padding: 10px 12px; border-radius: 12px; background: #f5f5f7; font-size: 13px; }
        .row .name { flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-weight: 500; }
        .meta { color: #6e6e73; font-size: 12px; white-space: nowrap; }
        progress { width: 120px; height: 8px; }
        button { border: 0; border-radius: 8px; padding: 5px 10px; font-size: 12px; cursor: pointer; background: #e5e5ea; color: #1d1d1f; }
        button.danger { background: #ffe5e5; color: #d70015; }
        a.btn { text-decoration: none; border-radius: 8px; padding: 5px 10px; font-size: 12px; background: #e8f2ff; color: #0066cc; }
      </style>
    </head>
    <body>
      <div class="wrap">
        <div class="card">
          <h1>Plozz Wi-Fi 无线传片（流式直写）</h1>
          <p>支持多文件队列、4K 大视频流式传输、实时速率/剩余时间、在线预览、重命名与删除。</p>
          <label id="dropZone" class="drop">
            <input id="fileInput" type="file" multiple style="display:none" />
            点击选择多个文件或直接拖拽到此处
          </label>
          <div id="queue" class="queue"></div>
        </div>
        <div class="card">
          <h2>本机媒体库文件</h2>
          <div id="files" class="files">加载中…</div>
        </div>
      </div>
      <script>
        const input = document.getElementById('fileInput');
        const dropZone = document.getElementById('dropZone');
        const queueEl = document.getElementById('queue');
        const filesEl = document.getElementById('files');
        const queue = [];
        let uploading = false;

        function fmtBytes(n) {
          if (n < 1024) return n + ' B';
          if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
          if (n < 1073741824) return (n / 1048576).toFixed(1) + ' MB';
          return (n / 1073741824).toFixed(2) + ' GB';
        }
        function fmtETA(sec) {
          if (!isFinite(sec) || sec < 0) return '--';
          const s = Math.ceil(sec);
          return s < 60 ? s + 's' : Math.floor(s / 60) + 'm' + (s % 60) + 's';
        }

        function enqueueFiles(fileList) {
          for (const file of fileList) {
            const row = document.createElement('div');
            row.className = 'row';
            row.innerHTML = '<span class="name"></span><progress value="0" max="100"></progress><span class="meta">等待中</span>';
            row.querySelector('.name').textContent = file.name;
            queueEl.prepend(row);
            queue.push({ file, row });
          }
          if (!uploading) processQueue();
        }

        async function processQueue() {
          uploading = true;
          while (queue.length > 0) {
            const item = queue.shift();
            const bar = item.row.querySelector('progress');
            const meta = item.row.querySelector('.meta');
            const startedAt = performance.now();
            try {
              await new Promise((resolve, reject) => {
                const xhr = new XMLHttpRequest();
                xhr.open('POST', '/upload');
                xhr.setRequestHeader('X-File-Name', encodeURIComponent(item.file.name));
                xhr.upload.onprogress = (e) => {
                  if (!e.lengthComputable) return;
                  const pct = Math.round((e.loaded / e.total) * 100);
                  const elapsed = Math.max(0.1, (performance.now() - startedAt) / 1000);
                  const bps = e.loaded / elapsed;
                  const eta = (e.total - e.loaded) / Math.max(1, bps);
                  bar.value = pct;
                  meta.textContent = pct + '% · ' + fmtBytes(bps) + '/s · ETA ' + fmtETA(eta);
                };
                xhr.onload = () => xhr.status >= 200 && xhr.status < 300 ? resolve() : reject(new Error(xhr.status));
                xhr.onerror = () => reject(new Error('network'));
                xhr.send(item.file);
              });
              bar.value = 100;
              meta.textContent = '已完成';
              loadFiles();
            } catch (err) {
              meta.textContent = '失败: ' + err.message;
            }
          }
          uploading = false;
        }

        async function loadFiles() {
          try {
            const res = await fetch('/api/files');
            const data = await res.json();
            filesEl.innerHTML = '';
            if (!data.files || data.files.length === 0) {
              filesEl.textContent = '暂无文件';
              return;
            }
            for (const f of data.files) {
              const row = document.createElement('div');
              row.className = 'row';
              const nameEl = document.createElement('span');
              nameEl.className = 'name';
              nameEl.textContent = f.name;
              const sizeEl = document.createElement('span');
              sizeEl.className = 'meta';
              sizeEl.textContent = fmtBytes(f.size);
              const dl = document.createElement('a');
              dl.className = 'btn';
              dl.href = f.url;
              dl.target = '_blank';
              dl.textContent = '预览/下载';
              const ren = document.createElement('button');
              ren.textContent = '重命名';
              ren.onclick = async () => {
                const next = prompt('输入新文件名：', f.name);
                if (!next || next === f.name) return;
                await fetch('/api/rename', { method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({from: f.name, to: next}) });
                loadFiles();
              };
              const del = document.createElement('button');
              del.className = 'danger';
              del.textContent = '删除';
              del.onclick = async () => {
                if (!confirm('确认删除 ' + f.name + '？')) return;
                await fetch('/api/files?name=' + encodeURIComponent(f.name), { method: 'DELETE' });
                loadFiles();
              };
              row.append(nameEl, sizeEl, dl, ren, del);
              filesEl.append(row);
            }
          } catch (_) {
            filesEl.textContent = '加载失败';
          }
        }

        input.addEventListener('change', (e) => enqueueFiles(e.target.files));
        dropZone.addEventListener('dragover', (e) => { e.preventDefault(); dropZone.classList.add('dragover'); });
        dropZone.addEventListener('dragleave', () => dropZone.classList.remove('dragover'));
        dropZone.addEventListener('drop', (e) => {
          e.preventDefault();
          dropZone.classList.remove('dragover');
          enqueueFiles(e.dataTransfer.files);
        });
        loadFiles();
      </script>
    </body>
    </html>
    """
}
