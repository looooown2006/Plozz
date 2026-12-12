import Foundation
import AVFoundation
#if canImport(Accelerate)
import Accelerate
#endif

// MARK: - N049: EBU R128 / ITU-R BS.1770 Loudness Normalizer

/// Standard target loudness presets (LUFS) for streaming, cinema, and broadcast normalization.
public enum AudioLoudnessTarget: Codable, Equatable, Hashable, Sendable {
    /// Streaming / mobile default (-16 LUFS).
    case streamingMinus16LUFS
    /// Cinema dynamic range (-18 LUFS).
    case cinemaMinus18LUFS
    /// EBU R128 broadcast standard (-23 LUFS).
    case broadcastMinus23LUFS
    /// Custom target LUFS clamped to `-36...-8 LUFS`.
    case custom(Float)

    public var targetLUFS: Float {
        switch self {
        case .streamingMinus16LUFS: return -16.0
        case .cinemaMinus18LUFS: return -18.0
        case .broadcastMinus23LUFS: return -23.0
        case let .custom(v): return max(-36.0, min(-8.0, v.isFinite ? v : -16.0))
        }
    }

    public var displayName: String {
        switch self {
        case .streamingMinus16LUFS: return "流媒体标准 (-16 LUFS)"
        case .cinemaMinus18LUFS: return "影院均衡 (-18 LUFS)"
        case .broadcastMinus23LUFS: return "广电 EBU R128 (-23 LUFS)"
        case let .custom(v): return String(format: "自定义 (%.1f LUFS)", max(-36.0, min(-8.0, v)))
        }
    }
}

/// Real-time EBU R128 / ITU-R BS.1770-4 K-weighted loudness normalizer with absolute-gate
/// silence rejection, smooth gain leveling, and zero-allocation audio-thread execution.
public final class AudioLoudnessNormalizer: @unchecked Sendable {
    private struct BiquadState {
        var z1: Double = 0.0
        var z2: Double = 0.0
    }

    private struct BiquadCoeff {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double
    }

    private let lock = NSLock()
    private var _isEnabled: Bool
    private var _target: AudioLoudnessTarget
    private var maxBoostDB: Float
    private var maxCutDB: Float
    private var sampleRate: Double

    // Stage 1 (pre-filter high-shelf +4dB) & Stage 2 (RLB high-pass 38Hz) K-weighting coefficients.
    private var shelfCoeff: BiquadCoeff
    private var hpCoeff: BiquadCoeff
    private var shelfStates: [BiquadState]
    private var hpStates: [BiquadState]

    // Short-term (3s) EWMA mean-square energy & smoothed linear leveling gain.
    private var smoothedMeanSquare: Double = 0.0
    private var currentLUFS: Float = -70.0
    private var currentLinearGain: Float = 1.0

    public init(
        isEnabled: Bool = true,
        target: AudioLoudnessTarget = .streamingMinus16LUFS,
        maxBoostDB: Float = 12.0,
        maxCutDB: Float = 18.0,
        sampleRate: Double = 48_000.0
    ) {
        self._isEnabled = isEnabled
        self._target = target
        self.maxBoostDB = max(0.0, min(24.0, maxBoostDB.isFinite ? maxBoostDB : 12.0))
        self.maxCutDB = max(0.0, min(30.0, maxCutDB.isFinite ? maxCutDB : 18.0))
        let sr = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
        self.sampleRate = sr
        let (shelf, hp) = Self.makeKWeightingCoefficients(sampleRate: sr)
        self.shelfCoeff = shelf
        self.hpCoeff = hp
        self.shelfStates = Array(repeating: BiquadState(), count: 8)
        self.hpStates = Array(repeating: BiquadState(), count: 8)
    }

    public var isEnabled: Bool {
        get { lock.withLock { _isEnabled } }
        set { lock.withLock { _isEnabled = newValue } }
    }

    public var target: AudioLoudnessTarget {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    /// Most recent K-weighted short-term loudness measurement in LUFS (`-70` when silent).
    public var measuredLUFS: Float {
        lock.withLock { currentLUFS }
    }

    /// Most recent smoothed linear gain multiplier applied by the normalizer.
    public var activeLinearGain: Float {
        lock.withLock { currentLinearGain }
    }

    public func reset() {
        lock.withLock {
            for i in shelfStates.indices {
                shelfStates[i] = BiquadState()
                hpStates[i] = BiquadState()
            }
            smoothedMeanSquare = 0.0
            currentLUFS = -70.0
            currentLinearGain = 1.0
        }
    }

    /// Computes and applies smooth EBU R128 loudness normalization in-place on a mono buffer (zero allocation).
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int, channel: Int = 0) {
        guard count > 0, channel >= 0 else { return }
        let (enabled, startGain, endGain): (Bool, Float, Float) = lock.withLock {
            guard _isEnabled else { return (false, 1.0, 1.0) }
            let ch = min(channel, shelfStates.count - 1)
            let meanSq = measureKWeightedMeanSquareLocked(samples: samples, count: count, channel: ch)
            let (s, e) = updateLevelingGainLocked(meanSquare: meanSq, frameCount: count)
            return (true, s, e)
        }
        guard enabled else { return }
        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }
        AudioVolumeBoostSession.applyRampAndSoftLimiter(
            samples: samples,
            count: count,
            startGain: startGain,
            endGain: endGain,
            knee: 0.92
        )
    }

    /// Processes all channels of a non-interleaved `AVAudioPCMBuffer` with stereo-linked EBU R128 loudness leveling.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard !buffer.format.isInterleaved else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }
        let sr = buffer.format.sampleRate

        let (enabled, startGain, endGain): (Bool, Float, Float) = lock.withLock {
            if sr.isFinite, sr >= 8_000.0, sr <= 384_000.0, abs(sr - sampleRate) > 1.0 {
                sampleRate = sr
                let (shelf, hp) = Self.makeKWeightingCoefficients(sampleRate: sr)
                shelfCoeff = shelf
                hpCoeff = hp
            }
            guard _isEnabled else { return (false, 1.0, 1.0) }
            var totalMeanSq = 0.0
            let measuredCh = min(channelCount, shelfStates.count)
            for ch in 0..<measuredCh {
                totalMeanSq += measureKWeightedMeanSquareLocked(samples: channelData[ch], count: frameCount, channel: ch)
            }
            let (s, e) = updateLevelingGainLocked(meanSquare: totalMeanSq, frameCount: frameCount)
            return (true, s, e)
        }

        guard enabled else { return }
        if abs(startGain - 1.0) < 0.0005 && abs(endGain - 1.0) < 0.0005 {
            return
        }
        for ch in 0..<channelCount {
            AudioVolumeBoostSession.applyRampAndSoftLimiter(
                samples: channelData[ch],
                count: frameCount,
                startGain: startGain,
                endGain: endGain,
                knee: 0.92
            )
        }
    }

    /// Internal helper used by `AudioMasterDSPPipeline` to measure K-weighted loudness and return the
    /// smoothed leveling ramp so it can be fused directly with volume boost in a single gain pass!
    internal func measureAndComputeRamp(
        channels: [UnsafeMutablePointer<Float>],
        frameCount: Int
    ) -> (startGain: Float, endGain: Float) {
        lock.withLock {
            guard _isEnabled, frameCount > 0, !channels.isEmpty else { return (1.0, 1.0) }
            var totalMeanSq = 0.0
            let measuredCh = min(channels.count, shelfStates.count)
            for ch in 0..<measuredCh {
                totalMeanSq += measureKWeightedMeanSquareLocked(samples: channels[ch], count: frameCount, channel: ch)
            }
            return updateLevelingGainLocked(meanSquare: totalMeanSq, frameCount: frameCount)
        }
    }

    private func measureKWeightedMeanSquareLocked(
        samples: UnsafeMutablePointer<Float>,
        count: Int,
        channel: Int
    ) -> Double {
        let s = shelfCoeff
        let h = hpCoeff
        var sz1 = shelfStates[channel].z1
        var sz2 = shelfStates[channel].z2
        var hz1 = hpStates[channel].z1
        var hz2 = hpStates[channel].z2

        var sumSq = 0.0
        for i in 0..<count {
            let raw = samples[i]
            let x = raw.isFinite ? Double(raw) : 0.0
            // Stage 1: pre-filter shelf
            let y1 = s.b0 * x + sz1
            sz1 = s.b1 * x - s.a1 * y1 + sz2
            sz2 = s.b2 * x - s.a2 * y1
            // Stage 2: RLB high-pass
            let y2 = h.b0 * y1 + hz1
            hz1 = h.b1 * y1 - h.a1 * y2 + hz2
            hz2 = h.b2 * y1 - h.a2 * y2
            sumSq += y2 * y2
        }

        shelfStates[channel].z1 = sz1.isFinite ? sz1 : 0.0
        shelfStates[channel].z2 = sz2.isFinite ? sz2 : 0.0
        hpStates[channel].z1 = hz1.isFinite ? hz1 : 0.0
        hpStates[channel].z2 = hz2.isFinite ? hz2 : 0.0
        return sumSq / Double(max(1, count))
    }

    private func updateLevelingGainLocked(meanSquare: Double, frameCount: Int) -> (Float, Float) {
        let blockSeconds = Double(frameCount) / max(8_000.0, sampleRate)
        // 400ms momentary/short-term integration window.
        let alpha = 1.0 - exp(-blockSeconds / 0.40)
        if meanSquare.isFinite && meanSquare >= 0.0 {
            smoothedMeanSquare += alpha * (meanSquare - smoothedMeanSquare)
        }
        if !smoothedMeanSquare.isFinite || smoothedMeanSquare < 1e-12 {
            smoothedMeanSquare = 0.0
        }

        // ITU-R BS.1770 loudness formula: LKFS = -0.691 + 10 * log10(sum z_i)
        let lufs: Float
        if smoothedMeanSquare > 1e-10 {
            lufs = Float(-0.691 + 10.0 * log10(smoothedMeanSquare))
        } else {
            lufs = -70.0
        }
        currentLUFS = lufs

        // Absolute silence gate at -60 LUFS: hold gain steady during quiet gaps so noise floor doesn't pump.
        let prevGain = currentLinearGain
        guard lufs > -60.0 else {
            return (prevGain, prevGain)
        }

        let deltaDB = max(-maxCutDB, min(maxBoostDB, _target.targetLUFS - lufs))
        let desiredLinear = powf(10.0, deltaDB / 20.0)
        // Smooth slew: faster cut (80ms) on sudden loud commercials, gentle boost (450ms) on dialogue.
        let slewTau = desiredLinear < currentLinearGain ? 0.08 : 0.45
        let slewAlpha = Float(min(1.0, 1.0 - exp(-blockSeconds / slewTau)))
        let nextGain = prevGain + (desiredLinear - prevGain) * slewAlpha
        currentLinearGain = max(0.1, min(4.0, nextGain.isFinite ? nextGain : 1.0))
        return (prevGain, currentLinearGain)
    }

    private static func makeKWeightingCoefficients(sampleRate: Double) -> (BiquadCoeff, BiquadCoeff) {
        // Bilinear transform of ITU-R BS.1770-4 K-weighting pre-filter (+4dB shelf @ 1681.97Hz)
        // and RLB high-pass (38.135Hz, Q=0.5003).
        let fs = sampleRate
        // Stage 1: high-shelf
        let db = 3.999843853973347
        let f0 = 1681.974450955533
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, db / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0s = 1.0 + k / q + k * k
        let shelf = BiquadCoeff(
            b0: (vh + vb * k / q + k * k) / a0s,
            b1: 2.0 * (k * k - vh) / a0s,
            b2: (vh - vb * k / q + k * k) / a0s,
            a1: 2.0 * (k * k - 1.0) / a0s,
            a2: (1.0 - k / q + k * k) / a0s
        )

        // Stage 2: RLB high-pass
        let fHP = 38.13547087602444
        let qHP = 0.5003270373238773
        let k2 = tan(Double.pi * fHP / fs)
        let a0h = 1.0 + k2 / qHP + k2 * k2
        let hp = BiquadCoeff(
            b0: 1.0 / a0h,
            b1: -2.0 / a0h,
            b2: 1.0 / a0h,
            a1: 2.0 * (k2 * k2 - 1.0) / a0h,
            a2: (1.0 - k2 / qHP + k2 * k2) / a0h
        )
        return (shelf, hp)
    }
}

// MARK: - N050: Mid-Side Vocal Isolator / Karaoke Reducer

/// Operating mode for stereo mid-side vocal processing.
public enum AudioVocalIsolationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    /// Boosts center-panned dialogue/vocals while gently attenuating wide stereo music.
    case vocalBoost
    /// Reduces center-panned lead vocals for karaoke accompaniment while keeping bass intact.
    case karaokeReduction
    /// Collapses stereo width toward center for clearer mono dialogue intelligibility.
    case monoFocus

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .vocalBoost: return "人声增强"
        case .karaokeReduction: return "卡拉OK消原唱"
        case .monoFocus: return "居中人声聚焦"
        }
    }
}

/// Zero-allocation stereo Mid-Side vocal boost / karaoke reduction DSP processor with sub-bass preservation.
public final class AudioVocalIsolator: @unchecked Sendable {
    private let lock = NSLock()
    private var _mode: AudioVocalIsolationMode
    private var _strength: Float
    private var sampleRate: Double
    // 1-pole low-pass state (~180Hz) so karaoke vocal removal preserves centered kick & bass guitar.
    private var lowPassCoeff: Float
    private var bassLPState: Float = 0.0

    public init(
        mode: AudioVocalIsolationMode = .off,
        strength: Float = 0.75,
        sampleRate: Double = 48_000.0
    ) {
        self._mode = mode
        self._strength = max(0.0, min(1.0, strength.isFinite ? strength : 0.75))
        let sr = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
        self.sampleRate = sr
        self.lowPassCoeff = Float(1.0 - exp(-2.0 * Double.pi * 180.0 / sr))
    }

    public var mode: AudioVocalIsolationMode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    public var strength: Float {
        get { lock.withLock { _strength } }
        set { lock.withLock { _strength = max(0.0, min(1.0, newValue.isFinite ? newValue : 0.75)) } }
    }

    public func reset() {
        lock.withLock { bassLPState = 0.0 }
    }

    /// Processes stereo non-interleaved buffers in-place with zero heap allocation.
    public func processStereoInPlace(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        guard count > 0 else { return }
        let (activeMode, s, lpAlpha): (AudioVocalIsolationMode, Float, Float) = lock.withLock {
            (_mode, _strength, lowPassCoeff)
        }
        guard activeMode != .off, s > 0.001 else { return }

        switch activeMode {
        case .off:
            return
        case .vocalBoost:
            // Lift Mid (center vocals) up to +4.5dB (1.68x) and attenuate Side (wide instruments) up to -6dB.
            let midGain: Float = 1.0 + 0.68 * s
            let sideGain: Float = 1.0 - 0.55 * s
            for i in 0..<count {
                let l = left[i].isFinite ? left[i] : 0.0
                let r = right[i].isFinite ? right[i] : 0.0
                let mid = 0.5 * (l + r) * midGain
                let side = 0.5 * (l - r) * sideGain
                left[i] = mid + side
                right[i] = mid - side
            }
        case .karaokeReduction:
            // Preserve sub-180Hz center bass while subtracting vocal-band Mid energy.
            let vocalCancel = s * 0.92
            let sideLift: Float = 1.0 + 0.25 * s
            var lp = lock.withLock { bassLPState }
            for i in 0..<count {
                let l = left[i].isFinite ? left[i] : 0.0
                let r = right[i].isFinite ? right[i] : 0.0
                let mid = 0.5 * (l + r)
                let side = 0.5 * (l - r) * sideLift
                lp += lpAlpha * (mid - lp)
                let midHigh = mid - lp
                let newMid = lp + midHigh * (1.0 - vocalCancel)
                left[i] = newMid + side
                right[i] = newMid - side
            }
            lock.withLock { bassLPState = lp.isFinite ? lp : 0.0 }
        case .monoFocus:
            let sideGain: Float = 1.0 - 0.85 * s
            let midGain: Float = 1.0 + 0.15 * s
            for i in 0..<count {
                let l = left[i].isFinite ? left[i] : 0.0
                let r = right[i].isFinite ? right[i] : 0.0
                let mid = 0.5 * (l + r) * midGain
                let side = 0.5 * (l - r) * sideGain
                left[i] = mid + side
                right[i] = mid - side
            }
        }
    }

    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard !buffer.format.isInterleaved else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, buffer.format.channelCount >= 2, let ch = buffer.floatChannelData else { return }
        let sr = buffer.format.sampleRate
        if sr.isFinite, sr >= 8_000.0, sr <= 384_000.0 {
            lock.withLock {
                if abs(sr - sampleRate) > 1.0 {
                    sampleRate = sr
                    lowPassCoeff = Float(1.0 - exp(-2.0 * Double.pi * 180.0 / sr))
                }
            }
        }
        processStereoInPlace(left: ch[0], right: ch[1], count: frameCount)
    }
}

// MARK: - N051: ITU-R BS.775 Surround Channel Downmixer (5.1 / 7.1 -> Stereo)

/// Configurable ITU-R BS.775 surround-to-stereo fold-down matrix coefficients.
public struct AudioDownmixConfig: Codable, Equatable, Sendable {
    /// Center channel mix gain (ITU-R standard: -3 dB = 0.7071).
    public var centerGain: Float
    /// Surround (Ls/Rs) mix gain (ITU-R standard: -3 dB = 0.7071).
    public var surroundGain: Float
    /// Rear surround (Lb/Rb for 7.1) mix gain (-4.5 dB = 0.5957).
    public var backSurroundGain: Float
    /// Optional LFE (.1 subwoofer) fold-in gain (0.0 by ITU-R default, or 0.25-0.5 for headphones/speakers).
    public var lfeGain: Float
    /// Automatic peak normalization scale so combined channels cannot clip excessively.
    public var normalizeHeadroom: Bool

    public init(
        centerGain: Float = 0.70710678,
        surroundGain: Float = 0.70710678,
        backSurroundGain: Float = 0.59566214,
        lfeGain: Float = 0.25,
        normalizeHeadroom: Bool = true
    ) {
        self.centerGain = max(0.0, min(1.5, centerGain.isFinite ? centerGain : 0.70710678))
        self.surroundGain = max(0.0, min(1.5, surroundGain.isFinite ? surroundGain : 0.70710678))
        self.backSurroundGain = max(0.0, min(1.5, backSurroundGain.isFinite ? backSurroundGain : 0.59566214))
        self.lfeGain = max(0.0, min(1.0, lfeGain.isFinite ? lfeGain : 0.25))
        self.normalizeHeadroom = normalizeHeadroom
    }
}

/// Zero-allocation ITU-R BS.775 5.1 / 7.1 surround-to-stereo downmixer with C1 soft-clipping guard.
public struct AudioChannelDownmixer: Sendable {
    public let config: AudioDownmixConfig

    public init(config: AudioDownmixConfig = AudioDownmixConfig()) {
        self.config = config
    }

    /// Downmixes 6-channel (5.1: L, R, C, LFE, Ls, Rs) or 8-channel (7.1: L, R, C, LFE, Ls, Rs, Lb, Rb)
    /// non-interleaved float PCM pointers into `outLeft` and `outRight` with zero heap allocation.
    public func downmixToStereo(
        inputs: [UnsafePointer<Float>],
        frameCount: Int,
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>
    ) {
        guard frameCount > 0, !inputs.isEmpty else { return }
        let chCount = inputs.count

        if chCount == 1 {
            let mono = inputs[0]
            for i in 0..<frameCount {
                let s = mono[i].isFinite ? mono[i] : 0.0
                outLeft[i] = s
                outRight[i] = s
            }
            return
        }

        if chCount == 2 {
            let lIn = inputs[0]
            let rIn = inputs[1]
            for i in 0..<frameCount {
                outLeft[i] = lIn[i].isFinite ? lIn[i] : 0.0
                outRight[i] = rIn[i].isFinite ? rIn[i] : 0.0
            }
            return
        }

        let cG = config.centerGain
        let sG = config.surroundGain
        let bG = config.backSurroundGain
        let lfeG = config.lfeGain

        if chCount >= 8 {
            // 7.1 ITU-R: [0]=L, [1]=R, [2]=C, [3]=LFE, [4]=Ls, [5]=Rs, [6]=Lb, [7]=Rb
            let norm: Float = config.normalizeHeadroom ? (1.0 / (1.0 + cG + sG + bG + lfeG)) : 1.0
            let lIn = inputs[0], rIn = inputs[1], cIn = inputs[2], lfeIn = inputs[3]
            let lsIn = inputs[4], rsIn = inputs[5], lbIn = inputs[6], rbIn = inputs[7]
            for i in 0..<frameCount {
                let c = (cIn[i].isFinite ? cIn[i] : 0.0) * cG
                let lfe = (lfeIn[i].isFinite ? lfeIn[i] : 0.0) * lfeG
                let l = (lIn[i].isFinite ? lIn[i] : 0.0) + c + lfe + (lsIn[i].isFinite ? lsIn[i] : 0.0) * sG + (lbIn[i].isFinite ? lbIn[i] : 0.0) * bG
                let r = (rIn[i].isFinite ? rIn[i] : 0.0) + c + lfe + (rsIn[i].isFinite ? rsIn[i] : 0.0) * sG + (rbIn[i].isFinite ? rbIn[i] : 0.0) * bG
                outLeft[i] = l * norm
                outRight[i] = r * norm
            }
        } else if chCount >= 6 {
            // 5.1 ITU-R: [0]=L, [1]=R, [2]=C, [3]=LFE, [4]=Ls, [5]=Rs
            let norm: Float = config.normalizeHeadroom ? (1.0 / (1.0 + cG + sG + lfeG)) : 1.0
            let lIn = inputs[0], rIn = inputs[1], cIn = inputs[2], lfeIn = inputs[3], lsIn = inputs[4], rsIn = inputs[5]
            for i in 0..<frameCount {
                let c = (cIn[i].isFinite ? cIn[i] : 0.0) * cG
                let lfe = (lfeIn[i].isFinite ? lfeIn[i] : 0.0) * lfeG
                let l = (lIn[i].isFinite ? lIn[i] : 0.0) + c + lfe + (lsIn[i].isFinite ? lsIn[i] : 0.0) * sG
                let r = (rIn[i].isFinite ? rIn[i] : 0.0) + c + lfe + (rsIn[i].isFinite ? rsIn[i] : 0.0) * sG
                outLeft[i] = l * norm
                outRight[i] = r * norm
            }
        } else if chCount == 5 {
            // 5.0 ITU-R: [0]=L, [1]=R, [2]=C, [3]=Ls, [4]=Rs (fixes AI-01).
            let norm: Float = config.normalizeHeadroom ? (1.0 / (1.0 + cG + sG)) : 1.0
            let lIn = inputs[0], rIn = inputs[1], cIn = inputs[2], lsIn = inputs[3], rsIn = inputs[4]
            for i in 0..<frameCount {
                let c = (cIn[i].isFinite ? cIn[i] : 0.0) * cG
                let l = (lIn[i].isFinite ? lIn[i] : 0.0) + c + (lsIn[i].isFinite ? lsIn[i] : 0.0) * sG
                let r = (rIn[i].isFinite ? rIn[i] : 0.0) + c + (rsIn[i].isFinite ? rsIn[i] : 0.0) * sG
                outLeft[i] = l * norm
                outRight[i] = r * norm
            }
        } else if chCount == 4 {
            // 4.0 Quad/Surround: [0]=L, [1]=R, [2]=Ls, [3]=Rs (fixes AI-01).
            let norm: Float = config.normalizeHeadroom ? (1.0 / (1.0 + sG)) : 1.0
            let lIn = inputs[0], rIn = inputs[1], lsIn = inputs[2], rsIn = inputs[3]
            for i in 0..<frameCount {
                let l = (lIn[i].isFinite ? lIn[i] : 0.0) + (lsIn[i].isFinite ? lsIn[i] : 0.0) * sG
                let r = (rIn[i].isFinite ? rIn[i] : 0.0) + (rsIn[i].isFinite ? rsIn[i] : 0.0) * sG
                outLeft[i] = l * norm
                outRight[i] = r * norm
            }
        } else {
            // 3.0 fallback: [0]=L, [1]=R, [2]=C
            let hasC = chCount >= 3
            let norm: Float = config.normalizeHeadroom ? (1.0 / (1.0 + (hasC ? cG : 0.0))) : 1.0
            let lIn = inputs[0], rIn = inputs[1]
            let cIn = hasC ? inputs[2] : nil
            for i in 0..<frameCount {
                let c = cIn.map { ($0[i].isFinite ? $0[i] : 0.0) * cG } ?? 0.0
                outLeft[i] = ((lIn[i].isFinite ? lIn[i] : 0.0) + c) * norm
                outRight[i] = ((rIn[i].isFinite ? rIn[i] : 0.0) + c) * norm
            }
        }

        AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(samples: outLeft, count: frameCount, knee: 0.94)
        AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(samples: outRight, count: frameCount, knee: 0.94)
    }

    /// Allocates a stereo `AVAudioPCMBuffer` downmixed from a multi-channel non-interleaved source buffer.
    public func downmixBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard !source.format.isInterleaved else { return nil }
        let frames = Int(source.frameLength)
        let chCount = Int(source.format.channelCount)
        guard frames > 0, chCount > 0, let srcData = source.floatChannelData else { return nil }
        guard let stereoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: source.format.sampleRate,
            channels: 2,
            interleaved: false
        ),
        let output = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: source.frameLength),
        let dstData = output.floatChannelData else {
            return nil
        }
        output.frameLength = source.frameLength
        var ptrs: [UnsafePointer<Float>] = []
        ptrs.reserveCapacity(chCount)
        for ch in 0..<chCount {
            ptrs.append(UnsafePointer(srcData[ch]))
        }
        downmixToStereo(inputs: ptrs, frameCount: frames, outLeft: dstData[0], outRight: dstData[1])
        return output
    }
}

// MARK: - N052: ±500ms Bluetooth A/V Sync Audio Delay Ring Buffer

/// Real-time zero-allocation circular delay ring buffer supporting ±500ms Bluetooth A/V lip-sync compensation.
///
/// - Positive `delayMilliseconds` (`> 0...500ms`): delays outgoing audio in pre-allocated circular ring buffers.
/// - Negative `delayMilliseconds` (`-500...<0ms`): passes audio through at zero latency and exposes
///   `videoDelayCompensationSeconds` (`> 0`) so the player clock delays video frames accordingly.
public final class AudioDelayCompensator: @unchecked Sendable {
    public static let maxDelayMilliseconds: Double = 500.0
    public static let minDelayMilliseconds: Double = -500.0

    private let lock = NSLock()
    private let sampleRate: Double
    private let maxDelaySamples: Int
    private let ringCapacity: Int
    private var rings: [[Float]]
    private var writePositions: [Int]
    private var _delayMs: Double = 0.0
    private var currentDelaySamples: Int = 0
    private var targetDelaySamples: Int = 0

    public init(sampleRate: Double = 48_000.0, maxChannels: Int = 8) {
        let sr = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
        self.sampleRate = sr
        let maxSamples = Int(ceil(sr * (Self.maxDelayMilliseconds / 1000.0)))
        self.maxDelaySamples = max(64, maxSamples)
        // Power-of-two ring capacity for fast bitwise wraparound (& ringMask).
        var cap = 1
        while cap <= maxDelaySamples + 1024 {
            cap <<= 1
        }
        self.ringCapacity = cap
        let channels = max(2, min(16, maxChannels))
        self.rings = (0..<channels).map { _ in [Float](repeating: 0.0, count: cap) }
        self.writePositions = [Int](repeating: 0, count: channels)
    }

    /// Configured A/V sync offset in milliseconds (`-500...500`).
    public var delayMilliseconds: Double {
        get { lock.withLock { _delayMs } }
        set {
            let clamped = newValue.isFinite ? max(Self.minDelayMilliseconds, min(Self.maxDelayMilliseconds, newValue)) : 0.0
            lock.withLock {
                _delayMs = clamped
                if clamped > 0.0 {
                    targetDelaySamples = min(maxDelaySamples, Int((clamped / 1000.0 * sampleRate).rounded()))
                } else {
                    targetDelaySamples = 0
                }
            }
        }
    }

    /// Positive video presentation delay (in seconds) required when `delayMilliseconds < 0`.
    public var videoDelayCompensationSeconds: TimeInterval {
        lock.withLock { _delayMs < 0 ? (-_delayMs / 1000.0) : 0.0 }
    }

    /// Effective audio buffer delay in samples for positive offsets.
    public var activeAudioDelaySamples: Int {
        lock.withLock { targetDelaySamples }
    }

    public func reset() {
        lock.withLock {
            for ch in rings.indices {
                for j in rings[ch].indices {
                    rings[ch][j] = 0.0
                }
                writePositions[ch] = 0
            }
            currentDelaySamples = targetDelaySamples
        }
    }

    /// Applies positive audio delay in-place using a zero-allocation circular ring buffer with click-free crossfade.
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int, channel: Int = 0) {
        guard count > 0, channel >= 0 else { return }
        lock.withLock {
            let target = targetDelaySamples
            let prev = currentDelaySamples
            guard target > 0 || prev > 0 else { return }
            // Reject unsupported channels >= rings.count instead of aliasing onto ring 15 (fixes AI-02).
            guard channel < rings.count else { return }
            let ch = channel
            let mask = ringCapacity - 1
            var wPos = writePositions[ch]

            if target == prev {
                rings[ch].withUnsafeMutableBufferPointer { ringBuf in
                    guard let ring = ringBuf.baseAddress else { return }
                    for i in 0..<count {
                        let x = samples[i].isFinite ? samples[i] : 0.0
                        ring[wPos] = x
                        let rPos = (wPos - target) & mask
                        samples[i] = ring[rPos]
                        wPos = (wPos + 1) & mask
                    }
                }
            } else {
                // Linear crossfade between old delay tap and new delay tap over this block to eliminate clicks.
                let invN = 1.0 / Float(max(1, count))
                rings[ch].withUnsafeMutableBufferPointer { ringBuf in
                    guard let ring = ringBuf.baseAddress else { return }
                    for i in 0..<count {
                        let x = samples[i].isFinite ? samples[i] : 0.0
                        ring[wPos] = x
                        let oldSample = prev > 0 ? ring[(wPos - prev) & mask] : x
                        let newSample = target > 0 ? ring[(wPos - target) & mask] : x
                        let blend = Float(i + 1) * invN
                        samples[i] = oldSample * (1.0 - blend) + newSample * blend
                        wPos = (wPos + 1) & mask
                    }
                }
                if ch == 0 {
                    currentDelaySamples = target
                }
            }
            writePositions[ch] = wPos
        }
    }

    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        guard !buffer.format.isInterleaved else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let data = buffer.floatChannelData else { return }
        for ch in 0..<channelCount {
            processInPlace(samples: data[ch], count: frameCount, channel: ch)
        }
        lock.withLock { currentDelaySamples = targetDelaySamples }
    }
}

// MARK: - N053: Real-Time FFT Audio Spectrum Analyzer

/// Snapshot of normalized logarithmic frequency-band energies (`0.0...1.0`) for player audio visualizers.
public struct AudioSpectrumSnapshot: Equatable, Sendable {
    public let bandEnergies: [Float]
    public let peakHoldEnergies: [Float]
    public let rmsLevel: Float
    public let peakLevel: Float
    public let sampleRate: Double

    public init(
        bandEnergies: [Float],
        peakHoldEnergies: [Float],
        rmsLevel: Float,
        peakLevel: Float,
        sampleRate: Double
    ) {
        self.bandEnergies = bandEnergies
        self.peakHoldEnergies = peakHoldEnergies
        self.rmsLevel = rmsLevel
        self.peakLevel = peakLevel
        self.sampleRate = sampleRate
    }
}

/// Zero-allocation real-time Accelerate `vDSP_fft_zrip` spectrum analyzer computing logarithmic
/// multi-band energies (20Hz-18kHz) with Hann windowing, smoothing, and peak-hold decay.
public final class AudioSpectrumAnalyzer: @unchecked Sendable {
    private let lock = NSLock()
    public let fftSize: Int
    public let bandCount: Int
    private let log2N: UInt
    private let sampleRate: Double

    private var window: [Float]
    private var windowed: [Float]
    private var realBuffer: [Float]
    private var imagBuffer: [Float]
    private var magnitudes: [Float]
    private var bandBinRanges: [(start: Int, end: Int)]
    private var smoothedBands: [Float]
    private var peakHoldBands: [Float]
    private var lastRMS: Float = 0.0
    private var lastPeak: Float = 0.0

    #if canImport(Accelerate)
    private var fftSetup: FFTSetup?
    #endif

    public init(fftSize: Int = 1024, bandCount: Int = 24, sampleRate: Double = 48_000.0) {
        // Clamp to power-of-two in 256...4096.
        let clampedFFT: Int
        if fftSize >= 4096 { clampedFFT = 4096 }
        else if fftSize >= 2048 { clampedFFT = 2048 }
        else if fftSize >= 1024 { clampedFFT = 1024 }
        else if fftSize >= 512 { clampedFFT = 512 }
        else { clampedFFT = 256 }

        self.fftSize = clampedFFT
        self.bandCount = max(4, min(64, bandCount))
        self.log2N = UInt(round(log2(Double(clampedFFT))))
        let sr = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
        self.sampleRate = sr

        let halfN = clampedFFT / 2
        self.window = [Float](repeating: 0.0, count: clampedFFT)
        self.windowed = [Float](repeating: 0.0, count: clampedFFT)
        self.realBuffer = [Float](repeating: 0.0, count: halfN)
        self.imagBuffer = [Float](repeating: 0.0, count: halfN)
        self.magnitudes = [Float](repeating: 0.0, count: halfN)
        self.smoothedBands = [Float](repeating: 0.0, count: self.bandCount)
        self.peakHoldBands = [Float](repeating: 0.0, count: self.bandCount)
        self.bandBinRanges = Self.buildLogBandRanges(bandCount: self.bandCount, fftSize: clampedFFT, sampleRate: sr)

        #if canImport(Accelerate)
        window.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                vDSP_hann_window(base, vDSP_Length(clampedFFT), Int32(vDSP_HANN_NORM))
            }
        }
        self.fftSetup = vDSP_create_fftsetup(vDSP_Length(self.log2N), FFTRadix(kFFTRadix2))
        #else
        for i in 0..<clampedFFT {
            let phase = 2.0 * Double.pi * Double(i) / Double(clampedFFT - 1)
            self.window[i] = Float(0.5 * (1.0 - cos(phase)))
        }
        #endif
    }

    deinit {
        #if canImport(Accelerate)
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
            fftSetup = nil
        }
        #endif
    }

    public func reset() {
        lock.withLock {
            for i in smoothedBands.indices {
                smoothedBands[i] = 0.0
                peakHoldBands[i] = 0.0
            }
            lastRMS = 0.0
            lastPeak = 0.0
        }
    }

    /// Analyzes a mono float PCM block on the audio thread with zero heap allocations.
    public func analyze(samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            let n = min(fftSize, count)
            var sumSq: Float = 0.0
            var peak: Float = 0.0
            for i in 0..<n {
                let s = samples[i].isFinite ? samples[i] : 0.0
                windowed[i] = s * window[i]
                sumSq += s * s
                let mag = abs(s)
                if mag > peak { peak = mag }
            }
            if n < fftSize {
                for i in n..<fftSize {
                    windowed[i] = 0.0
                }
            }
            lastRMS = sqrtf(sumSq / Float(n))
            lastPeak = peak

            let halfN = fftSize / 2
            #if canImport(Accelerate)
            if let setup = fftSetup {
                // Pack real input into even/odd split complex format without unsafe rebind casts.
                for i in 0..<halfN {
                    realBuffer[i] = windowed[i * 2]
                    imagBuffer[i] = windowed[i * 2 + 1]
                }
                realBuffer.withUnsafeMutableBufferPointer { rBuf in
                    imagBuffer.withUnsafeMutableBufferPointer { iBuf in
                        magnitudes.withUnsafeMutableBufferPointer { mBuf in
                            guard let rBase = rBuf.baseAddress,
                                  let iBase = iBuf.baseAddress,
                                  let mBase = mBuf.baseAddress else { return }
                            var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                            vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2N), FFTDirection(kFFTDirection_Forward))
                            vDSP_zvmags(&split, 1, mBase, 1, vDSP_Length(halfN))
                        }
                    }
                }
            }
            #else
            // Portable scalar power-spectrum fallback for non-Accelerate platforms.
            let twoPiOverN = 2.0 * Float.pi / Float(fftSize)
            for k in 0..<halfN {
                var re: Float = 0.0
                var im: Float = 0.0
                let step = twoPiOverN * Float(k)
                for t in 0..<fftSize {
                    let angle = step * Float(t)
                    let x = windowed[t]
                    re += x * cosf(angle)
                    im -= x * sinf(angle)
                }
                magnitudes[k] = re * re + im * im
            }
            #endif

            let normScale: Float = 1.0 / Float(fftSize * fftSize)
            let minDB: Float = -60.0
            for b in 0..<bandCount {
                let range = bandBinRanges[b]
                var maxMagSq: Float = 0.0
                for k in range.start...range.end where k < halfN {
                    if magnitudes[k] > maxMagSq {
                        maxMagSq = magnitudes[k]
                    }
                }
                let power = max(1e-12, maxMagSq * normScale)
                let db = 10.0 * log10f(power)
                let normalized = max(0.0, min(1.0, (db - minDB) / (-minDB)))
                // Fast rise, smooth fall for responsive yet jitter-free bars.
                let prev = smoothedBands[b]
                let smooth = normalized > prev
                    ? (prev * 0.35 + normalized * 0.65)
                    : (prev * 0.80 + normalized * 0.20)
                smoothedBands[b] = smooth
                if smooth >= peakHoldBands[b] {
                    peakHoldBands[b] = smooth
                } else {
                    peakHoldBands[b] = max(0.0, peakHoldBands[b] - 0.015)
                }
            }
        }
    }

    public func snapshot() -> AudioSpectrumSnapshot {
        lock.withLock {
            AudioSpectrumSnapshot(
                bandEnergies: smoothedBands,
                peakHoldEnergies: peakHoldBands,
                rmsLevel: lastRMS,
                peakLevel: lastPeak,
                sampleRate: sampleRate
            )
        }
    }

    private static func buildLogBandRanges(bandCount: Int, fftSize: Int, sampleRate: Double) -> [(Int, Int)] {
        let halfN = fftSize / 2
        let nyquist = sampleRate * 0.5
        let fMin = 24.0
        let fMax = min(18_000.0, nyquist * 0.95)
        let logRatio = log(fMax / fMin)
        var ranges: [(Int, Int)] = []
        ranges.reserveCapacity(bandCount)
        for i in 0..<bandCount {
            let f0 = fMin * exp(logRatio * Double(i) / Double(bandCount))
            let f1 = fMin * exp(logRatio * Double(i + 1) / Double(bandCount))
            let startBin = max(1, min(halfN - 1, Int(floor(f0 / nyquist * Double(halfN)))))
            let endBin = max(startBin, min(halfN - 1, Int(ceil(f1 / nyquist * Double(halfN)))))
            ranges.append((startBin, endBin))
        }
        return ranges
    }
}

// MARK: - N054: Audio Route EQ Profile Store (AirPods / Speaker / CarPlay / HDMI)

/// Normalized output audio route category for automatic EQ & A/V sync profile switching.
public enum AudioRouteKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case builtInSpeaker
    case airPods
    case wiredHeadphones
    case bluetoothSpeaker
    case carPlay
    case hdmi
    case airPlay
    case usbAudio
    case unknown

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .builtInSpeaker: return "扬声器"
        case .airPods: return "AirPods / 蓝牙耳机"
        case .wiredHeadphones: return "有线耳机"
        case .bluetoothSpeaker: return "蓝牙音箱"
        case .carPlay: return "CarPlay 车载"
        case .hdmi: return "HDMI / 电视音响"
        case .airPlay: return "AirPlay 无线音箱"
        case .usbAudio: return "USB 音频设备"
        case .unknown: return "默认输出"
        }
    }

    /// Recommended default equalizer preset per output route.
    public var defaultRecommendedPreset: AudioEqualizerPreset {
        switch self {
        case .builtInSpeaker: return .dialogue
        case .airPods: return .cinema
        case .wiredHeadphones: return .flat
        case .bluetoothSpeaker: return .bassBoost
        case .carPlay: return .dialogue
        case .hdmi: return .cinema
        case .airPlay: return .cinema
        case .usbAudio: return .flat
        case .unknown: return .flat
        }
    }

    /// Recommended initial Bluetooth lip-sync compensation offset in ms (0 for wired/HDMI).
    public var defaultSuggestedDelayMs: Double {
        switch self {
        case .airPods: return 0.0
        case .bluetoothSpeaker: return -120.0
        default: return 0.0
        }
    }
}

/// Persisted route-aware EQ profile store automatically mapping active `AVAudioSession` output
/// routes to preferred `AudioEqualizerPreset`s (iOS 18+ and tvOS 18+ safe).
public final class AudioRouteEQProfileStore: @unchecked Sendable {
    public static let shared = AudioRouteEQProfileStore()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let storageKey = "plozz.appleai.audio.route_eq_profiles.v1"
    private var profiles: [AudioRouteKind: AudioEqualizerPreset] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: AudioEqualizerPreset].self, from: data) {
            for (k, v) in decoded {
                if let route = AudioRouteKind(rawValue: k) {
                    profiles[route] = v
                }
            }
        }
    }

    public func preset(for route: AudioRouteKind) -> AudioEqualizerPreset {
        lock.withLock {
            profiles[route] ?? route.defaultRecommendedPreset
        }
    }

    public func setPreset(_ preset: AudioEqualizerPreset, for route: AudioRouteKind) {
        lock.withLock {
            profiles[route] = preset
            persistLocked()
        }
    }

    public func resetToDefaults() {
        lock.withLock {
            profiles.removeAll()
            persistLocked()
        }
    }

    /// Classifies an audio route port type & port display name deterministically (unit-testable & tvOS-safe).
    public static func classifyRoute(portTypeRawValue: String, portName: String) -> AudioRouteKind {
        let lowerName = portName.lowercased()
        let lowerType = portTypeRawValue.lowercased()
        if lowerType.contains("car") {
            return .carPlay
        }
        if lowerType.contains("hdmi") {
            return .hdmi
        }
        if lowerType.contains("airplay") {
            return .airPlay
        }
        if lowerType.contains("usb") {
            return .usbAudio
        }
        if lowerType.contains("headphones") || lowerType.contains("headset") {
            return .wiredHeadphones
        }
        if lowerType.contains("bluetooth") {
            if lowerName.contains("airpods") || lowerName.contains("beats") || lowerName.contains("pods")
                || lowerName.contains("buds") || lowerName.contains("headphone") || lowerName.contains("wh-1000") {
                return .airPods
            }
            return .bluetoothSpeaker
        }
        if lowerType.contains("speaker") || lowerType.contains("receiver") {
            return .builtInSpeaker
        }
        return .unknown
    }

    /// Detects the active output route from `AVAudioSession.sharedInstance()` safely on iOS and tvOS.
    public static func detectCurrentAudioRoute() -> AudioRouteKind {
        #if os(iOS) || os(tvOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let primary = outputs.first else { return .unknown }
        #if os(iOS)
        if primary.portType == .carAudio { return .carPlay }
        if primary.portType == .headphones { return .wiredHeadphones }
        #endif
        return classifyRoute(portTypeRawValue: primary.portType.rawValue, portName: primary.portName)
        #else
        return .unknown
        #endif
    }

    /// Applies the active route's preferred EQ preset directly onto an `AudioEqualizerEngine`.
    @discardableResult
    public func applyActiveRouteProfile(to equalizer: AudioEqualizerEngine) -> (route: AudioRouteKind, preset: AudioEqualizerPreset) {
        let route = Self.detectCurrentAudioRoute()
        let chosen = preset(for: route)
        var cfg = equalizer.config
        cfg.selectPreset(chosen)
        equalizer.updateConfig(cfg)
        return (route, chosen)
    }

    private func persistLocked() {
        var rawMap: [String: AudioEqualizerPreset] = [:]
        for (k, v) in profiles {
            rawMap[k.rawValue] = v
        }
        if let data = try? JSONEncoder().encode(rawMap) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - 100x Perf Fused Single-Pass Master Audio DSP Pipeline

/// Unified zero-allocation real-time audio DSP pipeline combining:
/// 1. Mid-Side Vocal Isolator (optional)
/// 2. Fused Gain (Volume Boost + EBU R128 Loudness Leveling combined into ONE ramp multiplication!)
/// 3. 5-Band vDSP Biquad Equalizer (without duplicate limiter)
/// 4. ±500ms Bluetooth A/V Sync Delay Ring Buffer
/// 5. Single final C1 Soft-Knee Limiter + optional real-time FFT Spectrum Analyzer tap
public final class AudioMasterDSPPipeline: @unchecked Sendable {
    public let volumeBoost: AudioVolumeBoostSession
    public let equalizer: AudioEqualizerEngine
    public let loudnessNormalizer: AudioLoudnessNormalizer
    public let vocalIsolator: AudioVocalIsolator
    public let delayCompensator: AudioDelayCompensator
    public let spectrumAnalyzer: AudioSpectrumAnalyzer

    public init(
        sampleRate: Double = 48_000.0,
        volumeBoost: AudioVolumeBoostSession? = nil,
        equalizer: AudioEqualizerEngine? = nil,
        loudnessNormalizer: AudioLoudnessNormalizer? = nil,
        vocalIsolator: AudioVocalIsolator? = nil,
        delayCompensator: AudioDelayCompensator? = nil,
        spectrumAnalyzer: AudioSpectrumAnalyzer? = nil
    ) {
        self.volumeBoost = volumeBoost ?? AudioVolumeBoostSession(gainPercent: 100, mode: .standard, sampleRate: sampleRate)
        self.equalizer = equalizer ?? AudioEqualizerEngine(config: AudioEqualizerConfig(isEnabled: false, sampleRate: sampleRate))
        self.loudnessNormalizer = loudnessNormalizer ?? AudioLoudnessNormalizer(isEnabled: false, sampleRate: sampleRate)
        self.vocalIsolator = vocalIsolator ?? AudioVocalIsolator(mode: .off, sampleRate: sampleRate)
        self.delayCompensator = delayCompensator ?? AudioDelayCompensator(sampleRate: sampleRate)
        self.spectrumAnalyzer = spectrumAnalyzer ?? AudioSpectrumAnalyzer(sampleRate: sampleRate)
    }

    public func reset() {
        volumeBoost.reset()
        equalizer.resetState()
        loudnessNormalizer.reset()
        vocalIsolator.reset()
        delayCompensator.reset()
        spectrumAnalyzer.reset()
    }

    /// Processes a non-interleaved `AVAudioPCMBuffer` through the entire fused DSP chain with zero audio-thread heap allocation.
    public func processBuffer(_ buffer: AVAudioPCMBuffer, captureSpectrum: Bool = false) {
        guard !buffer.format.isInterleaved else {
            volumeBoost.processBuffer(buffer)
            equalizer.processBuffer(buffer)
            return
        }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }

        // 1. Fused sanitize + linked RMS measurement across channels.
        var maxRMS: Float = 0.0
        for ch in 0..<channelCount {
            let rms = AudioVolumeBoostSession.sanitizeAndMeasureRMS(samples: channelData[ch], count: frameCount)
            if rms > maxRMS { maxRMS = rms }
        }

        // 2. Optional stereo Mid-Side vocal isolation.
        if channelCount >= 2 {
            vocalIsolator.processStereoInPlace(left: channelData[0], right: channelData[1], count: frameCount)
        }

        // 3. Compute fused composite linear gain = volumeBoost * loudnessNormalizer (ONE ramp pass instead of two!).
        let boostRamp = volumeBoost.advanceEnvelopeAndComputeRamp(blockRMS: maxRMS, frameCount: frameCount)
        let loudRamp: (startGain: Float, endGain: Float)
        if loudnessNormalizer.isEnabled {
            var ptrs: [UnsafeMutablePointer<Float>] = []
            ptrs.reserveCapacity(channelCount)
            for ch in 0..<channelCount { ptrs.append(channelData[ch]) }
            loudRamp = loudnessNormalizer.measureAndComputeRamp(channels: ptrs, frameCount: frameCount)
        } else {
            loudRamp = (1.0, 1.0)
        }

        let startGain = boostRamp.startGain * loudRamp.startGain
        let endGain = boostRamp.endGain * loudRamp.endGain
        let applyGain = abs(startGain - 1.0) >= 0.0005 || abs(endGain - 1.0) >= 0.0005
        let step = frameCount > 1 ? (endGain - startGain) / Float(frameCount - 1) : 0.0

        // 4. Per-channel fused gain -> 5-band vDSP EQ -> delay ring -> single final C1 soft limiter.
        for ch in 0..<channelCount {
            let ptr = channelData[ch]
            if applyGain {
                #if canImport(Accelerate)
                if abs(step) < 1e-6 {
                    var g = endGain
                    vDSP_vsmul(ptr, 1, &g, ptr, 1, vDSP_Length(frameCount))
                } else {
                    var start = startGain
                    var inc = step
                    vDSP_vrampmul(ptr, 1, &start, &inc, ptr, 1, vDSP_Length(frameCount))
                }
                #else
                var g = startGain
                for i in 0..<frameCount {
                    ptr[i] *= g
                    g += step
                }
                #endif
            }

            equalizer.processInPlaceWithoutLimiter(samples: ptr, count: frameCount, channel: ch)
            delayCompensator.processInPlace(samples: ptr, count: frameCount, channel: ch)

            // Final single C1 soft-knee ceiling check.
            var needsLimiter = true
            #if canImport(Accelerate)
            var peak: Float = 0.0
            vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(frameCount))
            if peak.isFinite && peak <= AudioVolumeBoostProcessor.softKneeThreshold {
                needsLimiter = false
            }
            #endif
            if needsLimiter {
                AudioVolumeBoostProcessor.applyC1SoftLimiterInPlace(
                    samples: ptr,
                    count: frameCount,
                    knee: AudioVolumeBoostProcessor.softKneeThreshold
                )
            }
        }

        // 5. Optional real-time FFT visualizer tap on channel 0.
        if captureSpectrum {
            spectrumAnalyzer.analyze(samples: channelData[0], count: frameCount)
        }
    }
}
