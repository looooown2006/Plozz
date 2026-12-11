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

/// Immutable filter rule configuration supporting mode, keyword, regex, color, and density caps.
public struct DanmakuFilterRuleSet: Codable, Equatable, Sendable {
    public var allowScroll: Bool
    public var allowTop: Bool
    public var allowBottom: Bool
    public var blockedKeywords: [String]
    public var blockedRegexPatterns: [String]
    public var blockedColorsRGB: [UInt32]
    public var maxVisibleOnScreen: Int
    public var maxCommentsPerSecond: Int
    public var deduplicateRepeatedText: Bool

    public init(
        allowScroll: Bool = true,
        allowTop: Bool = true,
        allowBottom: Bool = true,
        blockedKeywords: [String] = [],
        blockedRegexPatterns: [String] = [],
        blockedColorsRGB: [UInt32] = [],
        maxVisibleOnScreen: Int = 80,
        maxCommentsPerSecond: Int = 0,
        deduplicateRepeatedText: Bool = false
    ) {
        self.allowScroll = allowScroll
        self.allowTop = allowTop
        self.allowBottom = allowBottom
        self.blockedKeywords = blockedKeywords
        self.blockedRegexPatterns = blockedRegexPatterns
        self.blockedColorsRGB = blockedColorsRGB
        self.maxVisibleOnScreen = max(5, min(500, maxVisibleOnScreen))
        self.maxCommentsPerSecond = max(0, maxCommentsPerSecond)
        self.deduplicateRepeatedText = deduplicateRepeatedText
    }
}

/// High-performance precompiled danmaku filter engine.
/// Compiles regex patterns, normalizes keywords, and builds O(1) color sets once per config change
/// so 100k+ comment streams filter with zero per-comment regex compilation overhead.
public struct DanmakuFilterEngine: @unchecked Sendable {
    public let ruleSet: DanmakuFilterRuleSet
    public let invalidRegexPatterns: [String]

    private let allowScroll: Bool
    private let allowTop: Bool
    private let allowBottom: Bool
    private let normalizedKeywords: [String]
    private let compiledRegexes: [NSRegularExpression]
    private let blockedColorSet: Set<UInt32>

    public init(ruleSet: DanmakuFilterRuleSet) {
        self.ruleSet = ruleSet
        self.allowScroll = ruleSet.allowScroll
        self.allowTop = ruleSet.allowTop
        self.allowBottom = ruleSet.allowBottom

        var kwSeen = Set<String>()
        var keywords: [String] = []
        for raw in ruleSet.blockedKeywords {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty, kwSeen.insert(norm).inserted {
                keywords.append(norm)
            }
        }
        self.normalizedKeywords = keywords

        var regexes: [NSRegularExpression] = []
        var invalid: [String] = []
        for rawPattern in ruleSet.blockedRegexPatterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let compiled = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) {
                regexes.append(compiled)
            } else {
                invalid.append(trimmed)
            }
        }
        self.compiledRegexes = regexes
        self.invalidRegexPatterns = invalid
        self.blockedColorSet = Set(ruleSet.blockedColorsRGB.map { $0 & 0xFFFFFF })
    }

    public var hasContentFilters: Bool {
        !normalizedKeywords.isEmpty || !compiledRegexes.isEmpty || !blockedColorSet.isEmpty
    }

    /// Evaluates a single comment against static rules (validity, mode, color, keyword, precompiled regex).
    /// Returns `nil` if the comment passes, or the first matching `DanmakuFilterRejectionReason`.
    public func evaluate(_ comment: DanmakuComment) -> DanmakuFilterRejectionReason? {
        guard comment.timeSeconds.isFinite, comment.timeSeconds >= 0, !comment.text.isEmpty else {
            return .invalid
        }
        switch comment.mode {
        case .scroll:
            if !allowScroll { return .mode }
        case .top:
            if !allowTop { return .mode }
        case .bottom:
            if !allowBottom { return .mode }
        }
        if !blockedColorSet.isEmpty && blockedColorSet.contains(comment.colorRGB & 0xFFFFFF) {
            return .color
        }
        if !normalizedKeywords.isEmpty {
            let lowered = comment.text.lowercased()
            for kw in normalizedKeywords {
                if lowered.contains(kw) {
                    return .keyword
                }
            }
        }
        if !compiledRegexes.isEmpty {
            let range = NSRange(comment.text.startIndex..<comment.text.endIndex, in: comment.text)
            for regex in compiledRegexes {
                if regex.firstMatch(in: comment.text, options: [], range: range) != nil {
                    return .regex
                }
            }
        }
        return nil
    }

    /// Returns `true` when the comment passes static filter rules.
    public func allows(_ comment: DanmakuComment) -> Bool {
        evaluate(comment) == nil
    }

    /// Filters a batch of comments in a single O(N) pass, applying rate caps and optional repeat-text deduplication.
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

        var currentSecond: Int64 = Int64.min
        var countInSecond = 0
        var seenTextInWindow = Set<String>()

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
                }
                continue
            }

            let sec = Int64(comment.timeSeconds.rounded(.towardZero))
            if sec != currentSecond {
                currentSecond = sec
                countInSecond = 0
                if dedupEnabled {
                    seenTextInWindow.removeAll(keepingCapacity: true)
                }
            }

            if dedupEnabled {
                let normalizedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !seenTextInWindow.insert(normalizedText).inserted {
                    stats.blockedByDuplicate += 1
                    continue
                }
            }

            if perSecondCap > 0 && countInSecond >= perSecondCap {
                stats.blockedByDensityCap += 1
                continue
            }

            countInSecond += 1
            destination.append(comment)
            stats.passedCount += 1
        }

        return stats
    }
}
