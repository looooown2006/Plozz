import Foundation

/// Single parsed external subtitle cue from `.srt` or `.vtt` files (P15).
public struct ExternalSubtitleCue: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval
    public let text: String

    public init(id: Int, startSeconds: TimeInterval, endSeconds: TimeInterval, text: String) {
        self.id = id
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
    }
}

/// Fast `.srt` and `.vtt` external subtitle parser with UTF-8 BOM handling, VTT STYLE/REGION skipping,
/// inline HTML & ASS override tag stripping, and O(log N) binary-search lookup (B086).
public enum ExternalSubtitleParser {
    /// Parses `.srt` or `.vtt` subtitle text into time-sorted cues.
    public static func parse(content: String) -> [ExternalSubtitleCue] {
        // Strip leading UTF-8 BOM if present (B086).
        let withoutBOM = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        let normalized = withoutBOM
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")

        var cues: [ExternalSubtitleCue] = []
        cues.reserveCapacity(blocks.count)
        var nextID = 1

        for rawBlock in blocks {
            let lines = rawBlock
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard !lines.isEmpty else { continue }
            let upperFirst = lines[0].uppercased()
            if upperFirst.hasPrefix("WEBVTT")
                || upperFirst.hasPrefix("NOTE")
                || upperFirst.hasPrefix("STYLE")
                || upperFirst.hasPrefix("REGION") {
                continue
            }

            guard let timingLineIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }
            guard let (start, end) = parseTimingLine(lines[timingLineIndex]), end > start else {
                continue
            }

            let textLines = lines.dropFirst(timingLineIndex + 1)
            guard !textLines.isEmpty else { continue }
            let joined = stripInlineTags(textLines.joined(separator: "\n"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else { continue }

            cues.append(ExternalSubtitleCue(id: nextID, startSeconds: start, endSeconds: end, text: joined))
            nextID += 1
        }

        return cues.sorted { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            return lhs.endSeconds < rhs.endSeconds
        }
    }

    /// Loads and parses a local `.srt` or `.vtt` file URL (handles security-scoped access).
    public static func parse(url: URL) throws -> [ExternalSubtitleCue] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        return parse(content: text)
    }

    /// O(log N) binary search for the active subtitle cue at `time`.
    /// Supports long overlapping cues without a 30s truncation cutoff (B086).
    public static func activeCue(in sortedCues: [ExternalSubtitleCue], at time: TimeInterval) -> ExternalSubtitleCue? {
        guard !sortedCues.isEmpty, time.isFinite, time >= 0 else { return nil }
        var low = 0
        var high = sortedCues.count - 1
        var candidateIndex: Int?

        while low <= high {
            let mid = low + (high - low) / 2
            let cue = sortedCues[mid]
            if cue.startSeconds <= time {
                candidateIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let startIdx = candidateIndex else { return nil }
        // Check exact match first, then scan backwards up to 64 cues for overlapping long cues.
        var idx = startIdx
        var scanned = 0
        while idx >= 0 && scanned < 64 {
            let cue = sortedCues[idx]
            if time >= cue.startSeconds && time <= cue.endSeconds {
                return cue
            }
            idx -= 1
            scanned += 1
        }
        return nil
    }

    private static func parseTimingLine(_ line: String) -> (TimeInterval, TimeInterval)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let startRaw = parts[0].trimmingCharacters(in: .whitespaces)
        // WebVTT may include trailing cue settings (e.g. "align:start") after end time.
        let endRaw = parts[1]
            .trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .first
            .map(String.init) ?? ""
        guard let start = parseTimestamp(startRaw), let end = parseTimestamp(endRaw) else {
            return nil
        }
        return (start, end)
    }

    private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let cleaned = raw.replacingOccurrences(of: ",", with: ".")
        let components = cleaned.split(separator: ":")
        guard components.count == 2 || components.count == 3 else { return nil }

        if components.count == 3 {
            guard let h = Double(components[0]),
                  let m = Double(components[1]),
                  let s = Double(components[2]),
                  h.isFinite, m.isFinite, s.isFinite else { return nil }
            return max(0, h * 3600 + m * 60 + s)
        } else {
            guard let m = Double(components[0]),
                  let s = Double(components[1]),
                  m.isFinite, s.isFinite else { return nil }
            return max(0, m * 60 + s)
        }
    }

    /// Strips inline HTML (`<i>`, `<font>`, `<c.color>`) and ASS/SSA override blocks (`{\an8}`).
    private static func stripInlineTags(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var insideAngle = false
        var insideBrace = false
        for char in input {
            if char == "<" {
                insideAngle = true
            } else if char == ">" && insideAngle {
                insideAngle = false
            } else if char == "{" {
                insideBrace = true
            } else if char == "}" && insideBrace {
                insideBrace = false
            } else if !insideAngle && !insideBrace {
                output.append(char)
            }
        }
        return output
    }
}
