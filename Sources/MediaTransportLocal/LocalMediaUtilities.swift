import Foundation

// MARK: - N023: M3UPlaylistCodec (Parse & Export .m3u / .m3u8 Playlists)

/// Single item inside a local or LAN `.m3u` / `.m3u8` playlist (N023).
public struct M3UPlaylistEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let location: String
    public let durationSeconds: Double?
    public let groupTitle: String?
    public let attributes: [String: String]
    public let vlcOptions: [String]

    public init(
        id: String = UUID().uuidString,
        title: String,
        location: String,
        durationSeconds: Double? = nil,
        groupTitle: String? = nil,
        attributes: [String: String] = [:],
        vlcOptions: [String] = []
    ) {
        self.id = id
        self.title = title
        self.location = location
        self.durationSeconds = durationSeconds
        self.groupTitle = groupTitle
        self.attributes = attributes
        self.vlcOptions = vlcOptions
    }
}

/// Parsed `.m3u` / `.m3u8` playlist document (N023).
public struct M3UPlaylist: Codable, Hashable, Sendable {
    public let title: String?
    public let entries: [M3UPlaylistEntry]

    public init(title: String? = nil, entries: [M3UPlaylistEntry]) {
        self.title = title
        self.entries = entries
    }
}

/// Full `#EXTM3U` / `#EXTINF` / `#EXTGRP` / `#EXTVLCOPT` parser & exporter for local/LAN playlists (N023).
public enum M3UPlaylistCodec {
    public static func parse(_ text: String, baseDirectory: URL? = nil) -> M3UPlaylist {
        var cleaned = text
        if cleaned.hasPrefix("\u{FEFF}") {
            cleaned.removeFirst()
        }
        let lines = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var playlistTitle: String?
        var entries: [M3UPlaylistEntry] = []
        var pendingDuration: Double?
        var pendingTitle: String?
        var pendingAttrs: [String: String] = [:]
        var pendingGroup: String?
        var pendingVLCOpts: [String] = []

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if line.uppercased().hasPrefix("#PLAYLIST:") {
                    let val = String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { playlistTitle = val }
                } else if line.uppercased().hasPrefix("#EXTINF:") {
                    let payload = String(line.dropFirst("#EXTINF:".count))
                    let parsed = parseExtInf(payload)
                    pendingDuration = parsed.duration
                    pendingTitle = parsed.title
                    pendingAttrs = parsed.attributes
                    if let g = parsed.attributes["group-title"], !g.isEmpty {
                        pendingGroup = g
                    }
                } else if line.uppercased().hasPrefix("#EXTGRP:") {
                    let val = String(line.dropFirst("#EXTGRP:".count)).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { pendingGroup = val }
                } else if line.uppercased().hasPrefix("#EXTVLCOPT:") {
                    let val = String(line.dropFirst("#EXTVLCOPT:".count)).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { pendingVLCOpts.append(val) }
                }
                continue
            }

            let resolvedLocation: String
            if let baseDirectory,
               !line.contains("://"),
               !line.hasPrefix("/") {
                resolvedLocation = baseDirectory.appendingPathComponent(line).standardizedFileURL.path
            } else {
                resolvedLocation = line
            }

            let fallbackTitle = URL(fileURLWithPath: line).deletingPathExtension().lastPathComponent
            let title = (pendingTitle?.isEmpty == false) ? pendingTitle! : (fallbackTitle.isEmpty ? line : fallbackTitle)

            entries.append(M3UPlaylistEntry(
                id: "m3u-\(entries.count)-\(line.hashValue)",
                title: title,
                location: resolvedLocation,
                durationSeconds: pendingDuration,
                groupTitle: pendingGroup,
                attributes: pendingAttrs,
                vlcOptions: pendingVLCOpts
            ))

            pendingDuration = nil
            pendingTitle = nil
            pendingAttrs = [:]
            pendingGroup = nil
            pendingVLCOpts = []
        }

        return M3UPlaylist(title: playlistTitle, entries: entries)
    }

    public static func export(_ playlist: M3UPlaylist) -> String {
        var lines: [String] = ["#EXTM3U"]
        if let title = playlist.title, !title.isEmpty {
            lines.append("#PLAYLIST:\(sanitizeLine(title))")
        }
        for entry in playlist.entries {
            let dur = entry.durationSeconds.map { Int($0.rounded()) } ?? -1
            var attrPairs = entry.attributes
            if let group = entry.groupTitle, !group.isEmpty, attrPairs["group-title"] == nil {
                attrPairs["group-title"] = group
            }
            let attrFragment = attrPairs.keys.sorted().map { key -> String in
                let val = sanitizeAttributeValue(attrPairs[key] ?? "")
                return "\(key)=\"\(val)\""
            }.joined(separator: " ")

            let headerPrefix = attrFragment.isEmpty ? "#EXTINF:\(dur)" : "#EXTINF:\(dur) \(attrFragment)"
            lines.append("\(headerPrefix),\(sanitizeLine(entry.title))")

            if let group = entry.groupTitle, !group.isEmpty {
                lines.append("#EXTGRP:\(sanitizeLine(group))")
            }
            for opt in entry.vlcOptions where !opt.isEmpty {
                lines.append("#EXTVLCOPT:\(sanitizeLine(opt))")
            }
            lines.append(sanitizeLine(entry.location))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func read(from url: URL) throws -> M3UPlaylist {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return parse(text, baseDirectory: url.deletingLastPathComponent())
    }

    public static func write(_ playlist: M3UPlaylist, to url: URL) throws {
        let content = export(playlist)
        guard let data = content.data(using: .utf8) else {
            throw NSError(domain: "M3UPlaylistCodec", code: 1)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static func parseExtInf(_ payload: String) -> (duration: Double?, title: String?, attributes: [String: String]) {
        // Split at the first comma outside quotes.
        var inQuotes = false
        var commaIndex: String.Index?
        var idx = payload.startIndex
        while idx < payload.endIndex {
            let ch = payload[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                commaIndex = idx
                break
            }
            idx = payload.index(after: idx)
        }

        let metaPart = commaIndex.map { String(payload[..<$0]) } ?? payload
        let titlePart = commaIndex.map { String(payload[payload.index(after: $0)...]).trimmingCharacters(in: .whitespaces) }

        let trimmedMeta = metaPart.trimmingCharacters(in: .whitespaces)
        let firstSpace = trimmedMeta.firstIndex(where: \.isWhitespace)
        let durationStr = firstSpace.map { String(trimmedMeta[..<$0]) } ?? trimmedMeta
        let parsedDuration = Double(durationStr).flatMap { $0 >= 0 ? $0 : nil }

        var attrs: [String: String] = [:]
        if let firstSpace {
            let attrStr = String(trimmedMeta[firstSpace...])
            var cursor = attrStr.startIndex
            while cursor < attrStr.endIndex {
                while cursor < attrStr.endIndex && attrStr[cursor].isWhitespace {
                    cursor = attrStr.index(after: cursor)
                }
                guard cursor < attrStr.endIndex else { break }
                guard let eqIdx = attrStr[cursor...].firstIndex(of: "=") else { break }
                let key = String(attrStr[cursor..<eqIdx]).trimmingCharacters(in: .whitespaces).lowercased()
                var valStart = attrStr.index(after: eqIdx)
                guard valStart < attrStr.endIndex else { break }
                let value: String
                if attrStr[valStart] == "\"" {
                    valStart = attrStr.index(after: valStart)
                    if let endQuote = attrStr[valStart...].firstIndex(of: "\"") {
                        value = String(attrStr[valStart..<endQuote])
                        cursor = attrStr.index(after: endQuote)
                    } else {
                        value = String(attrStr[valStart...])
                        cursor = attrStr.endIndex
                    }
                } else {
                    if let nextSpace = attrStr[valStart...].firstIndex(where: \.isWhitespace) {
                        value = String(attrStr[valStart..<nextSpace])
                        cursor = nextSpace
                    } else {
                        value = String(attrStr[valStart...])
                        cursor = attrStr.endIndex
                    }
                }
                if !key.isEmpty {
                    attrs[key] = value
                }
            }
        }
        return (parsedDuration, titlePart, attrs)
    }

    private static func sanitizeLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    private static func sanitizeAttributeValue(_ s: String) -> String {
        sanitizeLine(s).replacingOccurrences(of: "\"", with: "'")
    }
}

// MARK: - N024: LocalDuplicateScanner (Fast Size + Partial-Hash Deduplicator)

/// Group of duplicate local files sharing identical size and content fingerprint (N024).
public struct LocalDuplicateGroup: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let byteSize: Int64
    public let fingerprint: String
    public let files: [URL]

    public var wastedBytes: Int64 {
        guard files.count > 1 else { return 0 }
        return byteSize * Int64(files.count - 1)
    }

    public init(byteSize: Int64, fingerprint: String, files: [URL]) {
        self.id = "\(byteSize)-\(fingerprint)"
        self.byteSize = byteSize
        self.fingerprint = fingerprint
        self.files = files
    }
}

/// Summary report emitted by `LocalDuplicateScanner` (N024).
public struct LocalDuplicateReport: Hashable, Sendable {
    public let scannedFileCount: Int
    public let hashedCandidateCount: Int
    public let duplicateGroups: [LocalDuplicateGroup]
    public let totalWastedBytes: Int64
    public let scanDurationMs: Double

    public init(
        scannedFileCount: Int,
        hashedCandidateCount: Int,
        duplicateGroups: [LocalDuplicateGroup],
        totalWastedBytes: Int64,
        scanDurationMs: Double
    ) {
        self.scannedFileCount = scannedFileCount
        self.hashedCandidateCount = hashedCandidateCount
        self.duplicateGroups = duplicateGroups
        self.totalWastedBytes = totalWastedBytes
        self.scanDurationMs = scanDurationMs
    }
}

/// Fast 3-stage duplicate file scanner: size bucketing -> head/middle/tail partial hash -> optional full confirmation (N024).
public struct LocalDuplicateScanner: Sendable {
    public let minimumFileSizeBytes: Int64
    public let sampleChunkBytes: Int
    public let verifyFullContent: Bool

    public init(
        minimumFileSizeBytes: Int64 = 1024,
        sampleChunkBytes: Int = 16 * 1024,
        verifyFullContent: Bool = false
    ) {
        self.minimumFileSizeBytes = max(1, minimumFileSizeBytes)
        self.sampleChunkBytes = max(1024, sampleChunkBytes)
        self.verifyFullContent = verifyFullContent
    }

    /// Scans `directoryURL` recursively (with symlink containment) and returns grouped duplicates sorted by wasted bytes.
    public func scan(directoryURL: URL, includeHiddenFiles: Bool = false) -> LocalDuplicateReport {
        let start = Date()
        let accessed = directoryURL.startAccessingSecurityScopedResource()
        defer { if accessed { directoryURL.stopAccessingSecurityScopedResource() } }

        let resolvedRoot = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : (resolvedRoot + "/")
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = includeHiddenFiles ? [] : [.skipsHiddenFiles]

        var bySize: [Int64: [URL]] = [:]
        var scannedCount = 0

        if let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: options
        ) {
            for case let fileURL as URL in enumerator {
                let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved == resolvedRoot || resolved.hasPrefix(rootPrefix) else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      vals.isRegularFile == true,
                      vals.isSymbolicLink != true,
                      let size = vals.fileSize.map(Int64.init) else {
                    continue
                }
                scannedCount += 1
                guard size >= minimumFileSizeBytes else { continue }
                bySize[size, default: []].append(fileURL)
            }
        }

        // Stage 2: Partial hash (head + middle + tail) only for size buckets with >= 2 files.
        var hashedCandidates = 0
        var partialBuckets: [String: (Int64, [URL])] = [:]

        for (size, urls) in bySize where urls.count >= 2 {
            for url in urls {
                hashedCandidates += 1
                guard let hash = partialFingerprint(url: url, byteSize: size) else { continue }
                let key = "\(size):\(hash)"
                if var existing = partialBuckets[key] {
                    existing.1.append(url)
                    partialBuckets[key] = existing
                } else {
                    partialBuckets[key] = (size, [url])
                }
            }
        }

        // Stage 3: Optional full streaming hash confirmation.
        var groups: [LocalDuplicateGroup] = []
        for (partialKey, pair) in partialBuckets where pair.1.count >= 2 {
            let (size, candidates) = pair
            if verifyFullContent && size > Int64(sampleChunkBytes * 3) {
                var fullBuckets: [String: [URL]] = [:]
                for url in candidates {
                    guard let fullHash = fullStreamFingerprint(url: url) else { continue }
                    fullBuckets[fullHash, default: []].append(url)
                }
                for (fullHash, matched) in fullBuckets where matched.count >= 2 {
                    groups.append(LocalDuplicateGroup(
                        byteSize: size,
                        fingerprint: fullHash,
                        files: matched.sorted { $0.path < $1.path }
                    ))
                }
            } else {
                let fp = partialKey.split(separator: ":", maxSplits: 1).last.map(String.init) ?? partialKey
                groups.append(LocalDuplicateGroup(
                    byteSize: size,
                    fingerprint: fp,
                    files: candidates.sorted { $0.path < $1.path }
                ))
            }
        }

        groups.sort { $0.wastedBytes > $1.wastedBytes }
        let totalWasted = groups.reduce(Int64(0)) { $0 + $1.wastedBytes }

        return LocalDuplicateReport(
            scannedFileCount: scannedCount,
            hashedCandidateCount: hashedCandidates,
            duplicateGroups: groups,
            totalWastedBytes: totalWasted,
            scanDurationMs: Date().timeIntervalSince(start) * 1000.0
        )
    }

    private func partialFingerprint(url: URL, byteSize: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        let offsets: [Int64]
        let chunk = Int64(sampleChunkBytes)
        if byteSize <= chunk * 3 {
            offsets = [0]
        } else {
            let mid = max(chunk, (byteSize / 2) - (chunk / 2))
            let tail = max(mid, byteSize - chunk)
            offsets = [0, mid, tail]
        }

        for off in offsets {
            do {
                try handle.seek(toOffset: UInt64(off))
                let readLen = byteSize <= chunk * 3 ? Int(byteSize) : sampleChunkBytes
                guard let data = try handle.read(upToCount: readLen) else { continue }
                mixFNV128(data, h1: &h1, h2: &h2)
            } catch {
                return nil
            }
        }
        return String(format: "%016llx%016llx", h1, h2)
    }

    private func fullStreamFingerprint(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        while true {
            guard let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
            mixFNV128(chunk, h1: &h1, h2: &h2)
        }
        return String(format: "%016llx%016llx", h1, h2)
    }

    private func mixFNV128(_ data: Data, h1: inout UInt64, h2: inout UInt64) {
        data.withUnsafeBytes { raw in
            for byte in raw {
                h1 ^= UInt64(byte)
                h1 &*= 0x100000001b3
                h2 ^= UInt64(byte ^ 0xA5)
                h2 &*= 0x100000001b3
                h2 = (h2 << 7) | (h2 >> 57)
            }
        }
    }
}

// MARK: - N025: SidecarSubtitleMatcher (Fuzzy Multi-Language Subtitle Scorer)

/// Scored subtitle candidate matched against a target video file (N025).
public struct ScoredSubtitleMatch: Hashable, Sendable {
    public let subtitle: LocalSubtitleSidecar
    public let score: Double
    public let reasons: [String]

    public init(subtitle: LocalSubtitleSidecar, score: Double, reasons: [String]) {
        self.subtitle = subtitle
        self.score = score
        self.reasons = reasons
    }
}

/// Fuzzy multi-language subtitle matcher scoring `.srt`/`.ass`/`.ssa`/`.vtt`/`.sub`/`.sup` candidates (N025).
public struct SidecarSubtitleMatcher: Sendable {
    public let preferredLanguages: [String]
    public let preferStyledFormats: Bool
    public let avoidForcedByDefault: Bool
    public let avoidSDHByDefault: Bool

    public init(
        preferredLanguages: [String] = ["zh-Hans", "zh", "zh-Hant", "en"],
        preferStyledFormats: Bool = true,
        avoidForcedByDefault: Bool = true,
        avoidSDHByDefault: Bool = false
    ) {
        self.preferredLanguages = preferredLanguages
        self.preferStyledFormats = preferStyledFormats
        self.avoidForcedByDefault = avoidForcedByDefault
        self.avoidSDHByDefault = avoidSDHByDefault
    }

    /// Ranks candidate subtitles for a video filename from best to worst match.
    public func rank(
        candidates: [LocalSubtitleSidecar],
        forVideoFileName videoFileName: String
    ) -> [ScoredSubtitleMatch] {
        let videoParsed = MediaFilenameParser.shared.parse(videoFileName)
        let videoStem = URL(fileURLWithPath: videoFileName)
            .deletingPathExtension()
            .lastPathComponent
            .precomposedStringWithCanonicalMapping
            .lowercased()
        let videoTokens = tokenize(videoStem)

        var scored: [ScoredSubtitleMatch] = []
        scored.reserveCapacity(candidates.count)

        for sub in candidates {
            var score = 0.0
            var reasons: [String] = []
            let subStem = URL(fileURLWithPath: sub.fileName)
                .deletingPathExtension()
                .lastPathComponent
                .precomposedStringWithCanonicalMapping
                .lowercased()

            // 1. Stem exact/prefix/token similarity
            if subStem == videoStem {
                score += 60.0
                reasons.append("exact-stem")
            } else if subStem.hasPrefix(videoStem + ".") || subStem.hasPrefix(videoStem + "_") || subStem.hasPrefix(videoStem + "-") || subStem.hasPrefix(videoStem + " ") {
                score += 52.0
                reasons.append("prefix-stem")
            } else {
                let subTokens = tokenize(subStem)
                let overlap = jaccardSimilarity(videoTokens, subTokens)
                if overlap > 0 {
                    score += overlap * 40.0
                    reasons.append(String(format: "fuzzy-%.0f%%", overlap * 100))
                }
            }

            // 2. Season/Episode agreement
            let subParsed = MediaFilenameParser.shared.parse(sub.fileName)
            if let vS = videoParsed.season, let vE = videoParsed.episode,
               let sS = subParsed.season, let sE = subParsed.episode {
                if vS == sS && vE == sE {
                    score += 20.0
                    reasons.append("episode-match")
                } else {
                    score -= 40.0
                    reasons.append("episode-mismatch")
                }
            }

            // 3. Language preference bonus
            if let lang = sub.languageCode {
                if let prefIdx = preferredLanguages.firstIndex(where: { $0.caseInsensitiveCompare(lang) == .orderedSame }) {
                    let bonus = max(4.0, 24.0 - Double(prefIdx) * 5.0)
                    score += bonus
                    reasons.append("lang:\(lang)")
                } else if preferredLanguages.contains(where: { lang.lowercased().hasPrefix($0.lowercased()) || $0.lowercased().hasPrefix(lang.lowercased()) }) {
                    score += 10.0
                    reasons.append("lang-family:\(lang)")
                }
            }

            // 4. Format quality ranking
            switch sub.format.lowercased() {
            case "ass", "ssa":
                score += preferStyledFormats ? 8.0 : 4.0
            case "srt":
                score += 6.0
            case "vtt":
                score += 5.0
            case "sup", "sub":
                score += 2.0
            default:
                break
            }

            // 5. Forced / SDH weighting
            if sub.isForced && avoidForcedByDefault {
                score -= 12.0
                reasons.append("forced-penalty")
            }
            if sub.isSDH && avoidSDHByDefault {
                score -= 4.0
                reasons.append("sdh-penalty")
            }

            scored.append(ScoredSubtitleMatch(subtitle: sub, score: score, reasons: reasons))
        }

        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.subtitle.fileName.localizedStandardCompare(rhs.subtitle.fileName) == .orderedAscending
        }
    }

    private func tokenize(_ text: String) -> Set<String> {
        let parts = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return Set(parts.map(String.init).filter { $0.count >= 2 })
    }

    private func jaccardSimilarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let inter = a.intersection(b).count
        let uni = a.union(b).count
        return uni > 0 ? Double(inter) / Double(uni) : 0
    }
}

// MARK: - N026: LocalStorageQuotaAnalyzer (Per-Type Space Breakdown)

/// Media file storage category for quota analysis (N026).
public enum LocalMediaStorageCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case video
    case audio
    case subtitle
    case artwork
    case metadata
    case playlist
    case other
}

/// Aggregated file count and byte usage for a single storage category (N026).
public struct LocalStorageCategoryUsage: Codable, Hashable, Identifiable, Sendable {
    public var id: String { category.rawValue }
    public let category: LocalMediaStorageCategory
    public let fileCount: Int
    public let totalBytes: Int64
    public let shareFraction: Double

    public init(category: LocalMediaStorageCategory, fileCount: Int, totalBytes: Int64, shareFraction: Double) {
        self.category = category
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.shareFraction = shareFraction
    }
}

/// Largest-file highlight entry inside a quota report (N026).
public struct LocalStorageFileEntry: Codable, Hashable, Identifiable, Sendable {
    public var id: String { relativePath }
    public let relativePath: String
    public let category: LocalMediaStorageCategory
    public let byteSize: Int64

    public init(relativePath: String, category: LocalMediaStorageCategory, byteSize: Int64) {
        self.relativePath = relativePath
        self.category = category
        self.byteSize = byteSize
    }
}

/// Full local folder storage quota breakdown report (N026).
public struct LocalStorageQuotaReport: Codable, Hashable, Sendable {
    public let rootPath: String
    public let totalBytes: Int64
    public let totalFileCount: Int
    public let volumeAvailableBytes: Int64?
    public let volumeTotalBytes: Int64?
    public let breakdown: [LocalStorageCategoryUsage]
    public let largestFiles: [LocalStorageFileEntry]
    public let analyzedAt: Date

    public init(
        rootPath: String,
        totalBytes: Int64,
        totalFileCount: Int,
        volumeAvailableBytes: Int64?,
        volumeTotalBytes: Int64?,
        breakdown: [LocalStorageCategoryUsage],
        largestFiles: [LocalStorageFileEntry],
        analyzedAt: Date = Date()
    ) {
        self.rootPath = rootPath
        self.totalBytes = totalBytes
        self.totalFileCount = totalFileCount
        self.volumeAvailableBytes = volumeAvailableBytes
        self.volumeTotalBytes = volumeTotalBytes
        self.breakdown = breakdown
        self.largestFiles = largestFiles
        self.analyzedAt = analyzedAt
    }
}

/// Computes per-media-type storage space usage, volume free headroom, and largest-file rankings (N026).
public struct LocalStorageQuotaAnalyzer: Sendable {
    public init() {}

    public static func classify(extension ext: String) -> LocalMediaStorageCategory {
        switch ext.lowercased() {
        case "mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "iso", "webm", "flv", "rmvb", "mpg", "mpeg":
            return .video
        case "flac", "mp3", "m4a", "wav", "ape", "alac", "aac", "ogg", "opus", "dsf", "dff", "aiff":
            return .audio
        case "srt", "ass", "ssa", "vtt", "sub", "sup", "idx":
            return .subtitle
        case "jpg", "jpeg", "png", "webp", "heic", "avif", "gif", "tbn":
            return .artwork
        case "nfo", "xml", "json":
            return .metadata
        case "m3u", "m3u8", "pls", "xspf":
            return .playlist
        default:
            return .other
        }
    }

    public func analyze(
        directoryURL: URL,
        topLargestCount: Int = 10,
        includeHiddenFiles: Bool = false
    ) -> LocalStorageQuotaReport {
        let accessed = directoryURL.startAccessingSecurityScopedResource()
        defer { if accessed { directoryURL.stopAccessingSecurityScopedResource() } }

        let resolvedRoot = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : (resolvedRoot + "/")
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = includeHiddenFiles ? [] : [.skipsHiddenFiles]

        var counts: [LocalMediaStorageCategory: Int] = [:]
        var bytesByCat: [LocalMediaStorageCategory: Int64] = [:]
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var topFiles: [LocalStorageFileEntry] = []
        let maxTop = max(0, topLargestCount)

        if let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: options
        ) {
            for case let fileURL as URL in enumerator {
                let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved == resolvedRoot || resolved.hasPrefix(rootPrefix) else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      vals.isRegularFile == true,
                      vals.isSymbolicLink != true else {
                    continue
                }
                let size = Int64(vals.fileSize ?? 0)
                let cat = Self.classify(extension: fileURL.pathExtension)
                counts[cat, default: 0] += 1
                bytesByCat[cat, default: 0] += size
                totalBytes += size
                totalFiles += 1

                if maxTop > 0 {
                    let rel = resolved.hasPrefix(rootPrefix) ? String(resolved.dropFirst(rootPrefix.count)) : fileURL.lastPathComponent
                    if topFiles.count < maxTop {
                        topFiles.append(LocalStorageFileEntry(relativePath: rel, category: cat, byteSize: size))
                        topFiles.sort { $0.byteSize > $1.byteSize }
                    } else if let smallest = topFiles.last, size > smallest.byteSize {
                        topFiles[topFiles.count - 1] = LocalStorageFileEntry(relativePath: rel, category: cat, byteSize: size)
                        topFiles.sort { $0.byteSize > $1.byteSize }
                    }
                }
            }
        }

        let breakdown: [LocalStorageCategoryUsage] = LocalMediaStorageCategory.allCases.map { cat in
            let catBytes = bytesByCat[cat] ?? 0
            let share = totalBytes > 0 ? Double(catBytes) / Double(totalBytes) : 0
            return LocalStorageCategoryUsage(
                category: cat,
                fileCount: counts[cat] ?? 0,
                totalBytes: catBytes,
                shareFraction: share
            )
        }.sorted { $0.totalBytes > $1.totalBytes }

        let volVals = try? directoryURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey
        ])
        let availableBytes = volVals?.volumeAvailableCapacityForImportantUsage
        let volumeTotal = volVals?.volumeTotalCapacity.map(Int64.init)

        return LocalStorageQuotaReport(
            rootPath: resolvedRoot,
            totalBytes: totalBytes,
            totalFileCount: totalFiles,
            volumeAvailableBytes: availableBytes,
            volumeTotalBytes: volumeTotal,
            breakdown: breakdown,
            largestFiles: topFiles
        )
    }
}
