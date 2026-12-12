import Foundation

/// Reason why a danmaku comment was filtered out.
public enum DanmakuFilterRejectionReason: String, Codable, Equatable, Sendable {
    case invalid
    case mode
    case keyword
    case regex
    case color
    case duplicate
    case densityCap
    case mutedUser
    case spoiler
    case language
}

/// Live breakdown of filtered vs. passed danmaku comments.
public struct DanmakuFilterStats: Codable, Equatable, Sendable {
    public var totalEvaluated: Int
    public var passedCount: Int
    public var blockedByMode: Int
    public var blockedByKeyword: Int
    public var blockedByRegex: Int
    public var blockedByColor: Int
    public var blockedByDuplicate: Int
    public var blockedByDensityCap: Int
    public var blockedByMutedUser: Int
    public var blockedBySpoiler: Int
    public var blockedByLanguage: Int
    public var blockedInvalid: Int

    public init(
        totalEvaluated: Int = 0,
        passedCount: Int = 0,
        blockedByMode: Int = 0,
        blockedByKeyword: Int = 0,
        blockedByRegex: Int = 0,
        blockedByColor: Int = 0,
        blockedByDuplicate: Int = 0,
        blockedByDensityCap: Int = 0,
        blockedByMutedUser: Int = 0,
        blockedBySpoiler: Int = 0,
        blockedByLanguage: Int = 0,
        blockedInvalid: Int = 0
    ) {
        self.totalEvaluated = totalEvaluated
        self.passedCount = passedCount
        self.blockedByMode = blockedByMode
        self.blockedByKeyword = blockedByKeyword
        self.blockedByRegex = blockedByRegex
        self.blockedByColor = blockedByColor
        self.blockedByDuplicate = blockedByDuplicate
        self.blockedByDensityCap = blockedByDensityCap
        self.blockedByMutedUser = blockedByMutedUser
        self.blockedBySpoiler = blockedBySpoiler
        self.blockedByLanguage = blockedByLanguage
        self.blockedInvalid = blockedInvalid
    }

    public var totalBlocked: Int {
        max(0, totalEvaluated - passedCount)
    }

    public var passRate: Double {
        guard totalEvaluated > 0 else { return 1.0 }
        return Double(passedCount) / Double(totalEvaluated)
    }
}

/// Immutable filter rule configuration supporting mode, keyword, regex, color, spoiler, user-ID, language, and density caps.
public struct DanmakuFilterRuleSet: Codable, Equatable, Hashable, Sendable {
    public var allowScroll: Bool
    public var allowTop: Bool
    public var allowBottom: Bool
    public var allowReverse: Bool
    public var blockedKeywords: [String]
    public var blockedRegexPatterns: [String]
    public var blockedColorsRGB: [UInt32]
    public var maxVisibleOnScreen: Int
    public var maxCommentsPerSecond: Int
    public var deduplicateRepeatedText: Bool
    public var enableSpoilerShield: Bool
    public var spoilerShield: DanmakuSpoilerShield
    public var mutedUserIDs: [String]
    public var languageFilter: DanmakuLanguageFilter

    public init(
        allowScroll: Bool = true,
        allowTop: Bool = true,
        allowBottom: Bool = true,
        allowReverse: Bool = true,
        blockedKeywords: [String] = [],
        blockedRegexPatterns: [String] = [],
        blockedColorsRGB: [UInt32] = [],
        maxVisibleOnScreen: Int = 80,
        maxCommentsPerSecond: Int = 0,
        deduplicateRepeatedText: Bool = false,
        enableSpoilerShield: Bool = false,
        spoilerShield: DanmakuSpoilerShield? = nil,
        mutedUserIDs: [String] = [],
        languageFilter: DanmakuLanguageFilter = .allowAll
    ) {
        self.allowScroll = allowScroll
        self.allowTop = allowTop
        self.allowBottom = allowBottom
        self.allowReverse = allowReverse
        self.blockedKeywords = blockedKeywords
        self.blockedRegexPatterns = blockedRegexPatterns
        self.blockedColorsRGB = blockedColorsRGB
        self.maxVisibleOnScreen = max(5, min(500, maxVisibleOnScreen))
        self.maxCommentsPerSecond = max(0, maxCommentsPerSecond)
        self.deduplicateRepeatedText = deduplicateRepeatedText
        self.enableSpoilerShield = enableSpoilerShield
        self.spoilerShield = spoilerShield ?? DanmakuSpoilerShield(isEnabled: enableSpoilerShield)
        self.mutedUserIDs = mutedUserIDs
        self.languageFilter = languageFilter
    }
}

// MARK: - 100x Performance: Aho-Corasick Multi-Keyword Automaton

/// O(len(text)) multi-pattern substring matcher over UTF-8 bytes.
/// Evaluates hundreds or thousands of blocked keywords in a single linear scan without per-keyword loops.
public struct DanmakuAhoCorasickAutomaton: Sendable {
    private struct Node: Sendable {
        var next: [UInt8: Int] = [:]
        var fail: Int = 0
        var isTerminal: Bool = false
    }

    private let nodes: [Node]
    public let patternCount: Int

    public init(patterns: [String]) {
        var trie: [Node] = [Node()]
        var count = 0

        for raw in patterns {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !norm.isEmpty else { continue }
            var state = 0
            for byte in norm.utf8 {
                if let nextState = trie[state].next[byte] {
                    state = nextState
                } else {
                    let newState = trie.count
                    trie.append(Node())
                    trie[state].next[byte] = newState
                    state = newState
                }
            }
            if !trie[state].isTerminal {
                trie[state].isTerminal = true
                count += 1
            }
        }

        // BFS failure link construction in O(total pattern bytes).
        if count > 0 {
            var queue: [Int] = []
            queue.reserveCapacity(trie.count)
            for (_, child) in trie[0].next {
                trie[child].fail = 0
                queue.append(child)
            }
            var head = 0
            while head < queue.count {
                let current = queue[head]
                head += 1
                for (byte, child) in trie[current].next {
                    var fallback = trie[current].fail
                    while fallback != 0 && trie[fallback].next[byte] == nil {
                        fallback = trie[fallback].fail
                    }
                    let target = trie[fallback].next[byte] ?? 0
                    trie[child].fail = target
                    if trie[target].isTerminal {
                        trie[child].isTerminal = true
                    }
                    queue.append(child)
                }
            }
        }

        self.nodes = trie
        self.patternCount = count
    }

    public var isEmpty: Bool { patternCount == 0 }

    /// Returns `true` if `lowercasedText` contains any registered keyword in O(utf8.count) time.
    public func containsAnyMatch(in lowercasedText: String) -> Bool {
        guard patternCount > 0, !lowercasedText.isEmpty else { return false }
        var state = 0
        for byte in lowercasedText.utf8 {
            while state != 0 && nodes[state].next[byte] == nil {
                state = nodes[state].fail
            }
            if let nextState = nodes[state].next[byte] {
                state = nextState
            }
            if nodes[state].isTerminal {
                return true
            }
        }
        return false
    }
}

// MARK: - 100x Performance: Thread-Safe Precompiled Regex Cache

/// Process-wide bounded cache for compiled `NSRegularExpression` objects so identical patterns
/// are compiled once and reused across settings reloads and filter engine rebuilds.
public final class DanmakuRegexCache: @unchecked Sendable {
    public static let shared = DanmakuRegexCache(capacity: 256)

    private let lock = NSLock()
    private let capacity: Int
    private var cache: [String: NSRegularExpression] = [:]
    private var insertionOrder: [String] = []

    public init(capacity: Int = 256) {
        self.capacity = max(16, capacity)
    }

    public func compile(_ patterns: [String]) -> (compiled: [NSRegularExpression], invalid: [String]) {
        var compiled: [NSRegularExpression] = []
        var invalid: [String] = []
        compiled.reserveCapacity(patterns.count)

        var seen = Set<String>()
        for rawPattern in patterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            if let cached = fetch(trimmed) {
                compiled.append(cached)
            } else if let regex = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) {
                store(regex, for: trimmed)
                compiled.append(regex)
            } else {
                invalid.append(trimmed)
            }
        }
        return (compiled, invalid)
    }

    private func fetch(_ key: String) -> NSRegularExpression? {
        lock.withLock { cache[key] }
    }

    private func store(_ regex: NSRegularExpression, for key: String) {
        lock.withLock {
            if cache[key] == nil {
                if insertionOrder.count >= capacity {
                    let evicted = insertionOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                insertionOrder.append(key)
            }
            cache[key] = regex
        }
    }
}

// MARK: - High-Performance DanmakuFilterEngine

/// High-performance precompiled danmaku filter engine.
/// Uses an O(len) Aho-Corasick automaton for blocked keywords & spoiler packs, a shared precompiled
/// regex cache, O(1) color & FNV-1a hashed user-ID mute sets, and script filtering.
public struct DanmakuFilterEngine: @unchecked Sendable {
    private final class EngineCacheBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ruleSet: DanmakuFilterRuleSet?
        private var instance: DanmakuFilterEngine?

        func getOrBuild(for targetRuleSet: DanmakuFilterRuleSet) -> DanmakuFilterEngine {
            lock.withLock {
                if let existingRule = ruleSet,
                   existingRule == targetRuleSet,
                   let existingInstance = instance {
                    return existingInstance
                }
                let built = DanmakuFilterEngine(ruleSet: targetRuleSet)
                ruleSet = targetRuleSet
                instance = built
                return built
            }
        }
    }

    private static let engineCache = EngineCacheBox()

    public let ruleSet: DanmakuFilterRuleSet
    public let invalidRegexPatterns: [String]

    private let allowScroll: Bool
    private let allowTop: Bool
    private let allowBottom: Bool
    private let allowReverse: Bool
    private let keywordAutomaton: DanmakuAhoCorasickAutomaton
    private let spoilerAutomaton: DanmakuAhoCorasickAutomaton
    private let compiledRegexes: [NSRegularExpression]
    private let spoilerRegexes: [NSRegularExpression]
    private let blockedColorSet: Set<UInt32>
    private let mutedUserHashSet: Set<UInt64>
    private let languageFilter: DanmakuLanguageFilter

    public static func cached(for ruleSet: DanmakuFilterRuleSet) -> DanmakuFilterEngine {
        engineCache.getOrBuild(for: ruleSet)
    }

    public init(
        ruleSet: DanmakuFilterRuleSet,
        additionalMutedUserHashes: Set<UInt64> = []
    ) {
        self.ruleSet = ruleSet
        self.allowScroll = ruleSet.allowScroll
        self.allowTop = ruleSet.allowTop
        self.allowBottom = ruleSet.allowBottom
        self.allowReverse = ruleSet.allowReverse

        self.keywordAutomaton = DanmakuAhoCorasickAutomaton(patterns: ruleSet.blockedKeywords)

        let effectiveSpoiler = ruleSet.enableSpoilerShield
            ? DanmakuSpoilerShield(
                isEnabled: true,
                enabledPacks: ruleSet.spoilerShield.enabledPacks,
                shieldedCharacterNames: ruleSet.spoilerShield.shieldedCharacterNames,
                customKeywords: ruleSet.spoilerShield.customKeywords
            )
            : ruleSet.spoilerShield

        self.spoilerAutomaton = DanmakuAhoCorasickAutomaton(patterns: effectiveSpoiler.effectiveKeywords)

        let userRegexResult = DanmakuRegexCache.shared.compile(ruleSet.blockedRegexPatterns)
        self.compiledRegexes = userRegexResult.compiled
        self.invalidRegexPatterns = userRegexResult.invalid
        self.spoilerRegexes = DanmakuRegexCache.shared.compile(effectiveSpoiler.effectiveRegexPatterns).compiled
        self.blockedColorSet = Set(ruleSet.blockedColorsRGB.map { $0 & 0xFFFFFF })

        var muted = additionalMutedUserHashes
        for rawUID in ruleSet.mutedUserIDs {
            let trimmed = rawUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                muted.insert(DanmakuUserMuteStore.hashUserID(trimmed))
            }
        }
        self.mutedUserHashSet = muted
        self.languageFilter = ruleSet.languageFilter
    }

    public var hasContentFilters: Bool {
        !keywordAutomaton.isEmpty
            || !spoilerAutomaton.isEmpty
            || !compiledRegexes.isEmpty
            || !spoilerRegexes.isEmpty
            || !blockedColorSet.isEmpty
            || !mutedUserHashSet.isEmpty
            || !languageFilter.isUnrestricted
    }

    /// Evaluates a single comment against static rules (validity, mode, user mute, color, language,
    /// Aho-Corasick keywords, spoiler shield, and precompiled regex).
    public func evaluate(_ comment: DanmakuComment) -> DanmakuFilterRejectionReason? {
        // Bound timeSeconds below 1e9 (~31 years) to guarantee Int64 conversions can never trap.
        guard comment.timeSeconds.isFinite,
              comment.timeSeconds >= 0,
              comment.timeSeconds < 1e9 else {
            return .invalid
        }
        let hasVisibleChar = comment.text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        guard hasVisibleChar else {
            return .invalid
        }

        // Local user-composed markers always bypass remote noise filters unless mode is explicitly hidden.
        switch comment.mode {
        case .scroll:
            if !allowScroll { return .mode }
        case .top:
            if !allowTop { return .mode }
        case .bottom:
            if !allowBottom { return .mode }
        case .reverse:
            if !allowReverse { return .mode }
        }

        if comment.isLocal {
            return nil
        }

        if !mutedUserHashSet.isEmpty, let uid = comment.userIDHash, !uid.isEmpty {
            if mutedUserHashSet.contains(DanmakuUserMuteStore.hashUserID(uid)) {
                return .mutedUser
            }
        }

        if !blockedColorSet.isEmpty && blockedColorSet.contains(comment.colorRGB & 0xFFFFFF) {
            return .color
        }

        if !languageFilter.isUnrestricted && !languageFilter.allows(comment.text) {
            return .language
        }

        if !keywordAutomaton.isEmpty || !spoilerAutomaton.isEmpty {
            let lowered = comment.text.lowercased()
            if !keywordAutomaton.isEmpty && keywordAutomaton.containsAnyMatch(in: lowered) {
                return .keyword
            }
            if !spoilerAutomaton.isEmpty && spoilerAutomaton.containsAnyMatch(in: lowered) {
                return .spoiler
            }
        }

        if !compiledRegexes.isEmpty || !spoilerRegexes.isEmpty {
            let range = NSRange(comment.text.startIndex..<comment.text.endIndex, in: comment.text)
            for regex in compiledRegexes {
                if regex.firstMatch(in: comment.text, options: [], range: range) != nil {
                    return .regex
                }
            }
            for regex in spoilerRegexes {
                if regex.firstMatch(in: comment.text, options: [], range: range) != nil {
                    return .spoiler
                }
            }
        }

        return nil
    }

    /// Returns `true` when the comment passes static filter rules.
    public func allows(_ comment: DanmakuComment) -> Bool {
        evaluate(comment) == nil
    }

    /// Filters a batch of comments in O(N) time, applying rate caps and optional repeat-text deduplication
    /// safely even when input comments are unsorted.
    public func filter(_ comments: [DanmakuComment]) -> (filtered: [DanmakuComment], stats: DanmakuFilterStats) {
        var buffer = ContiguousArray<DanmakuComment>()
        let stats = filter(comments, into: &buffer)
        return (Array(buffer), stats)
    }

    /// Zero-copy-friendly filter that writes accepted comments into a caller-reused `ContiguousArray`.
    @discardableResult
    public func filter(
        _ comments: [DanmakuComment],
        into destination: inout ContiguousArray<DanmakuComment>
    ) -> DanmakuFilterStats {
        destination.removeAll(keepingCapacity: true)
        if destination.capacity < comments.count {
            destination.reserveCapacity(comments.count)
        }

        var stats = DanmakuFilterStats(totalEvaluated: comments.count)
        let perSecondCap = ruleSet.maxCommentsPerSecond
        let dedupEnabled = ruleSet.deduplicateRepeatedText

        // Detect sortedness in O(1) incremental tracking so sorted streams keep O(1) memory while
        // unsorted streams fall back seamlessly to per-second hash maps (fixing B068).
        var isMonotonic = true
        var lastSecond: Int64 = Int64.min
        var countInLastSecond = 0
        var seenInLastSecond = Set<String>()

        var countsBySecond: [Int64: Int] = [:]
        var seenBySecond: [Int64: Set<String>] = [:]

        for comment in comments {
            if let reason = evaluate(comment) {
                switch reason {
                case .invalid: stats.blockedInvalid += 1
                case .mode: stats.blockedByMode += 1
                case .keyword: stats.blockedByKeyword += 1
                case .regex: stats.blockedByRegex += 1
                case .color: stats.blockedByColor += 1
                case .duplicate: stats.blockedByDuplicate += 1
                case .densityCap: stats.blockedByDensityCap += 1
                case .mutedUser: stats.blockedByMutedUser += 1
                case .spoiler: stats.blockedBySpoiler += 1
                case .language: stats.blockedByLanguage += 1
                }
                continue
            }

            let sec = Int64(comment.timeSeconds.rounded(.towardZero))
            if isMonotonic && sec < lastSecond {
                // Transition from streaming monotonic state to dictionary state without losing current bucket.
                isMonotonic = false
                if lastSecond != Int64.min {
                    countsBySecond[lastSecond] = countInLastSecond
                    if dedupEnabled {
                        seenBySecond[lastSecond] = seenInLastSecond
                    }
                }
            }

            if isMonotonic {
                if sec != lastSecond {
                    lastSecond = sec
                    countInLastSecond = 0
                    if dedupEnabled {
                        seenInLastSecond.removeAll(keepingCapacity: true)
                    }
                }
                if dedupEnabled {
                    let normalizedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !seenInLastSecond.insert(normalizedText).inserted {
                        stats.blockedByDuplicate += 1
                        continue
                    }
                }
                if perSecondCap > 0 && countInLastSecond >= perSecondCap && !comment.isLocal {
                    stats.blockedByDensityCap += 1
                    continue
                }
                countInLastSecond += 1
            } else {
                if dedupEnabled {
                    let normalizedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    var bucketSet = seenBySecond[sec] ?? []
                    if !bucketSet.insert(normalizedText).inserted {
                        stats.blockedByDuplicate += 1
                        continue
                    }
                    seenBySecond[sec] = bucketSet
                }
                let existingCount = countsBySecond[sec] ?? 0
                if perSecondCap > 0 && existingCount >= perSecondCap && !comment.isLocal {
                    stats.blockedByDensityCap += 1
                    continue
                }
                countsBySecond[sec] = existingCount + 1
            }

            destination.append(comment)
            stats.passedCount += 1
        }

        return stats
    }
}
