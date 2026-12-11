import Foundation
import SwiftUI

/// One time-bucket of danmaku density used to draw the player "高能进度条" energy curve.
public struct DanmakuHeatmapBucket: Equatable, Identifiable, Sendable {
    public let id: Int
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let count: Int
    /// Normalized density in `[0.0, 1.0]`.
    public let normalizedEnergy: Double

    public init(id: Int, startTime: TimeInterval, endTime: TimeInterval, count: Int, normalizedEnergy: Double) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.count = count
        self.normalizedEnergy = normalizedEnergy
    }

    public var midpointTime: TimeInterval {
        (startTime + endTime) * 0.5
    }
}

/// Detected high-energy peak moment along the video timeline.
public struct DanmakuPeakMarker: Equatable, Identifiable, Sendable {
    public let id: Int
    public let timeSeconds: TimeInterval
    public let energy: Double
    public let commentCount: Int
    public let sampleText: String?

    public init(id: Int, timeSeconds: TimeInterval, energy: Double, commentCount: Int, sampleText: String?) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.energy = energy
        self.commentCount = commentCount
        self.sampleText = sampleText
    }
}

/// Complete O(N) precomputed heatmap energy curve and peak markers for a video.
public struct DanmakuHeatmapData: Equatable, Sendable {
    public let duration: TimeInterval
    public let bucketDuration: TimeInterval
    public let buckets: [DanmakuHeatmapBucket]
    public let peaks: [DanmakuPeakMarker]
    public let maxBucketCount: Int
    public let totalComments: Int

    public init(
        duration: TimeInterval,
        bucketDuration: TimeInterval,
        buckets: [DanmakuHeatmapBucket],
        peaks: [DanmakuPeakMarker],
        maxBucketCount: Int,
        totalComments: Int
    ) {
        self.duration = duration
        self.bucketDuration = bucketDuration
        self.buckets = buckets
        self.peaks = peaks
        self.maxBucketCount = maxBucketCount
        self.totalComments = totalComments
    }

    public static let empty = DanmakuHeatmapData(
        duration: 0,
        bucketDuration: 0,
        buckets: [],
        peaks: [],
        maxBucketCount: 0,
        totalComments: 0
    )

    /// O(1) lookup for the normalized danmaku energy at a playback timestamp.
    public func energy(at timeSeconds: TimeInterval) -> Double {
        guard !buckets.isEmpty, duration > 0, bucketDuration > 0, timeSeconds.isFinite else { return 0.0 }
        let clamped = max(0.0, min(duration, timeSeconds))
        let idx = min(buckets.count - 1, max(0, Int((clamped / bucketDuration).rounded(.towardZero))))
        return buckets[idx].normalizedEnergy
    }
}

/// O(N + B) single-pass danmaku energy curve & peak-moment generator.
public enum DanmakuHeatmapGenerator: Sendable {
    /// Generates a smoothed danmaku energy curve and top-K peak markers in O(N + bucketCount) time.
    public static func generate(
        from comments: [DanmakuComment],
        duration: TimeInterval? = nil,
        bucketCount: Int = 100,
        smoothingRadius: Int = 1,
        maxPeaks: Int = 5,
        minPeakEnergy: Double = 0.65
    ) -> DanmakuHeatmapData {
        let clampedBucketCount = max(4, min(600, bucketCount))
        guard !comments.isEmpty else { return .empty }

        // Determine timeline duration in O(N) if not explicitly provided.
        var inferredMaxTime: TimeInterval = 0
        var validCount = 0
        for c in comments {
            guard c.timeSeconds.isFinite, c.timeSeconds >= 0 else { continue }
            validCount += 1
            if c.timeSeconds > inferredMaxTime {
                inferredMaxTime = c.timeSeconds
            }
        }
        guard validCount > 0 else { return .empty }

        let resolvedDuration: TimeInterval
        if let duration, duration.isFinite, duration > 0 {
            resolvedDuration = duration
        } else {
            resolvedDuration = max(1.0, inferredMaxTime + 1.0)
        }

        let bucketDuration = resolvedDuration / Double(clampedBucketCount)
        guard bucketDuration.isFinite, bucketDuration > 0 else { return .empty }

        var rawCounts = ContiguousArray<Int>(repeating: 0, count: clampedBucketCount)
        var sampleTexts = ContiguousArray<String?>(repeating: nil, count: clampedBucketCount)

        for c in comments {
            guard c.timeSeconds.isFinite, c.timeSeconds >= 0 else { continue }
            let idx = min(clampedBucketCount - 1, max(0, Int((c.timeSeconds / bucketDuration).rounded(.towardZero))))
            rawCounts[idx] += 1
            if sampleTexts[idx] == nil && !c.text.isEmpty {
                sampleTexts[idx] = c.text
            }
        }

        // Smooth with a lightweight triangular kernel (O(B * radius)).
        let radius = max(0, min(4, smoothingRadius))
        var smoothed = ContiguousArray<Double>(repeating: 0.0, count: clampedBucketCount)
        var maxEnergy: Double = 0.0
        var maxRawCount = 0

        for i in 0..<clampedBucketCount {
            if rawCounts[i] > maxRawCount {
                maxRawCount = rawCounts[i]
            }
            if radius == 0 {
                let val = Double(rawCounts[i])
                smoothed[i] = val
                if val > maxEnergy { maxEnergy = val }
            } else {
                var weightedSum = 0.0
                var weightTotal = 0.0
                let lo = max(0, i - radius)
                let hi = min(clampedBucketCount - 1, i + radius)
                for j in lo...hi {
                    let w = Double(radius + 1 - abs(i - j))
                    weightedSum += Double(rawCounts[j]) * w
                    weightTotal += w
                }
                let val = weightTotal > 0 ? (weightedSum / weightTotal) : 0.0
                smoothed[i] = val
                if val > maxEnergy { maxEnergy = val }
            }
        }

        var buckets: [DanmakuHeatmapBucket] = []
        buckets.reserveCapacity(clampedBucketCount)
        let invMax = maxEnergy > 0 ? (1.0 / maxEnergy) : 0.0
        for i in 0..<clampedBucketCount {
            let start = Double(i) * bucketDuration
            let end = min(resolvedDuration, start + bucketDuration)
            buckets.append(DanmakuHeatmapBucket(
                id: i,
                startTime: start,
                endTime: end,
                count: rawCounts[i],
                normalizedEnergy: min(1.0, max(0.0, smoothed[i] * invMax))
            ))
        }

        // Detect separated local maxima as peak "高能" markers.
        let peakThreshold = min(1.0, max(0.05, minPeakEnergy))
        let minBucketSpacing = max(2, clampedBucketCount / max(4, maxPeaks * 2))
        var candidates: [Int] = []
        for i in 0..<clampedBucketCount {
            let e = buckets[i].normalizedEnergy
            guard e >= peakThreshold else { continue }
            let left = i > 0 ? buckets[i - 1].normalizedEnergy : 0.0
            let right = i + 1 < clampedBucketCount ? buckets[i + 1].normalizedEnergy : 0.0
            if e >= left && e >= right {
                candidates.append(i)
            }
        }
        candidates.sort { buckets[$0].normalizedEnergy > buckets[$1].normalizedEnergy }

        var selectedIndices: [Int] = []
        for idx in candidates {
            if selectedIndices.count >= max(0, maxPeaks) { break }
            if selectedIndices.allSatisfy({ abs($0 - idx) >= minBucketSpacing }) {
                selectedIndices.append(idx)
            }
        }
        selectedIndices.sort()

        let peaks = selectedIndices.enumerated().map { rank, idx in
            DanmakuPeakMarker(
                id: rank,
                timeSeconds: buckets[idx].midpointTime,
                energy: buckets[idx].normalizedEnergy,
                commentCount: buckets[idx].count,
                sampleText: sampleTexts[idx]
            )
        }

        return DanmakuHeatmapData(
            duration: resolvedDuration,
            bucketDuration: bucketDuration,
            buckets: buckets,
            peaks: peaks,
            maxBucketCount: maxRawCount,
            totalComments: validCount
        )
    }
}

/// Compact SwiftUI "高能进度条" mini heatmap bar showing danmaku density, playback progress, and peak markers.
public struct DanmakuHeatmapBarView: View {
    public let heatmap: DanmakuHeatmapData
    public let currentTime: TimeInterval
    public let accentColor: Color
    public let onSeek: ((TimeInterval) -> Void)?

    public init(
        heatmap: DanmakuHeatmapData,
        currentTime: TimeInterval,
        accentColor: Color = .orange,
        onSeek: ((TimeInterval) -> Void)? = nil
    ) {
        self.heatmap = heatmap
        self.currentTime = currentTime
        self.accentColor = accentColor
        self.onSeek = onSeek
    }

    public var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let progressRatio: Double = {
                guard heatmap.duration > 0, currentTime.isFinite else { return 0 }
                return min(1.0, max(0.0, currentTime / heatmap.duration))
            }()

            ZStack(alignment: .leading) {
                Canvas { context, size in
                    guard size.width > 1, size.height > 1, !heatmap.buckets.isEmpty else { return }
                    let curvePath = Self.makeCurvePath(buckets: heatmap.buckets, size: size)

                    // Unplayed translucent curve
                    context.fill(curvePath, with: .color(.white.opacity(0.24)))

                    // Played highlighted curve clipped at current playhead
                    let playedWidth = size.width * CGFloat(progressRatio)
                    if playedWidth > 0 {
                        context.drawLayer { layer in
                            layer.clip(to: Path(CGRect(x: 0, y: 0, width: playedWidth, height: size.height)))
                            layer.fill(
                                curvePath,
                                with: .linearGradient(
                                    Gradient(colors: [accentColor.opacity(0.45), accentColor.opacity(0.9)]),
                                    startPoint: CGPoint(x: 0, y: size.height),
                                    endPoint: CGPoint(x: 0, y: 0)
                                )
                            )
                        }
                    }

                    // Peak markers
                    if heatmap.duration > 0 {
                        for peak in heatmap.peaks {
                            let ratio = min(1.0, max(0.0, peak.timeSeconds / heatmap.duration))
                            let x = CGFloat(ratio) * size.width
                            let y = max(CGFloat(3.0), size.height * CGFloat(1.0 - peak.energy * 0.85))
                            let dot = Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5.0, height: 5.0))
                            context.fill(dot, with: .color(.yellow))
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            #if !os(tvOS)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        guard let onSeek, width > 0, heatmap.duration > 0 else { return }
                        let ratio = min(1.0, max(0.0, Double(value.location.x / width)))
                        onSeek(ratio * heatmap.duration)
                    }
            )
            #endif
        }
        .frame(height: 28)
    }

    private static func makeCurvePath(buckets: [DanmakuHeatmapBucket], size: CGSize) -> Path {
        var path = Path()
        let count = buckets.count
        guard count > 0 else { return path }

        let stepX: CGFloat = count > 1 ? (size.width / CGFloat(count - 1)) : size.width
        path.move(to: CGPoint(x: 0, y: size.height))

        var previous = CGPoint(
            x: 0,
            y: size.height * CGFloat(1.0 - buckets[0].normalizedEnergy * 0.85)
        )
        path.addLine(to: previous)

        for i in 1..<count {
            let current = CGPoint(
                x: CGFloat(i) * stepX,
                y: size.height * CGFloat(1.0 - buckets[i].normalizedEnergy * 0.85)
            )
            let midX = (previous.x + current.x) * 0.5
            path.addCurve(
                to: current,
                control1: CGPoint(x: midX, y: previous.y),
                control2: CGPoint(x: midX, y: current.y)
            )
            previous = current
        }

        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        return path
    }
}
