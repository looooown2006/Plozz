import Foundation
import Combine
import SwiftUI

/// Pre-bucketed spatial-time index for 100k+ danmaku streams providing O(1) bucket jump + O(log B)
/// range refinement with overflow-safe math and zero per-frame heap allocations.
public struct DanmakuTimeIndex: Sendable {
    public let bucketDuration: TimeInterval
    public let sortedComments: ContiguousArray<DanmakuComment>
    private let bucketOffsets: ContiguousArray<Int>
    private let minTime: TimeInterval
    private let bucketCount: Int

    public static let empty = DanmakuTimeIndex(comments: [])

    public init(comments: [DanmakuComment], bucketDuration: TimeInterval = 2.0) {
        self.init(contiguous: ContiguousArray(comments), bucketDuration: bucketDuration)
    }

    public init(contiguous raw: ContiguousArray<DanmakuComment>, bucketDuration: TimeInterval = 2.0) {
        let safeBucket = (bucketDuration.isFinite && bucketDuration > 0.1) ? bucketDuration : 2.0
        self.bucketDuration = safeBucket

        var isAlreadySorted = true
        var lastT = -Double.infinity
        for c in raw {
            guard c.timeSeconds.isFinite, c.timeSeconds >= 0, c.timeSeconds < 1e9 else {
                isAlreadySorted = false
                break
            }
            if c.timeSeconds < lastT {
                isAlreadySorted = false
                break
            }
            lastT = c.timeSeconds
        }

        var ordered: ContiguousArray<DanmakuComment>
        if isAlreadySorted {
            ordered = raw
        } else {
            ordered = ContiguousArray(raw.filter { $0.timeSeconds.isFinite && $0.timeSeconds >= 0 && $0.timeSeconds < 1e9 })
            ordered.sort { $0.timeSeconds < $1.timeSeconds }
        }

        self.sortedComments = ordered
        guard let first = ordered.first, let last = ordered.last else {
            self.minTime = 0
            self.bucketCount = 0
            self.bucketOffsets = []
            return
        }

        let base = first.timeSeconds
        let span = max(0.0, last.timeSeconds - base)
        let rawBuckets = span / safeBucket
        let count: Int
        if !rawBuckets.isFinite || rawBuckets >= 499_999.0 {
            count = 500_000
        } else {
            count = max(1, Int(rawBuckets.rounded(.towardZero)) + 1)
        }
        self.minTime = base
        self.bucketCount = count

        var offsets = ContiguousArray<Int>(repeating: 0, count: count + 1)
        let invBucket = 1.0 / safeBucket
        for c in ordered {
            let b = Self.safeBucketIndex(time: c.timeSeconds, minTime: base, invBucket: invBucket, bucketCount: count)
            offsets[b + 1] += 1
        }
        for i in 1...count {
            offsets[i] += offsets[i - 1]
        }
        self.bucketOffsets = offsets
    }

    public var count: Int { sortedComments.count }
    public var isEmpty: Bool { sortedComments.isEmpty }

    /// Returns the index range `[start..<end]` covering `[windowStart, windowEnd]` in O(1) bucket jump + O(log B_size).
    public func indexRange(windowStart: TimeInterval, windowEnd: TimeInterval) -> Range<Int> {
        guard !sortedComments.isEmpty,
              windowStart.isFinite,
              windowEnd.isFinite,
              windowEnd >= windowStart else {
            return 0..<0
        }

        let invBucket = 1.0 / bucketDuration
        let startBucket = Self.safeBucketIndex(time: windowStart, minTime: minTime, invBucket: invBucket, bucketCount: bucketCount)
        let endBucket = Self.safeBucketIndex(time: windowEnd, minTime: minTime, invBucket: invBucket, bucketCount: bucketCount)

        let loSearchStart = bucketOffsets[startBucket]
        let loSearchEnd = bucketOffsets[startBucket + 1]
        let hiSearchStart = bucketOffsets[endBucket]
        let hiSearchEnd = bucketOffsets[endBucket + 1]

        let startIdx = lowerBound(from: loSearchStart, to: loSearchEnd, time: windowStart)
        let endIdx = upperBound(from: hiSearchStart, to: hiSearchEnd, time: windowEnd)
        guard startIdx < endIdx else { return 0..<0 }
        return startIdx..<endIdx
    }

    /// Zero-copy slice query reusing caller's `ContiguousArray` storage (0 allocations per frame).
    /// When the active window exceeds `limit`, keeps the most recent arrivals rather than starving new comments (fixes B066).
    public func queryWindow(
        start windowStart: TimeInterval,
        end windowEnd: TimeInterval,
        limit: Int = Int.max,
        into destination: inout ContiguousArray<DanmakuComment>
    ) {
        destination.removeAll(keepingCapacity: true)
        let range = indexRange(windowStart: windowStart, windowEnd: windowEnd)
        guard !range.isEmpty, limit > 0 else { return }
        let takeCount = min(range.count, limit)
        if destination.capacity < takeCount {
            destination.reserveCapacity(takeCount)
        }
        let start = range.upperBound - takeCount
        for idx in start..<range.upperBound {
            destination.append(sortedComments[idx])
        }
    }

    /// Zero-copy priority-aware query keeping folded high-weight and local comments first under heavy burst spikes.
    public func queryPrioritizedWindow(
        start windowStart: TimeInterval,
        end windowEnd: TimeInterval,
        limit: Int,
        scratch: inout ContiguousArray<DanmakuComment>,
        into destination: inout ContiguousArray<DanmakuComment>
    ) {
        destination.removeAll(keepingCapacity: true)
        let range = indexRange(windowStart: windowStart, windowEnd: windowEnd)
        guard !range.isEmpty, limit > 0 else { return }
        if range.count <= limit {
            if destination.capacity < range.count {
                destination.reserveCapacity(range.count)
            }
            for idx in range {
                destination.append(sortedComments[idx])
            }
            return
        }
        scratch.removeAll(keepingCapacity: true)
        let maxScan = min(range.count, max(limit * 4, 400))
        let scanStart = range.upperBound - maxScan
        if scratch.capacity < maxScan {
            scratch.reserveCapacity(maxScan)
        }
        for idx in scanStart..<range.upperBound {
            scratch.append(sortedComments[idx])
        }
        DanmakuDensityController.samplePrioritized(from: scratch, limit: limit, into: &destination)
    }

    @inline(__always)
    private static func safeBucketIndex(
        time: TimeInterval,
        minTime: TimeInterval,
        invBucket: Double,
        bucketCount: Int
    ) -> Int {
        let scaled = (time - minTime) * invBucket
        guard scaled.isFinite else { return 0 }
        if scaled <= 0 { return 0 }
        if scaled >= Double(bucketCount - 1) { return bucketCount - 1 }
        return Int(scaled.rounded(.towardZero))
    }

    private func lowerBound(from start: Int, to end: Int, time: TimeInterval) -> Int {
        var lo = start
        var hi = end
        while lo < hi {
            let mid = (lo + hi) >> 1
            if sortedComments[mid].timeSeconds < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func upperBound(from start: Int, to end: Int, time: TimeInterval) -> Int {
        var lo = start
        var hi = end
        while lo < hi {
            let mid = (lo + hi) >> 1
            if sortedComments[mid].timeSeconds <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}

/// Binary-search + O(1) bitmask lane-occupancy scheduler for scroll, reverse, top, and bottom danmaku.
public enum DanmakuScheduler: Sendable {
    /// Returns the slice of sorted `comments` active within `[windowStart, windowEnd]` in O(log N + K).
    public static func visibleSlice(
        in sortedComments: [DanmakuComment],
        windowStart: TimeInterval,
        windowEnd: TimeInterval
    ) -> ArraySlice<DanmakuComment> {
        guard !sortedComments.isEmpty,
              windowStart.isFinite,
              windowEnd.isFinite,
              windowEnd >= windowStart else { return [] }
        let startIdx = lowerBound(in: sortedComments, time: windowStart)
        let endIdx = upperBound(in: sortedComments, time: windowEnd)
        guard startIdx < endIdx else { return [] }
        return sortedComments[startIdx..<endIdx]
    }

    /// O(1) free-lane selector using a 64-bit occupancy bitmask (`~mask` trailing zero count).
    /// Returns `nil` if all lanes in `0..<trackCount` are occupied (preventing lane-0 pileups).
    public static func firstFreeFixedLane(mask: UInt64, trackCount: Int) -> Int? {
        let clampedCount = max(0, min(64, trackCount))
        guard clampedCount > 0 else { return nil }
        let validBits: UInt64 = clampedCount == 64 ? UInt64.max : ((UInt64(1) << clampedCount) - 1)
        let freeBits = (~mask) & validBits
        guard freeBits != 0 else { return nil }
        return freeBits.trailingZeroBitCount
    }

    /// True physics catch-up clearance test for scrolling danmaku: verifies both current spatial gap
    /// AND that a wider (faster-moving) trailing comment will not overtake the leading comment before exit.
    @inline(__always)
    public static func hasScrollClearance(
        leadingRightEdge: Double,
        leadingExitTime: TimeInterval,
        trailingLeftEdge: Double,
        trailingStartTime: TimeInterval,
        trailingWidth: Double,
        canvasWidth: Double,
        duration: TimeInterval,
        minGap: Double
    ) -> Bool {
        if leadingRightEdge == -Double.greatestFiniteMagnitude {
            return true
        }
        guard leadingRightEdge + minGap <= trailingLeftEdge else {
            return false
        }
        let timeUntilLeadExits = leadingExitTime - trailingStartTime
        guard timeUntilLeadExits > 0 else { return true }
        let trailingSpeed = (canvasWidth + trailingWidth) / max(0.5, duration)
        let trailingLeftAtLeadExit = canvasWidth - timeUntilLeadExits * trailingSpeed
        return trailingLeftAtLeadExit >= minGap * 0.5
    }

    /// Fast glyph-width estimate forwarding to `DanmakuGlyphWidthEstimator` (zero CoreText overhead).
    @inline(__always)
    public static func estimateTextWidth(_ text: String, fontSize: Double, isBold: Bool = true) -> Double {
        DanmakuGlyphWidthEstimator.estimateWidth(of: text, fontSize: fontSize, isBold: isBold)
    }

    private static func lowerBound(in comments: [DanmakuComment], time: TimeInterval) -> Int {
        var lo = 0
        var hi = comments.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if comments[mid].timeSeconds < time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func upperBound(in comments: [DanmakuComment], time: TimeInterval) -> Int {
        var lo = 0
        var hi = comments.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if comments[mid].timeSeconds <= time {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}

/// Pre-positioned item computed under lightweight lock and drawn completely lock-free on the Canvas.
private struct DanmakuPositionedItem {
    let text: String
    let color: Color
    let center: CGPoint
    let fontSize: Double
    let isHighlighted: Bool
}

/// Persistent per-overlay coordinator that caches the pre-filtered & optionally burst-folded `DanmakuTimeIndex`,
/// reuses `ContiguousArray` scratch storage, computes lanes with zero CoreText measurement overhead,
/// and renders completely lock-free at 120Hz (fixes B063, B064, B065, B066).
public final class DanmakuRenderCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var _index: DanmakuTimeIndex = .empty
    private var _filterStats: DanmakuFilterStats = DanmakuFilterStats()
    private var _foldedCollapsedCount: Int = 0
    private let densityController = DanmakuDensityController(targetFPS: 60.0)

    private var lastComments: [DanmakuComment]?
    private var lastRuleSet: DanmakuFilterRuleSet?
    private var lastFoldSetting: Bool?
    private var lastMutedHashes: Set<UInt64> = []

    private var filteredScratch = ContiguousArray<DanmakuComment>()
    private var foldedScratch = ContiguousArray<DanmakuComment>()
    private var queryScratch = ContiguousArray<DanmakuComment>()
    private var visibleScratch = ContiguousArray<DanmakuComment>()

    // Reusable per-frame lane tracking buffers (zero allocations after warm-up).
    private var scrollLaneRightEdge = ContiguousArray<Double>()
    private var scrollLaneEndTime = ContiguousArray<Double>()
    private var reverseLaneLeftEdge = ContiguousArray<Double>()
    private var reverseLaneEndTime = ContiguousArray<Double>()
    private var stableLaneByID: [String: Int] = [:]
    private var activeIDsThisFrame = Set<String>()
    private var drawQueue = ContiguousArray<DanmakuPositionedItem>()

    private var lastRenderedTime: TimeInterval?
    private var lastPausedRawTime: TimeInterval?

    public init() {}

    public var index: DanmakuTimeIndex {
        lock.withLock { _index }
    }

    public var filterStats: DanmakuFilterStats {
        lock.withLock { _filterStats }
    }

    public var foldedCollapsedCount: Int {
        lock.withLock { _foldedCollapsedCount }
    }

    public var estimatedFPS: Double {
        densityController.estimatedFPS
    }

    /// Rebuilds the pre-filtered `DanmakuTimeIndex` only when comments, filter rules, folding toggle, or mute list change.
    public func syncIndexIfNeeded(
        comments: [DanmakuComment],
        ruleSet: DanmakuFilterRuleSet,
        foldRepeatedBursts: Bool = false
    ) {
        lock.withLock {
            syncIndexLocked(comments: comments, ruleSet: ruleSet, foldRepeatedBursts: foldRepeatedBursts)
        }
    }

    private func syncIndexLocked(
        comments: [DanmakuComment],
        ruleSet: DanmakuFilterRuleSet,
        foldRepeatedBursts: Bool
    ) {
        let mutedHashes = DanmakuUserMuteStore.shared.snapshotHashes()
        // Exact Equatable comparison ensures same-length text/color/mode edits & user mute swaps never hit stale index cache (fixes DM-04).
        if lastComments == comments
            && ruleSet == lastRuleSet
            && foldRepeatedBursts == lastFoldSetting
            && mutedHashes == lastMutedHashes {
            return
        }
        lastComments = comments
        lastRuleSet = ruleSet
        lastFoldSetting = foldRepeatedBursts
        lastMutedHashes = mutedHashes

        let engine = mutedHashes.isEmpty
            ? DanmakuFilterEngine.cached(for: ruleSet)
            : DanmakuFilterEngine(ruleSet: ruleSet, additionalMutedUserHashes: mutedHashes)
        _filterStats = engine.filter(comments, into: &filteredScratch)

        if foldRepeatedBursts {
            _foldedCollapsedCount = DanmakuDuplicateFolder.fold(filteredScratch, into: &foldedScratch)
            _index = DanmakuTimeIndex(contiguous: foldedScratch)
        } else {
            _foldedCollapsedCount = 0
            _index = DanmakuTimeIndex(contiguous: filteredScratch)
        }
        stableLaneByID.removeAll(keepingCapacity: true)
    }

    /// Computes effective display time honoring `isPaused` AND allowing live scrubbing while paused (fixes B063).
    public func effectiveTime(rawTime: TimeInterval, isPaused: Bool, timeOffset: TimeInterval) -> TimeInterval? {
        lock.withLock {
            effectiveTimeLocked(rawTime: rawTime, isPaused: isPaused, timeOffset: timeOffset)
        }
    }

    private func effectiveTimeLocked(rawTime: TimeInterval, isPaused: Bool, timeOffset: TimeInterval) -> TimeInterval? {
        guard rawTime.isFinite, rawTime >= 0 else { return nil }
        let safeOffset = timeOffset.isFinite ? timeOffset : 0.0

        let anchorTime: TimeInterval
        if !isPaused {
            lastRenderedTime = rawTime
            lastPausedRawTime = nil
            anchorTime = rawTime
        } else {
            if let prevPausedRaw = lastPausedRawTime, abs(rawTime - prevPausedRaw) > 0.05 {
                // User scrubbed timeline while paused — reflect the new seek position immediately.
                lastRenderedTime = rawTime
                lastPausedRawTime = rawTime
            } else if lastRenderedTime == nil {
                // First frame started paused at non-zero playhead — use rawTime instead of 0.
                lastRenderedTime = rawTime
                lastPausedRawTime = rawTime
            } else if lastPausedRawTime == nil {
                lastPausedRawTime = rawTime
            }
            anchorTime = lastRenderedTime ?? rawTime
        }

        let shifted = anchorTime - safeOffset
        return shifted.isFinite ? shifted : nil
    }

    /// Thread-safe per-frame entry point invoked by SwiftUI `Canvas`.
    /// Computes layout under brief lock and performs all SwiftUI `context.resolve`/`context.draw` lock-free (fixes B063, B064).
    internal func renderFrame(
        in context: inout GraphicsContext,
        size: CGSize,
        comments: [DanmakuComment],
        rawTime: TimeInterval,
        isPaused: Bool,
        settings: DanmakuSettings
    ) {
        if !isPaused {
            densityController.recordFrame()
        }

        let preset = DanmakuStylePreset.resolve(id: settings.stylePresetID)
        let safeOpacity = settings.opacity.isFinite ? max(0.0, min(1.0, settings.opacity)) : 0.85

        // Build draw batch inside lock using fast O(1) glyph estimator (zero CoreText calls under lock!).
        let batch: [DanmakuPositionedItem] = lock.withLock {
            syncIndexLocked(
                comments: comments,
                ruleSet: settings.filterRuleSet,
                foldRepeatedBursts: settings.foldRepeatedBursts
            )
            guard let renderTime = effectiveTimeLocked(
                rawTime: rawTime,
                isPaused: isPaused,
                timeOffset: settings.timeOffsetSeconds
            ) else {
                return []
            }
            prepareDrawBatchLocked(size: size, effectiveTime: renderTime, settings: settings, preset: preset)
            return Array(drawQueue)
        }

        guard !batch.isEmpty else { return }

        // Lock-free SwiftUI Canvas drawing pass.
        let fontWeight = preset.fontWeight.swiftUIWeight
        let fontDesign = preset.fontDesign.swiftUIDesign
        let shadowOffset = CGFloat(preset.shadowOffset)
        let shadowColor = Color.black.opacity(safeOpacity * preset.shadowOpacity)
        let outlineDelta = CGFloat(preset.outlineThickness)

        for item in batch {
            let font = Font.system(size: item.fontSize, weight: fontWeight, design: fontDesign)
            let foreground = context.resolve(
                Text(item.text)
                    .font(font)
                    .foregroundStyle(item.color.opacity(safeOpacity))
            )

            if preset.drawOutline {
                let outline = context.resolve(
                    Text(item.text)
                        .font(font)
                        .foregroundStyle(shadowColor)
                )
                context.draw(outline, at: CGPoint(x: item.center.x - outlineDelta, y: item.center.y), anchor: .center)
                context.draw(outline, at: CGPoint(x: item.center.x + outlineDelta, y: item.center.y), anchor: .center)
                context.draw(outline, at: CGPoint(x: item.center.x, y: item.center.y - outlineDelta), anchor: .center)
                context.draw(outline, at: CGPoint(x: item.center.x, y: item.center.y + outlineDelta), anchor: .center)
            } else {
                let shadow = context.resolve(
                    Text(item.text)
                        .font(font)
                        .foregroundStyle(shadowColor)
                )
                context.draw(shadow, at: CGPoint(x: item.center.x + shadowOffset, y: item.center.y + shadowOffset), anchor: .center)
            }
            context.draw(foreground, at: item.center, anchor: .center)
        }
    }

    private func prepareDrawBatchLocked(
        size: CGSize,
        effectiveTime: TimeInterval,
        settings: DanmakuSettings,
        preset: DanmakuStylePreset
    ) {
        drawQueue.removeAll(keepingCapacity: true)

        let canvasWidth = Double(size.width)
        let canvasHeight = Double(size.height)
        guard !_index.isEmpty,
              canvasWidth > 0, canvasHeight > 0,
              canvasWidth.isFinite, canvasHeight.isFinite,
              effectiveTime.isFinite else {
            return
        }

        let safeSpeed = settings.speedMultiplier.isFinite ? max(0.4, min(4.0, settings.speedMultiplier)) : 1.0
        let safeAreaRatio = settings.displayAreaRatio.isFinite ? max(0.1, min(1.0, settings.displayAreaRatio)) : 0.5
        let safeFontSize = settings.fontSize.isFinite ? max(10.0, min(48.0, settings.fontSize)) : 18.0

        let scrollDuration = max(3.5, 8.0 / safeSpeed)
        let fixedDuration = 4.0
        let maxWindow = max(scrollDuration, fixedDuration)

        let safeZone = DanmakuLaneCollisionAvoidance(
            reserveSubtitleSafeZone: settings.reserveSubtitleSafeZone
        ).layout(
            canvasHeight: canvasHeight,
            fontSize: safeFontSize,
            displayAreaRatio: safeAreaRatio
        )

        let adaptiveLimit = densityController.effectiveLimit(baseLimit: settings.maxVisibleOnScreen)

        _index.queryPrioritizedWindow(
            start: effectiveTime - maxWindow,
            end: effectiveTime,
            limit: adaptiveLimit,
            scratch: &queryScratch,
            into: &visibleScratch
        )
        guard !visibleScratch.isEmpty else {
            if !stableLaneByID.isEmpty {
                stableLaneByID.removeAll(keepingCapacity: true)
            }
            return
        }

        let scrollTracks = safeZone.scrollTrackCount
        ensureLaneBuffers(count: scrollTracks)

        var scrollOccupiedMask: UInt64 = 0
        var reverseOccupiedMask: UInt64 = 0
        var topOccupiedMask: UInt64 = 0
        var bottomOccupiedMask: UInt64 = 0
        let minGap: Double = 28.0
        let isBoldWeight = preset.fontWeight == .semibold || preset.fontWeight == .bold || preset.fontWeight == .heavy
        activeIDsThisFrame.removeAll(keepingCapacity: true)

        if drawQueue.capacity < visibleScratch.count {
            drawQueue.reserveCapacity(visibleScratch.count)
        }

        for comment in visibleScratch {
            let elapsed = effectiveTime - comment.timeSeconds
            let duration = (comment.mode == .scroll || comment.mode == .reverse) ? scrollDuration : fixedDuration
            let progress = elapsed / duration
            guard progress.isFinite, progress >= 0, progress <= 1 else { continue }

            // Boost folded high-weight comments slightly (up to +18%) for visual clarity.
            let weightScale = comment.weight >= 5 ? 1.15 : (comment.weight >= 2 ? 1.06 : 1.0)
            let itemFontSize = min(48.0, safeFontSize * weightScale)
            let textW = DanmakuGlyphWidthEstimator.estimateWidth(of: comment.text, fontSize: itemFontSize, isBold: isBoldWeight)
            let textH = DanmakuGlyphWidthEstimator.estimateHeight(fontSize: itemFontSize)
            guard textW.isFinite, textH.isFinite, textW > 0, textH > 0 else { continue }

            let x: Double
            let chosenLane: Int
            let finalY: Double

            switch comment.mode {
            case .scroll:
                x = canvasWidth - progress * (canvasWidth + textW)
                let endTime = comment.timeSeconds + scrollDuration
                if let cached = stableLaneByID[comment.id], cached < scrollTracks {
                    chosenLane = cached
                } else {
                    var picked: Int?
                    // O(1) fast path: check completely unused lane bitmask first.
                    if let free = DanmakuScheduler.firstFreeFixedLane(mask: scrollOccupiedMask, trackCount: scrollTracks) {
                        picked = free
                    } else {
                        for lane in 0..<scrollTracks {
                            if DanmakuScheduler.hasScrollClearance(
                                leadingRightEdge: scrollLaneRightEdge[lane],
                                leadingExitTime: scrollLaneEndTime[lane],
                                trailingLeftEdge: x,
                                trailingStartTime: comment.timeSeconds,
                                trailingWidth: textW,
                                canvasWidth: canvasWidth,
                                duration: scrollDuration,
                                minGap: minGap
                            ) {
                                picked = lane
                                break
                            }
                        }
                    }
                    if let picked {
                        chosenLane = picked
                    } else {
                        var bestLane = 0
                        var minEdge = scrollLaneRightEdge[0]
                        for lane in 1..<scrollTracks where scrollLaneRightEdge[lane] < minEdge {
                            minEdge = scrollLaneRightEdge[lane]
                            bestLane = lane
                        }
                        chosenLane = bestLane
                    }
                    stableLaneByID[comment.id] = chosenLane
                }
                if chosenLane < 64 {
                    scrollOccupiedMask |= (UInt64(1) << chosenLane)
                }
                scrollLaneRightEdge[chosenLane] = max(scrollLaneRightEdge[chosenLane], x + textW)
                scrollLaneEndTime[chosenLane] = max(scrollLaneEndTime[chosenLane], endTime)
                finalY = safeZone.topAlignedY(forLane: chosenLane)

            case .reverse:
                x = -textW + progress * (canvasWidth + textW)
                let endTime = comment.timeSeconds + scrollDuration
                if let cached = stableLaneByID[comment.id], cached < scrollTracks {
                    chosenLane = cached
                } else if let free = DanmakuScheduler.firstFreeFixedLane(mask: reverseOccupiedMask, trackCount: scrollTracks) {
                    chosenLane = free
                    stableLaneByID[comment.id] = free
                } else {
                    var bestLane = 0
                    var maxLeft = reverseLaneLeftEdge[0]
                    for lane in 1..<scrollTracks where reverseLaneLeftEdge[lane] > maxLeft {
                        maxLeft = reverseLaneLeftEdge[lane]
                        bestLane = lane
                    }
                    chosenLane = bestLane
                    stableLaneByID[comment.id] = chosenLane
                }
                if chosenLane < 64 {
                    reverseOccupiedMask |= (UInt64(1) << chosenLane)
                }
                reverseLaneLeftEdge[chosenLane] = min(reverseLaneLeftEdge[chosenLane], x)
                reverseLaneEndTime[chosenLane] = max(reverseLaneEndTime[chosenLane], endTime)
                finalY = safeZone.topAlignedY(forLane: chosenLane)

            case .top:
                x = (canvasWidth - textW) / 2.0
                let topTracks = safeZone.topTrackCount
                if let cached = stableLaneByID[comment.id], cached < topTracks,
                   (topOccupiedMask & (UInt64(1) << cached)) == 0 {
                    chosenLane = cached
                } else if let free = DanmakuScheduler.firstFreeFixedLane(mask: topOccupiedMask, trackCount: topTracks) {
                    chosenLane = free
                    stableLaneByID[comment.id] = free
                } else {
                    continue
                }
                topOccupiedMask |= (UInt64(1) << chosenLane)
                finalY = safeZone.topAlignedY(forLane: chosenLane)

            case .bottom:
                x = (canvasWidth - textW) / 2.0
                let bottomTracks = safeZone.bottomTrackCount
                if let cached = stableLaneByID[comment.id], cached < bottomTracks,
                   (bottomOccupiedMask & (UInt64(1) << cached)) == 0 {
                    chosenLane = cached
                } else if let free = DanmakuScheduler.firstFreeFixedLane(mask: bottomOccupiedMask, trackCount: bottomTracks) {
                    chosenLane = free
                    stableLaneByID[comment.id] = free
                } else {
                    continue
                }
                bottomOccupiedMask |= (UInt64(1) << chosenLane)
                finalY = safeZone.bottomAlignedY(forLane: chosenLane)
            }

            activeIDsThisFrame.insert(comment.id)
            let center = CGPoint(x: x + textW * 0.5, y: finalY + textH * 0.5)
            guard center.x.isFinite, center.y.isFinite else { continue }

            drawQueue.append(DanmakuPositionedItem(
                text: comment.text,
                color: comment.swiftUIColor,
                center: center,
                fontSize: itemFontSize,
                isHighlighted: comment.isLocal || comment.weight > 1
            ))
        }

        if stableLaneByID.count > activeIDsThisFrame.count * 2 + 64 {
            stableLaneByID = stableLaneByID.filter { activeIDsThisFrame.contains($0.key) }
        }
    }

    public func clearCachedBuffers() {
        lock.withLock {
            _index = .empty
            lastComments = nil
            lastRuleSet = nil
            lastFoldSetting = nil
            lastMutedHashes = []
            filteredScratch.removeAll(keepingCapacity: false)
            foldedScratch.removeAll(keepingCapacity: false)
            queryScratch.removeAll(keepingCapacity: false)
            visibleScratch.removeAll(keepingCapacity: false)
            stableLaneByID.removeAll(keepingCapacity: false)
            activeIDsThisFrame.removeAll(keepingCapacity: false)
            drawQueue.removeAll(keepingCapacity: false)
            lastRenderedTime = nil
            lastPausedRawTime = nil
        }
    }

    private func ensureLaneBuffers(count: Int) {
        if scrollLaneRightEdge.count != count {
            scrollLaneRightEdge = ContiguousArray(repeating: -Double.greatestFiniteMagnitude, count: count)
            scrollLaneEndTime = ContiguousArray(repeating: -Double.greatestFiniteMagnitude, count: count)
            reverseLaneLeftEdge = ContiguousArray(repeating: Double.greatestFiniteMagnitude, count: count)
            reverseLaneEndTime = ContiguousArray(repeating: -Double.greatestFiniteMagnitude, count: count)
        } else {
            for i in 0..<count {
                scrollLaneRightEdge[i] = -Double.greatestFiniteMagnitude
                scrollLaneEndTime[i] = -Double.greatestFiniteMagnitude
                reverseLaneLeftEdge[i] = Double.greatestFiniteMagnitude
                reverseLaneEndTime[i] = -Double.greatestFiniteMagnitude
            }
        }
    }

    /// Multi-point deterministic fingerprint sampling up to 9 evenly-spaced slots + endpoints (fixes B065).
    private static func fingerprint(_ comments: [DanmakuComment]) -> Int {
        var hasher = Hasher()
        let n = comments.count
        hasher.combine(n)
        guard n > 0 else { return hasher.finalize() }

        let sampleCount = min(n, 9)
        if sampleCount == n {
            for c in comments {
                hasher.combine(c.id)
                hasher.combine(c.timeSeconds)
                hasher.combine(c.text.count)
                hasher.combine(c.weight)
            }
        } else {
            let step = Double(n - 1) / Double(sampleCount - 1)
            for k in 0..<sampleCount {
                let idx = min(n - 1, Int((Double(k) * step).rounded()))
                let c = comments[idx]
                hasher.combine(c.id)
                hasher.combine(c.timeSeconds)
                hasher.combine(c.text.count)
                hasher.combine(c.weight)
            }
        }
        return hasher.finalize()
    }
}

/// High-frame-rate SwiftUI Canvas overlay for rendering scrolling, reverse, top, and bottom danmaku
/// with pre-bucketed O(1)+O(log B) window lookup, O(1) bitmask lane occupancy, fast glyph width
/// estimation, subtitle safe-zone collision avoidance, and lock-free 120Hz rendering.
@MainActor
public struct DanmakuOverlayView: View {
    public let comments: [DanmakuComment]
    public let currentTime: TimeInterval
    public let isPaused: Bool
    @ObservedObject private var store: DanmakuSettingsStore
    @State private var coordinator = DanmakuRenderCoordinator()

    public init(
        comments: [DanmakuComment],
        currentTime: TimeInterval,
        isPaused: Bool = false,
        store: DanmakuSettingsStore? = nil
    ) {
        self.comments = comments
        self.currentTime = currentTime
        self.isPaused = isPaused
        self.store = store ?? .shared
    }

    public var body: some View {
        let settings = store.settings
        let snapshotComments = comments
        let snapshotTime = currentTime
        let snapshotPaused = isPaused
        let coord = coordinator
        Group {
            if settings.isOverlayActive && !snapshotComments.isEmpty {
                Canvas { context, size in
                    coord.renderFrame(
                        in: &context,
                        size: size,
                        comments: snapshotComments,
                        rawTime: snapshotTime,
                        isPaused: snapshotPaused,
                        settings: settings
                    )
                }
                .allowsHitTesting(false)
                .onDisappear {
                    coord.clearCachedBuffers()
                }
            }
        }
        .onChange(of: store.settings.isOverlayActive) { _, active in
            if !active {
                coordinator.clearCachedBuffers()
            }
        }
    }
}

/// Settings page matching the Danmaku configuration UI (toggle button, built-in danmaku, API 1/2/3,
/// precompiled regex/keyword/spoiler/density filter rules, style presets, and display style).
@MainActor
public struct DanmakuSettingsView: View {
    @ObservedObject private var store: DanmakuSettingsStore
    @State private var keywordsDraft: String = ""
    @State private var regexDraft: String = ""

    public init(store: DanmakuSettingsStore? = nil) {
        self.store = store ?? .shared
    }

    public var body: some View {
        Form {
            generalSection
            endpointsSection
            filteringSection
            stylePresetSection
            displayStyleSection
        }
        .navigationTitle("弹幕")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            syncDraftsFromStore()
        }
        .onChange(of: store.settings.blockedKeywords) { _, newList in
            let joined = newList.joined(separator: ", ")
            if Self.parseDelimitedList(keywordsDraft) != newList {
                keywordsDraft = joined
            }
        }
        .onChange(of: store.settings.blockedRegexPatterns) { _, newList in
            let joined = newList.joined(separator: ", ")
            if Self.parseDelimitedList(regexDraft) != newList {
                regexDraft = joined
            }
        }
    }

    // MARK: - Split Sections (keeps Swift 6.2.4 type-check fast)

    private var generalSection: some View {
        Section("弹幕") {
            Toggle("显示弹幕按钮", isOn: $store.settings.showDanmakuButton)
            Toggle("使用内置弹幕", isOn: $store.settings.useBuiltInDanmaku)
            Toggle("底部字幕避让安全区", isOn: $store.settings.reserveSubtitleSafeZone)
        }
    }

    private var endpointsSection: some View {
        Section("弹幕 API") {
            ForEach($store.settings.apiEndpoints) { $endpoint in
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(endpoint.title, isOn: $endpoint.isEnabled)
                    TextField("弹幕 API 地址", text: $endpoint.urlString)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var filteringSection: some View {
        Section("弹幕过滤") {
            Toggle("显示滚动弹幕", isOn: $store.settings.allowScrollComments)
            Toggle("显示顶部弹幕", isOn: $store.settings.allowTopComments)
            Toggle("显示底部弹幕", isOn: $store.settings.allowBottomComments)
            Toggle("显示逆向弹幕", isOn: $store.settings.allowReverseComments)
            Toggle("智能折叠刷屏弹幕（×N）", isOn: $store.settings.foldRepeatedBursts)
            Toggle("过滤重复文本", isOn: $store.settings.deduplicateRepeatedText)
            Toggle("防剧透护盾", isOn: $store.settings.enableSpoilerShield)

            TextField("屏蔽关键词（逗号分隔）", text: $keywordsDraft)
                .font(.footnote)
                .autocorrectionDisabled()
                .onChange(of: keywordsDraft) { _, newValue in
                    let parsed = Self.parseDelimitedList(newValue)
                    if store.settings.blockedKeywords != parsed {
                        store.settings.blockedKeywords = parsed
                    }
                }

            TextField("屏蔽正则（逗号分隔，如 ^刷屏.*）", text: $regexDraft)
                .font(.footnote)
                .autocorrectionDisabled()
                .onChange(of: regexDraft) { _, newValue in
                    let parsed = Self.parseDelimitedList(newValue)
                    if store.settings.blockedRegexPatterns != parsed {
                        store.settings.blockedRegexPatterns = parsed
                    }
                }

            Picker("同屏密度上限", selection: $store.settings.maxVisibleOnScreen) {
                ForEach(Self.intOptions([30, 50, 80, 120, 200], including: store.settings.maxVisibleOnScreen), id: \.self) { cap in
                    Text("\(cap) 条").tag(cap)
                }
            }
        }
    }

    private var stylePresetSection: some View {
        Section("风格预设") {
            Picker("弹幕风格", selection: stylePresetBinding) {
                ForEach(DanmakuStylePreset.builtInPresets) { preset in
                    Text(preset.name).tag(preset.id)
                }
            }
        }
    }

    private var displayStyleSection: some View {
        Section("显示样式") {
            #if os(iOS)
            iOSDisplaySliders
            #else
            tvOSDisplayPickers
            #endif
        }
    }

    #if os(iOS)
    private var iOSDisplaySliders: some View {
        Group {
            sliderRow(
                title: "不透明度",
                valueLabel: "\(Int((clampedOpacity * 100).rounded()))%",
                binding: clampedBinding(\.opacity, min: 0.1, max: 1.0),
                range: 0.1...1.0,
                step: 0.05
            )
            sliderRow(
                title: "字体大小",
                valueLabel: "\(Int(clampedFontSize.rounded())) pt",
                binding: clampedBinding(\.fontSize, min: 10.0, max: 48.0),
                range: 10.0...48.0,
                step: 1.0
            )
            sliderRow(
                title: "滚动速度",
                valueLabel: String(format: "%.1fx", clampedSpeed),
                binding: clampedBinding(\.speedMultiplier, min: 0.4, max: 4.0),
                range: 0.4...4.0,
                step: 0.1
            )
            sliderRow(
                title: "显示区域",
                valueLabel: "\(Int((clampedArea * 100).rounded()))%",
                binding: clampedBinding(\.displayAreaRatio, min: 0.1, max: 1.0),
                range: 0.1...1.0,
                step: 0.05
            )
        }
    }

    private func sliderRow(
        title: String,
        valueLabel: String,
        binding: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(valueLabel)
                    .foregroundStyle(.secondary)
            }
            Slider(value: binding, in: range, step: step)
        }
    }
    #else
    private var tvOSDisplayPickers: some View {
        Group {
            Picker("不透明度", selection: $store.settings.opacity) {
                ForEach(Self.exactDoubleOptions([0.4, 0.6, 0.85, 1.0], including: store.settings.opacity), id: \.self) { v in
                    Text("\(Int((v * 100).rounded()))%").tag(v)
                }
            }
            Picker("字体大小", selection: $store.settings.fontSize) {
                ForEach(Self.exactDoubleOptions([14.0, 18.0, 22.0, 26.0, 32.0], including: store.settings.fontSize), id: \.self) { v in
                    Text("\(Int(v.rounded())) pt").tag(v)
                }
            }
            Picker("滚动速度", selection: $store.settings.speedMultiplier) {
                ForEach(Self.exactDoubleOptions([0.7, 1.0, 1.3, 1.6, 2.0], including: store.settings.speedMultiplier), id: \.self) { v in
                    Text(String(format: "%.1fx", v)).tag(v)
                }
            }
            Picker("显示区域", selection: $store.settings.displayAreaRatio) {
                ForEach(Self.exactDoubleOptions([0.25, 0.5, 0.75, 1.0], including: store.settings.displayAreaRatio), id: \.self) { v in
                    Text("\(Int((v * 100).rounded()))%").tag(v)
                }
            }
        }
    }
    #endif

    #if os(iOS)
    private var clampedOpacity: Double { Self.clamped(store.settings.opacity, min: 0.1, max: 1.0, fallback: 0.85) }
    private var clampedFontSize: Double { Self.clamped(store.settings.fontSize, min: 10.0, max: 48.0, fallback: 18.0) }
    private var clampedSpeed: Double { Self.clamped(store.settings.speedMultiplier, min: 0.4, max: 4.0, fallback: 1.0) }
    private var clampedArea: Double { Self.clamped(store.settings.displayAreaRatio, min: 0.1, max: 1.0, fallback: 0.5) }

    private func clampedBinding(
        _ keyPath: WritableKeyPath<DanmakuSettings, Double>,
        min lo: Double,
        max hi: Double
    ) -> Binding<Double> {
        Binding(
            get: { Self.clamped(store.settings[keyPath: keyPath], min: lo, max: hi, fallback: lo) },
            set: { store.settings[keyPath: keyPath] = Self.clamped($0, min: lo, max: hi, fallback: lo) }
        )
    }

    private static func clamped(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.max(lo, Swift.min(hi, value))
    }
    #endif

    private var stylePresetBinding: Binding<String> {
        Binding(
            get: { store.settings.stylePresetID },
            set: { newID in
                let preset = DanmakuStylePreset.resolve(id: newID)
                store.applyStylePreset(preset)
            }
        )
    }

    private func syncDraftsFromStore() {
        keywordsDraft = store.settings.blockedKeywords.joined(separator: ", ")
        regexDraft = store.settings.blockedRegexPatterns.joined(separator: ", ")
    }

    private static func parseDelimitedList(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Ensures the exact current Double selection is always present as a matching Picker tag (fixes B067 on tvOS).
    private static func exactDoubleOptions(_ base: [Double], including current: Double) -> [Double] {
        var result = base
        if current.isFinite && !result.contains(current) {
            result.append(current)
            result.sort()
        }
        return result
    }

    private static func intOptions(_ base: [Int], including current: Int) -> [Int] {
        var result = base
        if !result.contains(current) {
            result.append(current)
            result.sort()
        }
        return result
    }
}
