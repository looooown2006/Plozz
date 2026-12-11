import Foundation
import AVFoundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Built-in 5-band equalizer presets tuned for video playback.
public enum AudioEqualizerPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case flat = "flat"
    case cinema = "cinema"
    case dialogue = "dialogue"
    case night = "night"
    case bassBoost = "bassBoost"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .flat: return "原声平坦"
        case .cinema: return "影院环绕"
        case .dialogue: return "人声清晰"
        case .night: return "夜间模式"
        case .bassBoost: return "低音增强"
        case .custom: return "自定义"
        }
    }

    /// Default 5-band gains in dB at [60 Hz, 230 Hz, 910 Hz, 3.6 kHz, 14 kHz].
    public var defaultBandGainsDB: [Float] {
        switch self {
        case .flat:      return [0.0, 0.0, 0.0, 0.0, 0.0]
        case .cinema:    return [3.5, 1.5, -0.5, 2.0, 3.0]
        case .dialogue:  return [-3.0, -1.0, 3.5, 4.5, 1.0]
        case .night:     return [-5.0, -1.5, 2.5, 3.0, -2.5]
        case .bassBoost: return [6.5, 4.0, 0.0, -0.5, 1.0]
        case .custom:    return [0.0, 0.0, 0.0, 0.0, 0.0]
        }
    }
}

/// Metadata and gain parameters for one equalizer frequency band.
public struct AudioEqualizerBand: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let frequencyHz: Float
    public var gainDB: Float
    public let qFactor: Float
    public let label: String

    public init(id: Int, frequencyHz: Float, gainDB: Float, qFactor: Float, label: String) {
        self.id = id
        self.frequencyHz = max(20.0, min(20_000.0, frequencyHz.isFinite ? frequencyHz : 1000.0))
        self.gainDB = max(-12.0, min(12.0, gainDB.isFinite ? gainDB : 0.0))
        self.qFactor = max(0.3, min(10.0, qFactor.isFinite ? qFactor : 1.0))
        self.label = label
    }

    public static let defaultFrequencies: [(Float, Float, String)] = [
        (60.0, 0.707, "60Hz"),
        (230.0, 1.0, "230Hz"),
        (910.0, 1.0, "910Hz"),
        (3600.0, 1.1, "3.6kHz"),
        (14000.0, 0.707, "14kHz")
    ]
}

/// Sendable configuration for the 5-band audio equalizer.
public struct AudioEqualizerConfig: Codable, Equatable, Sendable {
    public static let bandCount = 5

    public var isEnabled: Bool
    public var preset: AudioEqualizerPreset
    public var bandGainsDB: [Float]
    public var preampDB: Float
    public var sampleRate: Double

    public init(
        isEnabled: Bool = true,
        preset: AudioEqualizerPreset = .flat,
        bandGainsDB: [Float]? = nil,
        preampDB: Float = 0.0,
        sampleRate: Double = 48_000.0
    ) {
        self.isEnabled = isEnabled
        self.preset = preset
        let sourceGains = bandGainsDB ?? preset.defaultBandGainsDB
        self.bandGainsDB = Self.normalizedGains(sourceGains)
        self.preampDB = max(-12.0, min(12.0, preampDB.isFinite ? preampDB : 0.0))
        self.sampleRate = (sampleRate.isFinite && sampleRate >= 8_000.0 && sampleRate <= 384_000.0) ? sampleRate : 48_000.0
    }

    public var bands: [AudioEqualizerBand] {
        AudioEqualizerBand.defaultFrequencies.enumerated().map { idx, spec in
            let gain = idx < bandGainsDB.count ? bandGainsDB[idx] : 0.0
            return AudioEqualizerBand(
                id: idx,
                frequencyHz: spec.0,
                gainDB: gain,
                qFactor: spec.1,
                label: spec.2
            )
        }
    }

    public mutating func selectPreset(_ newPreset: AudioEqualizerPreset) {
        preset = newPreset
        if newPreset != .custom {
            bandGainsDB = newPreset.defaultBandGainsDB
        }
    }

    public mutating func setGainDB(_ gainDB: Float, forBand index: Int) {
        guard index >= 0 && index < Self.bandCount else { return }
        if bandGainsDB.count < Self.bandCount {
            bandGainsDB = Self.normalizedGains(bandGainsDB)
        }
        bandGainsDB[index] = max(-12.0, min(12.0, gainDB.isFinite ? gainDB : 0.0))
        preset = .custom
    }

    public var isUnityPassThrough: Bool {
        guard isEnabled else { return true }
        if abs(preampDB) > 0.01 { return false }
        return bandGainsDB.allSatisfy { abs($0) <= 0.01 }
    }

    private static func normalizedGains(_ raw: [Float]) -> [Float] {
        var result = [Float](repeating: 0.0, count: bandCount)
        for i in 0..<min(raw.count, bandCount) {
            let value = raw[i]
            result[i] = max(-12.0, min(12.0, value.isFinite ? value : 0.0))
        }
        return result
    }
}

/// Real-time 5-band cascaded biquad equalizer accelerated via Accelerate `vDSP_biquad`
/// with scalar fallback, NaN/Inf sanitization, and smooth soft-limiting headroom protection.
public final class AudioEqualizerEngine: @unchecked Sendable {
    private struct BiquadSection {
        var b0: Double
        var b1: Double
        var b2: Double
        var a1: Double
        var a2: Double
    }

    private let lock = NSLock()
    private var _config: AudioEqualizerConfig
    private var sections: [BiquadSection] = []
    private var channelDelays: [[Float]] = []
    private var scratch: [Float] = []

    #if canImport(Accelerate)
    private var vdspSetup: vDSP_biquad_Setup?
    #endif

    public init(config: AudioEqualizerConfig = AudioEqualizerConfig()) {
        self._config = config
        rebuildFiltersLocked()
    }

    deinit {
        #if canImport(Accelerate)
        if let setup = vdspSetup {
            vDSP_biquad_DestroySetup(setup)
            vdspSetup = nil
        }
        #endif
    }

    public var config: AudioEqualizerConfig {
        lock.withLock { _config }
    }

    /// Updates equalizer configuration and recalculates RBJ biquad filter coefficients.
    public func updateConfig(_ newConfig: AudioEqualizerConfig) {
        lock.withLock {
            let sampleRateChanged = abs(_config.sampleRate - newConfig.sampleRate) > 1.0
            _config = newConfig
            rebuildFiltersLocked()
            if sampleRateChanged {
                resetDelayLinesLocked()
            }
        }
    }

    /// Clears internal IIR filter delay lines (call on seek or stream discontinuity).
    public func resetState() {
        lock.withLock {
            resetDelayLinesLocked()
        }
    }

    /// Applies the current 5-band configuration to an `AVAudioUnitEQ` node for AVAudioEngine pipelines.
    public func apply(to eqNode: AVAudioUnitEQ) {
        let snapshot = config
        eqNode.bypass = !snapshot.isEnabled
        eqNode.globalGain = snapshot.preampDB
        let bands = snapshot.bands
        let count = min(eqNode.bands.count, bands.count)
        for i in 0..<count {
            let target = eqNode.bands[i]
            let spec = bands[i]
            if i == 0 {
                target.filterType = .lowShelf
            } else if i == bands.count - 1 {
                target.filterType = .highShelf
            } else {
                target.filterType = .parametric
            }
            target.frequency = spec.frequencyHz
            target.bandwidth = max(0.3, 1.4 / spec.qFactor)
            target.gain = spec.gainDB
            target.bypass = !snapshot.isEnabled || abs(spec.gainDB) <= 0.01
        }
    }

    /// Processes a single mono float PCM buffer in-place (channel index 0 by default).
    public func processInPlace(samples: UnsafeMutablePointer<Float>, count: Int, channel: Int = 0) {
        guard count > 0, channel >= 0 else { return }
        lock.withLock {
            sanitizeInPlace(samples: samples, count: count)
            guard !_config.isUnityPassThrough else { return }
            ensureDelayLinesLocked(channelCount: channel + 1)
            processChannelLocked(samples: samples, count: count, channel: channel)
        }
    }

    /// Processes an `AVAudioPCMBuffer` (non-interleaved float32) in-place across all channels.
    public func processBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return }
        let sampleRate = buffer.format.sampleRate
        lock.withLock {
            if sampleRate.isFinite, sampleRate >= 8_000.0, abs(sampleRate - _config.sampleRate) > 1.0 {
                _config.sampleRate = sampleRate
                rebuildFiltersLocked()
                resetDelayLinesLocked()
            }
            ensureDelayLinesLocked(channelCount: channelCount)
            for ch in 0..<channelCount {
                let ptr = channelData[ch]
                sanitizeInPlace(samples: ptr, count: frameCount)
                guard !_config.isUnityPassThrough else { continue }
                processChannelLocked(samples: ptr, count: frameCount, channel: ch)
            }
        }
    }

    /// Computes normalized biquad coefficients `[b0, b1, b2, a1, a2]` for each of the 5 bands (useful for diagnostics/tests).
    public func currentCoefficients() -> [[Double]] {
        lock.withLock {
            sections.map { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        }
    }

    // MARK: - Internal DSP

    private func ensureDelayLinesLocked(channelCount: Int) {
        let requiredDelayLen = 2 * AudioEqualizerConfig.bandCount + 2
        while channelDelays.count < channelCount {
            channelDelays.append([Float](repeating: 0.0, count: requiredDelayLen))
        }
    }

    private func resetDelayLinesLocked() {
        for idx in channelDelays.indices {
            for j in channelDelays[idx].indices {
                channelDelays[idx][j] = 0.0
            }
        }
    }

    private func rebuildFiltersLocked() {
        let fs = _config.sampleRate
        let bands = _config.bands
        var built: [BiquadSection] = []
        built.reserveCapacity(bands.count)

        for (index, band) in bands.enumerated() {
            let section: BiquadSection
            if abs(band.gainDB) <= 0.01 {
                section = BiquadSection(b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0)
            } else if index == 0 {
                section = Self.makeLowShelf(freq: Double(band.frequencyHz), gainDB: Double(band.gainDB), q: Double(band.qFactor), sampleRate: fs)
            } else if index == bands.count - 1 {
                section = Self.makeHighShelf(freq: Double(band.frequencyHz), gainDB: Double(band.gainDB), q: Double(band.qFactor), sampleRate: fs)
            } else {
                section = Self.makePeakingEQ(freq: Double(band.frequencyHz), gainDB: Double(band.gainDB), q: Double(band.qFactor), sampleRate: fs)
            }
            built.append(section)
        }
        sections = built

        #if canImport(Accelerate)
        if let existing = vdspSetup {
            vDSP_biquad_DestroySetup(existing)
            vdspSetup = nil
        }
        var flatCoeffs: [Double] = []
        flatCoeffs.reserveCapacity(built.count * 5)
        for s in built {
            flatCoeffs.append(contentsOf: [s.b0, s.b1, s.b2, s.a1, s.a2])
        }
        vdspSetup = flatCoeffs.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return vDSP_biquad_CreateSetup(base, vDSP_Length(built.count))
        }
        #endif
    }

    private func processChannelLocked(samples: UnsafeMutablePointer<Float>, count: Int, channel: Int) {
        let preampLinear = powf(10.0, _config.preampDB / 20.0)
        if abs(preampLinear - 1.0) > 0.0005 {
            #if canImport(Accelerate)
            var gain = preampLinear
            vDSP_vsmul(samples, 1, &gain, samples, 1, vDSP_Length(count))
            #else
            for i in 0..<count {
                samples[i] *= preampLinear
            }
            #endif
        }

        #if canImport(Accelerate)
        if let setup = vdspSetup {
            if scratch.count < count {
                scratch = [Float](repeating: 0.0, count: count)
            }
            scratch.withUnsafeMutableBufferPointer { outBuf in
                guard let outBase = outBuf.baseAddress else { return }
                channelDelays[channel].withUnsafeMutableBufferPointer { delayBuf in
                    guard let delayBase = delayBuf.baseAddress else { return }
                    vDSP_biquad(
                        setup,
                        delayBase,
                        samples,
                        1,
                        outBase,
                        1,
                        vDSP_Length(count)
                    )
                }
                samples.update(from: outBase, count: count)
            }
        } else {
            processScalarBiquadsLocked(samples: samples, count: count, channel: channel)
        }
        #else
        processScalarBiquadsLocked(samples: samples, count: count, channel: channel)
        #endif

        // Guard against any numerical divergence and apply C1 soft-clipping ceiling above 0.92.
        var delayPoisoned = false
        for d in channelDelays[channel] where !d.isFinite {
            delayPoisoned = true
            break
        }
        if delayPoisoned {
            for j in channelDelays[channel].indices {
                channelDelays[channel][j] = 0.0
            }
        }

        let knee: Float = 0.92
        let headroom: Float = 1.0 - knee
        for i in 0..<count {
            let x = samples[i]
            if !x.isFinite {
                samples[i] = x.isNaN ? 0.0 : (x.sign == .minus ? -1.0 : 1.0)
            } else if abs(x) > knee {
                let sign: Float = x < 0 ? -1.0 : 1.0
                samples[i] = sign * (knee + headroom * tanhf((abs(x) - knee) / headroom))
            }
        }
    }

    private func processScalarBiquadsLocked(samples: UnsafeMutablePointer<Float>, count: Int, channel: Int) {
        // Direct Form II Transposed per band using channelDelays[channel] (2 states per band).
        for (bandIdx, s) in sections.enumerated() {
            let b0 = Float(s.b0)
            let b1 = Float(s.b1)
            let b2 = Float(s.b2)
            let a1 = Float(s.a1)
            let a2 = Float(s.a2)
            var z1 = channelDelays[channel][bandIdx * 2]
            var z2 = channelDelays[channel][bandIdx * 2 + 1]
            for i in 0..<count {
                let x = samples[i]
                let y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b2 * x - a2 * y
                samples[i] = y
            }
            channelDelays[channel][bandIdx * 2] = z1
            channelDelays[channel][bandIdx * 2 + 1] = z2
        }
    }

    private func sanitizeInPlace(samples: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            let s = samples[i]
            if !s.isFinite {
                samples[i] = s.isNaN ? 0.0 : (s.sign == .minus ? -1.0 : 1.0)
            }
        }
    }

    // MARK: - RBJ Audio EQ Cookbook Coefficients

    private static func makePeakingEQ(freq: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadSection {
        let clampedFreq = min(freq, sampleRate * 0.45)
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.3, q))

        let b0 = 1.0 + alpha * a
        let b1 = -2.0 * cosW0
        let b2 = 1.0 - alpha * a
        let a0 = 1.0 + alpha / a
        let a1 = -2.0 * cosW0
        let a2 = 1.0 - alpha / a

        return BiquadSection(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func makeLowShelf(freq: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadSection {
        let clampedFreq = min(freq, sampleRate * 0.45)
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.3, q))
        let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

        let b0 = a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha)
        let b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)
        let b2 = a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha)
        let a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha
        let a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW0)
        let a2 = (a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha

        return BiquadSection(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func makeHighShelf(freq: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadSection {
        let clampedFreq = min(freq, sampleRate * 0.45)
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.3, q))
        let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha

        let b0 = a * ((a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha)
        let b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosW0)
        let b2 = a * ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha)
        let a0 = (a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha
        let a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosW0)
        let a2 = (a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha

        return BiquadSection(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}
