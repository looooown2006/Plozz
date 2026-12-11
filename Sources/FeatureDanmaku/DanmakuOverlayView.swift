import Foundation
import Combine
import SwiftUI

/// Pre-bucketed time index for 100k+ danmaku streams providing O(1) bucket jump + O(log B)
/// range refinement with zero per-frame heap allocations.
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

        // Verify sortedness in O(N); sort only if needed (fixes unsorted input bugs without overhead on sorted input).
        var isAlreadySorted = true
        var lastT = -Double.infinity
        for c in raw {
            guard c.timeSeconds.isFinite, c.timeSeconds >= 0 else {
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
            ordered = ContiguousArray(raw.filter { $0.timeSeconds.isFinite && $0.timeSeconds >= 0 })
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
        let count = min(500_000, max(1, Int((span / safeBucket).rounded(.towardZero)) + 1))
        self.minTime = base
        self.bucketCount = count

        // Build prefix-offset bucket table in O(N + B).
        var offsets = ContiguousArray<Int>(repeating: 0, count: count + 1)
        let invBucket = 1.0 / safeBucket
        for c in ordered {
            let b = min(count - 1, max(0, Int(((c.timeSeconds - base) * invBucket).rounded(.towardZero))))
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
        let startBucket = min(bucketCount - 1, max(0, Int(((windowStart - minTime) * invBucket).rounded(.towardZero))))
        let endBucket = min(bucketCount - 1, max(0, Int(((windowEnd - minTime) * invBucket).rounded(.towardZero))))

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
        let end = range.lowerBound + takeCount
        for idx in range.lowerBound..<end {
            destination.append(sortedComments[idx])
        }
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

/// Binary-search + O(1) bitmask lane-occupancy scheduler for high-density danmaku playback.
public enum DanmakuScheduler {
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

/// Persistent per-overlay coordinator that caches the pre-filtered `DanmakuTimeIndex`,
/// reuses `ContiguousArray` scratch storage, and maintains stable lane assignments across frames
/// so danmaku never jump vertically at 120Hz.
public final class DanmakuRenderCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var _index: DanmakuTimeIndex = .empty
    private var _filterStats: DanmakuFilterStats = DanmakuFilterStats()

    private var lastCommentsFingerprint: Int = 0
    private var lastRuleSet: DanmakuFilterRuleSet?
    private var filteredScratch = ContiguousArray<DanmakuComment>()
    private var visibleScratch = ContiguousArray<DanmakuComment>()

    // Reusable per-frame lane tracking buffers (zero allocations per frame).
    private var scrollLaneRightEdge = ContiguousArray<Double>()
    private var scrollLaneEndTime = ContiguousArray<Double>()
    private var stableLaneByID: [String: Int] = [:]
    private var activeIDsThisFrame = Set<String>()
    private var lastRenderedTime: TimeInterval = 0

    public init() {}

    public var index: DanmakuTimeIndex {
        lock.withLock { _index }
    }

    public var filterStats: DanmakuFilterStats {
        lock.withLock { _filterStats }
    }

    /// Rebuilds the pre-filtered `DanmakuTimeIndex` only when comments or filter rules actually change.
    public func syncIndexIfNeeded(comments: [DanmakuComment], ruleSet: DanmakuFilterRuleSet) {
        lock.withLock {
            syncIndexLocked(comments: comments, ruleSet: ruleSet)
        }
    }

    private func syncIndexLocked(comments: [DanmakuComment], ruleSet: DanmakuFilterRuleSet) {
        let fingerprint = Self.fingerprint(comments)
        if fingerprint == lastCommentsFingerprint && ruleSet == lastRuleSet {
            return
        }
        lastCommentsFingerprint = fingerprint
        lastRuleSet = ruleSet

        let engine = DanmakuFilterEngine(ruleSet: ruleSet)
        _filterStats = engine.filter(comments, into: &filteredScratch)
        _index = DanmakuTimeIndex(contiguous: filteredScratch)
        stableLaneByID.removeAll(keepingCapacity: true)
    }

    /// Computes effective display time honoring `isPaused` and global `timeOffsetSeconds`.
    public func effectiveTime(rawTime: TimeInterval, isPaused: Bool, timeOffset: TimeInterval) -> TimeInterval? {
        lock.withLock {
            effectiveTimeLocked(rawTime: rawTime, isPaused: isPaused, timeOffset: timeOffset)
        }
    }

    private func effectiveTimeLocked(rawTime: TimeInterval, isPaused: Bool, timeOffset: TimeInterval) -> TimeInterval? {
        guard rawTime.isFinite, rawTime >= 0 else { return nil }
        let safeOffset = timeOffset.isFinite ? timeOffset : 0.0
        if !isPaused {
            lastRenderedTime = rawTime
        }
        let shifted = (isPaused ? lastRenderedTime : rawTime) - safeOffset
        return shifted.isFinite ? shifted : nil
    }

    /// Thread-safe, zero-allocation per-frame entry point invoked by SwiftUI `Canvas`.
    internal func renderFrame(
        in context: inout GraphicsContext,
        size: CGSize,
        comments: [DanmakuComment],
        rawTime: TimeInterval,
        isPaused: Bool,
        settings: DanmakuSettings
    ) {
        lock.withLock {
            syncIndexLocked(comments: comments, ruleSet: settings.filterRuleSet)
            guard let renderTime = effectiveTimeLocked(
                rawTime: rawTime,
                isPaused: isPaused,
                timeOffset: settings.timeOffsetSeconds
            ) else {
                return
            }
            renderLocked(in: &context, size: size, effectiveTime: renderTime, settings: settings)
        }
    }

    /// Queries the active visible window into reusable `ContiguousArray` storage and renders with
    /// O(1) bitmask fixed-lane occupancy and stable collision-avoiding scroll lane placement.
    private func renderLocked(
        in context: inout GraphicsContext,
        size: CGSize,
        effectiveTime: TimeInterval,
        settings: DanmakuSettings
    ) {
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
        let safeOpacity = settings.opacity.isFinite ? max(0.0, min(1.0, settings.opacity)) : 0.85

        let scrollDuration = max(3.5, 8.0 / safeSpeed)
        let fixedDuration = 4.0
        let maxWindow = max(scrollDuration, fixedDuration)
        let maxTrackY = max(40.0, canvasHeight * safeAreaRatio)
        let rowHeight = max(24.0, safeFontSize + 9.0)
        let trackCount = max(1, min(64, Int((maxTrackY / rowHeight).rounded(.towardZero))))
        let densityCap = max(5, min(500, settings.maxVisibleOnScreen))

        // O(1) bucket jump + O(log B) refinement into reused ContiguousArray.
        _index.queryWindow(
            start: effectiveTime - maxWindow,
            end: effectiveTime,
            limit: densityCap,
            into: &visibleScratch
        )
        guard !visibleScratch.isEmpty else {
            if !stableLaneByID.isEmpty {
                stableLaneByID.removeAll(keepingCapacity: true)
            }
            return
        }

        // Reset reusable lane occupancy buffers (zero allocations after warm-up).
        if scrollLaneRightEdge.count != trackCount {
            scrollLaneRightEdge = ContiguousArray(repeating: -Double.greatestFiniteMagnitude, count: trackCount)
            scrollLaneEndTime = ContiguousArray(repeating: -Double.greatestFiniteMagnitude, count: trackCount)
        } else {
            for i in 0..<trackCount {
                scrollLaneRightEdge[i] = -Double.greatestFiniteMagnitude
                scrollLaneEndTime[i] = -Double.greatestFiniteMagnitude
            }
        }
        var topOccupiedMask: UInt64 = 0
        var bottomOccupiedMask: UInt64 = 0
        let minGap: Double = 28.0
        activeIDsThisFrame.removeAll(keepingCapacity: true)

        for comment in visibleScratch {
            let elapsed = effectiveTime - comment.timeSeconds
            let duration = comment.mode == .scroll ? scrollDuration : fixedDuration
            let progress = elapsed / duration
            guard progress.isFinite, progress >= 0, progress <= 1 else { continue }

            let foregroundText = context.resolve(
                Text(comment.text)
                    .font(.system(size: safeFontSize, weight: .semibold))
                    .foregroundStyle(comment.swiftUIColor.opacity(safeOpacity))
            )
            let textSize = foregroundText.measure(in: CGSize(width: 2000, height: rowHeight))
            let textW = Double(textSize.width)
            let textH = Double(textSize.height)
            guard textW.isFinite, textH.isFinite, textW > 0, textH > 0 else { continue }

            let x: Double
            let chosenLane: Int
            let finalY: Double

            switch comment.mode {
            case .scroll:
                x = canvasWidth - progress * (canvasWidth + textW)
                let endTime = comment.timeSeconds + scrollDuration
                if let cached = stableLaneByID[comment.id], cached < trackCount {
                    chosenLane = cached
                } else {
                    var picked: Int?
                    for lane in 0..<trackCount {
                        // Spatial clearance + catch-up clearance (newer longer comments travel faster).
                        if scrollLaneRightEdge[lane] + minGap <= x && scrollLaneEndTime[lane] <= endTime + 0.15 {
                            picked = lane
                            break
                        }
                    }
                    if let picked {
                        chosenLane = picked
                    } else {
                        // Fallback to the lane with the leftmost right edge if density allows.
                        var bestLane = 0
                        var minEdge = scrollLaneRightEdge[0]
                        for lane in 1..<trackCount where scrollLaneRightEdge[lane] < minEdge {
                            minEdge = scrollLaneRightEdge[lane]
                            bestLane = lane
                        }
                        chosenLane = bestLane
                    }
                    stableLaneByID[comment.id] = chosenLane
                }
                scrollLaneRightEdge[chosenLane] = max(scrollLaneRightEdge[chosenLane], x + textW)
                scrollLaneEndTime[chosenLane] = max(scrollLaneEndTime[chosenLane], endTime)
                finalY = 14.0 + Double(chosenLane) * rowHeight

            case .top:
                x = (canvasWidth - textW) / 2.0
                if let cached = stableLaneByID[comment.id], cached < trackCount,
                   (topOccupiedMask & (UInt64(1) << cached)) == 0 {
                    chosenLane = cached
                } else if let free = DanmakuScheduler.firstFreeFixedLane(mask: topOccupiedMask, trackCount: trackCount) {
                    chosenLane = free
                    stableLaneByID[comment.id] = free
                } else {
                    // Drop overflow top comment cleanly instead of piling onto lane 0.
                    continue
                }
                topOccupiedMask |= (UInt64(1) << chosenLane)
                finalY = 14.0 + Double(chosenLane) * rowHeight

            case .bottom:
                x = (canvasWidth - textW) / 2.0
                if let cached = stableLaneByID[comment.id], cached < trackCount,
                   (bottomOccupiedMask & (UInt64(1) << cached)) == 0 {
                    chosenLane = cached
                } else if let free = DanmakuScheduler.firstFreeFixedLane(mask: bottomOccupiedMask, trackCount: trackCount) {
                    chosenLane = free
                    stableLaneByID[comment.id] = free
                } else {
                    continue
                }
                bottomOccupiedMask |= (UInt64(1) << chosenLane)
                finalY = max(14.0, canvasHeight - 64.0 - Double(chosenLane) * rowHeight)
            }

            activeIDsThisFrame.insert(comment.id)
            let center = CGPoint(x: x + textW / 2.0, y: finalY + textH / 2.0)
            guard center.x.isFinite, center.y.isFinite else { continue }

            let shadowText = context.resolve(
                Text(comment.text)
                    .font(.system(size: safeFontSize, weight: .semibold))
                    .foregroundStyle(.black.opacity(safeOpacity * 0.78))
            )
            context.draw(shadowText, at: CGPoint(x: center.x + 1.0, y: center.y + 1.0), anchor: .center)
            context.draw(foregroundText, at: center, anchor: .center)
        }

        // Prune expired comment IDs from stable lane cache to keep memory O(visible).
        if stableLaneByID.count > activeIDsThisFrame.count * 2 + 64 {
            stableLaneByID = stableLaneByID.filter { activeIDsThisFrame.contains($0.key) }
        }
    }

    private static func fingerprint(_ comments: [DanmakuComment]) -> Int {
        var hasher = Hasher()
        hasher.combine(comments.count)
        if let first = comments.first {
            hasher.combine(first.id)
            hasher.combine(first.timeSeconds)
        }
        if comments.count > 2 {
            let mid = comments[comments.count / 2]
            hasher.combine(mid.id)
        }
        if let last = comments.last {
            hasher.combine(last.id)
            hasher.combine(last.timeSeconds)
        }
        return hasher.finalize()
    }
}

/// High-frame-rate SwiftUI Canvas overlay for rendering scrolling, top, and bottom danmaku
/// with pre-bucketed O(1)+O(log B) window lookup, O(1) bitmask fixed-lane occupancy,
/// stable anti-overlap lane placement, and zero per-frame allocations at 120Hz.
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
        }
    }
}

/// Settings page matching the Danmaku configuration UI (toggle button, built-in danmaku, API 1/2/3,
/// precompiled regex/keyword/density filter rules, and display style).
@MainActor
public struct DanmakuSettingsView: View {
    @ObservedObject private var store: DanmakuSettingsStore
    @State private var keywordsDraft: String = ""
    @State private var regexDraft: String = ""
    @State private var hasLoadedDrafts = false

    public init(store: DanmakuSettingsStore? = nil) {
        self.store = store ?? .shared
    }

    public var body: some View {
        let safeOpacity = Self.clamped(store.settings.opacity, min: 0.1, max: 1.0, fallback: 0.85)
        let safeFontSize = Self.clamped(store.settings.fontSize, min: 10.0, max: 48.0, fallback: 18.0)
        let safeSpeed = Self.clamped(store.settings.speedMultiplier, min: 0.4, max: 4.0, fallback: 1.0)
        let safeArea = Self.clamped(store.settings.displayAreaRatio, min: 0.1, max: 1.0, fallback: 0.5)

        Form {
            Section("弹幕") {
                Toggle("显示弹幕按钮", isOn: $store.settings.showDanmakuButton)
                Toggle("使用内置弹幕", isOn: $store.settings.useBuiltInDanmaku)
            }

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

            Section("弹幕过滤") {
                Toggle("显示滚动弹幕", isOn: $store.settings.allowScrollComments)
                Toggle("显示顶部弹幕", isOn: $store.settings.allowTopComments)
                Toggle("显示底部弹幕", isOn: $store.settings.allowBottomComments)
                Toggle("合并重复刷屏弹幕", isOn: $store.settings.deduplicateRepeatedText)

                TextField("屏蔽关键词（逗号分隔）", text: $keywordsDraft)
                    .font(.footnote)
                    .autocorrectionDisabled()
                    .onChange(of: keywordsDraft) { _, newValue in
                        store.settings.blockedKeywords = Self.parseDelimitedList(newValue)
                    }

                TextField("屏蔽正则（逗号分隔，如 ^刷屏.*）", text: $regexDraft)
                    .font(.footnote)
                    .autocorrectionDisabled()
                    .onChange(of: regexDraft) { _, newValue in
                        store.settings.blockedRegexPatterns = Self.parseDelimitedList(newValue)
                    }

                Picker("同屏密度上限", selection: $store.settings.maxVisibleOnScreen) {
                    ForEach(Self.intOptions([30, 50, 80, 120, 200], including: store.settings.maxVisibleOnScreen), id: \.self) { cap in
                        Text("\(cap) 条").tag(cap)
                    }
                }
            }

            Section("显示样式") {
                #if os(iOS)
                VStack(alignment: .leading) {
                    HStack {
                        Text("不透明度")
                        Spacer()
                        Text("\(Int((safeOpacity * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.settings.opacity, in: 0.2...1.0, step: 0.05)
                }

                VStack(alignment: .leading) {
                    HStack {
                        Text("字体大小")
                        Spacer()
                        Text("\(Int(safeFontSize.rounded())) pt")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.settings.fontSize, in: 12...30, step: 1)
                }

                VStack(alignment: .leading) {
                    HStack {
                        Text("滚动速度")
                        Spacer()
                        Text(String(format: "%.1fx", safeSpeed))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.settings.speedMultiplier, in: 0.5...2.0, step: 0.1)
                }

                VStack(alignment: .leading) {
                    HStack {
                        Text("显示区域")
                        Spacer()
                        Text("\(Int((safeArea * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.settings.displayAreaRatio, in: 0.25...1.0, step: 0.25)
                }
                #else
                Picker("不透明度", selection: $store.settings.opacity) {
                    ForEach(Self.doubleOptions([0.4, 0.6, 0.85, 1.0], including: safeOpacity), id: \.self) { v in
                        Text("\(Int((v * 100).rounded()))%").tag(v)
                    }
                }
                Picker("字体大小", selection: $store.settings.fontSize) {
                    ForEach(Self.doubleOptions([14.0, 18.0, 22.0, 26.0], including: safeFontSize), id: \.self) { v in
                        Text("\(Int(v.rounded())) pt").tag(v)
                    }
                }
                Picker("滚动速度", selection: $store.settings.speedMultiplier) {
                    ForEach(Self.doubleOptions([0.7, 1.0, 1.3, 1.6], including: safeSpeed), id: \.self) { v in
                        Text(String(format: "%.1fx", v)).tag(v)
                    }
                }
                Picker("显示区域", selection: $store.settings.displayAreaRatio) {
                    ForEach(Self.doubleOptions([0.25, 0.5, 0.75, 1.0], including: safeArea), id: \.self) { v in
                        Text("\(Int((v * 100).rounded()))%").tag(v)
                    }
                }
                #endif
            }
        }
        .navigationTitle("弹幕")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            guard !hasLoadedDrafts else { return }
            hasLoadedDrafts = true
            keywordsDraft = store.settings.blockedKeywords.joined(separator: ", ")
            regexDraft = store.settings.blockedRegexPatterns.joined(separator: ", ")
        }
    }

    private static func parseDelimitedList(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func clamped(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.max(lo, Swift.min(hi, value))
    }

    private static func doubleOptions(_ base: [Double], including current: Double) -> [Double] {
        var result = base
        if !result.contains(where: { abs($0 - current) < 0.001 }) {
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
