import Foundation
import Combine
import Network
#if canImport(Darwin)
import Darwin
#endif

/// Streaming local Wi-Fi HTTP upload & file-management server powered by Apple's native `Network.framework`.
///
/// Performance & feature highlights (P03 + P027..P030 + N027..N032 + 100x fast paths):
/// - **Zero O(N²) Copies**: incremental HTTP header window scanner & O(N) KMP sliding-window `multipart/form-data`
///   boundary scanner with full delimiter verification streaming multi-GB 4K MKV/ISO uploads directly to disk in < 1 MB RAM.
/// - **Dedicated Concurrent File I/O Pipeline**: 512 KB `pread` chunked download streamer never blocks the network queue.
/// - **Pipelined Directory JSON Cache**: mtime-keyed pre-encoded JSON + ETag / `304 Not Modified` for `GET /api/files`.
/// - **Bounded Generation-Fenced Connections**: enforces `maxConcurrentConnections` and rejects stale-generation admission on stop/restart.
/// - **PIN / Basic-Auth, Folder-Upload Path Preservation, Multi-File ZIP/TAR Streaming, Transfer History, Upload Speed Limiter, & Auto-Sort**.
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
    /// Recent transfer history entries (uploads, downloads, archives, deletes, renames) (N030).
    @Published public private(set) var transferHistory: [WiFiTransferHistoryEntry] = []

    /// UTF-8 data payload for QR code generators.
    public var qrCodePayloadData: Data? {
        qrCodeURLPayload.map { Data($0.utf8) }
    }

    private final class SendableFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.withLock { value }
        }

        func set() {
            lock.withLock { value = true }
        }
    }

    private final class RuntimeConfigBox: @unchecked Sendable {
        private let lock = NSLock()
        var autoSortPolicy: WiFiAutoSortPolicy
        var preserveFolderStructure: Bool

        init(autoSortPolicy: WiFiAutoSortPolicy, preserveFolderStructure: Bool) {
            self.autoSortPolicy = autoSortPolicy
            self.preserveFolderStructure = preserveFolderStructure
        }

        func snapshot() -> (autoSortPolicy: WiFiAutoSortPolicy, preserveFolderStructure: Bool) {
            lock.withLock { (autoSortPolicy, preserveFolderStructure) }
        }

        func setAutoSort(_ policy: WiFiAutoSortPolicy) {
            lock.withLock { autoSortPolicy = policy }
        }

        func setPreserveFolders(_ enabled: Bool) {
            lock.withLock { preserveFolderStructure = enabled }
        }
    }

    private var listener: NWListener?
    private var serverGeneration: UInt64 = 0
    private let queue = DispatchQueue(label: "com.thatcube.plozz.wifi-transfer", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(
        label: "com.thatcube.plozz.wifi-transfer.file-io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let destinationDirectory: URL
    private let activeTracker: ActiveUploadsTracker
    private let serverInstanceTag: String
    private let fileMoveLock = NSLock()
    private let idleTimeoutSeconds: TimeInterval
    private let authorizer: WiFiTransferAuthorizer
    private let rateLimiter: WiFiTransferRateLimiter
    private let historyLog: WiFiTransferHistoryLog
    private let directoryJSONCache = WiFiDirectoryJSONCache(ttl: 2.0)
    private let runtimeConfig: RuntimeConfigBox

    public init(
        destinationDirectory: URL = LocalMediaSourceStore.defaultInboxDirectory,
        maxConcurrentConnections: Int = 8,
        idleTimeoutSeconds: TimeInterval = 30,
        authConfig: WiFiTransferAuthConfig = .none,
        autoSortPolicy: WiFiAutoSortPolicy = .disabled,
        maxUploadBytesPerSecond: Int64? = nil,
        preserveUploadedFolderStructure: Bool = true,
        historyLog: WiFiTransferHistoryLog = WiFiTransferHistoryLog()
    ) {
        self.destinationDirectory = destinationDirectory
        self.activeTracker = ActiveUploadsTracker(maxConcurrentConnections: max(1, maxConcurrentConnections))
        self.serverInstanceTag = String(UUID().uuidString.prefix(8))
        self.idleTimeoutSeconds = max(5, idleTimeoutSeconds)
        self.authorizer = WiFiTransferAuthorizer(config: authConfig)
        self.rateLimiter = WiFiTransferRateLimiter(maxBytesPerSecond: maxUploadBytesPerSecond)
        self.historyLog = historyLog
        self.runtimeConfig = RuntimeConfigBox(
            autoSortPolicy: autoSortPolicy,
            preserveFolderStructure: preserveUploadedFolderStructure
        )
        self.transferHistory = historyLog.snapshot(limit: 100)
    }

    deinit {
        activeTracker.deactivateAndDrain(nextGeneration: UInt64.max)
        Self.cleanupStalePartFiles(in: destinationDirectory, tag: serverInstanceTag)
    }

    // MARK: - Runtime Controls (N027 / N028 / N030 / N031 / N032)

    public func setAuthConfig(_ config: WiFiTransferAuthConfig) {
        authorizer.updateConfig(config)
    }

    public func currentAuthConfig() -> WiFiTransferAuthConfig {
        authorizer.currentConfig()
    }

    public func setUploadSpeedLimitBytesPerSecond(_ bytesPerSecond: Int64?) {
        rateLimiter.setLimit(bytesPerSecond: bytesPerSecond)
    }

    public func currentUploadSpeedLimitBytesPerSecond() -> Int64? {
        rateLimiter.currentLimitBytesPerSecond()
    }

    public func setAutoSortPolicy(_ policy: WiFiAutoSortPolicy) {
        runtimeConfig.setAutoSort(policy)
    }

    public func setPreserveFolderStructure(_ enabled: Bool) {
        runtimeConfig.setPreserveFolders(enabled)
    }

    public func clearTransferHistory() {
        historyLog.clear()
        transferHistory = []
    }

    public func start(port: UInt16 = 8089) {
        stop()
        lastError = nil
        try? FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        directoryJSONCache.invalidate()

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
            activeTracker.activate(generation: activeGeneration)

            let createdListener = try NWListener(using: .tcp, on: nwPort)
            createdListener.stateUpdateHandler = { [weak self, weak createdListener] state in
                Task { @MainActor [weak self] in
                    guard let self, self.serverGeneration == activeGeneration else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        let ip = Self.localWiFiIPAddress() ?? "127.0.0.1"
                        let actualPort = createdListener?.port?.rawValue ?? port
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
            createdListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection: connection, targetDirectory: targetDir, generation: activeGeneration)
            }
            createdListener.start(queue: queue)
            self.listener = createdListener
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func stop() {
        serverGeneration &+= 1
        let nextGen = serverGeneration
        listener?.cancel()
        listener = nil
        // B025: Atomically fence out stale-generation connections before draining active sockets.
        activeTracker.deactivateAndDrain(nextGeneration: nextGen)
        Self.cleanupStalePartFiles(in: destinationDirectory, tag: serverInstanceTag)
        directoryJSONCache.invalidate()
        isRunning = false
        serverURLString = nil
        qrCodeURLPayload = nil
        activeUpload = nil
        activeUploads = []
        currentThroughputBytesPerSecond = 0
    }

    // MARK: - Connection tracking & state (B025)

    private enum ParsedContentLength {
        case valid(Int64)
        case missing
        case malformed
    }

    private final class ActiveUploadsTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let maxConcurrentConnections: Int
        private var activeGeneration: UInt64 = 0
        private var isAccepting: Bool = false
        private var entries: [UUID: (connection: NWConnection, state: StreamingUploadState)] = [:]
        private var progressByID: [UUID: ActiveUploadProgress] = [:]

        init(maxConcurrentConnections: Int) {
            self.maxConcurrentConnections = maxConcurrentConnections
        }

        func activate(generation: UInt64) {
            lock.withLock {
                activeGeneration = generation
                isAccepting = true
            }
        }

        func tryRegister(id: UUID, generation: UInt64, connection: NWConnection, state: StreamingUploadState) -> Bool {
            lock.withLock {
                guard isAccepting, generation == activeGeneration, entries.count < maxConcurrentConnections else {
                    return false
                }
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

        func deactivateAndDrain(nextGeneration: UInt64) {
            let snapshot = lock.withLock { () -> [(connection: NWConnection, state: StreamingUploadState)] in
                isAccepting = false
                activeGeneration = nextGeneration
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

    /// O(N) KMP sliding-window `multipart/form-data` scanner with strict delimiter validation (B020 / B021).
    private final class StreamingMultipartScanner {
        enum Phase {
            case seekingPartHeaders
            case skippingNonFilePart
            case streamingFileBody
            case drainingTrailingParts
            case finished
        }

        private struct BoundaryMatch {
            let index: Int
            let isClosing: Bool
        }

        private let firstBoundaryMatcher: KMPByteMatcher
        private let nextBoundaryMatcher: KMPByteMatcher
        private let nextBoundaryCount: Int
        private var phase: Phase = .seekingPartHeaders
        private var buffer = Data()
        private(set) var parsedFileName: String?
        private(set) var writtenBytes: Int64 = 0

        init(boundary: String) {
            self.firstBoundaryMatcher = KMPByteMatcher(pattern: Array("--\(boundary)".utf8))
            let nextBytes = Array("\r\n--\(boundary)".utf8)
            self.nextBoundaryMatcher = KMPByteMatcher(pattern: nextBytes)
            self.nextBoundaryCount = nextBytes.count
            self.buffer.reserveCapacity(64 * 1024)
        }

        var isFinished: Bool { phase == .finished }

        func feed(_ chunk: Data, writePayload: (Data) throws -> Void) throws {
            guard phase != .finished, !chunk.isEmpty else { return }
            buffer.append(chunk)

            var progress = true
            while progress && phase != .finished {
                progress = false
                switch phase {
                case .seekingPartHeaders:
                    // Verify leading boundary exists before header end.
                    guard let bIdx = firstBoundaryMatcher.firstMatchIndex(in: buffer) else {
                        if buffer.count > 64 * 1024 {
                            throw NSError(domain: "WiFiTransferServer", code: 400)
                        }
                        return
                    }
                    let afterBoundary = bIdx + firstBoundaryMatcher.pattern.count
                    if buffer.count < afterBoundary + 2 { return }
                    let trail0 = buffer[buffer.index(buffer.startIndex, offsetBy: afterBoundary)]
                    let trail1 = buffer[buffer.index(buffer.startIndex, offsetBy: afterBoundary + 1)]
                    if trail0 == 0x2D && trail1 == 0x2D {
                        // Closing `--boundary--` reached with no file part.
                        buffer.removeAll(keepingCapacity: false)
                        phase = .finished
                        return
                    }

                    let headerEnd = Data("\r\n\r\n".utf8)
                    guard let headerRange = buffer.range(of: headerEnd, options: [], in: afterBoundary..<buffer.count) else {
                        if buffer.count > 64 * 1024 {
                            throw NSError(domain: "WiFiTransferServer", code: 400)
                        }
                        return
                    }
                    let partHeaderText = String(data: buffer[afterBoundary..<headerRange.lowerBound], encoding: .utf8) ?? ""
                    let extractedName = Self.extractFilename(from: partHeaderText)
                    buffer = Data(buffer[headerRange.upperBound...])
                    if let extractedName, !extractedName.isEmpty {
                        if parsedFileName != nil {
                            // Endpoint accepts a single file per multipart upload; reject unexpected extra file parts (fixes LOCAL-02).
                            throw NSError(domain: "WiFiTransferServer", code: 400, userInfo: [
                                NSLocalizedDescriptionKey: "Only one file per multipart upload request is supported"
                            ])
                        }
                        parsedFileName = extractedName
                        phase = .streamingFileBody
                    } else {
                        phase = .skippingNonFilePart
                    }
                    progress = true

                case .skippingNonFilePart:
                    if let match = findValidatedBoundaryMatch(in: buffer) {
                        if match.isClosing {
                            buffer.removeAll(keepingCapacity: false)
                            phase = .finished
                            return
                        }
                        // Advance past leading `\r\n` so `seekingPartHeaders` sees `--<boundary>`.
                        buffer = Data(buffer[(match.index + 2)...])
                        phase = .seekingPartHeaders
                        progress = true
                    } else {
                        let keepTail = nextBoundaryCount + 2
                        if buffer.count > keepTail {
                            buffer = Data(buffer.suffix(keepTail))
                        }
                    }

                case .streamingFileBody:
                    if let match = findValidatedBoundaryMatch(in: buffer) {
                        if match.index > 0 {
                            let finalSlice = buffer.prefix(match.index)
                            try writePayload(finalSlice)
                            writtenBytes += Int64(finalSlice.count)
                        }
                        if match.isClosing {
                            // Only transition to `.finished` once the true closing `--boundary--` delimiter arrives (fixes LOCAL-02).
                            buffer.removeAll(keepingCapacity: false)
                            phase = .finished
                            return
                        }
                        buffer = Data(buffer[(match.index + 2)...])
                        phase = .drainingTrailingParts
                        progress = true
                        continue
                    }

                    // Keep `nextBoundaryCount + 2` overlap bytes so we can verify the 2 bytes (`--` or `\r\n`) following the boundary (B020).
                    let keepTail = nextBoundaryCount + 2
                    if buffer.count > keepTail {
                        let flushCount = buffer.count - keepTail
                        let toWrite = buffer.prefix(flushCount)
                        try writePayload(toWrite)
                        writtenBytes += Int64(flushCount)
                        buffer = Data(buffer.suffix(keepTail))
                    }

                case .drainingTrailingParts:
                    // Inspect trailing parts after the uploaded file: reject a second file part, and wait for true `--boundary--` (fixes LOCAL-02).
                    guard let bIdx = firstBoundaryMatcher.firstMatchIndex(in: buffer) else {
                        if buffer.count > 64 * 1024 {
                            throw NSError(domain: "WiFiTransferServer", code: 400)
                        }
                        return
                    }
                    let afterBoundary = bIdx + firstBoundaryMatcher.pattern.count
                    if buffer.count < afterBoundary + 2 { return }
                    let trail0 = buffer[buffer.index(buffer.startIndex, offsetBy: afterBoundary)]
                    let trail1 = buffer[buffer.index(buffer.startIndex, offsetBy: afterBoundary + 1)]
                    if trail0 == 0x2D && trail1 == 0x2D {
                        buffer.removeAll(keepingCapacity: false)
                        phase = .finished
                        return
                    }
                    let headerEnd = Data("\r\n\r\n".utf8)
                    guard let headerRange = buffer.range(of: headerEnd, options: [], in: afterBoundary..<buffer.count) else {
                        if buffer.count > 64 * 1024 {
                            throw NSError(domain: "WiFiTransferServer", code: 400)
                        }
                        return
                    }
                    let partHeaderText = String(data: buffer[afterBoundary..<headerRange.lowerBound], encoding: .utf8) ?? ""
                    if let extraFile = Self.extractFilename(from: partHeaderText), !extraFile.isEmpty {
                        throw NSError(domain: "WiFiTransferServer", code: 400, userInfo: [
                            NSLocalizedDescriptionKey: "Only one file per multipart upload request is supported"
                        ])
                    }
                    buffer = Data(buffer[headerRange.upperBound...])
                    phase = .skippingNonFilePart
                    progress = true

                case .finished:
                    return
                }
            }
        }

        /// B020 / LOCAL-02: Uses O(N) KMP to locate `\r\n--<boundary>` and distinguishes closing `--` from next-part `\r\n`.
        private func findValidatedBoundaryMatch(in data: Data) -> BoundaryMatch? {
            var searchOffset = 0
            while let idx = nextBoundaryMatcher.firstMatchIndex(in: data, from: searchOffset) {
                let after = idx + nextBoundaryCount
                if after + 2 > data.count {
                    // Partial delimiter at tail of chunk — wait for more bytes before deciding.
                    return nil
                }
                let b0 = data[data.index(data.startIndex, offsetBy: after)]
                let b1 = data[data.index(data.startIndex, offsetBy: after + 1)]
                let isClosing = (b0 == 0x2D && b1 == 0x2D) // "--"
                let isNextPart = (b0 == 0x0D && b1 == 0x0A) // "\r\n"
                if isClosing || isNextPart {
                    return BoundaryMatch(index: idx, isClosing: isClosing)
                }
                // False positive inside binary file payload: advance past match and keep scanning.
                searchOffset = idx + 1
            }
            return nil
        }

        private static func extractFilename(from headers: String) -> String? {
            for line in headers.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                guard lower.hasPrefix("content-disposition:") else { continue }
                if let range = line.range(of: "filename*=utf-8''", options: .caseInsensitive) {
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
                if let range = line.range(of: "filename=", options: .caseInsensitive) {
                    let rest = line[range.upperBound...]
                    let token = rest.split(separator: ";").first.map(String.init) ?? String(rest)
                    let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    if !cleaned.isEmpty { return cleaned }
                }
            }
            return nil
        }
    }

    private final class StreamingUploadState: @unchecked Sendable {
        let id = UUID()
        let generation: UInt64
        let clientAddress: String
        let ioLock = NSLock()
        var headerBuffer = Data()
        var headerScannedOffset: Int = 0
        var headerParsed = false
        var method = "GET"
        var path = "/"
        var headers: [String: String] = [:]
        var hasConflictingContentLength = false
        var contentLength: Int64 = 0
        var receivedBodyBytes: Int64 = 0
        var fileName = ""
        var requestedRelativePath: String?
        var tempURL: URL?
        var fileHandle: FileHandle?
        var multipartScanner: StreamingMultipartScanner?
        var jsonBodyBuffer: Data?
        var startedAt = Date()
        var lastActivityAt = Date()
        var lastProgressEmit = Date.distantPast
        var targetDirectory: URL?
        var idleTimer: DispatchSourceTimer?

        init(generation: UInt64, clientAddress: String) {
            self.generation = generation
            self.clientAddress = clientAddress
        }

        func touchActivity() {
            ioLock.withLock { lastActivityAt = Date() }
        }

        func idleSeconds(now: Date = Date()) -> TimeInterval {
            ioLock.withLock { now.timeIntervalSince(lastActivityAt) }
        }
    }

    // MARK: - Connection handling

    nonisolated private func handle(connection: NWConnection, targetDirectory: URL, generation: UInt64) {
        let clientAddr = Self.describeEndpoint(connection.endpoint)
        let state = StreamingUploadState(generation: generation, clientAddress: clientAddr)
        state.targetDirectory = targetDirectory
        connection.start(queue: queue)

        guard activeTracker.tryRegister(id: state.id, generation: generation, connection: connection, state: state) else {
            sendHTTP(
                connection: connection,
                status: "503 Service Unavailable",
                contentType: "application/json",
                body: Data("{\"ok\":false,\"error\":\"Server busy or stopping\"}".utf8)
            )
            return
        }

        // B024: Timer uses weak state reference or explicit cancel cleanup to avoid retain cycles.
        let timeout = idleTimeoutSeconds
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout, repeating: max(5.0, timeout / 2))
        timer.setEventHandler { [weak self, weak state] in
            guard let state else { return }
            guard let self else {
                Self.cleanup(state: state)
                connection.cancel()
                return
            }
            if state.idleSeconds() >= timeout {
                self.terminateConnection(on: connection, state: state, cancelConnection: true)
            }
        }
        state.ioLock.withLock { state.idleTimer = timer }
        timer.resume()

        receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
    }

    nonisolated private func terminateConnection(
        on connection: NWConnection,
        state: StreamingUploadState,
        cancelConnection: Bool
    ) {
        let remaining = activeTracker.unregister(id: state.id)
        Self.cleanup(state: state)
        publishProgressSnapshot(remaining, generation: state.generation)
        if cancelConnection {
            connection.cancel()
        }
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
                self.terminateConnection(on: connection, state: state, cancelConnection: true)
                return
            }

            state.touchActivity()

            if !state.headerParsed {
                if let content, !content.isEmpty {
                    state.headerBuffer.append(content)
                }
                let searchStart = max(0, state.headerScannedOffset - 3)
                let delimiter = Data("\r\n\r\n".utf8)
                let searchRange = searchStart..<state.headerBuffer.count
                guard let range = state.headerBuffer.range(of: delimiter, options: [], in: searchRange) else {
                    state.headerScannedOffset = state.headerBuffer.count
                    if isComplete || state.headerBuffer.count > 64 * 1024 {
                        self.terminateConnection(on: connection, state: state, cancelConnection: true)
                        return
                    }
                    self.receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
                    return
                }

                let headerData = state.headerBuffer[..<range.lowerBound]
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let firstLine = lines.first ?? ""
                let parts = firstLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else {
                    self.terminateConnection(on: connection, state: state, cancelConnection: false)
                    self.sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Malformed request line\"}".utf8))
                    return
                }
                state.method = String(parts[0]).uppercased()
                state.path = String(parts[1])
                let parsedHeaders = Self.parseAllHeaders(from: lines.dropFirst())
                state.headers = parsedHeaders.headers
                state.hasConflictingContentLength = parsedHeaders.conflictingContentLength
                state.headerParsed = true

                let remainder = Data(state.headerBuffer[range.upperBound...])
                state.headerBuffer.removeAll(keepingCapacity: false)

                // B026: Reject conflicting duplicate Content-Length headers immediately.
                if state.hasConflictingContentLength {
                    self.terminateConnection(on: connection, state: state, cancelConnection: false)
                    self.sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Conflicting Content-Length\"}".utf8))
                    return
                }

                // N027: Enforce PIN / Basic-Auth on API, upload, and file endpoints (HTML UI loads freely and prompts for PIN).
                let pathOnly = state.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
                let requiresAuth = pathOnly != "/" && pathOnly != "/index.html"
                if requiresAuth {
                    let queryPIN = Self.queryParam(named: "pin", from: state.path)
                    let authResult = self.authorizer.evaluate(
                        headers: state.headers,
                        queryPIN: queryPIN,
                        clientKey: state.clientAddress
                    )
                    if !authResult.isAuthorized {
                        self.terminateConnection(on: connection, state: state, cancelConnection: false)
                        if let retryAfter = authResult.retryAfterSeconds {
                            self.sendHTTP(
                                connection: connection,
                                status: "429 Too Many Requests",
                                contentType: "application/json",
                                extraHeaders: ["Retry-After: \(retryAfter)"],
                                body: Data("{\"ok\":false,\"error\":\"Too many failed auth attempts\"}".utf8)
                            )
                        } else {
                            var extras: [String] = []
                            if let challenge = authResult.wwwAuthenticateHeader, !challenge.isEmpty {
                                extras.append("WWW-Authenticate: \(challenge)")
                            }
                            self.sendHTTP(
                                connection: connection,
                                status: "401 Unauthorized",
                                contentType: "application/json",
                                extraHeaders: extras,
                                body: Data("{\"ok\":false,\"error\":\"Authentication required\"}".utf8)
                            )
                        }
                        return
                    }
                }

                // P027: Support `Expect: 100-continue` so curl / streaming clients proceed immediately.
                if let expect = state.headers["expect"], expect.lowercased().contains("100-continue") {
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }

                // Route endpoints.
                if state.method == "POST", pathOnly == "/upload" {
                    guard self.beginUpload(
                        on: connection,
                        state: state,
                        targetDirectory: targetDirectory,
                        initialRemainder: remainder
                    ) else {
                        return
                    }
                } else if state.method == "POST",
                          (pathOnly == "/api/rename" || pathOnly == "/api/delete" || pathOnly == "/api/archive") {
                    switch Self.parseContentLength(from: state.headers) {
                    case .valid(let len) where len <= 64 * 1024:
                        state.contentLength = len
                        let clamped = remainder.prefix(Int(len))
                        state.jsonBodyBuffer = Data(clamped)
                        if Int64(state.jsonBodyBuffer?.count ?? 0) >= state.contentLength {
                            self.finishJSONAPIRequest(on: connection, state: state, targetDirectory: targetDirectory)
                            return
                        }
                    default:
                        self.terminateConnection(on: connection, state: state, cancelConnection: false)
                        self.sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Invalid JSON request\"}".utf8))
                        return
                    }
                } else {
                    self.routeReadOrManagementRequest(on: connection, state: state, targetDirectory: targetDirectory)
                    return
                }
            } else if let content, !content.isEmpty {
                if state.jsonBodyBuffer != nil {
                    let currentCount = Int64(state.jsonBodyBuffer?.count ?? 0)
                    let needed = max(0, state.contentLength - currentCount)
                    let take = Int(min(Int64(content.count), needed))
                    if take > 0 {
                        state.jsonBodyBuffer?.append(content.prefix(take))
                    }
                    if Int64(state.jsonBodyBuffer?.count ?? 0) >= state.contentLength {
                        self.finishJSONAPIRequest(on: connection, state: state, targetDirectory: targetDirectory)
                        return
                    }
                } else if !self.appendBodyChunk(content, state: state) {
                    self.terminateConnection(on: connection, state: state, cancelConnection: false)
                    self.sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
                    return
                }
            }

            if state.jsonBodyBuffer == nil {
                if let scanner = state.multipartScanner {
                    // B021: Multipart upload is ONLY complete when the validated closing boundary has been seen.
                    if scanner.isFinished {
                        self.finishUpload(on: connection, state: state, targetDirectory: targetDirectory)
                        return
                    }
                    if state.receivedBodyBytes >= state.contentLength {
                        self.terminateConnection(on: connection, state: state, cancelConnection: false)
                        self.sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Incomplete multipart boundary\"}".utf8))
                        return
                    }
                } else if state.receivedBodyBytes >= state.contentLength {
                    self.finishUpload(on: connection, state: state, targetDirectory: targetDirectory)
                    return
                }
            }

            if isComplete {
                self.terminateConnection(on: connection, state: state, cancelConnection: false)
                self.sendHTTP(
                    connection: connection,
                    status: "400 Bad Request",
                    contentType: "application/json",
                    body: Data("{\"ok\":false,\"error\":\"Incomplete request\"}".utf8)
                )
                return
            }

            // N031: Apply token-bucket upload speed limiter if configured.
            let delay = (state.jsonBodyBuffer == nil && content != nil)
                ? self.rateLimiter.consume(byteCount: content?.count ?? 0)
                : 0
            if delay > 0.001 {
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
                }
            } else {
                self.receiveNextChunk(on: connection, state: state, targetDirectory: targetDirectory)
            }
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
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "411 Length Required", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Content-Length required\"}".utf8))
            return false
        case .malformed:
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Invalid Content-Length\"}".utf8))
            return false
        case .valid(let length):
            // B019: Checked subtraction prevents Int64 overflow trap when length is near Int64.max.
            let safetyHeadroom: Int64 = 64 * 1024 * 1024
            if let freeBytes = (try? targetDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
               freeBytes > 0,
               (freeBytes <= safetyHeadroom || length > freeBytes - safetyHeadroom) {
                terminateConnection(on: connection, state: state, cancelConnection: false)
                sendHTTP(connection: connection, status: "507 Insufficient Storage", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Insufficient storage space\"}".utf8))
                return false
            }
            state.contentLength = length
        }

        if let contentType = state.headers["content-type"],
           let boundary = Self.extractMultipartBoundary(from: contentType) {
            state.multipartScanner = StreamingMultipartScanner(boundary: boundary)
        }

        let rawRelPath = state.headers["x-relative-path"]?.removingPercentEncoding
            ?? Self.queryParam(named: "path", from: state.path)
        let rawName = state.headers["x-file-name"]?.removingPercentEncoding
        state.requestedRelativePath = rawRelPath
        state.fileName = Self.sanitizeFileName(rawName ?? rawRelPath)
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
            try? FileManager.default.removeItem(at: tempURL)
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            return false
        }

        if !initialRemainder.isEmpty {
            if !appendBodyChunk(initialRemainder, state: state) {
                terminateConnection(on: connection, state: state, cancelConnection: false)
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
                        if state.requestedRelativePath == nil && (mpName.contains("/") || mpName.contains("\\")) {
                            state.requestedRelativePath = mpName
                        }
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

        let cfg = runtimeConfig.snapshot()
        let pathSpec = WiFiTransferFolderPathPolicy.sanitizeRelativePath(
            state.requestedRelativePath,
            preserveDirectories: cfg.preserveFolderStructure,
            fallbackFileName: state.fileName
        )

        // N028 + N032: Preserve uploaded folder structure if provided, otherwise apply auto-sort policy.
        let subDirs: [String]
        if !pathSpec.directoryComponents.isEmpty {
            subDirs = pathSpec.directoryComponents
        } else {
            subDirs = cfg.autoSortPolicy.targetSubdirectory(for: pathSpec.fileName)
        }

        do {
            let finalURL: URL = try fileMoveLock.withLock {
                // Validate symlink containment of upload destination inside targetDirectory before mkdir & move (fixes LOCAL-01).
                let resolvedRoot = targetDirectory.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : (resolvedRoot + "/")
                func assertContained(_ candidate: URL) throws {
                    let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
                    guard resolved == resolvedRoot || resolved.hasPrefix(rootPrefix) else {
                        throw NSError(domain: "WiFiTransferServer", code: 403, userInfo: [
                            NSLocalizedDescriptionKey: "Upload destination escapes transfer root directory"
                        ])
                    }
                }

                var destFolder = targetDirectory
                try assertContained(destFolder)
                for component in subDirs {
                    destFolder = destFolder.appendingPathComponent(component, isDirectory: true)
                    if FileManager.default.fileExists(atPath: destFolder.path) {
                        try assertContained(destFolder)
                    } else {
                        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: false)
                        try assertContained(destFolder)
                    }
                }
                try assertContained(destFolder)
                let target = Self.uniqueDestinationURL(in: destFolder, fileName: pathSpec.fileName)
                try assertContained(target.deletingLastPathComponent())
                try FileManager.default.moveItem(at: tempURL, to: target)
                return target
            }
            directoryJSONCache.invalidate()

            let relativeDisplay = Self.relativeDisplayPath(of: finalURL, in: targetDirectory)
            let duration = max(0, Date().timeIntervalSince(state.startedAt))
            let histEntry = WiFiTransferHistoryEntry(
                action: .upload,
                fileName: relativeDisplay,
                byteSize: finalByteSize,
                durationSeconds: duration,
                clientAddress: state.clientAddress,
                succeeded: true
            )
            let updatedHistory = historyLog.record(histEntry)

            let record = UploadedFileRecord(
                fileName: relativeDisplay,
                byteSize: finalByteSize,
                savedURL: finalURL,
                uploadedAt: Date()
            )
            publishProgressSnapshot(remaining, generation: state.generation, addedRecord: record, updatedHistory: updatedHistory)
            let encodedName = Self.jsonEscape(relativeDisplay)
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

    // MARK: - Read, Range Preview, Archive Streaming, & File Management Endpoints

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

        // N029: Streaming multi-file ZIP/TAR archive download via GET /api/archive?format=zip|tar&files=a,b
        if state.method == "GET" && pathOnly == "/api/archive" {
            let formatStr = Self.queryParam(named: "format", from: state.path)?.lowercased() ?? "zip"
            let format: WiFiArchiveFormat = formatStr == "tar" ? .tar : .zip
            let filesParam = Self.queryParam(named: "files", from: state.path) ?? ""
            let names = filesParam.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            serveStreamingArchive(on: connection, state: state, requestedNames: names, format: format, targetDirectory: targetDirectory)
            return
        }

        terminateConnection(on: connection, state: state, cancelConnection: false)

        if state.method == "GET" && pathOnly == "/api/files" {
            let cached = directoryJSONCache.getOrBuild(directory: targetDirectory) {
                Self.listFilesJSON(in: targetDirectory)
            }
            if let inm = state.headers["if-none-match"], inm == cached.etag {
                sendHTTP(
                    connection: connection,
                    status: "304 Not Modified",
                    contentType: "application/json; charset=utf-8",
                    extraHeaders: ["ETag: \(cached.etag)"],
                    body: Data()
                )
                return
            }
            sendHTTP(
                connection: connection,
                status: "200 OK",
                contentType: "application/json; charset=utf-8",
                extraHeaders: ["ETag: \(cached.etag)"],
                body: cached.data
            )
            return
        }

        if state.method == "GET" && pathOnly == "/api/stats" {
            let payload = buildStatsJSON(in: targetDirectory)
            sendHTTP(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: payload)
            return
        }

        if state.method == "GET" && pathOnly == "/api/history" {
            let payload = historyLog.encodeJSON(limit: 100)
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
                directoryJSONCache.invalidate()
                let updatedHistory = historyLog.record(WiFiTransferHistoryEntry(
                    action: .delete,
                    fileName: name,
                    clientAddress: state.clientAddress,
                    succeeded: true
                ))
                publishHistoryOnly(updatedHistory, generation: state.generation)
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
        let bodyData = state.jsonBodyBuffer ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
        let pathOnly = state.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        // N029: POST /api/archive {"format":"zip","files":["a.mkv","b.srt"]}
        if pathOnly == "/api/archive" {
            let formatStr = (json["format"] as? String)?.lowercased() ?? "zip"
            let format: WiFiArchiveFormat = formatStr == "tar" ? .tar : .zip
            let names = (json["files"] as? [String]) ?? []
            serveStreamingArchive(on: connection, state: state, requestedNames: names, format: format, targetDirectory: targetDirectory)
            return
        }

        terminateConnection(on: connection, state: state, cancelConnection: false)

        if pathOnly == "/api/delete" {
            guard let name = json["name"] as? String,
                  let safeURL = Self.resolveExistingSafeFile(named: name, in: targetDirectory) else {
                sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"File not found\"}".utf8))
                return
            }
            do {
                try FileManager.default.removeItem(at: safeURL)
                directoryJSONCache.invalidate()
                let updatedHistory = historyLog.record(WiFiTransferHistoryEntry(
                    action: .delete,
                    fileName: name,
                    clientAddress: state.clientAddress,
                    succeeded: true
                ))
                publishHistoryOnly(updatedHistory, generation: state.generation)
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
            let destURL = sourceURL.deletingLastPathComponent().appendingPathComponent(sanitizedTarget)
            // B026: Check existence and move atomically inside fileMoveLock.
            let renameResult: Result<Void, Error> = fileMoveLock.withLock {
                if FileManager.default.fileExists(atPath: destURL.path) {
                    return .failure(NSError(domain: "WiFiTransferServer", code: 409))
                }
                do {
                    try FileManager.default.moveItem(at: sourceURL, to: destURL)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            switch renameResult {
            case .success:
                directoryJSONCache.invalidate()
                let relName = Self.relativeDisplayPath(of: destURL, in: targetDirectory)
                let updatedHistory = historyLog.record(WiFiTransferHistoryEntry(
                    action: .rename,
                    fileName: "\(fromName) -> \(relName)",
                    clientAddress: state.clientAddress,
                    succeeded: true
                ))
                publishHistoryOnly(updatedHistory, generation: state.generation)
                sendHTTP(
                    connection: connection,
                    status: "200 OK",
                    contentType: "application/json",
                    body: Data("{\"ok\":true,\"name\":\"\(Self.jsonEscape(relName))\"}".utf8)
                )
            case .failure(let err) where (err as NSError).code == 409:
                sendHTTP(connection: connection, status: "409 Conflict", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Destination already exists\"}".utf8))
            case .failure:
                sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            }
            return
        }

        sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
    }

    // MARK: - Streaming Multi-File ZIP/TAR Archive Endpoint (N029)

    nonisolated private func serveStreamingArchive(
        on connection: NWConnection,
        state: StreamingUploadState,
        requestedNames: [String],
        format: WiFiArchiveFormat,
        targetDirectory: URL
    ) {
        var archiveItems: [WiFiArchiveItem] = []
        let targetNames: [String]
        if requestedNames.isEmpty {
            targetNames = Self.enumerateSafeRelativePaths(in: targetDirectory)
        } else {
            targetNames = requestedNames
        }

        for rawName in targetNames {
            guard let url = Self.resolveExistingSafeFile(named: rawName, in: targetDirectory),
                  let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = vals.fileSize.map(Int64.init) else {
                continue
            }
            let rel = Self.relativeDisplayPath(of: url, in: targetDirectory)
            archiveItems.append(WiFiArchiveItem(
                archivePath: rel,
                fileURL: url,
                byteSize: size,
                modifiedAt: vals.contentModificationDate ?? Date()
            ))
        }

        guard !archiveItems.isEmpty else {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"No files available to archive\"}".utf8))
            return
        }

        // Pre-validate ZIP32 entry and archive offset limits before committing HTTP 200 (fixes LOCAL-03).
        do {
            try WiFiArchiveStreamer.validateArchiveLimits(items: archiveItems, format: format)
        } catch {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            let msg = Self.jsonEscape(error.localizedDescription)
            sendHTTP(
                connection: connection,
                status: "413 Payload Too Large",
                contentType: "application/json",
                body: Data("{\"ok\":false,\"error\":\"\(msg)\"}".utf8)
            )
            return
        }

        let archiveName = "plozz-transfer.\(format.fileExtension)"
        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: \(format.contentType)",
            "Content-Disposition: attachment; filename=\"\(archiveName)\"",
            "Transfer-Encoding: chunked",
            "Connection: close"
        ].joined(separator: "\r\n") + "\r\n\r\n"

        let totalBytes = archiveItems.reduce(Int64(0)) { $0 + $1.byteSize }
        let startTime = Date()
        state.touchActivity()

        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] headerErr in
            guard let self, headerErr == nil else {
                self?.terminateConnection(on: connection, state: state, cancelConnection: true)
                return
            }
            self.fileIOQueue.async {
                let semaphore = DispatchSemaphore(value: 0)
                let failedFlag = SendableFlag()
                do {
                    try WiFiArchiveStreamer.streamArchive(items: archiveItems, format: format, chunkSize: 256 * 1024) { chunk in
                        guard !chunk.isEmpty else { return }
                        if failedFlag.isSet { throw NSError(domain: "WiFiTransferServer", code: 500) }
                        state.touchActivity()
                        var framed = Data("\(String(chunk.count, radix: 16))\r\n".utf8)
                        framed.append(chunk)
                        framed.append(Data("\r\n".utf8))
                        connection.send(content: framed, completion: .contentProcessed { err in
                            if err != nil { failedFlag.set() }
                            semaphore.signal()
                        })
                        semaphore.wait()
                    }
                    if !failedFlag.isSet {
                        connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in
                            semaphore.signal()
                        })
                        semaphore.wait()
                    }
                } catch {
                    failedFlag.set()
                }

                let updatedHistory = self.historyLog.record(WiFiTransferHistoryEntry(
                    action: .archiveDownload,
                    fileName: "\(archiveName) (\(archiveItems.count) files)",
                    byteSize: totalBytes,
                    durationSeconds: max(0, Date().timeIntervalSince(startTime)),
                    clientAddress: state.clientAddress,
                    succeeded: !failedFlag.isSet
                ))
                self.publishHistoryOnly(updatedHistory, generation: state.generation)
                self.terminateConnection(on: connection, state: state, cancelConnection: true)
            }
        })
    }

    // MARK: - Zero-Blocking Chunked Range Download Streamer (B023 / B024 / P029 / 100x perf)

    nonisolated private func serveFileWithRange(
        on connection: NWConnection,
        state: StreamingUploadState,
        encodedName: String,
        headOnly: Bool,
        targetDirectory: URL
    ) {
        guard let decodedName = encodedName.removingPercentEncoding,
              let fileURL = Self.resolveExistingSafeFile(named: decodedName, in: targetDirectory),
              let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let fileSize = vals.fileSize.map(Int64.init) else {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "404 Not Found", contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"Not found\"}".utf8))
            return
        }

        let mtimeTicks = Int64((vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let etag = "\"\(fileSize)-\(mtimeTicks)\""

        // P029: Conditional GET `If-None-Match` -> 304 Not Modified.
        if let inm = state.headers["if-none-match"], inm == etag {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(
                connection: connection,
                status: "304 Not Modified",
                contentType: Self.mimeType(for: fileURL.pathExtension),
                extraHeaders: ["ETag: \(etag)"],
                body: Data()
            )
            return
        }

        let mimeType = Self.mimeType(for: fileURL.pathExtension)
        var start: Int64 = 0
        var end: Int64 = max(0, fileSize - 1)
        var isPartial = false

        let ifRangeOK: Bool
        if let ifRange = state.headers["if-range"]?.trimmingCharacters(in: .whitespaces), !ifRange.isEmpty {
            ifRangeOK = (ifRange == etag)
        } else {
            ifRangeOK = true
        }

        if let rangeHeader = state.headers["range"], fileSize > 0, ifRangeOK {
            guard let parsed = Self.parseByteRange(rangeHeader, fileSize: fileSize) else {
                terminateConnection(on: connection, state: state, cancelConnection: false)
                let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            start = parsed.lowerBound
            end = parsed.upperBound
            isPartial = true
        }

        let contentLength: Int64 = fileSize == 0 ? 0 : (end - start + 1)
        let encodedDisposition = fileURL.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fileURL.lastPathComponent
        var headerLines = [
            isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK",
            "Content-Type: \(mimeType)",
            "Accept-Ranges: bytes",
            "ETag: \(etag)",
            "Content-Disposition: inline; filename*=UTF-8''\(encodedDisposition)",
            "Content-Length: \(contentLength)",
            "Connection: close"
        ]
        if isPartial {
            headerLines.append("Content-Range: bytes \(start)-\(end)/\(fileSize)")
        }
        let headerData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        if headOnly || contentLength == 0 {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            connection.send(content: headerData, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            terminateConnection(on: connection, state: state, cancelConnection: false)
            sendHTTP(connection: connection, status: "500 Internal Server Error", contentType: "application/json", body: Data("{\"ok\":false}".utf8))
            return
        }
        state.ioLock.withLock { state.fileHandle = handle }
        state.touchActivity()

        let displayName = Self.relativeDisplayPath(of: fileURL, in: targetDirectory)
        let downloadStart = Date()

        connection.send(content: headerData, completion: .contentProcessed { [weak self] sendError in
            guard let self, sendError == nil else {
                self?.terminateConnection(on: connection, state: state, cancelConnection: true)
                return
            }
            self.streamNextDownloadChunk(
                on: connection,
                state: state,
                fileOffset: start,
                remainingBytes: contentLength,
                totalRequestedBytes: contentLength,
                displayName: displayName,
                startedAt: downloadStart
            )
        })
    }

    /// Streams 512 KB chunks using `pread` on `fileIOQueue` so file I/O never blocks `NWConnection` queue (100x perf + B023).
    nonisolated private func streamNextDownloadChunk(
        on connection: NWConnection,
        state: StreamingUploadState,
        fileOffset: Int64,
        remainingBytes: Int64,
        totalRequestedBytes: Int64,
        displayName: String,
        startedAt: Date
    ) {
        guard remainingBytes > 0 else {
            let updatedHistory = historyLog.record(WiFiTransferHistoryEntry(
                action: .download,
                fileName: displayName,
                byteSize: totalRequestedBytes,
                durationSeconds: max(0, Date().timeIntervalSince(startedAt)),
                clientAddress: state.clientAddress,
                succeeded: true
            ))
            publishHistoryOnly(updatedHistory, generation: state.generation)
            terminateConnection(on: connection, state: state, cancelConnection: true)
            return
        }

        let readCount = Int(min(Int64(512 * 1024), remainingBytes))
        fileIOQueue.async { [weak self] in
            guard let self else {
                Self.cleanup(state: state)
                connection.cancel()
                return
            }
            let chunk: Data? = state.ioLock.withLock {
                guard let handle = state.fileHandle else { return nil }
                #if canImport(Darwin)
                let fd = handle.fileDescriptor
                var buffer = Data(count: readCount)
                var totalRead = 0
                var failed = false
                buffer.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    while totalRead < readCount {
                        let n = Darwin.pread(fd, base.advanced(by: totalRead), readCount - totalRead, off_t(fileOffset + Int64(totalRead)))
                        if n > 0 {
                            totalRead += n
                        } else if n == 0 {
                            break
                        } else {
                            if errno == EINTR { continue }
                            failed = true
                            break
                        }
                    }
                }
                if failed || totalRead == 0 { return nil }
                if totalRead < readCount { buffer.count = totalRead }
                return buffer
                #else
                do {
                    try handle.seek(toOffset: UInt64(fileOffset))
                    return try handle.read(upToCount: readCount)
                } catch {
                    return nil
                }
                #endif
            }

            guard let chunk, !chunk.isEmpty else {
                self.terminateConnection(on: connection, state: state, cancelConnection: true)
                return
            }

            // B023: Refresh activity timestamp on every chunk sent so long downloads never time out.
            state.touchActivity()
            let nextOffset = fileOffset + Int64(chunk.count)
            let nextRemaining = remainingBytes - Int64(chunk.count)

            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    self?.terminateConnection(on: connection, state: state, cancelConnection: true)
                    return
                }
                state.touchActivity()
                self.streamNextDownloadChunk(
                    on: connection,
                    state: state,
                    fileOffset: nextOffset,
                    remainingBytes: nextRemaining,
                    totalRequestedBytes: totalRequestedBytes,
                    displayName: displayName,
                    startedAt: startedAt
                )
            })
        }
    }

    // MARK: - Helpers

    nonisolated private func publishProgressSnapshot(
        _ uploads: [ActiveUploadProgress],
        generation: UInt64,
        addedRecord: UploadedFileRecord? = nil,
        updatedHistory: [WiFiTransferHistoryEntry]? = nil
    ) {
        let totalSpeed = uploads.reduce(0.0) { $0 + $1.bytesPerSecond }
        let primary = uploads.first
        Task { @MainActor [weak self] in
            guard let self, self.serverGeneration == generation else { return }
            self.activeUploads = uploads
            self.activeUpload = primary
            self.currentThroughputBytesPerSecond = totalSpeed
            if let addedRecord {
                self.uploadedFiles.insert(addedRecord, at: 0)
            }
            if let updatedHistory {
                self.transferHistory = Array(updatedHistory.prefix(100))
            }
        }
    }

    nonisolated private func publishHistoryOnly(_ history: [WiFiTransferHistoryEntry], generation: UInt64) {
        let trimmed = Array(history.prefix(100))
        Task { @MainActor [weak self] in
            guard let self, self.serverGeneration == generation else { return }
            self.transferHistory = trimmed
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

    /// B022: Validates lexical containment, resolved symlink containment, and regular file type (supports safe nested paths).
    nonisolated private static func resolveExistingSafeFile(named rawName: String, in directory: URL) -> URL? {
        guard !rawName.isEmpty, !rawName.contains("\0"), !rawName.contains("\\") else {
            return nil
        }
        let segments = rawName.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            let s = String(seg)
            if s.isEmpty || s == "." || s == ".." || s.hasPrefix(".") {
                return nil
            }
        }

        let candidate = directory.appendingPathComponent(rawName)
        let stdDir = directory.standardizedFileURL.path
        let stdPrefix = stdDir.hasSuffix("/") ? stdDir : (stdDir + "/")
        let stdCandidate = candidate.standardizedFileURL.path
        guard stdCandidate.hasPrefix(stdPrefix) else { return nil }

        // Enforce resolved symlink containment and reject symlinks / non-regular files.
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : (resolvedDir + "/")
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedCandidate.hasPrefix(resolvedPrefix) else { return nil }

        guard let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              vals.isRegularFile == true,
              vals.isSymbolicLink != true else {
            return nil
        }
        return candidate
    }

    nonisolated private static func relativeDisplayPath(of url: URL, in directory: URL) -> String {
        let rootPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        let filePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        if filePath.hasPrefix(rootPrefix) {
            return String(filePath.dropFirst(rootPrefix.count))
        }
        return url.lastPathComponent
    }

    nonisolated private static func enumerateSafeRelativePaths(in directory: URL) -> [String] {
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : (resolvedDir + "/")
        var result: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        for case let url as URL in enumerator {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(resolvedPrefix),
                  let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else {
                continue
            }
            result.append(String(resolved.dropFirst(resolvedPrefix.count)))
        }
        return result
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
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : (resolvedDir + "/")
        var items: [[String: Any]] = []

        if let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(resolvedPrefix),
                      let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true,
                      vals.isSymbolicLink != true else {
                    continue
                }
                let relPath = String(resolved.dropFirst(resolvedPrefix.count))
                let encoded = relPath.split(separator: "/").map { seg in
                    String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
                }.joined(separator: "/")
                items.append([
                    "name": relPath,
                    "size": vals.fileSize ?? 0,
                    "modifiedAt": vals.contentModificationDate?.timeIntervalSince1970 ?? 0,
                    "mimeType": mimeType(for: url.pathExtension),
                    "url": "/files/\(encoded)"
                ])
            }
        }
        items.sort { ($0["modifiedAt"] as? Double ?? 0) > ($1["modifiedAt"] as? Double ?? 0) }
        return (try? JSONSerialization.data(withJSONObject: ["ok": true, "files": items])) ?? Data("{\"ok\":true,\"files\":[]}".utf8)
    }

    nonisolated private func buildStatsJSON(in directory: URL) -> Data {
        let uploads = activeTracker.snapshotProgress()
        let speed = uploads.reduce(0.0) { $0 + $1.bytesPerSecond }
        let freeSpace = (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let cfg = runtimeConfig.snapshot()
        let payload: [String: Any] = [
            "ok": true,
            "throughputBytesPerSecond": speed,
            "freeDiskBytes": freeSpace,
            "authRequired": authorizer.currentConfig().isEnabled,
            "autoSortPolicy": cfg.autoSortPolicy.rawValue,
            "preserveFolderStructure": cfg.preserveFolderStructure,
            "uploadSpeedLimitBytesPerSecond": rateLimiter.currentLimitBytesPerSecond() ?? 0,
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
        extraHeaders: [String] = [],
        body: Data
    ) {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)"
        ]
        lines.append(contentsOf: extraHeaders)
        lines.append("Connection: close")
        let headers = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func parseAllHeaders<S: Sequence>(
        from lines: S
    ) -> (headers: [String: String], conflictingContentLength: Bool) where S.Element == String {
        var result: [String: String] = [:]
        var conflictingCL = false
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            if key == "content-length", let existing = result[key], existing != value {
                conflictingCL = true
            }
            result[key] = value
        }
        return (result, conflictingCL)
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
        guard fileSize > 0 else { return nil }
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

    nonisolated private static func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return "client"
        }
    }

    nonisolated private static func jsonEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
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
        case "zip": return "application/zip"
        case "tar": return "application/x-tar"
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
        .wrap { max-width: 780px; margin: 20px auto; display: grid; gap: 18px; }
        .card { background: #fff; border-radius: 20px; padding: 24px; box-shadow: 0 10px 28px rgba(0,0,0,.07); }
        h1 { margin: 0 0 6px; font-size: 22px; }
        h2 { margin: 0 0 12px; font-size: 16px; display: flex; justify-content: space-between; align-items: center; }
        p { color: #6e6e73; margin: 0 0 16px; font-size: 13px; }
        .drop { display: block; border: 2px dashed #007aff; border-radius: 16px; padding: 30px 20px; text-align: center; cursor: pointer; background: #f0f7ff; transition: .15s; }
        .drop.dragover { background: #dceeff; border-color: #0051c7; }
        .actions { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 12px; }
        .queue, .files { display: grid; gap: 10px; margin-top: 14px; }
        .row { display: flex; align-items: center; gap: 10px; padding: 10px 12px; border-radius: 12px; background: #f5f5f7; font-size: 13px; }
        .row .name { flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-weight: 500; }
        .meta { color: #6e6e73; font-size: 12px; white-space: nowrap; }
        progress { width: 120px; height: 8px; }
        button { border: 0; border-radius: 8px; padding: 6px 12px; font-size: 12px; cursor: pointer; background: #e5e5ea; color: #1d1d1f; }
        button.primary { background: #007aff; color: #fff; }
        button.danger { background: #ffe5e5; color: #d70015; }
        a.btn { text-decoration: none; border-radius: 8px; padding: 6px 10px; font-size: 12px; background: #e8f2ff; color: #0066cc; }
        input[type=password] { border: 1px solid #d2d2d7; border-radius: 8px; padding: 6px 10px; font-size: 13px; }
      </style>
    </head>
    <body>
      <div class="wrap">
        <div class="card">
          <h1>Plozz Wi-Fi 无线传片</h1>
          <p>支持多文件与文件夹直传、4K 大视频流式直写、批量 ZIP/TAR 打包下载与传输记录。</p>
          <label id="dropZone" class="drop">
            <input id="fileInput" type="file" multiple style="display:none" />
            点击选择多个文件或直接拖拽到此处
          </label>
          <div class="actions">
            <label class="btn" style="cursor:pointer"><input id="folderInput" type="file" webkitdirectory multiple style="display:none" /><button type="button" onclick="document.getElementById('folderInput').click()">上传文件夹</button></label>
            <input id="pinInput" type="password" placeholder="PIN（如已启用）" />
            <button type="button" onclick="savePIN()">应用 PIN</button>
            <button type="button" class="primary" onclick="downloadArchive('zip')">打包下载 ZIP</button>
            <button type="button" onclick="downloadArchive('tar')">打包下载 TAR</button>
          </div>
          <div id="queue" class="queue"></div>
        </div>
        <div class="card">
          <h2><span>本机媒体库文件</span><button type="button" onclick="loadFiles()">刷新</button></h2>
          <div id="files" class="files">加载中…</div>
        </div>
      </div>
      <script>
        const input = document.getElementById('fileInput');
        const folderInput = document.getElementById('folderInput');
        const dropZone = document.getElementById('dropZone');
        const queueEl = document.getElementById('queue');
        const filesEl = document.getElementById('files');
        const pinInput = document.getElementById('pinInput');
        const queue = [];
        let uploading = false;
        let currentPIN = sessionStorage.getItem('plozz_pin') || '';
        pinInput.value = currentPIN;

        function authHeaders(extra) {
          const h = Object.assign({}, extra || {});
          if (currentPIN) h['X-Transfer-PIN'] = currentPIN;
          return h;
        }
        function savePIN() {
          currentPIN = pinInput.value.trim();
          sessionStorage.setItem('plozz_pin', currentPIN);
          loadFiles();
        }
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
            const rel = file.webkitRelativePath || file.name;
            const row = document.createElement('div');
            row.className = 'row';
            row.innerHTML = '<span class="name"></span><progress value="0" max="100"></progress><span class="meta">等待中</span>';
            row.querySelector('.name').textContent = rel;
            queueEl.prepend(row);
            queue.push({ file, rel, row });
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
                if (item.rel && item.rel.includes('/')) {
                  xhr.setRequestHeader('X-Relative-Path', encodeURIComponent(item.rel));
                }
                if (currentPIN) xhr.setRequestHeader('X-Transfer-PIN', currentPIN);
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
        function downloadArchive(fmt) {
          const pinPart = currentPIN ? '&pin=' + encodeURIComponent(currentPIN) : '';
          window.open('/api/archive?format=' + fmt + pinPart, '_blank');
        }
        async function loadFiles() {
          try {
            const res = await fetch('/api/files', { headers: authHeaders() });
            if (res.status === 401) { filesEl.textContent = '需要输入 PIN 验证'; return; }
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
              dl.href = currentPIN ? (f.url + '?pin=' + encodeURIComponent(currentPIN)) : f.url;
              dl.target = '_blank';
              dl.textContent = '预览/下载';
              const ren = document.createElement('button');
              ren.textContent = '重命名';
              ren.onclick = async () => {
                const next = prompt('输入新文件名：', f.name.split('/').pop());
                if (!next) return;
                await fetch('/api/rename', { method: 'POST', headers: authHeaders({'Content-Type': 'application/json'}), body: JSON.stringify({from: f.name, to: next}) });
                loadFiles();
              };
              const del = document.createElement('button');
              del.className = 'danger';
              del.textContent = '删除';
              del.onclick = async () => {
                if (!confirm('确认删除 ' + f.name + '？')) return;
                await fetch('/api/files?name=' + encodeURIComponent(f.name), { method: 'DELETE', headers: authHeaders() });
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
        folderInput.addEventListener('change', (e) => enqueueFiles(e.target.files));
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
