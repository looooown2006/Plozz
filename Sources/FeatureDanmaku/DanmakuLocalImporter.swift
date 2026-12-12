import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Supported local danmaku file formats.
public enum DanmakuLocalFormat: String, Codable, Hashable, Sendable {
    case bilibiliXML = "xml"
    case bilibiliJSON = "bilibili_json"
    case ass = "ass"
    case danDanJSON = "dandan_json"
    case acFunJSON = "acfun_json"
    case niconicoXML = "niconico_xml"
    case niconicoJSON = "niconico_json"
    case genericJSON = "json"
    case unknown = "unknown"
}

/// Options controlling local danmaku import and global time-offset shifting.
public struct DanmakuImportOptions: Equatable, Sendable {
    /// Global timestamp offset in seconds (positive delays danmaku, negative advances danmaku).
    public var timeOffsetSeconds: TimeInterval
    /// When `true`, comments shifted below 0.0s are dropped; when `false`, they are clamped to 0.0s.
    public var dropNegativeAfterShift: Bool
    /// Sorts imported comments in ascending `timeSeconds` order.
    public var sortByTime: Bool
    /// Deduplicates identical comments falling in the same 0.5s time bucket.
    public var deduplicate: Bool

    public init(
        timeOffsetSeconds: TimeInterval = 0.0,
        dropNegativeAfterShift: Bool = false,
        sortByTime: Bool = true,
        deduplicate: Bool = true
    ) {
        self.timeOffsetSeconds = timeOffsetSeconds.isFinite ? timeOffsetSeconds : 0.0
        self.dropNegativeAfterShift = dropNegativeAfterShift
        self.sortByTime = sortByTime
        self.deduplicate = deduplicate
    }
}

/// Result summary returned by `DanmakuLocalImporter`.
public struct DanmakuImportResult: Equatable, Sendable {
    public let format: DanmakuLocalFormat
    public let comments: [DanmakuComment]
    public let rawCount: Int
    public let droppedCount: Int
    public let appliedTimeOffset: TimeInterval

    public init(
        format: DanmakuLocalFormat,
        comments: [DanmakuComment],
        rawCount: Int,
        droppedCount: Int,
        appliedTimeOffset: TimeInterval
    ) {
        self.format = format
        self.comments = comments
        self.rawCount = rawCount
        self.droppedCount = droppedCount
        self.appliedTimeOffset = appliedTimeOffset
    }
}

/// Imports local Bilibili `.xml`/`.json`, AcFun `.json`, Niconico `.xml`/`.json`, DanDanPlay `.json`,
/// generic `.json`, and `.ass`/`.ssa` danmaku files with automatic format detection, encoding fallback,
/// `[V4+ Styles]` color/alignment inheritance, and global time-offset shifting.
public enum DanmakuLocalImporter: Sendable {
    private static let assTagRegex = try? NSRegularExpression(pattern: #"\{[^{}]*\}"#)

    private struct ASSStyleDef {
        let colorRGB: UInt32?
        let alignment: Int?
    }

    /// Reads and imports a local danmaku file from disk.
    public static func importFile(
        at url: URL,
        options: DanmakuImportOptions = DanmakuImportOptions()
    ) throws -> DanmakuImportResult {
        let data = try Data(contentsOf: url)
        return importData(data, fileExtension: url.pathExtension, options: options)
    }

    /// Imports danmaku comments from raw file `Data` with optional file extension hint.
    public static func importData(
        _ data: Data,
        fileExtension: String? = nil,
        options: DanmakuImportOptions = DanmakuImportOptions()
    ) -> DanmakuImportResult {
        guard !data.isEmpty else {
            return DanmakuImportResult(
                format: .unknown,
                comments: [],
                rawCount: 0,
                droppedCount: 0,
                appliedTimeOffset: options.timeOffsetSeconds
            )
        }

        let ext = fileExtension?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hint: DanmakuLocalFormat?
        switch ext {
        case "xml": hint = .bilibiliXML
        case "ass", "ssa": hint = .ass
        case "json": hint = .genericJSON
        default: hint = nil
        }

        // Single-pass JSON fast-path (fixing B060: no double JSONSerialization & handles empty valid JSON).
        if hint == .genericJSON || looksLikeJSON(data) {
            let jsonData: Data
            if data.count >= 3 && data[data.startIndex] == 0xEF && data[data.index(after: data.startIndex)] == 0xBB && data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
                jsonData = Data(data.dropFirst(3))
            } else {
                jsonData = data
            }
            if let jsonObj = try? JSONSerialization.jsonObject(with: jsonData) {
                let (parsed, dialect) = DanmakuPlatformParsers.parseJSONObject(jsonObj)
                let resolved = mapPlatformFormat(dialect, fallback: .genericJSON)
                return finalize(parsed, format: resolved, options: options)
            }
        }

        guard let text = DanmakuPlatformParsers.decodeTextWithFallback(data) else {
            return DanmakuImportResult(
                format: .unknown,
                comments: [],
                rawCount: 0,
                droppedCount: 0,
                appliedTimeOffset: options.timeOffsetSeconds
            )
        }

        return importText(text, formatHint: hint, options: options)
    }

    /// Imports danmaku comments from decoded text content.
    public static func importText(
        _ text: String,
        formatHint: DanmakuLocalFormat? = nil,
        options: DanmakuImportOptions = DanmakuImportOptions()
    ) -> DanmakuImportResult {
        let stripped = stripUTF8BOM(text)
        let format = formatHint ?? detectFormat(from: stripped)

        let raw: [DanmakuComment]
        let resolvedFormat: DanmakuLocalFormat
        switch format {
        case .ass:
            raw = parseASS(stripped)
            resolvedFormat = .ass
        case .niconicoXML:
            raw = DanmakuPlatformParsers.parseNiconicoXML(stripped)
            resolvedFormat = .niconicoXML
        case .bilibiliXML:
            if stripped.range(of: "<chat", options: [.caseInsensitive]) != nil &&
               stripped.range(of: "<d", options: [.caseInsensitive]) == nil {
                raw = DanmakuPlatformParsers.parseNiconicoXML(stripped)
                resolvedFormat = .niconicoXML
            } else {
                raw = DanmakuPlatformParsers.parseBilibiliXML(stripped)
                resolvedFormat = .bilibiliXML
            }
        case .danDanJSON, .genericJSON, .bilibiliJSON, .acFunJSON, .niconicoJSON:
            let data = Data(stripped.utf8)
            if let jsonObj = try? JSONSerialization.jsonObject(with: data) {
                let (parsed, dialect) = DanmakuPlatformParsers.parseJSONObject(jsonObj)
                raw = parsed
                resolvedFormat = mapPlatformFormat(dialect, fallback: format)
            } else {
                raw = []
                resolvedFormat = format
            }
        case .unknown:
            if stripped.contains("[Events]") || stripped.contains("Dialogue:") {
                raw = parseASS(stripped)
                resolvedFormat = .ass
            } else if let data = stripped.data(using: .utf8),
                      let jsonObj = try? JSONSerialization.jsonObject(with: data) {
                let (parsed, dialect) = DanmakuPlatformParsers.parseJSONObject(jsonObj)
                raw = parsed
                resolvedFormat = mapPlatformFormat(dialect, fallback: .genericJSON)
            } else if stripped.range(of: "<chat", options: [.caseInsensitive]) != nil {
                raw = DanmakuPlatformParsers.parseNiconicoXML(stripped)
                resolvedFormat = raw.isEmpty ? .unknown : .niconicoXML
            } else {
                raw = DanmakuPlatformParsers.parseBilibiliXML(stripped)
                resolvedFormat = raw.isEmpty ? .unknown : .bilibiliXML
            }
        }

        return finalize(raw, format: resolvedFormat, options: options)
    }

    /// Shifts all comment timestamps by `offsetSeconds` (positive delays, negative advances),
    /// always preserving metadata (`userIDHash`, `fontSize`, `weight`, `isLocal`) and filtering non-finite timestamps.
    public static func shiftTimestamps(
        _ comments: [DanmakuComment],
        by offsetSeconds: TimeInterval,
        dropNegative: Bool = false
    ) -> [DanmakuComment] {
        let safeOffset = offsetSeconds.isFinite ? offsetSeconds : 0.0
        var shifted: [DanmakuComment] = []
        shifted.reserveCapacity(comments.count)

        for comment in comments {
            guard comment.timeSeconds.isFinite, comment.timeSeconds < 1e9 else { continue }
            let nextTime = comment.timeSeconds + safeOffset
            if nextTime < 0 {
                if dropNegative { continue }
                shifted.append(comment.with(timeSeconds: 0.0))
            } else if nextTime < 1e9 {
                shifted.append(abs(safeOffset) > 1e-9 ? comment.with(timeSeconds: nextTime) : comment)
            }
        }
        return shifted
    }

    /// Parses ASS/SSA subtitle files (including DanmakuFactory / Bilibili2ASS / Aegisub karaoke exports)
    /// with `[V4+ Styles]` color & alignment inheritance and inline `{...}` override tag parsing.
    public static func parseASS(_ content: String) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        var playResY: Double = 1080.0
        var startIdx = 1
        var styleIdx = 3
        var textIdx = 9
        var expectedFieldCount = 10

        var styleNameIdx = 0
        var styleColorIdx = 3
        var styleAlignIdx = 18
        var styleFieldCount = 23
        var stylesByName: [String: ASSStyleDef] = [:]

        enum Section {
            case other
            case scriptInfo
            case styles
            case events
        }
        var currentSection: Section = .other

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix(";") { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                let lowerSection = line.lowercased()
                if lowerSection == "[events]" {
                    currentSection = .events
                } else if lowerSection == "[v4+ styles]" || lowerSection == "[v4 styles]" {
                    currentSection = .styles
                } else if lowerSection == "[script info]" {
                    currentSection = .scriptInfo
                } else {
                    currentSection = .other
                }
                continue
            }

            switch currentSection {
            case .scriptInfo, .other:
                if line.lowercased().hasPrefix("playresy:") {
                    let valStr = line.dropFirst("playresy:".count).trimmingCharacters(in: .whitespaces)
                    if let parsed = Double(valStr), parsed.isFinite, parsed > 0 {
                        playResY = parsed
                    }
                }

            case .styles:
                let lowerLine = line.lowercased()
                if lowerLine.hasPrefix("format:") {
                    let fields = line.dropFirst("format:".count)
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    if let n = fields.firstIndex(of: "name") { styleNameIdx = n }
                    if let c = fields.firstIndex(of: "primarycolour") { styleColorIdx = c }
                    if let a = fields.firstIndex(of: "alignment") { styleAlignIdx = a }
                    styleFieldCount = max(fields.count, max(styleNameIdx, max(styleColorIdx, styleAlignIdx)) + 1)
                } else if lowerLine.hasPrefix("style:") {
                    let payload = String(line.dropFirst("style:".count)).trimmingCharacters(in: .whitespaces)
                    let fields = splitASSFields(payload, maxFields: styleFieldCount)
                    guard fields.indices.contains(styleNameIdx) else { continue }
                    let nameKey = fields[styleNameIdx].lowercased()
                    let styleColor = fields.indices.contains(styleColorIdx)
                        ? DanmakuPlatformParsers.parseASSColorHex(fields[styleColorIdx])
                        : nil
                    let styleAlign = fields.indices.contains(styleAlignIdx)
                        ? Int(fields[styleAlignIdx].trimmingCharacters(in: .whitespaces))
                        : nil
                    stylesByName[nameKey] = ASSStyleDef(colorRGB: styleColor, alignment: styleAlign)
                }

            case .events:
                let lowerLine = line.lowercased()
                if lowerLine.hasPrefix("format:") {
                    let fields = line.dropFirst("format:".count)
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    if let s = fields.firstIndex(of: "start") { startIdx = s }
                    if let st = fields.firstIndex(of: "style") { styleIdx = st }
                    if let t = fields.firstIndex(of: "text") { textIdx = t }
                    expectedFieldCount = max(1, max(fields.count, textIdx + 1))
                    continue
                }

                guard lowerLine.hasPrefix("dialogue:") else { continue }
                let payload = String(line.dropFirst("dialogue:".count)).trimmingCharacters(in: .whitespaces)
                let fields = splitASSFields(payload, maxFields: expectedFieldCount)
                guard fields.count > max(startIdx, textIdx) else { continue }

                guard let timeSeconds = parseASSTimestamp(fields[startIdx]),
                      timeSeconds.isFinite, timeSeconds >= 0 else { continue }

                let styleName = fields.indices.contains(styleIdx) ? fields[styleIdx].lowercased() : ""
                let styleDef = stylesByName[styleName]
                let rawText = fields[textIdx]
                let tagMeta = DanmakuPlatformParsers.extractASSTagMetadata(from: rawText)

                let colorRGB = tagMeta.colorRGB ?? styleDef?.colorRGB ?? 0xFFFFFF
                let mode = inferASSMode(
                    tagMeta: tagMeta,
                    styleName: styleName,
                    styleAlignment: styleDef?.alignment,
                    playResY: playResY
                )
                let cleanedText = cleanASSText(rawText)
                guard !cleanedText.isEmpty else { continue }

                results.append(DanmakuComment(
                    timeSeconds: timeSeconds,
                    mode: mode,
                    colorRGB: colorRGB,
                    text: cleanedText
                ))
            }
        }

        return results
    }

    // MARK: - Helpers

    private static func finalize(
        _ raw: [DanmakuComment],
        format: DanmakuLocalFormat,
        options: DanmakuImportOptions
    ) -> DanmakuImportResult {
        var processed = shiftTimestamps(
            raw,
            by: options.timeOffsetSeconds,
            dropNegative: options.dropNegativeAfterShift
        )

        if options.deduplicate {
            var seen = Set<String>()
            seen.reserveCapacity(processed.count)
            processed = processed.filter { comment in
                guard comment.timeSeconds.isFinite, comment.timeSeconds >= 0, comment.timeSeconds < 1e9 else {
                    return false
                }
                let normalizedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalizedText.isEmpty else { return false }
                let bucket = Int64((comment.timeSeconds * 2.0).rounded(.towardZero))
                let key = "\(bucket)|\(comment.mode.rawValue)|\(normalizedText)"
                return seen.insert(key).inserted
            }
        }

        if options.sortByTime {
            processed.sort { $0.timeSeconds < $1.timeSeconds }
        }

        let dropped = max(0, raw.count - processed.count)
        return DanmakuImportResult(
            format: format,
            comments: processed,
            rawCount: raw.count,
            droppedCount: dropped,
            appliedTimeOffset: options.timeOffsetSeconds
        )
    }

    private static func mapPlatformFormat(
        _ dialect: DanmakuPlatformFormat,
        fallback: DanmakuLocalFormat
    ) -> DanmakuLocalFormat {
        switch dialect {
        case .bilibiliXML: return .bilibiliXML
        case .bilibiliJSON: return .bilibiliJSON
        case .danDanPlayJSON: return .danDanJSON
        case .acFunJSON: return .acFunJSON
        case .niconicoXML: return .niconicoXML
        case .niconicoJSON: return .niconicoJSON
        case .genericJSON: return .genericJSON
        case .ass: return .ass
        case .unknown: return fallback
        }
    }

    private static func stripUTF8BOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    private static func looksLikeJSON(_ data: Data) -> Bool {
        for byte in data.prefix(64) {
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D ||
               byte == 0xEF || byte == 0xBB || byte == 0xBF {
                continue
            }
            return byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[")
        }
        return false
    }

    private static func detectFormat(from text: String) -> DanmakuLocalFormat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Check ASS section headers before `[` JSON array detection so `[Script Info]` is never misclassified as JSON (fixes DM-02).
        if trimmed.hasPrefix("[Script Info]") ||
           trimmed.hasPrefix("[V4+ Styles]") ||
           trimmed.hasPrefix("[V4 Styles]") ||
           trimmed.hasPrefix("[Events]") {
            return .ass
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if trimmed.contains("\"comments\"") { return .danDanJSON }
            if trimmed.contains("\"danmakus\"") || trimmed.contains("\"danmaku\"") { return .acFunJSON }
            if trimmed.contains("\"threads\"") || trimmed.contains("\"vposMs\"") { return .niconicoJSON }
            if trimmed.contains("\"elems\"") { return .bilibiliJSON }
            return .genericJSON
        }
        if trimmed.contains("[Events]") || trimmed.contains("Dialogue:") {
            return .ass
        }
        if trimmed.range(of: "<chat", options: [.caseInsensitive]) != nil {
            return .niconicoXML
        }
        if trimmed.range(of: "<d", options: [.caseInsensitive]) != nil || trimmed.contains("<i>") {
            return .bilibiliXML
        }
        return .unknown
    }

    private static func splitASSFields(_ line: String, maxFields: Int) -> [String] {
        let safeMax = max(1, maxFields)
        var fields: [String] = []
        fields.reserveCapacity(safeMax)
        var start = line.startIndex
        var idx = start
        while idx < line.endIndex && fields.count < safeMax - 1 {
            if line[idx] == "," {
                fields.append(String(line[start..<idx]).trimmingCharacters(in: .whitespaces))
                start = line.index(after: idx)
                idx = start
            } else {
                idx = line.index(after: idx)
            }
        }
        fields.append(String(line[start..<line.endIndex]))
        return fields
    }

    private static func parseASSTimestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), h.isFinite, h >= 0,
              let m = Double(parts[1]), m.isFinite, m >= 0, m < 60,
              let s = Double(parts[2]), s.isFinite, s >= 0, s < 60 else {
            return nil
        }
        let total = h * 3600.0 + m * 60.0 + s
        return total.isFinite ? total : nil
    }

    private static func inferASSMode(
        tagMeta: DanmakuASSTagMetadata,
        styleName: String,
        styleAlignment: Int?,
        playResY: Double
    ) -> DanmakuMode {
        if tagMeta.isMove {
            return tagMeta.isReverseMove ? .reverse : .scroll
        }
        if styleName.contains("l2r") || styleName.contains("reverse") { return .reverse }
        if styleName.contains("top") { return .top }
        if styleName.contains("bottom") || styleName.contains("btm") { return .bottom }
        if styleName.contains("r2l") || styleName.contains("scroll") { return .scroll }

        if let align = tagMeta.alignment ?? styleAlignment {
            if align >= 7 { return .top }
            if align <= 3 { return .bottom }
        }

        if let yVal = tagMeta.posY, yVal.isFinite, playResY > 0 {
            let ratio = yVal / playResY
            if ratio <= 0.35 { return .top }
            if ratio >= 0.65 { return .bottom }
        }
        return .scroll
    }

    private static func cleanASSText(_ rawText: String) -> String {
        var text = rawText
        if let tagRegex = assTagRegex {
            // Strip nested or flat `{...}` blocks safely without leaving stray override text.
            for _ in 0..<3 {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                let replaced = tagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
                if replaced == text { break }
                text = replaced
            }
        }
        text = text
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\h", with: " ")
        // Collapse repeated spaces produced by stripped tags/linebreaks.
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
