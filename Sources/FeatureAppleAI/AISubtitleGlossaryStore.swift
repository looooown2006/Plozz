import Foundation
import Combine

/// Controls which subtitle stream a glossary override applies to.
public enum AISubtitleGlossaryScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case original
    case translated
    case both

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "仅原文"
        case .translated: return "仅译文"
        case .both: return "原文与译文"
        }
    }
}

/// A custom terminology or character-name override applied post-recognition / pre-display.
public struct AISubtitleGlossaryEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var sourceTerm: String
    public var replacement: String
    public var scope: AISubtitleGlossaryScope
    public var isCaseSensitive: Bool
    public var isWholeWord: Bool
    public var isEnabled: Bool
    public var note: String

    public init(
        id: UUID = UUID(),
        sourceTerm: String,
        replacement: String,
        scope: AISubtitleGlossaryScope = .both,
        isCaseSensitive: Bool = false,
        isWholeWord: Bool = false,
        isEnabled: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.sourceTerm = sourceTerm
        self.replacement = replacement
        self.scope = scope
        self.isCaseSensitive = isCaseSensitive
        self.isWholeWord = isWholeWord
        self.isEnabled = isEnabled
        self.note = note
    }
}

/// Compiled, immutable Sendable matcher that applies custom glossary overrides in longest-term-first order.
public struct AISubtitleGlossaryEngine: Sendable {
    private struct CompiledRule: @unchecked Sendable {
        let entry: AISubtitleGlossaryEntry
        let regex: NSRegularExpression?
    }

    private let rules: [CompiledRule]

    public init(entries: [AISubtitleGlossaryEntry]) {
        let active = entries
            .filter { $0.isEnabled && !$0.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if lhs.sourceTerm.count != rhs.sourceTerm.count {
                    return lhs.sourceTerm.count > rhs.sourceTerm.count
                }
                return lhs.sourceTerm < rhs.sourceTerm
            }

        self.rules = active.map { entry in
            let regex: NSRegularExpression?
            if entry.isWholeWord {
                let escaped = NSRegularExpression.escapedPattern(for: entry.sourceTerm)
                let options: NSRegularExpression.Options = entry.isCaseSensitive ? [] : [.caseInsensitive]
                regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])", options: options)
            } else {
                regex = nil
            }
            return CompiledRule(entry: entry, regex: regex)
        }
    }

    public var isEmpty: Bool { rules.isEmpty }

    /// Applies matching glossary rules to a single text string for the requested stream scope.
    public func apply(to text: String, scope: AISubtitleGlossaryScope) -> String {
        guard !rules.isEmpty, !text.isEmpty else { return text }
        var output = text
        for rule in rules {
            guard rule.entry.scope == .both || rule.entry.scope == scope else { continue }
            if let regex = rule.regex {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                let template = NSRegularExpression.escapedTemplate(for: rule.entry.replacement)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: template)
            } else {
                let options: String.CompareOptions = rule.entry.isCaseSensitive ? [] : [.caseInsensitive]
                output = output.replacingOccurrences(of: rule.entry.sourceTerm, with: rule.entry.replacement, options: options)
            }
        }
        return output
    }

    /// Applies glossary overrides to both `originalText` and `translatedText` of a subtitle cue.
    public func apply(to cue: AISubtitleCue) -> AISubtitleCue {
        guard !rules.isEmpty else { return cue }
        let updatedOriginal = apply(to: cue.originalText, scope: .original)
        let updatedTranslated = cue.translatedText.map { apply(to: $0, scope: .translated) }
        if updatedOriginal == cue.originalText && updatedTranslated == cue.translatedText {
            return cue
        }
        return AISubtitleCue(
            id: cue.id,
            originalText: updatedOriginal,
            translatedText: updatedTranslated,
            timestamp: cue.timestamp
        )
    }
}

/// Persisted store managing bilingual terminology and character-name overrides for AI Subtitles.
@MainActor
public final class AISubtitleGlossaryStore: ObservableObject {
    public static let shared = AISubtitleGlossaryStore()

    @Published public private(set) var entries: [AISubtitleGlossaryEntry] = [] {
        didSet {
            engine = AISubtitleGlossaryEngine(entries: entries)
            persist()
        }
    }

    public private(set) var engine: AISubtitleGlossaryEngine = AISubtitleGlossaryEngine(entries: [])

    private let defaults: UserDefaults
    private let storageKey = "plozz.appleai.subtitle.glossary.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([AISubtitleGlossaryEntry].self, from: data) {
            self.entries = decoded
            self.engine = AISubtitleGlossaryEngine(entries: decoded)
        }
    }

    public func upsert(_ entry: AISubtitleGlossaryEntry) {
        let trimmedSource = entry.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty else { return }
        var normalized = entry
        normalized.sourceTerm = trimmedSource
        if let idx = entries.firstIndex(where: { $0.id == normalized.id }) {
            entries[idx] = normalized
        } else if let idx = entries.firstIndex(where: {
            $0.sourceTerm.caseInsensitiveCompare(trimmedSource) == .orderedSame && $0.scope == normalized.scope
        }) {
            entries[idx] = normalized
        } else {
            entries.insert(normalized, at: 0)
        }
    }

    public func add(
        sourceTerm: String,
        replacement: String,
        scope: AISubtitleGlossaryScope = .both,
        isCaseSensitive: Bool = false,
        isWholeWord: Bool = false,
        note: String = ""
    ) {
        upsert(AISubtitleGlossaryEntry(
            sourceTerm: sourceTerm,
            replacement: replacement,
            scope: scope,
            isCaseSensitive: isCaseSensitive,
            isWholeWord: isWholeWord,
            isEnabled: true,
            note: note
        ))
    }

    public func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].isEnabled = enabled
    }

    public func clear() {
        entries = []
    }

    public func apply(to text: String, scope: AISubtitleGlossaryScope) -> String {
        engine.apply(to: text, scope: scope)
    }

    public func apply(to cue: AISubtitleCue) -> AISubtitleCue {
        engine.apply(to: cue)
    }

    /// Exports glossary rules as pretty-printed JSON data.
    public func exportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(entries)
    }

    /// Imports glossary rules from JSON data, merging with or replacing existing entries.
    @discardableResult
    public func importJSON(_ data: Data, replaceExisting: Bool = false) throws -> Int {
        let decoded = try JSONDecoder().decode([AISubtitleGlossaryEntry].self, from: data)
        if replaceExisting {
            entries = decoded
            return decoded.count
        }
        var imported = 0
        for item in decoded {
            upsert(item)
            imported += 1
        }
        return imported
    }

    /// Imports simple `sourceTerm\treplacement` or `sourceTerm=replacement` lines.
    @discardableResult
    public func importPlainText(_ text: String, scope: AISubtitleGlossaryScope = .both) -> Int {
        var count = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts: [Substring]
            if line.contains("\t") {
                parts = line.split(separator: "\t", maxSplits: 1)
            } else if line.contains("=") {
                parts = line.split(separator: "=", maxSplits: 1)
            } else {
                continue
            }
            guard parts.count == 2 else { continue }
            let src = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let dst = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty, !dst.isEmpty else { continue }
            add(sourceTerm: src, replacement: dst, scope: scope)
            count += 1
        }
        return count
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
