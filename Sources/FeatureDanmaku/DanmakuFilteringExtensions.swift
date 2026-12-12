import Foundation

// MARK: - N054: DanmakuSpoilerShield

/// Built-in spoiler protection packs covering common anime, film, and mystery plot reveals.
public enum DanmakuSpoilerPack: String, Codable, Hashable, CaseIterable, Identifiable, Sendable {
    case generalCN
    case generalEN
    case deathAndEnding
    case plotTwist

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .generalCN: return "中文剧透词"
        case .generalEN: return "English Spoilers"
        case .deathAndEnding: return "结局/角色领便当"
        case .plotTwist: return "反转/幕后黑手"
        }
    }

    public var keywords: [String] {
        switch self {
        case .generalCN:
            return ["剧透", "透剧", "原著党", "漫画党", "小说党", "后面会", "最后会", "大结局", "提前剧透", "预警剧透"]
        case .generalEN:
            return ["spoiler", "spoilers", "in the manga", "in the novel", "ending explained", "he dies", "she dies", "they die"]
        case .deathAndEnding:
            return ["领便当", "刀了", "寄了", "死了", "必死", "战死", "下线了", "be了", "全灭", "团灭", "发刀", "祭天"]
        case .plotTwist:
            return ["黑幕", "内鬼", "叛徒", "反派就是", "凶手是", "幕后黑手", "其实是反派", "假死", "背刺", "卧底是"]
        }
    }

    public var regexPatterns: [String] {
        switch self {
        case .generalCN:
            return [#"(?:第\s*\d+\s*[集话卷章]|后面|结局).{0,8}(?:死|刀|黑化|背叛|反转)"#]
        case .generalEN:
            return [#"\b(?:dies|killed|betrays|villain|killer)\s+(?:in|at)\s+(?:ep|episode|chapter|the\s+end)\b"#]
        case .deathAndEnding:
            return [#"(?:马上|待会|下集|最后).{0,6}(?:领便当|下线|牺牲|死了)"#]
        case .plotTwist:
            return [#"(?:真凶|凶手|内鬼|卧底|boss)\s*(?:是|就是)\s*\S+"#]
        }
    }
}

/// Configurable spoiler shield combining preset packs, character-name guards, and custom patterns.
public struct DanmakuSpoilerShield: Codable, Equatable, Hashable, Sendable {
    public var isEnabled: Bool
    public var enabledPacks: [DanmakuSpoilerPack]
    public var shieldedCharacterNames: [String]
    public var customKeywords: [String]

    public init(
        isEnabled: Bool = false,
        enabledPacks: [DanmakuSpoilerPack] = DanmakuSpoilerPack.allCases,
        shieldedCharacterNames: [String] = [],
        customKeywords: [String] = []
    ) {
        self.isEnabled = isEnabled
        self.enabledPacks = enabledPacks
        self.shieldedCharacterNames = shieldedCharacterNames
        self.customKeywords = customKeywords
    }

    public static let `default` = DanmakuSpoilerShield(isEnabled: true)

    /// Flattened keyword list ready to feed into Aho-Corasick multi-pattern matching.
    public var effectiveKeywords: [String] {
        guard isEnabled else { return [] }
        var list: [String] = []
        for pack in enabledPacks {
            list.append(contentsOf: pack.keywords)
        }
        list.append(contentsOf: customKeywords)
        for name in shieldedCharacterNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            list.append(trimmed)
        }
        return list
    }

    /// Flattened regex list compiled via `DanmakuRegexCache`.
    public var effectiveRegexPatterns: [String] {
        guard isEnabled else { return [] }
        var patterns: [String] = []
        for pack in enabledPacks {
            patterns.append(contentsOf: pack.regexPatterns)
        }
        return patterns
    }

    /// Convenience single-comment spoiler check backed by cached Aho-Corasick + regex engine.
    public func isSpoiler(_ text: String) -> Bool {
        guard isEnabled, !text.isEmpty else { return false }
        let automaton = DanmakuAhoCorasickAutomaton(patterns: effectiveKeywords)
        if automaton.containsAnyMatch(in: text.lowercased()) {
            return true
        }
        let regexes = DanmakuRegexCache.shared.compile(effectiveRegexPatterns).compiled
        guard !regexes.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for regex in regexes {
            if regex.firstMatch(in: text, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}

// MARK: - N061: DanmakuUserMuteStore

/// Fast, persistent hashed user-ID blocklist supporting O(1) lookup via 64-bit FNV-1a hashing.
public final class DanmakuUserMuteStore: @unchecked Sendable {
    public static let shared = DanmakuUserMuteStore()

    private let lock = NSLock()
    private let storageURL: URL?
    private var mutedHashes: Set<UInt64> = []
    private var mutedRawIDs: Set<String> = []

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            self.storageURL = base?.appendingPathComponent("PlozzDanmaku/muted_users.json")
        }
        loadFromDisk()
    }

    /// Stable 64-bit FNV-1a hash of a normalized user identifier.
    public static func hashUserID(_ rawUserID: String) -> UInt64 {
        let normalized = rawUserID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    public var count: Int {
        lock.withLock { mutedRawIDs.count }
    }

    public var allMutedUserIDs: [String] {
        lock.withLock { mutedRawIDs.sorted() }
    }

    /// Returns a lock-free snapshot of hashed muted IDs for O(1) inner-loop filtering.
    public func snapshotHashes() -> Set<UInt64> {
        lock.withLock { mutedHashes }
    }

    public func isMuted(_ rawUserID: String?) -> Bool {
        guard let rawUserID, !rawUserID.isEmpty else { return false }
        let h = Self.hashUserID(rawUserID)
        return lock.withLock { mutedHashes.contains(h) }
    }

    @discardableResult
    public func mute(_ rawUserID: String) -> Bool {
        let normalized = rawUserID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let h = Self.hashUserID(normalized)
        let inserted = lock.withLock { () -> Bool in
            mutedHashes.insert(h)
            return mutedRawIDs.insert(normalized).inserted
        }
        if inserted { saveToDisk() }
        return inserted
    }

    @discardableResult
    public func unmute(_ rawUserID: String) -> Bool {
        let normalized = rawUserID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let h = Self.hashUserID(normalized)
        let removed = lock.withLock { () -> Bool in
            mutedHashes.remove(h)
            return mutedRawIDs.remove(normalized) != nil
        }
        if removed { saveToDisk() }
        return removed
    }

    public func clearAll() {
        lock.withLock {
            mutedHashes.removeAll()
            mutedRawIDs.removeAll()
        }
        saveToDisk()
    }

    private func loadFromDisk() {
        guard let url = storageURL,
              let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        lock.withLock {
            mutedRawIDs = Set(ids)
            mutedHashes = Set(ids.map { Self.hashUserID($0) })
        }
    }

    private func saveToDisk() {
        guard let url = storageURL else { return }
        // Hold lock across snapshot + encode + atomic write to prevent out-of-order overwrite (fixes DM-05).
        lock.withLock {
            let ids = Array(mutedRawIDs)
            guard let data = try? JSONEncoder().encode(ids) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - N064: DanmakuLanguageFilter

/// Writing script categories detected in O(N) Unicode scalar inspection.
public enum DanmakuScript: String, Codable, Hashable, CaseIterable, Identifiable, Sendable {
    case cjk
    case latin
    case kana
    case hangul
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cjk: return "中文/汉字"
        case .latin: return "英文/拉丁"
        case .kana: return "日文假名"
        case .hangul: return "韩文"
        case .other: return "其他符号"
        }
    }
}

/// Fast zero-allocation Unicode script classifier and language filter for danmaku streams.
public struct DanmakuLanguageFilter: Codable, Equatable, Hashable, Sendable {
    public var allowCJK: Bool
    public var allowLatin: Bool
    public var allowKana: Bool
    public var allowHangul: Bool
    public var allowOther: Bool

    public init(
        allowCJK: Bool = true,
        allowLatin: Bool = true,
        allowKana: Bool = true,
        allowHangul: Bool = true,
        allowOther: Bool = true
    ) {
        self.allowCJK = allowCJK
        self.allowLatin = allowLatin
        self.allowKana = allowKana
        self.allowHangul = allowHangul
        self.allowOther = allowOther
    }

    public static let allowAll = DanmakuLanguageFilter()

    public var isUnrestricted: Bool {
        allowCJK && allowLatin && allowKana && allowHangul && allowOther
    }

    /// Detects the dominant writing script of `text` in a single Unicode-scalar pass.
    public static func dominantScript(of text: String) -> DanmakuScript {
        var cjk = 0
        var latin = 0
        var kana = 0
        var hangul = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) || (0x20000...0x2A6DF).contains(v) {
                cjk += 1
            } else if (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) {
                kana += 1
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                hangul += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || (0x00C0...0x024F).contains(v) {
                latin += 1
            }
        }

        // Japanese text commonly mixes Kana + Kanji (CJK); treat presence of Kana as `.kana`.
        if kana > 0 && kana * 3 >= cjk { return .kana }
        let maxCount = max(cjk, max(latin, max(kana, hangul)))
        guard maxCount > 0 else { return .other }
        if cjk == maxCount { return .cjk }
        if kana == maxCount { return .kana }
        if hangul == maxCount { return .hangul }
        return .latin
    }

    /// Returns `true` when `text`'s dominant script is enabled by this filter.
    public func allows(_ text: String) -> Bool {
        if isUnrestricted { return true }
        switch Self.dominantScript(of: text) {
        case .cjk: return allowCJK
        case .latin: return allowLatin
        case .kana: return allowKana
        case .hangul: return allowHangul
        case .other: return allowOther
        }
    }

    public func filter(_ comments: [DanmakuComment]) -> [DanmakuComment] {
        if isUnrestricted { return comments }
        return comments.filter { allows($0.text) }
    }
}
