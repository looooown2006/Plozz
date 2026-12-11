import Foundation
import AVFoundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Dynamic range processing profile for `AudioVolumeBoostProcessor` and `AudioVolumeBoostSession`.
public enum AudioBoostDynamicsMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Transparent linear volume boost with C1-continuous soft-knee ceiling protection.
    case standard
    /// Late-night dynamic range compression: tames loud peaks/explosions while lifting quiet dialogue.
    case nightMode
    /// Moderate upward compression tuned to keep speech intelligible over background scores.
    case dialogueClarity

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: return "标准增强"
        case .nightMode: return "夜间模式"
        case .dialogueClarity: return "人声清晰"
        }
    }

    /// Compressor threshold in linear amplitude.
    public var compressionThreshold: Float {
        switch self {
        case .standard: return 0.85
        case .nightMode: return 0.16
        case .dialogueClarity: return 0.24
        }
    }

    /// Compressor slope ratio (e.g. 4.0 means 4:1 compression above threshold).
    public var compressionRatio: Float {
        switch self {
        case .standard: return 1.0
        case .nightMode: return 4.5
        case .dialogueClarity: return 2.6
        }
    }

    /// Automatic makeup gain multiplier applied in dynamics modes.
    public var makeupGain: Float {
        switch self {
        case .standard: return 1.0
        case .nightMode: return 1.35
        case .dialogueClarity: return 1.2
        }
    }
}

/// Software audio volume boost processor (100% / 150% / 200% / 300%) with Accelerate/vDSP SIMD
/// fast paths, NaN/Inf sanitization, optional night-mode/dialogue compression, and C1-continuous
/// soft-clipping headroom protection.
public struct AudioVolumeBoostProcessor: Sendable {
    public let gainPercent: Int
    public let mode: AudioBoostDynamicsMode

    /// Soft-knee onset threshold (C1-continuous into `tanhf` ceiling up to 1.0).
    public static let softKneeThreshold: Float = 0.85

    public init(gainPercent: Int, mode: AudioBoostDynamicsMode = .standard) {
        self.gainPercent = max(100, min(300, gainPercent))
        self.mode = mode
    }

    /// Linear amplitude multiplier (1.0x to 3.0x).
    public var linearGain: Float {
        Float(gainPercent) / 100.0
    }

    /// Gain in decibels for `AVAudioUnitEQ.globalGain` (0 dB at 100%, +9.54 dB at 300%).
    public var gainDecibels: Float {
        guard gainPercent > 100 else { return 0.0 }
        return 20.0 * log10(linearGain)
    }

    /// Applies SIMD-accelerated volume boost, optional dynamics compression, and C1-continuous
    /// soft-knee limiting in-place to a float PCM buffer. Non-finite samples (NaN/Inf) are sanitized.
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }

        // 1. Sanitize non-finite samples first so NaN/Inf can never poison vDSP or envelope math.
        var hadNonFinite = false
        for i in 0..<count {
            let s = samples[i]
            if !s.isFinite {
                hadNonFinite = true
                samples[i] = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
            }
        }

        let effectiveGain: Float
        if mode == .standard {
            guard gainPercent > 100 else { return }
            effectiveGain = linearGain
        } else {
            effectiveGain = computeStaticBlockGain(samples: samples, count: count)
        }

        // 2. Vectorized SIMD gain scaling via Accelerate/vDSP.
        #if canImport(Accelerate)
        var gain = effectiveGain
        vDSP_vsmul(samples, 1, &gain, samples, 1, vDSP_Length(count))

        // Early fast-path: if block peak magnitude stays inside the linear headroom (<= 0.85),
        // zero transcendental tanhf calls are needed!
        var peak: Float = 0.0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        if !hadNonFinite && peak.isFinite && peak <= Self.softKneeThreshold {
            return
        }
        #else
        for i in 0..<count {
            samples[i] *= effectiveGain
        }
        #endif

        // 3. C1-continuous soft-knee limiter above 0.85:
        //    f(x) = sign(x) * (k + (1 - k) * tanh((|x| - k) / (1 - k)))
        //    Matches f(k) = k and f'(k) = 1.0 with zero step discontinuity or audio clicks.
        Self.applyC1SoftLimiterInPlace(samples: samples, count: count, knee: Self.softKneeThreshold)
    }

    /// Processes all float channels of an `AVAudioPCMBuffer` in-place.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }
        for ch in 0..<channelCount {
            processInPlace(samples: channelData[ch], count: frameCount)
        }
    }

    private func computeStaticBlockGain(samples: UnsafeMutablePointer<Float>, count: Int) -> Float {
        var rms: Float = 0.0
        #if canImport(Accelerate)
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        #else
        var sumSq: Float = 0.0
        for i in 0..<count {
            let s = samples[i]
            sumSq += s * s
        }
        rms = sqrtf(sumSq / Float(count))
        #endif

        let baseGain = linearGain * mode.makeupGain
        let level = rms * baseGain
        let threshold = mode.compressionThreshold
        guard level.isFinite, level > threshold, mode.compressionRatio > 1.0 else {
            return baseGain
        }
        let targetLevel = threshold * powf(level / threshold, 1.0 / mode.compressionRatio)
        return baseGain * (targetLevel / level)
    }

    internal static func applyC1SoftLimiterInPlace(
        samples: UnsafeMutablePointer<Float>,
        count: Int,
        knee: Float = softKneeThreshold
    ) {
        let headroom = max(0.01, 1.0 - knee)
        let invHeadroom = 1.0 / headroom
        for i in 0..<count {
            let x = samples[i]
            if !x.isFinite {
                samples[i] = x.isNaN ? 0.0 : (x.sign == .minus ? -1.0 : 1.0)
            } else {
                let mag = abs(x)
                if mag > knee {
                    let shaped = knee + headroom * tanhf((mag - knee) * invHeadroom)
                    samples[i] = x < 0 ? -shaped : shaped
                }
            }
        }
    }
}

/// Stateful streaming volume-boost + night-mode/dialogue compressor session with smooth per-buffer
/// gain ramping (via Accelerate `vDSP_vrampmul`) to guarantee click-free transitions during live playback.
public final class AudioVolumeBoostSession: @unchecked Sendable {
    private let lock = NSLock()
    private var targetGainPercent: Int
    private var mode: AudioBoostDynamicsMode
    private var sampleRate: Double
    private var currentGain: Float
    private var envelopeRMS: Float = 0.0

    public init(
        gainPercent: Int = 100,
        mode: AudioBoostDynamicsMode = .standard,
        sampleRate: Double = 48_000.0
    ) {
        let clamped = max(100, min(300, gainPercent))
        self.targetGainPercent = clamped
        self.mode = mode
        self.sampleRate = (sampleRate.isFinite && sampleRate >= 8_000.0) ? sampleRate : 48_000.0
        self.currentGain = Float(clamped) / 100.0
    }

    /// Updates target boost percentage and dynamics mode; gain transitions smoothly over subsequent buffers.
    public func update(gainPercent: Int, mode: AudioBoostDynamicsMode) {
        lock.withLock {
            self.targetGainPercent = max(100, min(300, gainPercent))
            self.mode = mode
        }
    }

    /// Resets envelope and gain ramp state (call on seek or track switch).
    public func reset() {
        lock.withLock {
            self.currentGain = Float(targetGainPercent) / 100.0
            self.envelopeRMS = 0.0
        }
    }

    /// Returns the most recently applied smoothed linear gain (useful for telemetry/tests).
    public var activeLinearGain: Float {
        lock.withLock { currentGain }
    }

    /// Processes a mono float PCM buffer in-place with smooth click-free gain ramping and soft limiting.
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }

        // Sanitize non-finite inputs outside or inside lock cleanly.
        for i in 0..<count {
            let s = samples[i]
            if !s.isFinite {
                samples[i] = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
            }
        }

        // Measure block RMS using SIMD vDSP.
        var blockRMS: Float = 0.0
        #if canImport(Accelerate)
        vDSP_rmsqv(samples, 1, &blockRMS, vDSP_Length(count))
        #else
        var sumSq: Float = 0.0
        for i in 0..<count {
            let s = samples[i]
            sumSq += s * s
        }
        blockRMS = sqrtf(sumSq / Float(count))
        #endif
        if !blockRMS.isFinite { blockRMS = 0.0 }

        let (startGain, endGain): (Float, Float) = lock.withLock {
            let blockSeconds = Double(count) / max(8_000.0, sampleRate)
            // Fast attack (12ms) to catch sudden explosions, gentle release (180ms) to avoid pumping.
            let tau = blockRMS > envelopeRMS ? 0.012 : 0.180
            let coeff = Float(1.0 - exp(-blockSeconds / tau))
            envelopeRMS += coeff * (blockRMS - envelopeRMS)

            let baseGain = (Float(targetGainPercent) / 100.0) * mode.makeupGain
            var desiredGain = baseGain
            if mode != .standard && mode.compressionRatio > 1.0 {
                let boostedRMS = envelopeRMS * baseGain
                let threshold = mode.compressionThreshold
                if boostedRMS > threshold {
                    let compressed = threshold * powf(boostedRMS / threshold, 1.0 / mode.compressionRatio)
                    desiredGain = baseGain * (compressed / boostedRMS)
                }
            }
            desiredGain = max(0.25, min(3.5, desiredGain.isFinite ? desiredGain : 1.0))

            // Smooth gain slew across this buffer (max ~15ms ramp rate) to eliminate clicks/pops.
            let rampAlpha = Float(min(1.0, blockSeconds / 0.015))
            let nextGain = currentGain + (desiredGain - currentGain) * rampAlpha
            let prevGain = currentGain
            currentGain = nextGain
            return (prevGain, nextGain)
        }

        // Fast bypass if unity throughout the block.
        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }

        // Apply click-free linear ramp across the buffer.
        let step = count > 1 ? (endGain - startGain) / Float(count - 1) : 0.0
        #if canImport(Accelerate)
        if abs(step) < 1e-6 {
            var g = endGain
            vDSP_vsmul(samples, 1, &g, samples, 1, vDSP_Length(count))
        } else {
            var start = startGain
            var increment = step
            vDSP_vrampmul(samples, 1, &start, &increment, samples, 1, vDSP_Length(count))
        }
        var peak: Float = 0.0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        if peak.isFinite && peak <= AudioVolumeBoostProcessor.softKneeThreshold {
            return
        }
        #else
        var g = startGain
        for i in 0..<count {
            samples[i] *= g
            g += step
        }
        #endif

        AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(
            samples: samples,
            count: count,
            knee: AudioVolumeBoostProcessor.softKneeThreshold
        )
    }

    /// Processes all float channels of an `AVAudioPCMBuffer` in-place with synchronized stereo gain ramping.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }

        let sr = buffer.format.sampleRate
        if sr.isFinite && sr >= 8_000.0 {
            lock.withLock { sampleRate = sr }
        }

        // Sanitize all channels and compute linked multi-channel RMS so stereo imaging stays centered.
        var maxChannelRMS: Float = 0.0
        for ch in 0..<channelCount {
            let ptr = channelData[ch]
            for i in 0..<frameCount {
                let s = ptr[i]
                if !s.isFinite {
                    ptr[i] = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
                }
            }
            var chRMS: Float = 0.0
            #if canImport(Accelerate)
            vDSP_rmsqv(ptr, 1, &chRMS, vDSP_Length(frameCount))
            #else
            var sumSq: Float = 0.0
            for i in 0..<frameCount { sumSq += ptr[i] * ptr[i] }
            chRMS = sqrtf(sumSq / Float(frameCount))
            #endif
            if chRMS.isFinite && chRMS > maxChannelRMS {
                maxChannelRMS = chRMS
            }
        }

        let (startGain, endGain): (Float, Float) = lock.withLock {
            let blockSeconds = Double(frameCount) / max(8_000.0, sampleRate)
            let tau = maxChannelRMS > envelopeRMS ? 0.012 : 0.180
            let coeff = Float(1.0 - exp(-blockSeconds / tau))
            envelopeRMS += coeff * (maxChannelRMS - envelopeRMS)

            let baseGain = (Float(targetGainPercent) / 100.0) * mode.makeupGain
            var desiredGain = baseGain
            if mode != .standard && mode.compressionRatio > 1.0 {
                let boostedRMS = envelopeRMS * baseGain
                let threshold = mode.compressionThreshold
                if boostedRMS > threshold {
                    let compressed = threshold * powf(boostedRMS / threshold, 1.0 / mode.compressionRatio)
                    desiredGain = baseGain * (compressed / boostedRMS)
                }
            }
            desiredGain = max(0.25, min(3.5, desiredGain.isFinite ? desiredGain : 1.0))

            let rampAlpha = Float(min(1.0, blockSeconds / 0.015))
            let nextGain = currentGain + (desiredGain - currentGain) * rampAlpha
            let prevGain = currentGain
            currentGain = nextGain
            return (prevGain, nextGain)
        }

        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }

        let step = frameCount > 1 ? (endGain - startGain) / Float(frameCount - 1) : 0.0
        for ch in 0..<channelCount {
            let ptr = channelData[ch]
            #if canImport(Accelerate)
            if abs(step) < 1e-6 {
                var g = endGain
                vDSP_vsmul(ptr, 1, &g, ptr, 1, vDSP_Length(frameCount))
            } else {
                var start = startGain
                var increment = step
                vDSP_vrampmul(ptr, 1, &start, &increment, ptr, 1, vDSP_Length(frameCount))
            }
            var peak: Float = 0.0
            vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(frameCount))
            if peak.isFinite && peak <= AudioVolumeBoostProcessor.softKneeThreshold {
                continue
            }
            #else
            var g = startGain
            for i in 0..<frameCount {
                ptr[i] *= g
                g += step
            }
            #endif
            AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(
                samples: ptr,
                count: frameCount,
                knee: AudioVolumeBoostProcessor.softKneeThreshold
            )
        }
    }
}
