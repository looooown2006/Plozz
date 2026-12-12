import Foundation
#if canImport(UIKit) && os(iOS)
import UIKit
#endif

// MARK: - N035: Adaptive Cadence Policy (24 -> 48 / 60 / 120 fps)

/// Target frame-rate cadence policy for Apple VideoToolbox AI frame interpolation.
public enum AIFrameInterpolationCadencePolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Automatically selects clean integer/pulldown cadence (24->48/60, 25->50, 30->60).
    case adaptive
    /// Cinema-preserving 2x doubling (24->48fps, 25->50fps, 30->60fps) for zero judder.
    case double2x
    /// Smooth 60fps display lock (generates exact sub-frame phases for 24->60 / 30->60).
    case smooth60
    /// ProMotion 120Hz cadence (up to 4x/5x sub-frames when thermal & latency headroom allows).
    case proMotion120

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .adaptive: return "智能自适应"
        case .double2x: return "2x 电影无抖动 (48/60fps)"
        case .smooth60: return "丝滑 60fps"
        case .proMotion120: return "ProMotion 120fps"
        }
    }

    public var maxTargetFPS: Double {
        switch self {
        case .adaptive: return 60.0
        case .double2x: return 60.0
        case .smooth60: return 60.0
        case .proMotion120: return 120.0
        }
    }
}

/// Deterministic cadence plan produced for one source frame interval.
public struct AIFrameInterpolationCadencePlan: Equatable, Sendable {
    public let sourceFPS: Double
    public let targetFPS: Double
    /// Sub-frame interpolation phases strictly in `(0.0, 1.0)` to synthesize between consecutive frames.
    public let phases: [Float]
    /// Per-frame synthesis budget in milliseconds derived from target frame rate.
    public let frameBudgetMs: Double

    public init(sourceFPS: Double, targetFPS: Double, phases: [Float], frameBudgetMs: Double) {
        self.sourceFPS = sourceFPS
        self.targetFPS = targetFPS
        self.phases = phases
        self.frameBudgetMs = frameBudgetMs
    }
}

/// Zero-allocation adaptive cadence scheduler converting 24/25/30fps streams to 48/50/60/120fps
/// with automatic thermal/display-refresh step-down.
public struct AIFrameInterpolationCadenceScheduler: Sendable {
    public let policy: AIFrameInterpolationCadencePolicy
    public let displayMaxRefreshHz: Double

    public init(
        policy: AIFrameInterpolationCadencePolicy = .adaptive,
        displayMaxRefreshHz: Double = 60.0
    ) {
        self.policy = policy
        let clampedHz = displayMaxRefreshHz.isFinite ? max(24.0, min(240.0, displayMaxRefreshHz)) : 60.0
        self.displayMaxRefreshHz = clampedHz
    }

    /// Computes exact sub-frame phases for one source interval `[frameIndex, frameIndex + 1]`.
    /// When `thermalHeadroom` is low (< 0.5), automatically steps 120fps down to 60fps or 48fps.
    public func plan(
        sourceFPS: Double,
        frameIndex: UInt64 = 0,
        thermalHeadroom: Double = 1.0
    ) -> AIFrameInterpolationCadencePlan {
        guard sourceFPS.isFinite, sourceFPS > 1.0 else {
            return AIFrameInterpolationCadencePlan(sourceFPS: 24.0, targetFPS: 24.0, phases: [], frameBudgetMs: 16.67)
        }
        let headroom = thermalHeadroom.isFinite ? max(0.0, min(1.0, thermalHeadroom)) : 1.0
        let targetFPS = resolvedTargetFPS(sourceFPS: sourceFPS, headroom: headroom)
        let ratio = targetFPS / sourceFPS

        if ratio <= 1.05 {
            return AIFrameInterpolationCadencePlan(
                sourceFPS: sourceFPS,
                targetFPS: sourceFPS,
                phases: [],
                frameBudgetMs: 1000.0 / max(1.0, sourceFPS)
            )
        }

        let phases: [Float]
        if abs(ratio - 2.0) < 0.12 {
            // Exact 2x (24->48, 25->50, 30->60)
            phases = [0.5]
        } else if abs(ratio - 2.5) < 0.15 {
            // Exact 24->60fps (5 output frames per 2 source intervals = 2.5x):
            // Even interval generates 2 sub-frames ([1/3, 2/3]), odd interval generates 1 sub-frame ([0.5]).
            // Including both original source frames yields 3 + 2 = 5 frames per 2/24s = exact 60.0fps!
            phases = (frameIndex & 1) == 0 ? [Float(1.0 / 3.0), Float(2.0 / 3.0)] : [0.5]
        } else if abs(ratio - 3.0) < 0.15 {
            phases = [Float(1.0 / 3.0), Float(2.0 / 3.0)]
        } else if abs(ratio - 4.0) < 0.2 {
            // 30->120fps or 24->96fps
            phases = [0.25, 0.5, 0.75]
        } else if ratio >= 4.5 {
            // 24->120fps exact 5x cadence
            phases = [0.2, 0.4, 0.6, 0.8]
        } else {
            let subCount = max(1, min(4, Int(ratio.rounded()) - 1))
            let denom = Float(subCount + 1)
            phases = (1...subCount).map { Float($0) / denom }
        }

        let budgetMs = min(16.67, 1000.0 / max(24.0, targetFPS))
        return AIFrameInterpolationCadencePlan(
            sourceFPS: sourceFPS,
            targetFPS: targetFPS,
            phases: phases,
            frameBudgetMs: budgetMs
        )
    }

    private func resolvedTargetFPS(sourceFPS: Double, headroom: Double) -> Double {
        let capHz = min(displayMaxRefreshHz, policy.maxTargetFPS)
        switch policy {
        case .double2x:
            return min(capHz, sourceFPS * 2.0)
        case .smooth60:
            if headroom < 0.35 {
                return min(capHz, sourceFPS * 2.0)
            }
            return min(capHz, 60.0)
        case .proMotion120:
            if headroom >= 0.75 && capHz >= 115.0 {
                return min(capHz, 120.0)
            }
            if headroom >= 0.4 {
                return min(capHz, 60.0)
            }
            return min(capHz, sourceFPS * 2.0)
        case .adaptive:
            if displayMaxRefreshHz >= 115.0 && headroom >= 0.85 && sourceFPS <= 25.0 {
                // Clean 2x (48fps/50fps) maps evenly onto 120Hz or 60Hz depending on headroom.
                return min(capHz, sourceFPS <= 24.5 ? 48.0 : 50.0)
            }
            if sourceFPS <= 24.5 {
                return min(capHz, headroom >= 0.55 ? 60.0 : 48.0)
            }
            return min(capHz, sourceFPS * 2.0)
        }
    }
}

// MARK: - N036: Motion-Blur & Scene-Cut Sensitivity Profiles

/// Tuning profile controlling static-frame skip threshold, scene-cut detection, and optical-flow sensitivity.
public enum AIFrameInterpolationSensitivityProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Balanced thresholds suitable for general film & TV drama.
    case balanced
    /// Conservative scene-cut threshold & subtle smoothing to preserve cinematic motion blur.
    case cinema
    /// Aggressive scene-cut guard & higher static tolerance for 2D animation (2s/3s cadence).
    case animation
    /// High motion tolerance for fast sports pans without false scene-cut triggers.
    case sports
    /// Strict static-frame skipping for slides, documentaries, and talking heads.
    case documentary

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .balanced: return "标准均衡"
        case .cinema: return "电影胶片感"
        case .animation: return "动漫防鬼影"
        case .sports: return "体育高速运动"
        case .documentary: return "纪录片省电"
        }
    }

    /// Mean absolute luma difference (0...255 scale) below which frames are considered static.
    public var staticFrameLumaThreshold: Double {
        switch self {
        case .balanced: return 0.8
        case .cinema: return 0.65
        case .animation: return 1.4
        case .sports: return 0.45
        case .documentary: return 1.8
        }
    }

    /// Mean absolute luma difference (0...255 scale) above which a hard scene cut is triggered.
    public var sceneCutLumaThreshold: Double {
        switch self {
        case .balanced: return 52.0
        case .cinema: return 46.0
        case .animation: return 36.0
        case .sports: return 74.0
        case .documentary: return 48.0
        }
    }

    /// Maximum allowed regional block-SAD peak ratio before treating a frame as a partial wipe/cut.
    public var maxRegionalSpikeLuma: Double {
        switch self {
        case .balanced: return 118.0
        case .cinema: return 108.0
        case .animation: return 88.0
        case .sports: return 145.0
        case .documentary: return 110.0
        }
    }
}

// MARK: - N037: Per-Video Interpolation Override Store

/// Per-video persisted override for AI frame interpolation enablement, cadence, and sensitivity.
public struct AIFrameInterpolationVideoOverride: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var isEnabled: Bool
    public var cadencePolicy: AIFrameInterpolationCadencePolicy
    public var sensitivityProfile: AIFrameInterpolationSensitivityProfile
    public var updatedAt: Date

    public init(
        videoID: String,
        isEnabled: Bool = true,
        cadencePolicy: AIFrameInterpolationCadencePolicy = .adaptive,
        sensitivityProfile: AIFrameInterpolationSensitivityProfile = .balanced,
        updatedAt: Date = Date()
    ) {
        self.id = videoID
        self.isEnabled = isEnabled
        self.cadencePolicy = cadencePolicy
        self.sensitivityProfile = sensitivityProfile
        self.updatedAt = updatedAt
    }
}

/// Thread-safe persisted store remembering per-video frame interpolation overrides (bounded LRU).
public final class AIFrameInterpolationVideoOverrideStore: @unchecked Sendable {
    public static let shared = AIFrameInterpolationVideoOverrideStore()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let storageKey = "plozz.appleai.frame_interpolation.video_overrides.v1"
    private let maxEntries: Int
    private var overrides: [String: AIFrameInterpolationVideoOverride] = [:]

    public init(defaults: UserDefaults = .standard, maxEntries: Int = 256) {
        self.defaults = defaults
        self.maxEntries = max(16, maxEntries)
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([AIFrameInterpolationVideoOverride].self, from: data) {
            for item in decoded {
                overrides[item.id] = item
            }
        }
    }

    public func override(for videoID: String) -> AIFrameInterpolationVideoOverride? {
        let key = videoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return lock.withLock { overrides[key] }
    }

    public func setOverride(_ override: AIFrameInterpolationVideoOverride) {
        let key = override.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        lock.withLock {
            var stamped = override
            stamped.updatedAt = Date()
            overrides[key] = stamped
            pruneIfNeededLocked()
            persistLocked()
        }
    }

    public func removeOverride(for videoID: String) {
        lock.withLock {
            if overrides.removeValue(forKey: videoID) != nil {
                persistLocked()
            }
        }
    }

    public func allOverrides() -> [AIFrameInterpolationVideoOverride] {
        lock.withLock {
            overrides.values.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    public func clear() {
        lock.withLock {
            overrides.removeAll()
            persistLocked()
        }
    }

    private func pruneIfNeededLocked() {
        guard overrides.count > maxEntries else { return }
        let sortedKeys = overrides.values
            .sorted { $0.updatedAt < $1.updatedAt }
            .prefix(overrides.count - maxEntries)
            .map(\.id)
        for key in sortedKeys {
            overrides.removeValue(forKey: key)
        }
    }

    private func persistLocked() {
        let snapshot = Array(overrides.values)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - N038: Thermal Headroom Predictor

/// Predictive thermal and latency headroom assessment used to proactively downshift cadence before
/// the OS escalates to `.serious` thermal throttling.
public struct FrameInterpolationThermalForecast: Equatable, Sendable {
    /// Normalized remaining headroom in `0.0...1.0` (`1.0` = cool/fast, `0.0` = saturated).
    public let headroomScore: Double
    /// Estimated synthesis latency slope in ms/frame (positive means heating up / slowing down).
    public let latencySlopeMsPerFrame: Double
    /// Recommended cadence stride (`1` = full rate, `2` = half rate, `3` = one-third, `0` = pause).
    public let recommendedStride: Int
    /// True when predictive trend warns of imminent thermal throttling within ~30 frames.
    public let isPreThrottling: Bool

    public init(
        headroomScore: Double,
        latencySlopeMsPerFrame: Double,
        recommendedStride: Int,
        isPreThrottling: Bool
    ) {
        self.headroomScore = max(0.0, min(1.0, headroomScore.isFinite ? headroomScore : 0.0))
        self.latencySlopeMsPerFrame = latencySlopeMsPerFrame.isFinite ? latencySlopeMsPerFrame : 0.0
        self.recommendedStride = max(0, recommendedStride)
        self.isPreThrottling = isPreThrottling
    }
}

/// Sliding-window linear-trend predictor for GPU/ANE frame-synthesis latency and OS thermal state.
public final class FrameInterpolationThermalPredictor: @unchecked Sendable {
    private let lock = NSLock()
    private let windowSize: Int
    private let budgetMs: Double
    private var samples: [Double]
    private var writeIndex: Int = 0
    private var sampleCount: Int = 0

    public init(windowSize: Int = 24, budgetMs: Double = 14.0) {
        let safeWindow = max(6, min(120, windowSize))
        self.windowSize = safeWindow
        self.budgetMs = max(4.0, budgetMs.isFinite ? budgetMs : 14.0)
        self.samples = [Double](repeating: 0.0, count: safeWindow)
    }

    public func record(latencyMs: Double) {
        guard latencyMs.isFinite, latencyMs >= 0 else { return }
        lock.withLock {
            samples[writeIndex] = latencyMs
            writeIndex = (writeIndex + 1) % windowSize
            if sampleCount < windowSize {
                sampleCount += 1
            }
        }
    }

    public func reset() {
        lock.withLock {
            for i in samples.indices {
                samples[i] = 0.0
            }
            writeIndex = 0
            sampleCount = 0
        }
    }

    public func forecast(
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> FrameInterpolationThermalForecast {
        if thermalState == .serious || thermalState == .critical {
            return FrameInterpolationThermalForecast(
                headroomScore: 0.0,
                latencySlopeMsPerFrame: 0.0,
                recommendedStride: 0,
                isPreThrottling: true
            )
        }

        return lock.withLock {
            let thermalPenalty: Double = (thermalState == .fair) ? 0.25 : 0.0
            guard sampleCount >= 4 else {
                let score = max(0.0, 1.0 - thermalPenalty)
                return FrameInterpolationThermalForecast(
                    headroomScore: score,
                    latencySlopeMsPerFrame: 0.0,
                    recommendedStride: thermalState == .fair ? 2 : 1,
                    isPreThrottling: thermalState == .fair
                )
            }

            // Compute chronological mean & ordinary least-squares slope over ring buffer.
            let n = Double(sampleCount)
            let start = (writeIndex - sampleCount + windowSize) % windowSize
            var sumX = 0.0
            var sumY = 0.0
            var sumXY = 0.0
            var sumXX = 0.0
            for i in 0..<sampleCount {
                let x = Double(i)
                let y = samples[(start + i) % windowSize]
                sumX += x
                sumY += y
                sumXY += x * y
                sumXX += x * x
            }
            let meanY = sumY / n
            let denom = n * sumXX - sumX * sumX
            let slope = denom > 1e-9 ? (n * sumXY - sumX * sumY) / denom : 0.0

            // Project latency 15 frames ahead to anticipate thermal ramp-up.
            let projectedMs = max(0.0, meanY + max(0.0, slope) * 15.0)
            let latencyRatio = projectedMs / budgetMs
            let rawHeadroom = max(0.0, min(1.0, 1.25 - latencyRatio * 0.85 - thermalPenalty))

            let stride: Int
            let preThrottle: Bool
            if rawHeadroom < 0.22 {
                stride = 3
                preThrottle = true
            } else if rawHeadroom < 0.50 || thermalState == .fair {
                stride = 2
                preThrottle = true
            } else {
                stride = 1
                preThrottle = false
            }

            return FrameInterpolationThermalForecast(
                headroomScore: rawHeadroom,
                latencySlopeMsPerFrame: slope,
                recommendedStride: stride,
                isPreThrottling: preThrottle
            )
        }
    }
}

// MARK: - N039: Battery-Saver Auto-Cutoff Policy

/// Configurable battery-level auto-cutoff policy for AI frame interpolation (iOS + tvOS safe).
public struct AIFrameInterpolationBatteryPolicy: Codable, Equatable, Sendable {
    public var cutoffBatteryPercent: Int
    public var allowWhenCharging: Bool
    public var pauseInLowPowerMode: Bool

    public init(
        cutoffBatteryPercent: Int = 20,
        allowWhenCharging: Bool = true,
        pauseInLowPowerMode: Bool = true
    ) {
        self.cutoffBatteryPercent = max(5, min(50, cutoffBatteryPercent))
        self.allowWhenCharging = allowWhenCharging
        self.pauseInLowPowerMode = pauseInLowPowerMode
    }

    /// Evaluates whether interpolation should pause based on explicit power telemetry.
    /// `batteryLevel` is in `0.0...1.0`, or `nil` / `< 0` when unavailable (e.g. tvOS / simulator).
    public func shouldCutoff(
        batteryLevel: Float?,
        isCharging: Bool,
        isLowPowerMode: Bool
    ) -> Bool {
        if pauseInLowPowerMode && isLowPowerMode {
            return true
        }
        if allowWhenCharging && isCharging {
            return false
        }
        guard let level = batteryLevel, level.isFinite, level >= 0.0 else {
            return false
        }
        let threshold = Float(cutoffBatteryPercent) / 100.0
        return level <= threshold
    }

    /// Captures live device power state on iOS (`@MainActor` safe) and evaluates cutoff.
    @MainActor
    public func shouldCutoffOnCurrentDevice() -> Bool {
        #if canImport(UIKit) && os(iOS)
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled {
            device.isBatteryMonitoringEnabled = true
        }
        let level: Float? = device.batteryLevel >= 0 ? device.batteryLevel : nil
        let state = device.batteryState
        let charging = (state == .charging || state == .full)
        return shouldCutoff(batteryLevel: level, isCharging: charging, isLowPowerMode: lowPower)
        #else
        return false
        #endif
    }
}

// MARK: - N040: Frame-Pacing Telemetry Histogram

/// Immutable percentile & distribution snapshot of frame-synthesis durations.
public struct AIFrameInterpolationPacingSnapshot: Equatable, Sendable {
    public let totalSamples: Int
    public let overBudgetSamples: Int
    public let budgetMs: Double
    public let p50Ms: Double
    public let p95Ms: Double
    public let p99Ms: Double
    public let maxMs: Double
    /// Counts across fixed millisecond edges `[2, 4, 6, 8, 10, 12, 16, 20, 28, +inf]`.
    public let bucketCounts: [Int]

    public var onTimeRatio: Double {
        guard totalSamples > 0 else { return 1.0 }
        return Double(totalSamples - overBudgetSamples) / Double(totalSamples)
    }

    public init(
        totalSamples: Int,
        overBudgetSamples: Int,
        budgetMs: Double,
        p50Ms: Double,
        p95Ms: Double,
        p99Ms: Double,
        maxMs: Double,
        bucketCounts: [Int]
    ) {
        self.totalSamples = totalSamples
        self.overBudgetSamples = overBudgetSamples
        self.budgetMs = budgetMs
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.p99Ms = p99Ms
        self.maxMs = maxMs
        self.bucketCounts = bucketCounts
    }
}

/// Zero-allocation O(1) fixed-bucket telemetry histogram tracking synthesis latency & frame pacing.
public final class AIFrameInterpolationPacingHistogram: @unchecked Sendable {
    /// Upper bounds in milliseconds for the 10 histogram buckets (last bucket is `+inf`).
    public static let bucketUpperBoundsMs: [Double] = [2, 4, 6, 8, 10, 12, 16, 20, 28, 100]

    private let lock = NSLock()
    private let budgetMs: Double
    private var buckets: [Int] = [Int](repeating: 0, count: 10)
    private var total: Int = 0
    private var overBudget: Int = 0
    private var maxObservedMs: Double = 0.0

    public init(budgetMs: Double = 16.67) {
        self.budgetMs = max(2.0, budgetMs.isFinite ? budgetMs : 16.67)
    }

    public func record(durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let idx = Self.bucketIndex(for: durationMs)
        lock.withLock {
            buckets[idx] += 1
            total += 1
            if durationMs > budgetMs {
                overBudget += 1
            }
            if durationMs > maxObservedMs {
                maxObservedMs = durationMs
            }
        }
    }

    public func reset() {
        lock.withLock {
            for i in buckets.indices {
                buckets[i] = 0
            }
            total = 0
            overBudget = 0
            maxObservedMs = 0.0
        }
    }

    public func snapshot() -> AIFrameInterpolationPacingSnapshot {
        lock.withLock {
            let p50 = Self.estimatePercentile(0.50, buckets: buckets, total: total, maxObserved: maxObservedMs)
            let p95 = Self.estimatePercentile(0.95, buckets: buckets, total: total, maxObserved: maxObservedMs)
            let p99 = Self.estimatePercentile(0.99, buckets: buckets, total: total, maxObserved: maxObservedMs)
            return AIFrameInterpolationPacingSnapshot(
                totalSamples: total,
                overBudgetSamples: overBudget,
                budgetMs: budgetMs,
                p50Ms: p50,
                p95Ms: p95,
                p99Ms: p99,
                maxMs: maxObservedMs,
                bucketCounts: buckets
            )
        }
    }

    private static func bucketIndex(for ms: Double) -> Int {
        for i in 0..<(bucketUpperBoundsMs.count - 1) {
            if ms <= bucketUpperBoundsMs[i] {
                return i
            }
        }
        return bucketUpperBoundsMs.count - 1
    }

    private static func estimatePercentile(
        _ q: Double,
        buckets: [Int],
        total: Int,
        maxObserved: Double
    ) -> Double {
        guard total > 0 else { return 0.0 }
        let targetRank = max(1, Int(ceil(Double(total) * q)))
        var cumulative = 0
        for i in buckets.indices {
            cumulative += buckets[i]
            if cumulative >= targetRank {
                let upper = i == buckets.count - 1 ? max(bucketUpperBoundsMs[i - 1], maxObserved) : bucketUpperBoundsMs[i]
                let lower = i == 0 ? 0.0 : bucketUpperBoundsMs[i - 1]
                let prevCum = cumulative - buckets[i]
                let frac = buckets[i] > 0 ? Double(targetRank - prevCum) / Double(buckets[i]) : 1.0
                return lower + (upper - lower) * max(0.0, min(1.0, frac))
            }
        }
        return maxObserved
    }
}
