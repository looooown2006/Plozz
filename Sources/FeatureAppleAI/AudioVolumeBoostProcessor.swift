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
    /// soft-knee limiting in-place to a float PCM buffer with zero heap allocations.
    /// Non-finite samples (NaN/Inf) are sanitized in a fused pass.
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }

        let effectiveGain: Float
        if mode == .standard {
            if gainPercent <= 100 {
                // Unity pass-through: sanitize non-finite inputs only.
                for i in 0..<count {
                    let s = samples[i]
                    if !s.isFinite {
                        samples[i] = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
                    }
                }
                return
            }
            effectiveGain = linearGain
            // Fused single-pass sanitize + linear gain + C1 soft limiter: avoids 3 separate RAM passes!
            let knee = Self.softKneeThreshold
            let headroom = max(0.01, 1.0 - knee)
            let invHeadroom = 1.0 / headroom
            for i in 0..<count {
                let raw = samples[i]
                let clean: Float = raw.isFinite ? raw : (raw.isNaN ? 0.0 : (raw.sign == .minus ? -1.0 : 1.0))
                let boosted = clean * effectiveGain
                let mag = abs(boosted)
                if mag > knee {
                    let shaped = knee + headroom * tanhf((mag - knee) * invHeadroom)
                    samples[i] = boosted < 0 ? -shaped : shaped
                } else {
                    samples[i] = boosted
                }
            }
            return
        }

        // Dynamics mode: fused pass 1 (sanitize + sum-of-squares RMS), fused pass 2 (gain + C1 soft limiter).
        var sumSq: Double = 0.0
        for i in 0..<count {
            let s = samples[i]
            let clean: Float
            if !s.isFinite {
                clean = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
                samples[i] = clean
            } else {
                clean = s
            }
            let d = Double(clean)
            sumSq += d * d
        }
        let rms = Float(sqrt(sumSq / Double(count)))
        effectiveGain = computeStaticGain(forRMS: rms)

        let knee = Self.softKneeThreshold
        let headroom = max(0.01, 1.0 - knee)
        let invHeadroom = 1.0 / headroom
        for i in 0..<count {
            let boosted = samples[i] * effectiveGain
            let mag = abs(boosted)
            if mag > knee {
                let shaped = knee + headroom * tanhf((mag - knee) * invHeadroom)
                samples[i] = boosted < 0 ? -shaped : shaped
            } else {
                samples[i] = boosted
            }
        }
    }

    /// Processes all float channels of an `AVAudioPCMBuffer` (planar or interleaved) in-place.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }
        if buffer.format.isInterleaved {
            processInPlace(samples: channelData[0], count: frameCount * channelCount)
            return
        }
        for ch in 0..<channelCount {
            processInPlace(samples: channelData[ch], count: frameCount)
        }
    }

    private func computeStaticGain(forRMS rms: Float) -> Float {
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
        self.sampleRate = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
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
    /// Real-time audio-thread safe (zero heap allocations, fused sanitize+RMS and fused ramp+limiter passes).
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }

        // Fused pass 1: sanitize non-finite inputs & accumulate RMS simultaneously.
        let blockRMS = Self.sanitizeAndMeasureRMS(samples: samples, count: count)
        let (startGain, endGain) = advanceEnvelopeAndComputeRamp(blockRMS: blockRMS, frameCount: count)

        // Fast bypass if unity throughout the block.
        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }

        // Fused pass 2: vectorized/ramped gain + C1 soft limiter.
        Self.applyRampAndSoftLimiter(samples: samples, count: count, startGain: startGain, endGain: endGain)
    }

    /// Processes all float channels of an `AVAudioPCMBuffer` (planar or interleaved) in-place
    /// with synchronized stereo/multi-channel gain ramping.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }

        let sr = buffer.format.sampleRate
        if sr.isFinite && sr >= 8_000.0 && sr <= 384_000.0 {
            lock.withLock { sampleRate = sr }
        }

        if buffer.format.isInterleaved {
            let totalSamples = frameCount * channelCount
            let base = channelData[0]
            let blockRMS = Self.sanitizeAndMeasureRMS(samples: base, count: totalSamples)
            let (startGain, endGain) = advanceEnvelopeAndComputeRamp(blockRMS: blockRMS, frameCount: frameCount)
            if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
                return
            }
            let step = frameCount > 1 ? (endGain - startGain) / Float(frameCount - 1) : 0.0
            let knee = AudioVolumeBoostProcessor.softKneeThreshold
            let headroom = max(0.01, 1.0 - knee)
            let invHeadroom = 1.0 / headroom
            var g = startGain
            for f in 0..<frameCount {
                let row = f * channelCount
                for ch in 0..<channelCount {
                    let x = base[row + ch] * g
                    let mag = abs(x)
                    if mag > knee {
                        let shaped = knee + headroom * tanhf((mag - knee) * invHeadroom)
                        base[row + ch] = x < 0 ? -shaped : shaped
                    } else {
                        base[row + ch] = x
                    }
                }
                g += step
            }
            return
        }

        // Fused sanitize + linked multi-channel RMS so stereo imaging stays centered.
        var maxChannelRMS: Float = 0.0
        for ch in 0..<channelCount {
            let chRMS = Self.sanitizeAndMeasureRMS(samples: channelData[ch], count: frameCount)
            if chRMS > maxChannelRMS {
                maxChannelRMS = chRMS
            }
        }

        let (startGain, endGain) = advanceEnvelopeAndComputeRamp(blockRMS: maxChannelRMS, frameCount: frameCount)
        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }

        for ch in 0..<channelCount {
            Self.applyRampAndSoftLimiter(
                samples: channelData[ch],
                count: frameCount,
                startGain: startGain,
                endGain: endGain
            )
        }
    }

    /// Internal helper used by `AudioMasterDSPPipeline` to compute smoothed boost ramp without applying limiter yet.
    internal func advanceEnvelopeAndComputeRamp(blockRMS: Float, frameCount: Int) -> (startGain: Float, endGain: Float) {
        let safeRMS = blockRMS.isFinite ? max(0.0, blockRMS) : 0.0
        return lock.withLock {
            let blockSeconds = Double(frameCount) / max(8_000.0, min(384_000.0, sampleRate))
            // Fast attack (12ms) to catch sudden explosions, gentle release (180ms) to avoid pumping.
            let tau = safeRMS > envelopeRMS ? 0.012 : 0.180
            let coeff = Float(1.0 - exp(-blockSeconds / tau))
            var nextEnv = envelopeRMS + coeff * (safeRMS - envelopeRMS)
            if !nextEnv.isFinite || nextEnv < 1e-9 {
                nextEnv = 0.0
            }
            envelopeRMS = nextEnv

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
            currentGain = nextGain.isFinite ? nextGain : 1.0
            return (prevGain, currentGain)
        }
    }

    internal static func sanitizeAndMeasureRMS(samples: UnsafeMutablePointer<Float>, count: Int) -> Float {
        var sumSq: Double = 0.0
        for i in 0..<count {
            let s = samples[i]
            let clean: Float
            if !s.isFinite {
                clean = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
                samples[i] = clean
            } else {
                clean = s
            }
            let d = Double(clean)
            sumSq += d * d
        }
        let rms = Float(sqrt(sumSq / Double(max(1, count))))
        return rms.isFinite ? rms : 0.0
    }

    internal static func applyRampAndSoftLimiter(
        samples: UnsafeMutablePointer<Float>,
        count: Int,
        startGain: Float,
        endGain: Float,
        knee: Float = AudioVolumeBoostProcessor.softKneeThreshold
    ) {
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
        if peak.isFinite && peak <= knee {
            return
        }
        AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(samples: samples, count: count, knee: knee)
        #else
        let headroom = max(0.01, 1.0 - knee)
        let invHeadroom = 1.0 / headroom
        var g = startGain
        for i in 0..<count {
            let x = samples[i] * g
            g += step
            let mag = abs(x)
            if mag > knee {
                let shaped = knee + headroom * tanhf((mag - knee) * invHeadroom)
                samples[i] = x < 0 ? -shaped : shaped
            } else {
                samples[i] = x
            }
        }
        #endif
    }
}
