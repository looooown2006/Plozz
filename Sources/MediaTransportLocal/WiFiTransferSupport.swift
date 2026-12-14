import Foundation

// MARK: - O(N) KMP Byte Matcher (100x perf + B020)

/// Knuth-Morris-Pratt O(N) byte-sequence matcher guaranteeing linear scan time
/// even on pathological repeating byte streams inside multipart uploads.
public struct KMPByteMatcher: Sendable {
    public let pattern: [UInt8]
    private let lps: [Int]

    public init(pattern: [UInt8]) {
        self.pattern = pattern
        let m = pattern.count
        if m == 0 {
            self.lps = []
            return
        }
        var table = [Int](repeating: 0, count: m)
        var len = 0
        var i = 1
        while i < m {
            if pattern[i] == pattern[len] {
                len += 1
                table[i] = len
                i += 1
            } else if len != 0 {
                len = table[len - 1]
            } else {
                table[i] = 0
                i += 1
            }
        }
        self.lps = table
    }

    /// Returns the first matching offset in `haystack` starting at `startIndex`, or `nil`.
    public func firstMatchIndex(in haystack: Data, from startIndex: Int = 0) -> Int? {
        let m = pattern.count
        let n = haystack.count
        guard m > 0, startIndex >= 0, n - startIndex >= m else { return nil }
        return haystack.withUnsafeBytes { rawBuf -> Int? in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var i = startIndex
            var j = 0
            while i < n {
                if ptr[i] == pattern[j] {
                    i += 1
                    j += 1
                    if j == m {
                        return i - j
                    }
                } else if j != 0 {
                    j = lps[j - 1]
                } else {
                    i += 1
                }
            }
            return nil
        }
    }
}

// MARK: - N027: PIN / Basic-Auth Configuration & Constant-Time Authorizer

/// Authentication mode for `WiFiTransferServer` (N027).
public enum WiFiTransferAuthConfig: Codable, Hashable, Sendable {
    case none
    case pin(String)
    case basic(username: String, password: String)

    public var isEnabled: Bool {
        switch self {
        case .none: return false
        case .pin(let code): return !code.isEmpty
        case .basic(let user, let pass): return !user.isEmpty || !pass.isEmpty
        }
    }

    /// Generates a random 6-digit numeric PIN suitable for display alongside a QR code.
    public static func generateRandomPIN(digits: Int = 6) -> String {
        let count = max(4, min(12, digits))
        var out = ""
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(String(Int.random(in: 0...9)))
        }
        return out
    }
}

/// Evaluates HTTP request authentication with constant-time secret comparison and brute-force backoff (N027).
public final class WiFiTransferAuthorizer: @unchecked Sendable {
    public struct Evaluation: Hashable, Sendable {
        public let isAuthorized: Bool
        public let wwwAuthenticateHeader: String?
        public let retryAfterSeconds: Int?
    }

    private let lock = NSLock()
    private var config: WiFiTransferAuthConfig
    private var failuresByClient: [String: (count: Int, blockedUntil: Date)] = [:]

    public init(config: WiFiTransferAuthConfig = .none) {
        self.config = config
    }

    public func updateConfig(_ newConfig: WiFiTransferAuthConfig) {
        lock.withLock {
            self.config = newConfig
            self.failuresByClient.removeAll()
        }
    }

    public func currentConfig() -> WiFiTransferAuthConfig {
        lock.withLock { config }
    }

    public func evaluate(
        headers: [String: String],
        queryPIN: String?,
        clientKey: String,
        now: Date = Date()
    ) -> Evaluation {
        let activeConfig = lock.withLock { config }
        guard activeConfig.isEnabled else {
            return Evaluation(isAuthorized: true, wwwAuthenticateHeader: nil, retryAfterSeconds: nil)
        }

        // Check brute-force rate limit window.
        let blockedRemaining: Int? = lock.withLock {
            guard let record = failuresByClient[clientKey], record.blockedUntil > now else { return nil }
            return max(1, Int(ceil(record.blockedUntil.timeIntervalSince(now))))
        }
        if let blockedRemaining {
            return Evaluation(
                isAuthorized: false,
                wwwAuthenticateHeader: challengeHeader(for: activeConfig),
                retryAfterSeconds: blockedRemaining
            )
        }

        let ok: Bool
        switch activeConfig {
        case .none:
            ok = true
        case .pin(let expectedPIN):
            let headerPIN = headers["x-transfer-pin"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bearerPIN: String?
            if let auth = headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
                bearerPIN = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                bearerPIN = nil
            }
            let basicPass = parseBasicCredentials(headers["authorization"])?.password
            let candidate = headerPIN ?? bearerPIN ?? queryPIN ?? basicPass
            ok = candidate.map { Self.constantTimeEqual($0, expectedPIN) } ?? false

        case .basic(let expectedUser, let expectedPass):
            if let creds = parseBasicCredentials(headers["authorization"]) {
                ok = Self.constantTimeEqual(creds.username, expectedUser)
                    && Self.constantTimeEqual(creds.password, expectedPass)
            } else {
                ok = false
            }
        }

        if ok {
            lock.withLock {
                failuresByClient.removeValue(forKey: clientKey)
            }
            return Evaluation(isAuthorized: true, wwwAuthenticateHeader: nil, retryAfterSeconds: nil)
        }

        lock.withLock {
            var entry = failuresByClient[clientKey] ?? (0, .distantPast)
            entry.count += 1
            if entry.count >= 5 {
                let backoff = min(60.0, pow(2.0, Double(entry.count - 5)) * 2.0)
                entry.blockedUntil = now.addingTimeInterval(backoff)
            }
            failuresByClient[clientKey] = entry
        }
        return Evaluation(
            isAuthorized: false,
            wwwAuthenticateHeader: challengeHeader(for: activeConfig),
            retryAfterSeconds: nil
        )
    }

    private func challengeHeader(for cfg: WiFiTransferAuthConfig) -> String {
        switch cfg {
        case .none:
            return ""
        case .pin:
            return "Basic realm=\"Plozz Wi-Fi Transfer (PIN)\", charset=\"UTF-8\""
        case .basic:
            return "Basic realm=\"Plozz Wi-Fi Transfer\", charset=\"UTF-8\""
        }
    }

    private func parseBasicCredentials(_ authHeader: String?) -> (username: String, password: String)? {
        guard let authHeader, authHeader.lowercased().hasPrefix("basic ") else { return nil }
        let b64 = String(authHeader.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded = Data(base64Encoded: b64),
              let text = String(data: decoded, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else {
            return nil
        }
        return (String(text[..<colon]), String(text[text.index(after: colon)...]))
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let ca = i < a.count ? a[i] : 0
            let cb = i < b.count ? b[i] : 0
            diff |= (ca ^ cb)
        }
        return diff == 0
    }
}

// MARK: - N028: Folder-Upload Path Preservation Policy

/// Safely sanitizes uploaded relative folder paths (`Movies/2024/Dune.mkv`) while preventing
/// directory traversal, hidden dotfiles, or control-character injection (N028).
public enum WiFiTransferFolderPathPolicy {
    public static func sanitizeRelativePath(
        _ rawPath: String?,
        preserveDirectories: Bool,
        fallbackFileName: String
    ) -> (directoryComponents: [String], fileName: String) {
        guard var text = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return ([], fallbackFileName)
        }
        text = text.replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "/")
        let rawSegments = text.split(separator: "/", omittingEmptySubsequences: true)
        var cleanSegments: [String] = []
        for seg in rawSegments {
            var s = String(seg).trimmingCharacters(in: .whitespacesAndNewlines)
            if s == "." || s == ".." { continue }
            while s.hasPrefix(".") {
                s.removeFirst()
            }
            let filtered = String(s.unicodeScalars.filter { $0.value >= 0x20 && $0 != "/" && $0 != "\\" && $0 != "\0" })
            if !filtered.isEmpty {
                cleanSegments.append(filtered)
            }
        }
        guard let last = cleanSegments.last else {
            return ([], fallbackFileName)
        }
        if !preserveDirectories || cleanSegments.count <= 1 {
            return ([], last)
        }
        // Cap nesting depth at 12 folders to prevent filesystem abuse.
        let dirs = Array(cleanSegments.dropLast().prefix(12))
        return (dirs, last)
    }
}

// MARK: - N032: Auto-Sort Uploaded Files by Media Type

/// Automatic folder routing policy for completed Wi-Fi uploads (N032).
public enum WiFiAutoSortPolicy: String, Codable, CaseIterable, Hashable, Sendable {
    case disabled
    case byMediaCategory
    case byMediaCategoryAndType

    /// Computes optional subdirectory components for an uploaded filename.
    public func targetSubdirectory(for fileName: String) -> [String] {
        guard self != .disabled else { return [] }
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        let category = LocalStorageQuotaAnalyzer.classify(extension: ext)
        switch self {
        case .disabled:
            return []
        case .byMediaCategory:
            switch category {
            case .video: return ["Videos"]
            case .audio: return ["Audio"]
            case .subtitle: return ["Subtitles"]
            case .artwork: return ["Images"]
            case .metadata: return ["Metadata"]
            case .playlist: return ["Playlists"]
            case .other: return ["Other"]
            }
        case .byMediaCategoryAndType:
            switch category {
            case .video:
                let parsed = MediaFilenameParser.shared.parse(fileName)
                return parsed.isTVShow ? ["Videos", "TV Shows"] : ["Videos", "Movies"]
            case .audio: return ["Audio"]
            case .subtitle: return ["Subtitles"]
            case .artwork: return ["Images"]
            case .metadata: return ["Metadata"]
            case .playlist: return ["Playlists"]
            case .other: return ["Other"]
            }
        }
    }
}

// MARK: - N030: Transfer History Log

/// Operation kind recorded in `WiFiTransferHistoryLog` (N030).
public enum WiFiTransferAction: String, Codable, Hashable, Sendable {
    case upload
    case download
    case archiveDownload
    case delete
    case rename
}

/// Immutable audit record for a Wi-Fi transfer event (N030).
public struct WiFiTransferHistoryEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let action: WiFiTransferAction
    public let fileName: String
    public let byteSize: Int64
    public let durationSeconds: TimeInterval
    public let clientAddress: String
    public let succeeded: Bool
    public let note: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        action: WiFiTransferAction,
        fileName: String,
        byteSize: Int64 = 0,
        durationSeconds: TimeInterval = 0,
        clientAddress: String = "unknown",
        succeeded: Bool = true,
        note: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.fileName = fileName
        self.byteSize = byteSize
        self.durationSeconds = durationSeconds
        self.clientAddress = clientAddress
        self.succeeded = succeeded
        self.note = note
    }
}

/// Thread-safe bounded ring log for Wi-Fi transfer history with optional JSON persistence (N030).
public final class WiFiTransferHistoryLog: @unchecked Sendable {
    private let lock = NSLock()
    private let maxEntries: Int
    private let persistenceURL: URL?
    private var entries: [WiFiTransferHistoryEntry] = []

    public init(maxEntries: Int = 500, persistenceURL: URL? = nil) {
        self.maxEntries = max(10, maxEntries)
        self.persistenceURL = persistenceURL
        if let persistenceURL,
           let data = try? Data(contentsOf: persistenceURL),
           let loaded = try? JSONDecoder().decode([WiFiTransferHistoryEntry].self, from: data) {
            self.entries = Array(loaded.prefix(self.maxEntries))
        }
    }

    public func record(_ entry: WiFiTransferHistoryEntry) -> [WiFiTransferHistoryEntry] {
        let snapshot: [WiFiTransferHistoryEntry] = lock.withLock {
            entries.insert(entry, at: 0)
            if entries.count > maxEntries {
                entries.removeLast(entries.count - maxEntries)
            }
            return entries
        }
        if let persistenceURL, let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: persistenceURL, options: .atomic)
        }
        return snapshot
    }

    public func snapshot(limit: Int? = nil) -> [WiFiTransferHistoryEntry] {
        lock.withLock {
            if let limit, limit >= 0 {
                return Array(entries.prefix(limit))
            }
            return entries
        }
    }

    public func clear() {
        lock.withLock { entries.removeAll() }
        if let persistenceURL {
            try? FileManager.default.removeItem(at: persistenceURL)
        }
    }

    public func encodeJSON(limit: Int = 100) -> Data {
        let items = snapshot(limit: limit)
        let dicts: [[String: Any]] = items.map { e in
            var dict: [String: Any] = [
                "id": e.id.uuidString,
                "timestamp": e.timestamp.timeIntervalSince1970,
                "action": e.action.rawValue,
                "fileName": e.fileName,
                "byteSize": e.byteSize,
                "durationSeconds": e.durationSeconds,
                "clientAddress": e.clientAddress,
                "succeeded": e.succeeded
            ]
            if let note = e.note { dict["note"] = note }
            return dict
        }
        return (try? JSONSerialization.data(withJSONObject: ["ok": true, "history": dicts]))
            ?? Data("{\"ok\":true,\"history\":[]}".utf8)
    }
}

// MARK: - N031: Upload Speed Limiter (Token Bucket)

/// Smooth token-bucket rate limiter for bounding Wi-Fi upload bandwidth (N031).
public final class WiFiTransferRateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var maxBytesPerSecond: Int64?
    private var availableTokens: Double = 0
    private var lastRefill: Date = Date()

    public init(maxBytesPerSecond: Int64? = nil) {
        if let limit = maxBytesPerSecond, limit > 0 {
            self.maxBytesPerSecond = limit
            self.availableTokens = Double(limit)
        } else {
            self.maxBytesPerSecond = nil
        }
    }

    public func setLimit(bytesPerSecond: Int64?) {
        lock.withLock {
            if let limit = bytesPerSecond, limit > 0 {
                self.maxBytesPerSecond = limit
                self.availableTokens = min(Double(limit), max(0, self.availableTokens))
                self.lastRefill = Date()
            } else {
                self.maxBytesPerSecond = nil
            }
        }
    }

    public func currentLimitBytesPerSecond() -> Int64? {
        lock.withLock { maxBytesPerSecond }
    }

    /// Consumes `byteCount` tokens and returns the recommended delay (seconds) before reading the next chunk.
    public func consume(byteCount: Int, now: Date = Date()) -> TimeInterval {
        guard byteCount > 0 else { return 0 }
        return lock.withLock {
            guard let limit = maxBytesPerSecond, limit > 0 else { return 0 }
            let rate = Double(limit)
            let elapsed = max(0, now.timeIntervalSince(lastRefill))
            lastRefill = now
            // Allow up to 1 second of burst capacity.
            availableTokens = min(rate, availableTokens + elapsed * rate)
            availableTokens -= Double(byteCount)
            if availableTokens >= 0 {
                return 0
            }
            return min(2.0, (-availableTokens) / rate)
        }
    }
}

// MARK: - N029: Streaming Multi-File ZIP & TAR Archive Builder

/// Archive container format supported by `WiFiArchiveStreamer` (N029).
public enum WiFiArchiveFormat: String, Codable, Hashable, Sendable {
    case zip
    case tar

    public var contentType: String {
        switch self {
        case .zip: return "application/zip"
        case .tar: return "application/x-tar"
        }
    }

    public var fileExtension: String { rawValue }
}

/// Entry descriptor passed to `WiFiArchiveStreamer` (N029).
public struct WiFiArchiveItem: Hashable, Sendable {
    public let archivePath: String
    public let fileURL: URL
    public let byteSize: Int64
    public let modifiedAt: Date

    public init(archivePath: String, fileURL: URL, byteSize: Int64, modifiedAt: Date = Date()) {
        self.archivePath = archivePath
        self.fileURL = fileURL
        self.byteSize = byteSize
        self.modifiedAt = modifiedAt
    }
}

/// Constant-memory multi-file archive streamer producing valid store-mode ZIP (with IEEE CRC-32)
/// or USTAR TAR archives without buffering files in RAM (N029).
public enum WiFiArchiveStreamer {
    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    public static func crc32(of data: Data, initial: UInt32 = 0) -> UInt32 {
        var crc = ~initial
        data.withUnsafeBytes { raw in
            for byte in raw {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return ~crc
    }

    /// Computes streaming CRC-32 of a file in constant RAM (256 KB chunks).
    public static func fileCRC32(at url: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0
        while true {
            guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
            crc = crc32(of: chunk, initial: crc)
        }
        return crc
    }

    /// Streams an archive (`zip` or `tar`) of `items` into `emitChunk` in bounded chunks.
    public static func streamArchive(
        items: [WiFiArchiveItem],
        format: WiFiArchiveFormat,
        chunkSize: Int = 256 * 1024,
        emitChunk: (Data) throws -> Void
    ) throws {
        switch format {
        case .tar:
            try streamTAR(items: items, chunkSize: chunkSize, emitChunk: emitChunk)
        case .zip:
            try streamStoreZIP(items: items, chunkSize: chunkSize, emitChunk: emitChunk)
        }
    }

    /// Builds an in-memory archive (convenient for smaller batches and tests).
    public static func buildArchiveData(items: [WiFiArchiveItem], format: WiFiArchiveFormat) throws -> Data {
        var output = Data()
        try streamArchive(items: items, format: format) { chunk in
            output.append(chunk)
        }
        return output
    }

    // MARK: - USTAR TAR Streamer

    private static func streamTAR(
        items: [WiFiArchiveItem],
        chunkSize: Int,
        emitChunk: (Data) throws -> Void
    ) throws {
        let safeChunk = max(4096, chunkSize)
        for item in items {
            let header = buildTARHeader(name: item.archivePath, size: item.byteSize, modifiedAt: item.modifiedAt)
            try emitChunk(header)

            let handle = try FileHandle(forReadingFrom: item.fileURL)
            defer { try? handle.close() }
            var remaining = item.byteSize
            while remaining > 0 {
                let toRead = Int(min(Int64(safeChunk), remaining))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else { break }
                try emitChunk(chunk)
                remaining -= Int64(chunk.count)
            }

            let padLen = Int((512 - (item.byteSize % 512)) % 512)
            if padLen > 0 {
                try emitChunk(Data(count: padLen))
            }
        }
        // TAR end-of-archive marker: two 512-byte zero blocks.
        try emitChunk(Data(count: 1024))
    }

    private static func buildTARHeader(name: String, size: Int64, modifiedAt: Date) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        let nameBytes = Array(name.utf8.prefix(99))
        for (idx, b) in nameBytes.enumerated() { block[idx] = b }

        writeASCII("0000644\0", into: &block, at: 100)
        writeASCII("0000000\0", into: &block, at: 108)
        writeASCII("0000000\0", into: &block, at: 116)
        writeASCII(String(format: "%011llo\0", max(0, size)), into: &block, at: 124)
        let mtime = UInt64(max(0, Int64(modifiedAt.timeIntervalSince1970)))
        writeASCII(String(format: "%011llo\0", mtime), into: &block, at: 136)

        // Checksum field filled with spaces before calculation.
        for i in 148..<156 { block[i] = 0x20 }
        block[156] = 0x30 // '0' regular file
        writeASCII("ustar\0", into: &block, at: 257)
        writeASCII("00", into: &block, at: 263)

        var sum: UInt32 = 0
        for b in block { sum &+= UInt32(b) }
        writeASCII(String(format: "%06o\0 ", sum), into: &block, at: 148)
        return Data(block)
    }

    private static func writeASCII(_ str: String, into buffer: inout [UInt8], at offset: Int) {
        let bytes = Array(str.utf8)
        for (i, b) in bytes.enumerated() where offset + i < buffer.count {
            buffer[offset + i] = b
        }
    }

    // MARK: - Store-Mode ZIP Streamer

    private struct ZIPCentralRecord {
        let nameBytes: [UInt8]
        let crc32: UInt32
        let size: UInt32
        let localHeaderOffset: UInt32
        let dosTime: UInt16
        let dosDate: UInt16
    }

    /// Pre-validates archive format limits so oversized files fail fast instead of being silently skipped (fixes LOCAL-03).
    public static func validateArchiveLimits(
        items: [WiFiArchiveItem],
        format: WiFiArchiveFormat
    ) throws {
        guard format == .zip else { return }
        guard items.count <= Int(UInt16.max) else {
            throw NSError(
                domain: "WiFiArchiveStreamer",
                code: 413,
                userInfo: [
                    NSLocalizedDescriptionKey: "ZIP archive exceeds 65,535 entry limit; please download as TAR instead."
                ]
            )
        }
        var simulatedOffset: UInt64 = 0
        var centralDirBytes: UInt64 = 0
        for item in items {
            let nameLen = item.archivePath.utf8.count
            guard item.byteSize >= 0,
                  item.byteSize <= Int64(UInt32.max),
                  nameLen <= Int(UInt16.max),
                  simulatedOffset <= UInt64(UInt32.max) else {
                throw NSError(
                    domain: "WiFiArchiveStreamer",
                    code: 413,
                    userInfo: [
                        NSLocalizedDescriptionKey: "File '\(item.archivePath)' exceeds standard 32-bit ZIP limit (4 GiB); please download as TAR instead."
                    ]
                )
            }
            let entryBytes = UInt64(30 + nameLen) + UInt64(item.byteSize)
            let (nextOffset, overflow) = simulatedOffset.addingReportingOverflow(entryBytes)
            guard !overflow, nextOffset <= UInt64(UInt32.max) else {
                throw NSError(
                    domain: "WiFiArchiveStreamer",
                    code: 413,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Total ZIP archive exceeds standard 32-bit ZIP limit (4 GiB); please download as TAR instead."
                    ]
                )
            }
            let (nextCentral, cdOverflow) = centralDirBytes.addingReportingOverflow(UInt64(46 + nameLen))
            guard !cdOverflow, nextCentral <= UInt64(UInt32.max) else {
                throw NSError(
                    domain: "WiFiArchiveStreamer",
                    code: 413,
                    userInfo: [
                        NSLocalizedDescriptionKey: "ZIP central directory exceeds 32-bit ZIP limit; please download as TAR instead."
                    ]
                )
            }
            simulatedOffset = nextOffset
            centralDirBytes = nextCentral
        }
        let (totalSize, totalOverflow) = simulatedOffset.addingReportingOverflow(centralDirBytes)
        guard !totalOverflow, totalSize <= UInt64(UInt32.max) else {
            throw NSError(
                domain: "WiFiArchiveStreamer",
                code: 413,
                userInfo: [
                    NSLocalizedDescriptionKey: "Total ZIP archive exceeds standard 32-bit ZIP limit (4 GiB); please download as TAR instead."
                ]
            )
        }
    }

    private static func streamStoreZIP(
        items: [WiFiArchiveItem],
        chunkSize: Int,
        emitChunk: (Data) throws -> Void
    ) throws {
        try validateArchiveLimits(items: items, format: .zip)
        let safeChunk = max(4096, chunkSize)
        var records: [ZIPCentralRecord] = []
        var offset: UInt64 = 0

        for item in items {
            // Standard 32-bit ZIP store mode supports entries up to 4 GiB - 1; fail loudly instead of silently omitting (fixes LOCAL-03).
            guard item.byteSize >= 0, item.byteSize <= Int64(UInt32.max), offset <= UInt64(UInt32.max) else {
                throw NSError(
                    domain: "WiFiArchiveStreamer",
                    code: 413,
                    userInfo: [
                        NSLocalizedDescriptionKey: "File '\(item.archivePath)' exceeds standard 32-bit ZIP limit (4 GiB); use TAR format instead."
                    ]
                )
            }
            let crc = try fileCRC32(at: item.fileURL)
            let nameBytes = Array(item.archivePath.utf8)
            let size32 = UInt32(item.byteSize)
            let (dosTime, dosDate) = dosDateTime(from: item.modifiedAt)

            var localHeader = Data()
            appendUInt32LE(&localHeader, 0x04034B50) // Local file header signature
            appendUInt16LE(&localHeader, 20)         // Version needed (2.0)
            appendUInt16LE(&localHeader, 0x0800)     // UTF-8 filename flag
            appendUInt16LE(&localHeader, 0)          // Compression: store (0)
            appendUInt16LE(&localHeader, dosTime)
            appendUInt16LE(&localHeader, dosDate)
            appendUInt32LE(&localHeader, crc)
            appendUInt32LE(&localHeader, size32)
            appendUInt32LE(&localHeader, size32)
            appendUInt16LE(&localHeader, UInt16(nameBytes.count))
            appendUInt16LE(&localHeader, 0)          // Extra length
            localHeader.append(contentsOf: nameBytes)

            let recordOffset = UInt32(offset)
            try emitChunk(localHeader)
            offset += UInt64(localHeader.count)

            let handle = try FileHandle(forReadingFrom: item.fileURL)
            defer { try? handle.close() }
            var remaining = item.byteSize
            while remaining > 0 {
                let toRead = Int(min(Int64(safeChunk), remaining))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else { break }
                try emitChunk(chunk)
                offset += UInt64(chunk.count)
                remaining -= Int64(chunk.count)
            }
            guard remaining == 0 else {
                throw NSError(
                    domain: "WiFiArchiveStreamer",
                    code: 500,
                    userInfo: [NSLocalizedDescriptionKey: "File '\(item.archivePath)' changed size while archiving"]
                )
            }

            records.append(ZIPCentralRecord(
                nameBytes: nameBytes,
                crc32: crc,
                size: size32,
                localHeaderOffset: recordOffset,
                dosTime: dosTime,
                dosDate: dosDate
            ))
        }

        let centralDirOffset = UInt32(min(offset, UInt64(UInt32.max)))
        var centralDir = Data()
        for rec in records {
            appendUInt32LE(&centralDir, 0x02014B50) // Central file header signature
            appendUInt16LE(&centralDir, 20)         // Version made by
            appendUInt16LE(&centralDir, 20)         // Version needed
            appendUInt16LE(&centralDir, 0x0800)     // UTF-8 flag
            appendUInt16LE(&centralDir, 0)          // Compression: store
            appendUInt16LE(&centralDir, rec.dosTime)
            appendUInt16LE(&centralDir, rec.dosDate)
            appendUInt32LE(&centralDir, rec.crc32)
            appendUInt32LE(&centralDir, rec.size)
            appendUInt32LE(&centralDir, rec.size)
            appendUInt16LE(&centralDir, UInt16(rec.nameBytes.count))
            appendUInt16LE(&centralDir, 0)          // Extra length
            appendUInt16LE(&centralDir, 0)          // Comment length
            appendUInt16LE(&centralDir, 0)          // Disk start
            appendUInt16LE(&centralDir, 0)          // Internal attrs
            appendUInt32LE(&centralDir, 0)          // External attrs
            appendUInt32LE(&centralDir, rec.localHeaderOffset)
            centralDir.append(contentsOf: rec.nameBytes)
        }

        // End of central directory record
        var eocd = Data()
        appendUInt32LE(&eocd, 0x06054B50)
        appendUInt16LE(&eocd, 0)
        appendUInt16LE(&eocd, 0)
        appendUInt16LE(&eocd, UInt16(min(records.count, Int(UInt16.max))))
        appendUInt16LE(&eocd, UInt16(min(records.count, Int(UInt16.max))))
        appendUInt32LE(&eocd, UInt32(centralDir.count))
        appendUInt32LE(&eocd, centralDirOffset)
        appendUInt16LE(&eocd, 0)

        var trailer = centralDir
        trailer.append(eocd)
        try emitChunk(trailer)
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2024)) - 1980
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2
        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Pipelined Directory JSON Cache (100x perf)

/// Thread-safe mtime-keyed cache for `GET /api/files` JSON responses so repeated browser polls
/// hit O(1) pre-serialized UTF-8 `Data` with zero directory scans.
public final class WiFiDirectoryJSONCache: @unchecked Sendable {
    private struct Entry {
        let directoryMtime: Date?
        let cachedAt: Date
        let jsonData: Data
        let etag: String
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private var entry: Entry?

    public init(ttl: TimeInterval = 2.0) {
        self.ttl = max(0.1, ttl)
    }

    public func invalidate() {
        lock.withLock { entry = nil }
    }

    public func getOrBuild(
        directory: URL,
        builder: () -> Data
    ) -> (data: Data, etag: String) {
        let now = Date()
        let currentMtime = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let cached = lock.withLock({ entry }),
           cached.directoryMtime == currentMtime,
           now.timeIntervalSince(cached.cachedAt) < ttl {
            return (cached.jsonData, cached.etag)
        }
        let freshData = builder()
        let hash = WiFiArchiveStreamer.crc32(of: freshData)
        let etag = "\"\(freshData.count)-\(String(format: "%08x", hash))\""
        lock.withLock {
            entry = Entry(directoryMtime: currentMtime, cachedAt: now, jsonData: freshData, etag: etag)
        }
        return (freshData, etag)
    }
}
