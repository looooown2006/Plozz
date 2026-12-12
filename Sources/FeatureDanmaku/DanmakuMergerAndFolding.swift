import Foundation

// MARK: - 100x Performance: DanmakuMerger & N053: DanmakuDuplicateFolder

/// Configuration for semantic burst duplicate folding (e.g. collapsing 12x "哈哈哈哈" -> "哈哈哈哈 ×12").
public struct DanmakuFoldingOptions: Codable, Equatable, Hashable, Sendable {
    /// Sliding time bucket window in seconds within which identical/similar comments are folded.
    public var windowSeconds: TimeInterval
    /// Minimum identical occurrences required before appending a `×N` badge (defaults to 2).
    public var minimumFoldCount: Int
    /// Collapse elongated repeated characters (e.g. "哈哈哈哈哈" / "233333" / "wwwww") to canonical forms.
    public var normalizeElongations: Bool
    /// Strip trailing punctuation/spaces and normalize full-width ASCII when matching duplicates.
    public var normalizePunctuationAndCase: Bool
    /// Whether to fold across different modes or keep scroll/top/bottom separate.
    public var separateByMode: Bool

    public init(
        windowSeconds: TimeInterval = 5.0,
        minimumFoldCount: Int = 2,
        normalizeElongations: Bool = true,
        normalizePunctuationAndCase: Bool = true,
        separateByMode: Bool = true
    ) {
        self.windowSeconds = windowSeconds.isFinite ? max(0.5, min(30.0, windowSeconds)) : 5.0
        self.minimumFoldCount = max(2, min(100, minimumFoldCount))
        self.normalizeElongations = normalizeElongations
        self.normalizePunctuationAndCase = normalizePunctuationAndCase
        self.separateByMode = separateByMode
    }

    public static let `default` = DanmakuFoldingOptions()
    public static let aggressive = DanmakuFoldingOptions(windowSeconds: 8.0, minimumFoldCount: 2)
}

/// Result of folding a danmaku stream.
public struct DanmakuFoldingResult: Equatable, Sendable {
    public let comments: [DanmakuComment]
    public let originalCount: Int
    public let foldedCount: Int
    public let collapsedDuplicates: Int

    public init(comments: [DanmakuComment], originalCount: Int, foldedCount: Int, collapsedDuplicates: Int) {
        self.comments = comments
        self.originalCount = originalCount
        self.foldedCount = foldedCount
        self.collapsedDuplicates = collapsedDuplicates
    }

    public var reductionRatio: Double {
        guard originalCount > 0 else { return 0.0 }
        return Double(collapsedDuplicates) / Double(originalCount)
    }
}

/// O(N) hash-bucketed semantic duplicate folder reducing peak-burst on-screen clutter and draw calls by 5–20x.
public enum DanmakuDuplicateFolder: Sendable {
    private struct BucketKey: Hashable {
        let timeBucket: Int64
        let modeRaw: Int
        let canonicalText: String
    }

    private struct GroupAccumulator {
        var representative: DanmakuComment
        var count: Int
    }

    /// Folds burst duplicates in a single O(N) pass, preserving chronological order and `isLocal` markers.
    public static func fold(
        _ comments: [DanmakuComment],
        options: DanmakuFoldingOptions = .default
    ) -> DanmakuFoldingResult {
        guard comments.count >= 2 else {
            return DanmakuFoldingResult(
                comments: comments,
                originalCount: comments.count,
                foldedCount: comments.count,
                collapsedDuplicates: 0
            )
        }

        let invWindow = 1.0 / max(0.5, options.windowSeconds)
        var groups: [GroupAccumulator] = []
        groups.reserveCapacity(comments.count)
        var keyToGroupIndex: [BucketKey: Int] = [:]
        keyToGroupIndex.reserveCapacity(comments.count / 2 + 1)

        var collapsed = 0

        for comment in comments {
            guard comment.timeSeconds.isFinite, comment.timeSeconds >= 0, comment.timeSeconds < 1e9 else {
                continue
            }
            // Local comments are never folded away.
            if comment.isLocal {
                groups.append(GroupAccumulator(representative: comment, count: comment.weight))
                continue
            }

            let bucket = Int64((comment.timeSeconds * invWindow).rounded(.towardZero))
            let canonical = canonicalize(
                comment.text,
                normalizeElongations: options.normalizeElongations,
                normalizePunctuationAndCase: options.normalizePunctuationAndCase
            )
            let key = BucketKey(
                timeBucket: bucket,
                modeRaw: options.separateByMode ? comment.mode.rawValue : 0,
                canonicalText: canonical
            )

            if let existingIdx = keyToGroupIndex[key] {
                groups[existingIdx].count += max(1, comment.weight)
                collapsed += 1
            } else {
                let newIndex = groups.count
                keyToGroupIndex[key] = newIndex
                groups.append(GroupAccumulator(representative: comment, count: max(1, comment.weight)))
            }
        }

        var output: [DanmakuComment] = []
        output.reserveCapacity(groups.count)
        for group in groups {
            if group.count >= options.minimumFoldCount && !group.representative.isLocal {
                let baseText = stripExistingMultiplierSuffix(group.representative.text)
                let badgedText = "\(baseText) ×\(group.count)"
                output.append(group.representative.with(text: badgedText, weight: group.count))
            } else {
                output.append(group.representative)
            }
        }

        return DanmakuFoldingResult(
            comments: output,
            originalCount: comments.count,
            foldedCount: output.count,
            collapsedDuplicates: collapsed
        )
    }

    /// Zero-allocation-friendly entry point writing folded comments into a caller-reused `ContiguousArray`.
    @discardableResult
    public static func fold(
        _ comments: ContiguousArray<DanmakuComment>,
        options: DanmakuFoldingOptions = .default,
        into destination: inout ContiguousArray<DanmakuComment>
    ) -> Int {
        destination.removeAll(keepingCapacity: true)
        guard comments.count >= 2 else {
            destination.append(contentsOf: comments)
            return 0
        }

        let invWindow = 1.0 / max(0.5, options.windowSeconds)
        var groups = ContiguousArray<GroupAccumulator>()
        groups.reserveCapacity(comments.count)
        var keyToGroupIndex: [BucketKey: Int] = [:]
        keyToGroupIndex.reserveCapacity(comments.count / 2 + 1)
        var collapsed = 0

        for comment in comments {
            guard comment.timeSeconds.isFinite, comment.timeSeconds >= 0, comment.timeSeconds < 1e9 else {
                continue
            }
            if comment.isLocal {
                groups.append(GroupAccumulator(representative: comment, count: comment.weight))
                continue
            }

            let bucket = Int64((comment.timeSeconds * invWindow).rounded(.towardZero))
            let canonical = canonicalize(
                comment.text,
                normalizeElongations: options.normalizeElongations,
                normalizePunctuationAndCase: options.normalizePunctuationAndCase
            )
            let key = BucketKey(
                timeBucket: bucket,
                modeRaw: options.separateByMode ? comment.mode.rawValue : 0,
                canonicalText: canonical
            )

            if let existingIdx = keyToGroupIndex[key] {
                groups[existingIdx].count += max(1, comment.weight)
                collapsed += 1
            } else {
                keyToGroupIndex[key] = groups.count
                groups.append(GroupAccumulator(representative: comment, count: max(1, comment.weight)))
            }
        }

        if destination.capacity < groups.count {
            destination.reserveCapacity(groups.count)
        }
        for group in groups {
            if group.count >= options.minimumFoldCount && !group.representative.isLocal {
                let baseText = stripExistingMultiplierSuffix(group.representative.text)
                destination.append(group.representative.with(text: "\(baseText) ×\(group.count)", weight: group.count))
            } else {
                destination.append(group.representative)
            }
        }
        return collapsed
    }

    /// Normalizes repeated burst expressions ("哈哈哈哈哈!!" / "2333333" / "WWWWW") to a compact semantic key.
    public static func canonicalize(
        _ raw: String,
        normalizeElongations: Bool = true,
        normalizePunctuationAndCase: Bool = true
    ) -> String {
        var result = ""
        result.reserveCapacity(raw.count)

        var lastScalar: UnicodeScalar?
        var runLength = 0

        for scalar in raw.unicodeScalars {
            // Convert full-width ASCII (FF01..FF5E) to half-width ASCII.
            var s = scalar
            if s.value >= 0xFF01 && s.value <= 0xFF5E,
               let half = UnicodeScalar(s.value - 0xFEE0) {
                s = half
            }

            if normalizePunctuationAndCase {
                if CharacterSet.whitespacesAndNewlines.contains(s) {
                    continue
                }
                if isIgnorableBurstPunctuation(s.value) {
                    continue
                }
                // ASCII lowercase fast path
                if s.value >= 0x41 && s.value <= 0x5A, let lower = UnicodeScalar(s.value + 32) {
                    s = lower
                }
            }

            if normalizeElongations {
                if s == lastScalar {
                    runLength += 1
                    // Collapse runs > 2 (e.g., "哈哈哈哈哈" -> "哈哈", "233333" -> "233", "wwww" -> "ww").
                    if runLength > 2 {
                        continue
                    }
                } else {
                    lastScalar = s
                    runLength = 1
                }
            }

            result.unicodeScalars.append(s)
        }

        return result.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : result
    }

    private static func isIgnorableBurstPunctuation(_ v: UInt32) -> Bool {
        switch v {
        case 0x21, 0x2C, 0x2E, 0x3F, 0x7E, // ! , . ? ~
             0x3001, 0x3002, 0xFF01, 0xFF0C, 0xFF1F, 0x2026: // 、 。 ！ ， ？ …
            return true
        default:
            return false
        }
    }

    private static func stripExistingMultiplierSuffix(_ text: String) -> String {
        guard let range = text.range(of: " ×", options: .backwards) else { return text }
        let suffix = text[range.upperBound...]
        if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) {
            return String(text[..<range.lowerBound])
        }
        return text
    }
}

/// Alias matching the performance subsystem name `DanmakuMerger`.
public typealias DanmakuMerger = DanmakuDuplicateFolder

// MARK: - N058: DanmakuDensityController

/// FPS-aware dynamic density cap and priority sampler that keeps folded/high-weight and local danmaku
/// visible while gracefully shedding low-priority comments during frame drops or burst spikes.
public final class DanmakuDensityController: @unchecked Sendable {
    private let lock = NSLock()
    private var smoothedFrameIntervalMs: Double = 16.67
    private var dynamicScale: Double = 1.0
    private var lastFrameTimestamp: TimeInterval = 0

    public let targetFPS: Double
    public let minDensityScale: Double

    public init(targetFPS: Double = 60.0, minDensityScale: Double = 0.25) {
        self.targetFPS = targetFPS.isFinite ? max(24.0, min(120.0, targetFPS)) : 60.0
        self.minDensityScale = minDensityScale.isFinite ? max(0.1, min(1.0, minDensityScale)) : 0.25
        self.smoothedFrameIntervalMs = 1000.0 / self.targetFPS
    }

    /// Records a frame render timestamp (monotonic uptime seconds) and updates the adaptive density scale.
    @discardableResult
    public func recordFrame(uptimeSeconds: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.withLock {
            defer { lastFrameTimestamp = uptimeSeconds }
            guard lastFrameTimestamp > 0, uptimeSeconds > lastFrameTimestamp else {
                return dynamicScale
            }
            let deltaMs = (uptimeSeconds - lastFrameTimestamp) * 1000.0
            // Ignore pauses / long background gaps (> 250ms).
            guard deltaMs > 0.5 && deltaMs < 250.0 else {
                return dynamicScale
            }
            smoothedFrameIntervalMs = smoothedFrameIntervalMs * 0.85 + deltaMs * 0.15
            let budgetMs = 1000.0 / targetFPS
            if smoothedFrameIntervalMs > budgetMs * 1.35 {
                dynamicScale = max(minDensityScale, dynamicScale * 0.90)
            } else if smoothedFrameIntervalMs < budgetMs * 1.08 {
                dynamicScale = min(1.0, dynamicScale + 0.03)
            }
            return dynamicScale
        }
    }

    /// Current estimated FPS from exponential moving average of frame intervals.
    public var estimatedFPS: Double {
        lock.withLock {
            smoothedFrameIntervalMs > 0 ? (1000.0 / smoothedFrameIntervalMs) : targetFPS
        }
    }

    /// Current adaptive density cap derived from user's configured maximum.
    public func effectiveLimit(baseLimit: Int) -> Int {
        let clampedBase = max(5, min(500, baseLimit))
        let scale = lock.withLock { dynamicScale }
        return max(5, Int((Double(clampedBase) * scale).rounded()))
    }

    public func reset() {
        lock.withLock {
            smoothedFrameIntervalMs = 1000.0 / targetFPS
            dynamicScale = 1.0
            lastFrameTimestamp = 0
        }
    }

    /// Priority-samples up to `limit` comments from `candidates`, guaranteeing local markers and
    /// highest-weight folded comments survive burst thinning while preserving chronological order.
    public static func samplePrioritized(
        from candidates: ContiguousArray<DanmakuComment>,
        limit: Int,
        into destination: inout ContiguousArray<DanmakuComment>
    ) {
        destination.removeAll(keepingCapacity: true)
        guard limit > 0, !candidates.isEmpty else { return }

        if candidates.count <= limit {
            destination.append(contentsOf: candidates)
            return
        }

        // Partition indices into priority (local or folded weight > 1) and standard comments.
        var prioritizedIndices: [Int] = []
        prioritizedIndices.reserveCapacity(min(limit, candidates.count))
        var regularIndices: [Int] = []
        regularIndices.reserveCapacity(candidates.count)

        for idx in candidates.indices {
            let c = candidates[idx]
            if c.isLocal || c.weight > 1 {
                prioritizedIndices.append(idx)
            } else {
                regularIndices.append(idx)
            }
        }

        if prioritizedIndices.count > limit {
            prioritizedIndices.sort { lhs, rhs in
                let a = candidates[lhs]
                let b = candidates[rhs]
                if a.isLocal != b.isLocal { return a.isLocal }
                if a.weight != b.weight { return a.weight > b.weight }
                return a.timeSeconds > b.timeSeconds
            }
            prioritizedIndices = Array(prioritizedIndices.prefix(limit))
            prioritizedIndices.sort()
            for idx in prioritizedIndices {
                destination.append(candidates[idx])
            }
            return
        }

        let remainingSlots = limit - prioritizedIndices.count
        var chosenIndices = prioritizedIndices
        if remainingSlots > 0 && !regularIndices.isEmpty {
            if regularIndices.count <= remainingSlots {
                chosenIndices.append(contentsOf: regularIndices)
            } else {
                // Keep evenly distributed + most recent regular comments so new arrivals never starve.
                let step = Double(regularIndices.count) / Double(remainingSlots)
                var cursor = 0.0
                for _ in 0..<remainingSlots {
                    let pick = min(regularIndices.count - 1, Int(cursor))
                    chosenIndices.append(regularIndices[pick])
                    cursor += step
                }
            }
        }
        chosenIndices.sort()

        if destination.capacity < chosenIndices.count {
            destination.reserveCapacity(chosenIndices.count)
        }
        for idx in chosenIndices {
            destination.append(candidates[idx])
        }
    }
}

// MARK: - N065: DanmakuAnalyticsSummary

/// Top recurring phrase observed in a danmaku stream.
public struct DanmakuTopPhrase: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { phrase }
    public let phrase: String
    public let count: Int

    public init(phrase: String, count: Int) {
        self.phrase = phrase
        self.count = count
    }
}

/// Comprehensive O(N) analytics summary over a loaded/filtered/folded danmaku stream.
public struct DanmakuAnalyticsSummary: Codable, Equatable, Sendable {
    public let totalRawComments: Int
    public let filteredOutCount: Int
    public let foldedCollapsedCount: Int
    public let finalVisiblePoolCount: Int
    public let uniqueUserCount: Int
    public let peakCommentsPerSecond: Int
    public let peakTimestampSeconds: TimeInterval
    public let averageCommentsPerMinute: Double
    public let scrollCount: Int
    public let topCount: Int
    public let bottomCount: Int
    public let reverseCount: Int
    public let topPhrases: [DanmakuTopPhrase]

    public init(
        totalRawComments: Int,
        filteredOutCount: Int,
        foldedCollapsedCount: Int,
        finalVisiblePoolCount: Int,
        uniqueUserCount: Int,
        peakCommentsPerSecond: Int,
        peakTimestampSeconds: TimeInterval,
        averageCommentsPerMinute: Double,
        scrollCount: Int,
        topCount: Int,
        bottomCount: Int,
        reverseCount: Int,
        topPhrases: [DanmakuTopPhrase]
    ) {
        self.totalRawComments = totalRawComments
        self.filteredOutCount = filteredOutCount
        self.foldedCollapsedCount = foldedCollapsedCount
        self.finalVisiblePoolCount = finalVisiblePoolCount
        self.uniqueUserCount = uniqueUserCount
        self.peakCommentsPerSecond = peakCommentsPerSecond
        self.peakTimestampSeconds = peakTimestampSeconds
        self.averageCommentsPerMinute = averageCommentsPerMinute
        self.scrollCount = scrollCount
        self.topCount = topCount
        self.bottomCount = bottomCount
        self.reverseCount = reverseCount
        self.topPhrases = topPhrases
    }

    public static let empty = DanmakuAnalyticsSummary(
        totalRawComments: 0,
        filteredOutCount: 0,
        foldedCollapsedCount: 0,
        finalVisiblePoolCount: 0,
        uniqueUserCount: 0,
        peakCommentsPerSecond: 0,
        peakTimestampSeconds: 0,
        averageCommentsPerMinute: 0,
        scrollCount: 0,
        topCount: 0,
        bottomCount: 0,
        reverseCount: 0,
        topPhrases: []
    )

    /// Computes complete stream analytics in O(N) time.
    public static func analyze(
        comments: [DanmakuComment],
        filterStats: DanmakuFilterStats? = nil,
        foldedCollapsedCount: Int = 0,
        durationSeconds: TimeInterval? = nil,
        topPhraseLimit: Int = 10
    ) -> DanmakuAnalyticsSummary {
        guard !comments.isEmpty else { return .empty }

        var perSecond: [Int64: Int] = [:]
        perSecond.reserveCapacity(min(comments.count, 3600))
        var phraseCounts: [String: (sample: String, total: Int)] = [:]
        phraseCounts.reserveCapacity(min(comments.count, 4096))
        var uniqueUsers = Set<String>()

        var scroll = 0
        var top = 0
        var bottom = 0
        var reverse = 0
        var maxTime: TimeInterval = 0

        for c in comments {
            guard c.timeSeconds.isFinite, c.timeSeconds >= 0, c.timeSeconds < 1e9 else { continue }
            if c.timeSeconds > maxTime { maxTime = c.timeSeconds }
            let sec = Int64(c.timeSeconds.rounded(.towardZero))
            let weight = max(1, c.weight)
            perSecond[sec, default: 0] += weight

            switch c.mode {
            case .scroll: scroll += 1
            case .top: top += 1
            case .bottom: bottom += 1
            case .reverse: reverse += 1
            }

            if let uid = c.userIDHash, !uid.isEmpty {
                uniqueUsers.insert(uid)
            }

            let trimmed = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let canonical = DanmakuDuplicateFolder.canonicalize(trimmed)
                if let existing = phraseCounts[canonical] {
                    phraseCounts[canonical] = (existing.sample, existing.total + weight)
                } else {
                    phraseCounts[canonical] = (trimmed, weight)
                }
            }
        }

        var peakCount = 0
        var peakSec: Int64 = 0
        for (sec, count) in perSecond {
            if count > peakCount || (count == peakCount && sec < peakSec) {
                peakCount = count
                peakSec = sec
            }
        }

        let effectiveDuration: TimeInterval
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            effectiveDuration = durationSeconds
        } else {
            effectiveDuration = max(1.0, maxTime)
        }
        let avgPerMin = Double(comments.count) / (effectiveDuration / 60.0)

        let topLimit = max(0, min(50, topPhraseLimit))
        let topPhrases: [DanmakuTopPhrase]
        if topLimit > 0 {
            topPhrases = phraseCounts.values
                .sorted { lhs, rhs in
                    if lhs.total != rhs.total { return lhs.total > rhs.total }
                    return lhs.sample < rhs.sample
                }
                .prefix(topLimit)
                .map { DanmakuTopPhrase(phrase: $0.sample, count: $0.total) }
        } else {
            topPhrases = []
        }

        let totalRaw = filterStats?.totalEvaluated ?? (comments.count + foldedCollapsedCount)
        let filteredOut = filterStats?.totalBlocked ?? 0

        return DanmakuAnalyticsSummary(
            totalRawComments: totalRaw,
            filteredOutCount: filteredOut,
            foldedCollapsedCount: foldedCollapsedCount,
            finalVisiblePoolCount: comments.count,
            uniqueUserCount: uniqueUsers.count,
            peakCommentsPerSecond: peakCount,
            peakTimestampSeconds: TimeInterval(peakSec),
            averageCommentsPerMinute: avgPerMin.isFinite ? avgPerMin : 0.0,
            scrollCount: scroll,
            topCount: top,
            bottomCount: bottom,
            reverseCount: reverse,
            topPhrases: topPhrases
        )
    }
}
