import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Supported local danmaku file formats.
public enum DanmakuLocalFormat: String, Codable, Hashable, Sendable {
    case bilibiliXML = "xml"
    case ass = "ass"
    case danDanJSON = "dandan_json"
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

/// Imports local Bilibili `.xml`, `.ass`, and `.json` (DanDanPlay or generic array) danmaku files
/// with automatic format detection, encoding fallback, and global time-offset shifting.
public enum DanmakuLocalImporter: Sendable {
    private static let assTagRegex = try? NSRegularExpression(pattern: #"\{[^}]*\}"#)
    private static let assColorRegex = try? NSRegularExpression(pattern: #"\\(?:1c|c)&H([0-9A-Fa-f]{6})&?"#)
    private static let assAlignmentRegex = try? NSRegularExpression(pattern: #"\\an([1-9])"#)
    private static let assMoveRegex = try? NSRegularExpression(pattern: #"\\move\("#)
    private static let assPosRegex = try? NSRegularExpression(pattern: #"\\pos\(([^,]+),([^)]+)\)"#)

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

        // Fast-path JSON directly from Data when JSON is detected or hinted.
        if hint == .genericJSON || looksLikeJSON(data) {
            let parsed = DanmakuService.parsePayload(data)
            if !parsed.isEmpty {
                let format = detectJSONSubtype(data)
                return finalize(parsed, format: format, options: options)
            }
        }

        guard let text = decodeTextWithFallback(data) else {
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
        case .bilibiliXML:
            raw = DanmakuService.parsePayload(Data(stripped.utf8))
            resolvedFormat = .bilibiliXML
        case .danDanJSON, .genericJSON:
            let data = Data(stripped.utf8)
            raw = DanmakuService.parsePayload(data)
            resolvedFormat = detectJSONSubtype(data)
        case .unknown:
            if stripped.contains("[Events]") || stripped.contains("Dialogue:") {
                raw = parseASS(stripped)
                resolvedFormat = .ass
            } else {
                let data = Data(stripped.utf8)
                raw = DanmakuService.parsePayload(data)
                resolvedFormat = raw.isEmpty ? .unknown : (looksLikeJSON(data) ? detectJSONSubtype(data) : .bilibiliXML)
            }
        }

        return finalize(raw, format: resolvedFormat, options: options)
    }

    /// Shifts all comment timestamps by `offsetSeconds` (positive delays, negative advances).
    public static func shiftTimestamps(
        _ comments: [DanmakuComment],
        by offsetSeconds: TimeInterval,
        dropNegative: Bool = false
    ) -> [DanmakuComment] {
        guard offsetSeconds.isFinite, abs(offsetSeconds) > 1e-9 else { return comments }
        var shifted: [DanmakuComment] = []
        shifted.reserveCapacity(comments.count)
        for comment in comments {
            guard comment.timeSeconds.isFinite else { continue }
            let nextTime = comment.timeSeconds + offsetSeconds
            if nextTime < 0 {
                if dropNegative { continue }
                shifted.append(DanmakuComment(
                    id: comment.id,
                    timeSeconds: 0.0,
                    mode: comment.mode,
                    colorRGB: comment.colorRGB,
                    text: comment.text
                ))
            } else {
                shifted.append(DanmakuComment(
                    id: comment.id,
                    timeSeconds: nextTime,
                    mode: comment.mode,
                    colorRGB: comment.colorRGB,
                    text: comment.text
                ))
            }
        }
        return shifted
    }

    /// Parses ASS/SSA subtitle files (including DanmakuFactory / Bilibili2ASS exports) into `DanmakuComment`s.
    public static func parseASS(_ content: String) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        var playResY: Double = 1080.0
        var startIdx = 1
        var styleIdx = 3
        var textIdx = 9
        var expectedFieldCount = 10
        var inEvents = false

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix(";") { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                inEvents = line.caseInsensitiveCompare("[Events]") == .orderedSame
                continue
            }

            if !inEvents {
                if line.lowercased().hasPrefix("playresy:") {
                    let valStr = line.dropFirst("playresy:".count).trimmingCharacters(in: .whitespaces)
                    if let parsed = Double(valStr), parsed.isFinite, parsed > 0 {
                        playResY = parsed
                    }
                }
                continue
            }

            if line.lowercased().hasPrefix("format:") {
                let fields = line.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = fields.firstIndex(of: "start") { startIdx = s }
                if let st = fields.firstIndex(of: "style") { styleIdx = st }
                if let t = fields.firstIndex(of: "text") { textIdx = t }
                expectedFieldCount = max(fields.count, textIdx + 1)
                continue
            }

            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let payload = String(line.dropFirst("dialogue:".count)).trimmingCharacters(in: .whitespaces)
            let fields = splitASSFields(payload, maxFields: expectedFieldCount)
            guard fields.count > max(startIdx, textIdx) else { continue }

            guard let timeSeconds = parseASSTimestamp(fields[startIdx]),
                  timeSeconds.isFinite, timeSeconds >= 0 else { continue }

            let styleName = fields.indices.contains(styleIdx) ? fields[styleIdx].lowercased() : ""
            let rawText = fields[textIdx]
            let colorRGB = extractASSColorRGB(from: rawText) ?? 0xFFFFFF
            let mode = inferASSMode(rawText: rawText, styleName: styleName, playResY: playResY)
            let cleanedText = cleanASSText(rawText)
            guard !cleanedText.isEmpty else { continue }

            results.append(DanmakuComment(
                timeSeconds: timeSeconds,
                mode: mode,
                colorRGB: colorRGB,
                text: cleanedText
            ))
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
                let bucket = Int64((comment.timeSeconds * 2.0).rounded(.towardZero))
                let key = "\(bucket)|\(comment.mode.rawValue)|\(comment.text)"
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

    private static func decodeTextWithFallback(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gb18030)) {
            return gb
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func stripUTF8BOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    private static func looksLikeJSON(_ data: Data) -> Bool {
        for byte in data.prefix(64) {
            // Skip whitespace & UTF-8 BOM bytes
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D ||
               byte == 0xEF || byte == 0xBB || byte == 0xBF {
                continue
            }
            return byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[")
        }
        return false
    }

    private static func detectJSONSubtype(_ data: Data) -> DanmakuLocalFormat {
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           dict["comments"] != nil {
            return .danDanJSON
        }
        return .genericJSON
    }

    private static func detectFormat(from text: String) -> DanmakuLocalFormat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return trimmed.contains("\"comments\"") ? .danDanJSON : .genericJSON
        }
        if trimmed.contains("[Events]") || trimmed.contains("Dialogue:") {
            return .ass
        }
        if trimmed.contains("<d ") || trimmed.contains("<d\t") || trimmed.contains("<i>") {
            return .bilibiliXML
        }
        return .unknown
    }

    private static func splitASSFields(_ line: String, maxFields: Int) -> [String] {
        var fields: [String] = []
        fields.reserveCapacity(maxFields)
        var start = line.startIndex
        var idx = start
        while idx < line.endIndex && fields.count < maxFields - 1 {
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
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]) else {
            return nil
        }
        let total = h * 3600.0 + m * 60.0 + s
        return total.isFinite ? total : nil
    }

    private static func extractASSColorRGB(from rawText: String) -> UInt32? {
        guard let regex = assColorRegex else { return nil }
        let range = NSRange(rawText.startIndex..<rawText.endIndex, in: rawText)
        guard let match = regex.firstMatch(in: rawText, range: range),
              match.numberOfRanges >= 2,
              let hexRange = Range(match.range(at: 1), in: rawText),
              let bgr = UInt32(rawText[hexRange], radix: 16) else {
            return nil
        }
        // ASS colors are BBGGRR; convert to RRGGBB.
        let b = (bgr >> 16) & 0xFF
        let g = (bgr >> 8) & 0xFF
        let r = bgr & 0xFF
        return (r << 16) | (g << 8) | b
    }

    private static func inferASSMode(rawText: String, styleName: String, playResY: Double) -> DanmakuMode {
        let range = NSRange(rawText.startIndex..<rawText.endIndex, in: rawText)
        if let moveRegex = assMoveRegex, moveRegex.firstMatch(in: rawText, range: range) != nil {
            return .scroll
        }
        if styleName.contains("top") { return .top }
        if styleName.contains("bottom") || styleName.contains("btm") { return .bottom }
        if styleName.contains("r2l") || styleName.contains("scroll") { return .scroll }

        if let alignRegex = assAlignmentRegex,
           let match = alignRegex.firstMatch(in: rawText, range: range),
           match.numberOfRanges >= 2,
           let numRange = Range(match.range(at: 1), in: rawText),
           let align = Int(rawText[numRange]) {
            if align >= 7 { return .top }
            if align <= 3 { return .bottom }
        }

        if let posRegex = assPosRegex,
           let match = posRegex.firstMatch(in: rawText, range: range),
           match.numberOfRanges >= 3,
           let yRange = Range(match.range(at: 2), in: rawText),
           let yVal = Double(rawText[yRange].trimmingCharacters(in: .whitespaces)),
           playResY > 0 {
            let ratio = yVal / playResY
            if ratio <= 0.35 { return .top }
            if ratio >= 0.65 { return .bottom }
        }
        return .scroll
    }

    private static func cleanASSText(_ rawText: String) -> String {
        var text = rawText
        if let tagRegex = assTagRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = tagRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        text = text
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\h", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text
    }
}
