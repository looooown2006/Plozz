import Foundation

// MARK: - 100x Performance: DanmakuCacheStore & N057: DanmakuLocalDiskCache

/// Cached danmaku payload entry stored with LZFSE compression, ETag, and TTL metadata.
public struct DanmakuDiskCacheEntry: Codable, Equatable, Sendable {
    public let key: String
    public let etag: String?
    public let cachedAt: Date
    public let ttlSeconds: TimeInterval
    public let comments: [DanmakuComment]

    public init(
        key: String,
        etag: String? = nil,
        cachedAt: Date = Date(),
        ttlSeconds: TimeInterval = 7 * 24 * 3600,
        comments: [DanmakuComment]
    ) {
        self.key = key
        self.etag = etag
        self.cachedAt = cachedAt
        self.ttlSeconds = ttlSeconds.isFinite ? max(60.0, ttlSeconds) : (7 * 24 * 3600)
        self.comments = comments
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince(cachedAt) > ttlSeconds
    }
}

/// Compressed local disk cache keyed by episode ID or media content hash with ETag, TTL,
/// LZFSE compression, and bounded LRU disk quota for instant offline danmaku replay.
public actor DanmakuLocalDiskCache {
    public static let shared = DanmakuLocalDiskCache()

    private static let magicHeader: [UInt8] = [0x50, 0x4C, 0x5A, 0x44, 0x01] // "PLZD\x01"
    private let directoryURL: URL
    private let maxDiskBytes: Int
    private var memoryCache: [String: DanmakuDiskCacheEntry] = [:]
    private let maxMemoryEntries: Int

    public init(
        directoryURL: URL? = nil,
        maxDiskBytes: Int = 64 * 1024 * 1024,
        maxMemoryEntries: Int = 16
    ) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directoryURL = caches.appendingPathComponent("PlozzDanmakuCache", isDirectory: true)
        }
        self.maxDiskBytes = max(1024 * 1024, maxDiskBytes)
        self.maxMemoryEntries = max(2, maxMemoryEntries)
    }

    /// Generates a stable filesystem-safe cache key from episode/media identity.
    public static func makeKey(title: String, episodeHint: String? = nil, fileHash: String? = nil) -> String {
        let raw = "\(title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\((episodeHint ?? "").lowercased())|\((fileHash ?? "").lowercased())"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    /// Loads a cached entry from memory or LZFSE-compressed disk file.
    /// When `allowExpired` is `true`, stale entries are returned (e.g., for offline replay or ETag revalidation).
    public func load(
        forKey key: String,
        allowExpired: Bool = false,
        now: Date = Date()
    ) -> DanmakuDiskCacheEntry? {
        let safeKey = Self.sanitizeKey(key)
        if let cached = memoryCache[safeKey] {
            if allowExpired || !cached.isExpired(now: now) {
                return cached
            }
            return nil
        }

        let fileURL = fileURL(forSafeKey: safeKey)
        guard let diskData = try? Data(contentsOf: fileURL), !diskData.isEmpty else {
            return nil
        }

        let jsonData: Data
        if diskData.count > Self.magicHeader.count && Array(diskData.prefix(Self.magicHeader.count)) == Self.magicHeader {
            let compressedPayload = Data(diskData.dropFirst(Self.magicHeader.count))
            guard let decompressed = try? (compressedPayload as NSData).decompressed(using: .lzfse) as Data else {
                return nil
            }
            jsonData = decompressed
        } else {
            jsonData = diskData
        }

        guard let entry = try? JSONDecoder().decode(DanmakuDiskCacheEntry.self, from: jsonData) else {
            return nil
        }
        storeInMemory(entry, forSafeKey: safeKey)
        if allowExpired || !entry.isExpired(now: now) {
            return entry
        }
        return nil
    }

    /// Returns stored ETag (even if expired) for HTTP `If-None-Match` conditional revalidation.
    public func storedETag(forKey key: String) -> String? {
        load(forKey: key, allowExpired: true)?.etag
    }

    /// Refreshes timestamp & ETag of an existing entry after an HTTP 304 Not Modified response.
    public func touch(forKey key: String, etag: String? = nil, ttlSeconds: TimeInterval? = nil) {
        guard let existing = load(forKey: key, allowExpired: true) else { return }
        let refreshed = DanmakuDiskCacheEntry(
            key: existing.key,
            etag: etag ?? existing.etag,
            cachedAt: Date(),
            ttlSeconds: ttlSeconds ?? existing.ttlSeconds,
            comments: existing.comments
        )
        save(refreshed)
    }

    /// Compresses and atomically persists an entry to disk, enforcing bounded LRU cache quota.
    public func save(_ entry: DanmakuDiskCacheEntry) {
        let safeKey = Self.sanitizeKey(entry.key)
        storeInMemory(entry, forSafeKey: safeKey)

        guard let encoded = try? JSONEncoder().encode(entry) else { return }
        let payload: Data
        if let compressed = try? (encoded as NSData).compressed(using: .lzfse) as Data {
            var framed = Data(capacity: Self.magicHeader.count + compressed.count)
            framed.append(contentsOf: Self.magicHeader)
            framed.append(compressed)
            payload = framed
        } else {
            payload = encoded
        }

        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let target = fileURL(forSafeKey: safeKey)
        try? payload.write(to: target, options: .atomic)
        evictIfNeeded()
    }

    public func remove(forKey key: String) {
        let safeKey = Self.sanitizeKey(key)
        memoryCache.removeValue(forKey: safeKey)
        try? FileManager.default.removeItem(at: fileURL(forSafeKey: safeKey))
    }

    public func clearAll() {
        memoryCache.removeAll()
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func storeInMemory(_ entry: DanmakuDiskCacheEntry, forSafeKey safeKey: String) {
        if memoryCache.count >= maxMemoryEntries, memoryCache[safeKey] == nil, let oldest = memoryCache.keys.first {
            memoryCache.removeValue(forKey: oldest)
        }
        memoryCache[safeKey] = entry
    }

    private func fileURL(forSafeKey safeKey: String) -> URL {
        directoryURL.appendingPathComponent("\(safeKey).plzdm")
    }

    private static func sanitizeKey(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter {
            ($0.value >= 48 && $0.value <= 57) ||
            ($0.value >= 65 && $0.value <= 90) ||
            ($0.value >= 97 && $0.value <= 122) ||
            $0.value == 45 || $0.value == 95
        }
        let cleaned = String(String.UnicodeScalarView(allowed))
        return cleaned.isEmpty ? makeKey(title: raw) : String(cleaned.prefix(64))
    }

    private func evictIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct FileMeta {
            let url: URL
            let size: Int
            let modified: Date
        }

        var files: [FileMeta] = []
        var totalSize = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = values?.fileSize ?? 0
            let mod = values?.contentModificationDate ?? .distantPast
            totalSize += size
            files.append(FileMeta(url: url, size: size, modified: mod))
        }

        guard totalSize > maxDiskBytes else { return }
        files.sort { $0.modified < $1.modified }
        for f in files where totalSize > maxDiskBytes {
            try? fm.removeItem(at: f.url)
            totalSize -= f.size
        }
    }
}

/// Alias matching the performance subsystem name `DanmakuCacheStore`.
public typealias DanmakuCacheStore = DanmakuLocalDiskCache

// MARK: - N059: DanmakuPeakChapterExporter

/// Player-jumpable highlight chapter synthesized from a danmaku heatmap energy peak.
public struct DanmakuHighlightChapter: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let startTime: TimeInterval
    public let peakTime: TimeInterval
    public let endTime: TimeInterval
    public let energy: Double
    public let commentCount: Int
    public let sampleQuote: String?

    public init(
        id: String,
        title: String,
        startTime: TimeInterval,
        peakTime: TimeInterval,
        endTime: TimeInterval,
        energy: Double,
        commentCount: Int,
        sampleQuote: String?
    ) {
        self.id = id
        self.title = title
        self.startTime = startTime
        self.peakTime = peakTime
        self.endTime = endTime
        self.energy = energy
        self.commentCount = commentCount
        self.sampleQuote = sampleQuote
    }
}

/// Converts `DanmakuHeatmapData` peaks into jumpable player chapters and FFMETADATA chapter files.
public enum DanmakuPeakChapterExporter: Sendable {
    public static func exportChapters(
        from heatmap: DanmakuHeatmapData,
        leadInSeconds: TimeInterval = 4.0,
        leadOutSeconds: TimeInterval = 8.0
    ) -> [DanmakuHighlightChapter] {
        guard !heatmap.peaks.isEmpty else { return [] }
        let safeLeadIn = leadInSeconds.isFinite ? max(0.0, min(30.0, leadInSeconds)) : 4.0
        let safeLeadOut = leadOutSeconds.isFinite ? max(1.0, min(60.0, leadOutSeconds)) : 8.0

        return heatmap.peaks.enumerated().map { idx, peak in
            let start = max(0.0, peak.timeSeconds - safeLeadIn)
            let rawEnd = peak.timeSeconds + safeLeadOut
            let end = heatmap.duration > 0 ? min(heatmap.duration, rawEnd) : rawEnd
            let quote = peak.sampleText?.trimmingCharacters(in: .whitespacesAndNewlines)
            let shortTitle: String
            if let quote, !quote.isEmpty {
                let clipped = quote.count > 16 ? "\(quote.prefix(16))…" : quote
                shortTitle = "高能 #\(idx + 1) · \(clipped)"
            } else {
                shortTitle = "高能时刻 #\(idx + 1)"
            }
            return DanmakuHighlightChapter(
                id: "peak-\(peak.id)",
                title: shortTitle,
                startTime: start,
                peakTime: peak.timeSeconds,
                endTime: max(start + 1.0, end),
                energy: peak.energy,
                commentCount: peak.commentCount,
                sampleQuote: quote
            )
        }
    }

    /// Formats highlight chapters in standard FFmpeg `FFMETADATA1` format.
    public static func exportFFMetadata(from chapters: [DanmakuHighlightChapter]) -> String {
        var lines: [String] = [";FFMETADATA1"]
        for ch in chapters {
            let startMs = Int64((ch.startTime * 1000.0).rounded())
            let endMs = Int64((ch.endTime * 1000.0).rounded())
            let escapedTitle = ch.title
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "=", with: "\\=")
                .replacingOccurrences(of: ";", with: "\\;")
                .replacingOccurrences(of: "#", with: "\\#")
                .replacingOccurrences(of: "\n", with: " ")
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(startMs)")
            lines.append("END=\(endMs)")
            lines.append("title=\(escapedTitle)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - N060: DanmakuSearchIndex

/// Search match result pointing to an exact jumpable timestamp inside a loaded danmaku stream.
public struct DanmakuSearchHit: Equatable, Identifiable, Sendable {
    public let id: String
    public let comment: DanmakuComment
    public let timeSeconds: TimeInterval
    public let matchedText: String

    public init(comment: DanmakuComment) {
        self.id = comment.id
        self.comment = comment
        self.timeSeconds = comment.timeSeconds
        self.matchedText = comment.text
    }
}

/// Fast in-memory inverted bigram/character index for instant tap-to-seek search inside 100k+ danmaku streams.
public struct DanmakuSearchIndex: Sendable {
    private let comments: ContiguousArray<DanmakuComment>
    private let loweredTexts: ContiguousArray<String>
    private let bigramPostings: [String: [Int]]

    public static let empty = DanmakuSearchIndex(comments: [])

    public init(comments: [DanmakuComment]) {
        let sorted = ContiguousArray(comments.sorted { $0.timeSeconds < $1.timeSeconds })
        self.comments = sorted
        var lowered = ContiguousArray<String>()
        lowered.reserveCapacity(sorted.count)
        var postings: [String: [Int]] = [:]
        postings.reserveCapacity(min(sorted.count * 2, 16_384))

        for (idx, comment) in sorted.enumerated() {
            let low = comment.text.lowercased()
            lowered.append(low)
            let chars = Array(low)
            if chars.count >= 2 {
                var seenBigrams = Set<String>()
                for k in 0..<(chars.count - 1) {
                    let gram = String([chars[k], chars[k + 1]])
                    if seenBigrams.insert(gram).inserted {
                        postings[gram, default: []].append(idx)
                    }
                }
            }
        }

        self.loweredTexts = lowered
        self.bigramPostings = postings
    }

    public var count: Int { comments.count }

    /// Searches loaded danmaku in chronological order, using inverted bigram intersection for queries >= 2 chars.
    public func search(_ query: String, limit: Int = 100) -> [DanmakuSearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, limit > 0, !comments.isEmpty else { return [] }

        let chars = Array(needle)
        if chars.count >= 2 {
            // Intersect rarest bigram posting list first for sub-millisecond search on 100k comments.
            var lists: [[Int]] = []
            for k in 0..<(chars.count - 1) {
                let gram = String([chars[k], chars[k + 1]])
                guard let list = bigramPostings[gram] else { return [] }
                lists.append(list)
            }
            lists.sort { $0.count < $1.count }
            let seedList = lists[0]
            var hits: [DanmakuSearchHit] = []
            hits.reserveCapacity(min(limit, seedList.count))
            for idx in seedList {
                if loweredTexts[idx].contains(needle) {
                    hits.append(DanmakuSearchHit(comment: comments[idx]))
                    if hits.count >= limit { break }
                }
            }
            return hits
        }

        // Single-character fallback linear scan
        var hits: [DanmakuSearchHit] = []
        hits.reserveCapacity(min(limit, 64))
        for idx in comments.indices {
            if loweredTexts[idx].contains(needle) {
                hits.append(DanmakuSearchHit(comment: comments[idx]))
                if hits.count >= limit { break }
            }
        }
        return hits
    }
}

// MARK: - N062: DanmakuOffsetMemoryStore

/// Persists per-episode and per-series danmaku time offsets so manual sync adjustments carry across playback sessions.
public final class DanmakuOffsetMemoryStore: @unchecked Sendable {
    public static let shared = DanmakuOffsetMemoryStore()

    private struct StoragePayload: Codable {
        var episodeOffsets: [String: TimeInterval]
        var seriesOffsets: [String: TimeInterval]
    }

    private let lock = NSLock()
    private let storageURL: URL?
    private var episodeOffsets: [String: TimeInterval] = [:]
    private var seriesOffsets: [String: TimeInterval] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            self.storageURL = base?.appendingPathComponent("PlozzDanmaku/time_offsets.json")
        }
        loadFromDisk()
    }

    /// Resolves effective offset: episode-specific override takes precedence, falling back to series default.
    public func offset(episodeKey: String?, seriesKey: String? = nil) -> TimeInterval {
        lock.withLock {
            if let ep = normalizeKey(episodeKey), let val = episodeOffsets[ep] {
                return val
            }
            if let series = normalizeKey(seriesKey), let val = seriesOffsets[series] {
                return val
            }
            return 0.0
        }
    }

    public func setEpisodeOffset(_ offsetSeconds: TimeInterval, for episodeKey: String) {
        guard let key = normalizeKey(episodeKey), offsetSeconds.isFinite else { return }
        let clamped = max(-3600.0, min(3600.0, offsetSeconds))
        lock.withLock {
            if abs(clamped) < 1e-4 {
                episodeOffsets.removeValue(forKey: key)
            } else {
                episodeOffsets[key] = clamped
            }
        }
        saveToDisk()
    }

    public func setSeriesOffset(_ offsetSeconds: TimeInterval, for seriesKey: String) {
        guard let key = normalizeKey(seriesKey), offsetSeconds.isFinite else { return }
        let clamped = max(-3600.0, min(3600.0, offsetSeconds))
        lock.withLock {
            if abs(clamped) < 1e-4 {
                seriesOffsets.removeValue(forKey: key)
            } else {
                seriesOffsets[key] = clamped
            }
        }
        saveToDisk()
    }

    public func clearAll() {
        lock.withLock {
            episodeOffsets.removeAll()
            seriesOffsets.removeAll()
        }
        saveToDisk()
    }

    private func normalizeKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func loadFromDisk() {
        guard let url = storageURL,
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(StoragePayload.self, from: data) else {
            return
        }
        lock.withLock {
            episodeOffsets = payload.episodeOffsets
            seriesOffsets = payload.seriesOffsets
        }
    }

    private func saveToDisk() {
        guard let url = storageURL else { return }
        // Hold lock across snapshot + encode + atomic write so older snapshots cannot overwrite newer writes (fixes DM-05).
        lock.withLock {
            let payload = StoragePayload(episodeOffsets: episodeOffsets, seriesOffsets: seriesOffsets)
            guard let data = try? JSONEncoder().encode(payload) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - N063: DanmakuLocalComposer

/// Allows users to compose, persist, edit, and merge personal timestamped local danmaku reactions per media item.
public final class DanmakuLocalComposer: @unchecked Sendable {
    public static let shared = DanmakuLocalComposer()

    private let lock = NSLock()
    private let storageURL: URL?
    private var commentsByMediaKey: [String: [DanmakuComment]] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            self.storageURL = base?.appendingPathComponent("PlozzDanmaku/local_comments.json")
        }
        loadFromDisk()
    }

    /// Creates and stores a personal local comment/reaction marker for `mediaKey`.
    @discardableResult
    public func addComment(
        mediaKey: String,
        text: String,
        at timeSeconds: TimeInterval,
        mode: DanmakuMode = .scroll,
        colorRGB: UInt32 = 0xFFD60A
    ) -> DanmakuComment? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, timeSeconds.isFinite, timeSeconds >= 0 else { return nil }
        let key = mediaKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }

        let comment = DanmakuComment(
            id: "local-\(UUID().uuidString)",
            timeSeconds: timeSeconds,
            mode: mode,
            colorRGB: colorRGB & 0xFFFFFF,
            text: trimmed,
            userIDHash: "local_me",
            weight: 1,
            isLocal: true
        )

        lock.withLock {
            var list = commentsByMediaKey[key] ?? []
            list.append(comment)
            list.sort { $0.timeSeconds < $1.timeSeconds }
            commentsByMediaKey[key] = list
        }
        saveToDisk()
        return comment
    }

    public func comments(for mediaKey: String) -> [DanmakuComment] {
        let key = mediaKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return [] }
        return lock.withLock { commentsByMediaKey[key] ?? [] }
    }

    @discardableResult
    public func removeComment(id: String, mediaKey: String) -> Bool {
        let key = mediaKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let removed = lock.withLock { () -> Bool in
            guard var list = commentsByMediaKey[key] else { return false }
            let before = list.count
            list.removeAll { $0.id == id }
            if list.isEmpty {
                commentsByMediaKey.removeValue(forKey: key)
            } else {
                commentsByMediaKey[key] = list
            }
            return list.count != before
        }
        if removed { saveToDisk() }
        return removed
    }

    /// Merges remote stream comments with personal local comments in ascending chronological order.
    public func merge(remote: [DanmakuComment], mediaKey: String) -> [DanmakuComment] {
        let local = comments(for: mediaKey)
        guard !local.isEmpty else { return remote }
        var combined = remote
        combined.reserveCapacity(remote.count + local.count)
        combined.append(contentsOf: local)
        combined.sort { $0.timeSeconds < $1.timeSeconds }
        return combined
    }

    private func loadFromDisk() {
        guard let url = storageURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [DanmakuComment]].self, from: data) else {
            return
        }
        lock.withLock { commentsByMediaKey = decoded }
    }

    private func saveToDisk() {
        guard let url = storageURL else { return }
        // Hold lock across snapshot + encode + atomic write so concurrent commits serialize cleanly (fixes DM-05).
        lock.withLock {
            guard let data = try? JSONEncoder().encode(commentsByMediaKey) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - N066: DanmakuExportService

/// Exports filtered, offset-shifted, or folded danmaku streams to standard Bilibili XML or ASS subtitle files.
public enum DanmakuExportService: Sendable {
    public struct ASSExportConfig: Equatable, Sendable {
        public var playResX: Int
        public var playResY: Int
        public var fontName: String
        public var fontSize: Int
        public var scrollDuration: TimeInterval
        public var fixedDuration: TimeInterval
        public var opacity: Double

        public init(
            playResX: Int = 1920,
            playResY: Int = 1080,
            fontName: String = "PingFang SC",
            fontSize: Int = 42,
            scrollDuration: TimeInterval = 8.0,
            fixedDuration: TimeInterval = 4.0,
            opacity: Double = 0.85
        ) {
            self.playResX = max(320, playResX)
            self.playResY = max(240, playResY)
            self.fontName = fontName.isEmpty ? "Sans" : fontName
            self.fontSize = max(14, min(96, fontSize))
            self.scrollDuration = max(2.0, scrollDuration)
            self.fixedDuration = max(1.0, fixedDuration)
            self.opacity = opacity.isFinite ? max(0.1, min(1.0, opacity)) : 0.85
        }
    }

    /// Exports comments to standard Bilibili `<i><d p="...">...</d></i>` XML with XML entity escaping.
    public static func exportBilibiliXML(
        _ comments: [DanmakuComment],
        timeOffset: TimeInterval = 0.0,
        filterRuleSet: DanmakuFilterRuleSet? = nil,
        foldDuplicates: Bool = false
    ) -> String {
        let prepared = prepareComments(
            comments,
            timeOffset: timeOffset,
            filterRuleSet: filterRuleSet,
            foldDuplicates: foldDuplicates
        )
        var lines: [String] = []
        lines.reserveCapacity(prepared.count + 4)
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<i>")
        let nowEpoch = Int(Date().timeIntervalSince1970)
        for (idx, c) in prepared.enumerated() {
            let fontSizeInt = Int((c.fontSize ?? 25.0).rounded())
            let uid = escapeXML(c.userIDHash ?? "0")
            let p = String(
                format: "%.3f,%d,%d,%u,%d,0,%@,%d",
                c.timeSeconds,
                c.mode.rawValue,
                fontSizeInt,
                c.colorRGB & 0xFFFFFF,
                nowEpoch,
                uid,
                idx + 1
            )
            lines.append("  <d p=\"\(p)\">\(escapeXML(c.text))</d>")
        }
        lines.append("</i>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports comments to a playable ASS subtitle script with scroll `\move(...)` and top/bottom `\an` positioning.
    public static func exportASS(
        _ comments: [DanmakuComment],
        config: ASSExportConfig = ASSExportConfig(),
        timeOffset: TimeInterval = 0.0,
        filterRuleSet: DanmakuFilterRuleSet? = nil,
        foldDuplicates: Bool = false
    ) -> String {
        let prepared = prepareComments(
            comments,
            timeOffset: timeOffset,
            filterRuleSet: filterRuleSet,
            foldDuplicates: foldDuplicates
        )

        let alphaByte = UInt8(max(0, min(255, Int(((1.0 - config.opacity) * 255.0).rounded()))))
        let alphaHex = String(format: "%02X", alphaByte)

        var lines: [String] = [
            "[Script Info]",
            "ScriptType: v4.00+",
            "PlayResX: \(config.playResX)",
            "PlayResY: \(config.playResY)",
            "WrapStyle: 2",
            "ScaledBorderAndShadow: yes",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            "Style: R2L,\(config.fontName),\(config.fontSize),&\(alphaHex)FFFFFF,&H00FFFFFF,&\(alphaHex)000000,&H80000000,1,0,0,0,100,100,0,0,1,1.6,1.0,7,0,0,0,1",
            "Style: Top,\(config.fontName),\(config.fontSize),&\(alphaHex)FFFFFF,&H00FFFFFF,&\(alphaHex)000000,&H80000000,1,0,0,0,100,100,0,0,1,1.6,1.0,8,0,0,16,1",
            "Style: Bottom,\(config.fontName),\(config.fontSize),&\(alphaHex)FFFFFF,&H00FFFFFF,&\(alphaHex)000000,&H80000000,1,0,0,0,100,100,0,0,1,1.6,1.0,2,0,0,96,1",
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
        ]
        lines.reserveCapacity(lines.count + prepared.count)

        let rowHeight = max(28, config.fontSize + 10)
        let maxLanes = max(1, (config.playResY * 3 / 4) / rowHeight)
        var laneNextAvailable = Array(repeating: -1.0, count: maxLanes)

        for c in prepared {
            let duration = (c.mode == .scroll || c.mode == .reverse) ? config.scrollDuration : config.fixedDuration
            let startStr = formatASSTime(c.timeSeconds)
            let endStr = formatASSTime(c.timeSeconds + duration)
            let colorTag = c.colorRGB == 0xFFFFFF ? "" : "\\c&H\(rgbToASSBGRHex(c.colorRGB))&"
            let escapedText = escapeASSText(c.text)

            switch c.mode {
            case .scroll, .reverse:
                var lane = 0
                for candidate in 0..<maxLanes {
                    if laneNextAvailable[candidate] <= c.timeSeconds {
                        lane = candidate
                        break
                    }
                }
                laneNextAvailable[lane] = c.timeSeconds + max(1.2, duration * 0.35)
                let y = 24 + lane * rowHeight
                let estWidth = Int(DanmakuGlyphWidthEstimator.estimateWidth(of: c.text, fontSize: Double(config.fontSize)))
                let xStart = c.mode == .scroll ? (config.playResX + 20) : (-estWidth - 20)
                let xEnd = c.mode == .scroll ? (-estWidth - 20) : (config.playResX + 20)
                lines.append("Dialogue: 0,\(startStr),\(endStr),R2L,,0,0,0,,{\\move(\(xStart),\(y),\(xEnd),\(y))\(colorTag)}\(escapedText)")

            case .top:
                let tag = colorTag.isEmpty ? "{\\an8}" : "{\\an8\(colorTag)}"
                lines.append("Dialogue: 1,\(startStr),\(endStr),Top,,0,0,0,,\(tag)\(escapedText)")

            case .bottom:
                let tag = colorTag.isEmpty ? "{\\an2}" : "{\\an2\(colorTag)}"
                lines.append("Dialogue: 1,\(startStr),\(endStr),Bottom,,0,0,0,,\(tag)\(escapedText)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private static func prepareComments(
        _ comments: [DanmakuComment],
        timeOffset: TimeInterval,
        filterRuleSet: DanmakuFilterRuleSet?,
        foldDuplicates: Bool
    ) -> [DanmakuComment] {
        var list = DanmakuLocalImporter.shiftTimestamps(comments, by: timeOffset, dropNegative: true)
        if let ruleSet = filterRuleSet {
            list = DanmakuFilterEngine.cached(for: ruleSet).filter(list).filtered
        }
        if foldDuplicates {
            list = DanmakuDuplicateFolder.fold(list).comments
        }
        list.sort { $0.timeSeconds < $1.timeSeconds }
        return list
    }

    private static func escapeXML(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func escapeASSText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "{", with: "｛")
            .replacingOccurrences(of: "}", with: "｝")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func rgbToASSBGRHex(_ rgb: UInt32) -> String {
        let r = (rgb >> 16) & 0xFF
        let g = (rgb >> 8) & 0xFF
        let b = rgb & 0xFF
        return String(format: "%02X%02X%02X", b, g, r)
    }

    private static func formatASSTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0.0, seconds.isFinite ? seconds : 0.0)
        let totalCs = Int((clamped * 100.0).rounded())
        let cs = totalCs % 100
        let totalSec = totalCs / 100
        let sec = totalSec % 60
        let totalMin = totalSec / 60
        let min = totalMin % 60
        let hr = totalMin / 60
        return String(format: "%d:%02d:%02d.%02d", hr, min, sec, cs)
    }
}
