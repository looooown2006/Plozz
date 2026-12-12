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

/// Single-pass O(text_len + matches) Aho-Corasick multi-pattern automaton with leftmost-longest
/// non-overlapping replacement (prevents cascading replacement corruption and eliminates O(N*M) scans).
internal struct AhoCorasickReplacer: Sendable {
    internal struct Pattern: Sendable {
        let exactChars: [Character]
        let lowerLength: Int
        let replacement: String
        let isCaseSensitive: Bool
        let isWholeWord: Bool
        let priority: Int
    }

    private struct Node: Sendable {
        var children: [Character: Int] = [:]
        var fail: Int = 0
        var output: [Int] = []
    }

    private let nodes: [Node]
    private let patterns: [Pattern]

    var isEmpty: Bool { patterns.isEmpty }

    init(entries: [AISubtitleGlossaryEntry]) {
        var compiledPatterns: [Pattern] = []
        compiledPatterns.reserveCapacity(entries.count)

        // Sort longest-first, deterministic tie-break by case-sensitive first then lexicographical.
        let sorted = entries.sorted { lhs, rhs in
            if lhs.sourceTerm.count != rhs.sourceTerm.count {
                return lhs.sourceTerm.count > rhs.sourceTerm.count
            }
            if lhs.isCaseSensitive != rhs.isCaseSensitive {
                return lhs.isCaseSensitive && !rhs.isCaseSensitive
            }
            return lhs.sourceTerm < rhs.sourceTerm
        }

        var trie: [Node] = [Node()]
        for (priority, entry) in sorted.enumerated() {
            let trimmed = entry.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let exactChars = Array(trimmed)
            let lowerChars = Array(trimmed.lowercased())
            guard !lowerChars.isEmpty else { continue }

            let patternIdx = compiledPatterns.count
            compiledPatterns.append(Pattern(
                exactChars: exactChars,
                lowerLength: lowerChars.count,
                replacement: entry.replacement,
                isCaseSensitive: entry.isCaseSensitive,
                isWholeWord: entry.isWholeWord,
                priority: priority
            ))

            var state = 0
            for ch in lowerChars {
                if let next = trie[state].children[ch] {
                    state = next
                } else {
                    let next = trie.count
                    trie[state].children[ch] = next
                    trie.append(Node())
                    state = next
                }
            }
            trie[state].output.append(patternIdx)
        }

        // BFS to build Aho-Corasick failure links and propagate dictionary output links.
        var queue: [Int] = []
        queue.reserveCapacity(trie.count)
        for (_, child) in trie[0].children {
            trie[child].fail = 0
            queue.append(child)
        }

        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            for (ch, nextState) in trie[current].children {
                var fallback = trie[current].fail
                while fallback != 0 && trie[fallback].children[ch] == nil {
                    fallback = trie[fallback].fail
                }
                let failTarget = trie[fallback].children[ch] ?? 0
                trie[nextState].fail = failTarget
                if !trie[failTarget].output.isEmpty {
                    trie[nextState].output.append(contentsOf: trie[failTarget].output)
                }
                queue.append(nextState)
            }
        }

        self.nodes = trie
        self.patterns = compiledPatterns
    }

    func apply(to text: String) -> String {
        guard !patterns.isEmpty, !text.isEmpty else { return text }

        let origChars = Array(text)
        // Build folded character stream alongside a 1:1 map back to original character indices
        // so Unicode multi-char case-folding expansions (e.g. ß -> ss, İ -> i\u{0307}) match accurately (fixes AI-04).
        var scanChars: [Character] = []
        var origIndexForScanPos: [Int] = []
        scanChars.reserveCapacity(origChars.count)
        origIndexForScanPos.reserveCapacity(origChars.count)
        for (origIdx, ch) in origChars.enumerated() {
            let lowered = String(ch).lowercased()
            if lowered.isEmpty {
                scanChars.append(ch)
                origIndexForScanPos.append(origIdx)
            } else {
                for lch in lowered {
                    scanChars.append(lch)
                    origIndexForScanPos.append(origIdx)
                }
            }
        }

        struct CandidateMatch {
            let start: Int
            let end: Int
            let patternIdx: Int
        }

        var matches: [CandidateMatch] = []
        var state = 0

        for idx in 0..<scanChars.count {
            let ch = scanChars[idx]
            while state != 0 && nodes[state].children[ch] == nil {
                state = nodes[state].fail
            }
            state = nodes[state].children[ch] ?? 0

            let outs = nodes[state].output
            guard !outs.isEmpty else { continue }
            let scanEnd = idx + 1
            for patIdx in outs {
                let pat = patterns[patIdx]
                let scanStart = scanEnd - pat.lowerLength
                guard scanStart >= 0 else { continue }
                let origStart = origIndexForScanPos[scanStart]
                let origEnd = origIndexForScanPos[scanEnd - 1] + 1
                // Ensure the match aligns on full original-character boundaries when an original char expanded.
                if scanStart > 0 && origIndexForScanPos[scanStart - 1] == origStart {
                    continue
                }
                if scanEnd < origIndexForScanPos.count && origIndexForScanPos[scanEnd] == origEnd - 1 {
                    continue
                }

                if pat.isCaseSensitive {
                    let origLen = origEnd - origStart
                    guard pat.exactChars.count == origLen else { continue }
                    var exactOK = true
                    for offset in 0..<origLen {
                        if origChars[origStart + offset] != pat.exactChars[offset] {
                            exactOK = false
                            break
                        }
                    }
                    if !exactOK { continue }
                }

                if pat.isWholeWord {
                    if !Self.satisfiesWordBoundaries(chars: origChars, start: origStart, end: origEnd) {
                        continue
                    }
                }

                matches.append(CandidateMatch(start: origStart, end: origEnd, patternIdx: patIdx))
            }
        }

        guard !matches.isEmpty else { return text }

        // Resolve overlaps: leftmost-first, then longest-match-first, then highest priority.
        matches.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            let lhsLen = lhs.end - lhs.start
            let rhsLen = rhs.end - rhs.start
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return patterns[lhs.patternIdx].priority < patterns[rhs.patternIdx].priority
        }

        var result = ""
        result.reserveCapacity(text.count + 16)
        var cursor = 0
        for m in matches {
            guard m.start >= cursor else { continue }
            if m.start > cursor {
                result.append(contentsOf: origChars[cursor..<m.start])
            }
            result.append(patterns[m.patternIdx].replacement)
            cursor = m.end
        }
        if cursor < origChars.count {
            result.append(contentsOf: origChars[cursor..<origChars.count])
        }
        return result
    }

    private static func satisfiesWordBoundaries(chars: [Character], start: Int, end: Int) -> Bool {
        let firstChar = chars[start]
        let lastChar = chars[end - 1]
        // Enforce word boundaries consistently for both ASCII/Latin and CJK/Unicode alphanumerics (fixes AI-05).
        if isWordChar(firstChar) && start > 0 && isWordChar(chars[start - 1]) {
            return false
        }
        if isWordChar(lastChar) && end < chars.count && isWordChar(chars[end]) {
            return false
        }
        return true
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        if ch == "_" { return true }
        return ch.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
}

/// Compiled, immutable Sendable matcher that applies custom glossary overrides in O(text_len) single-pass
/// Aho-Corasick leftmost-longest order without cascading replacement corruption.
public struct AISubtitleGlossaryEngine: Sendable {
    private let originalAutomaton: AhoCorasickReplacer
    private let translatedAutomaton: AhoCorasickReplacer
    private let bothAutomaton: AhoCorasickReplacer
    public let activeRuleCount: Int

    public init(entries: [AISubtitleGlossaryEntry]) {
        let active = entries.filter {
            $0.isEnabled && !$0.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        self.activeRuleCount = active.count
        let origEntries = active.filter { $0.scope == .both || $0.scope == .original }
        let transEntries = active.filter { $0.scope == .both || $0.scope == .translated }
        self.originalAutomaton = AhoCorasickReplacer(entries: origEntries)
        self.translatedAutomaton = AhoCorasickReplacer(entries: transEntries)
        self.bothAutomaton = AhoCorasickReplacer(entries: active)
    }

    public var isEmpty: Bool { activeRuleCount == 0 }

    /// Applies matching glossary rules to a single text string for the requested stream scope in O(text_len).
    public func apply(to text: String, scope: AISubtitleGlossaryScope) -> String {
        guard activeRuleCount > 0, !text.isEmpty else { return text }
        switch scope {
        case .original:
            return originalAutomaton.apply(to: text)
        case .translated:
            return translatedAutomaton.apply(to: text)
        case .both:
            return bothAutomaton.apply(to: text)
        }
    }

    /// Applies glossary overrides to both `originalText` and `translatedText` of a subtitle cue,
    /// preserving `endTimestamp` and `id`.
    public func apply(to cue: AISubtitleCue) -> AISubtitleCue {
        guard activeRuleCount > 0 else { return cue }
        let updatedOriginal = apply(to: cue.originalText, scope: .original)
        let updatedTranslated = cue.translatedText.map { apply(to: $0, scope: .translated) }
        if updatedOriginal == cue.originalText && updatedTranslated == cue.translatedText {
            return cue
        }
        return AISubtitleCue(
            id: cue.id,
            originalText: updatedOriginal,
            translatedText: updatedTranslated,
            timestamp: cue.timestamp,
            endTimestamp: cue.endTimestamp,
            speakerLabel: cue.speakerLabel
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
        var working = entries
        if Self.upsertInto(&working, entry: entry) {
            entries = working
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

    /// Imports glossary rules from JSON data in one batched commit (single automaton rebuild + single persist).
    @discardableResult
    public func importJSON(_ data: Data, replaceExisting: Bool = false) throws -> Int {
        let decoded = try JSONDecoder().decode([AISubtitleGlossaryEntry].self, from: data)
        var working: [AISubtitleGlossaryEntry] = replaceExisting ? [] : entries
        var imported = 0
        for item in decoded {
            if Self.upsertInto(&working, entry: item) {
                imported += 1
            }
        }
        entries = working
        return imported
    }

    /// Imports simple `sourceTerm\treplacement` or `sourceTerm=replacement` lines in one batched commit.
    @discardableResult
    public func importPlainText(_ text: String, scope: AISubtitleGlossaryScope = .both) -> Int {
        var working = entries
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
            let entry = AISubtitleGlossaryEntry(sourceTerm: src, replacement: dst, scope: scope)
            if Self.upsertInto(&working, entry: entry) {
                count += 1
            }
        }
        if count > 0 {
            entries = working
        }
        return count
    }

    private static func upsertInto(_ list: inout [AISubtitleGlossaryEntry], entry: AISubtitleGlossaryEntry) -> Bool {
        let trimmedSource = entry.sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty else { return false }
        var normalized = entry
        normalized.sourceTerm = trimmedSource
        if let idx = list.firstIndex(where: { $0.id == normalized.id }) {
            list[idx] = normalized
        } else if let idx = list.firstIndex(where: {
            $0.sourceTerm.caseInsensitiveCompare(trimmedSource) == .orderedSame && $0.scope == normalized.scope
        }) {
            list[idx] = normalized
        } else {
            list.insert(normalized, at: 0)
        }
        return true
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
