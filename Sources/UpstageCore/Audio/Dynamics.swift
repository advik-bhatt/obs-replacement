import Foundation

// MARK: - Settings

public struct GainSettings: Codable, Equatable, Hashable, Sendable {
    public var gainDB: Double
    public var invertPhase: Bool
    /// Sum both channels to mono (Logic's Gain plug-in has the same switch).
    public var monoSum: Bool
    public var swapChannels: Bool

    public init(gainDB: Double = 0, invertPhase: Bool = false, monoSum: Bool = false, swapChannels: Bool = false) {
        self.gainDB = gainDB
        self.invertPhase = invertPhase
        self.monoSum = monoSum
        self.swapChannels = swapChannels
    }
}

public enum DynamicsDetection: String, Codable, CaseIterable, Hashable, Sendable {
    case peak, rms
    public var displayName: String { self == .peak ? "Peak" : "RMS" }
}

public struct CompressorSettings: Codable, Equatable, Hashable, Sendable {
    public var thresholdDB: Double
    /// 1 = off, 100 ≈ limiting.
    public var ratio: Double
    public var attackMs: Double
    public var releaseMs: Double
    /// Soft knee width in dB; 0 is hard knee.
    public var kneeDB: Double
    public var makeupDB: Double
    public var autoMakeup: Bool
    public var detection: DynamicsDetection
    public var lookaheadMs: Double
    /// High-pass on the detector only, so bass does not pump the whole mix.
    public var sidechainHighPassHz: Double
    /// 0...1 dry/wet (parallel compression).
    public var mix: Double

    public init(thresholdDB: Double = -18, ratio: Double = 4, attackMs: Double = 10,
                releaseMs: Double = 100, kneeDB: Double = 6, makeupDB: Double = 0,
                autoMakeup: Bool = false, detection: DynamicsDetection = .peak,
                lookaheadMs: Double = 0, sidechainHighPassHz: Double = 0, mix: Double = 1) {
        self.thresholdDB = thresholdDB
        self.ratio = ratio
        self.attackMs = attackMs
        self.releaseMs = releaseMs
        self.kneeDB = kneeDB
        self.makeupDB = makeupDB
        self.autoMakeup = autoMakeup
        self.detection = detection
        self.lookaheadMs = lookaheadMs
        self.sidechainHighPassHz = sidechainHighPassHz
        self.mix = mix
    }
}

public struct NoiseGateSettings: Codable, Equatable, Hashable, Sendable {
    public var openThresholdDB: Double
    /// Gate closes below this; keeping it under the open threshold stops chattering.
    public var closeThresholdDB: Double
    public var attackMs: Double
    public var holdMs: Double
    public var releaseMs: Double
    /// How far down a closed gate pulls the signal (0 = silence, -20 = soft gate).
    public var rangeDB: Double
    public var sidechainHighPassHz: Double
    public var sidechainLowPassHz: Double

    public init(openThresholdDB: Double = -35, closeThresholdDB: Double = -45,
                attackMs: Double = 2, holdMs: Double = 150, releaseMs: Double = 120,
                rangeDB: Double = -60, sidechainHighPassHz: Double = 0,
                sidechainLowPassHz: Double = 0) {
        self.openThresholdDB = openThresholdDB
        self.closeThresholdDB = closeThresholdDB
        self.attackMs = attackMs
        self.holdMs = holdMs
        self.releaseMs = releaseMs
        self.rangeDB = rangeDB
        self.sidechainHighPassHz = sidechainHighPassHz
        self.sidechainLowPassHz = sidechainLowPassHz
    }
}

public struct LimiterSettings: Codable, Equatable, Hashable, Sendable {
    /// True peak ceiling in dB; nothing leaves above it.
    public var ceilingDB: Double
    public var releaseMs: Double
    public var lookaheadMs: Double
    public var inputGainDB: Double

    public init(ceilingDB: Double = -1, releaseMs: Double = 60, lookaheadMs: Double = 3,
                inputGainDB: Double = 0) {
        self.ceilingDB = ceilingDB
        self.releaseMs = releaseMs
        self.lookaheadMs = lookaheadMs
        self.inputGainDB = inputGainDB
    }
}

// MARK: - Helpers

/// One-pole smoothing coefficient for a time constant in milliseconds.
@inline(__always)
func dynamicsCoefficient(ms: Double, sampleRate: Double) -> Double {
    guard ms > 0 else { return 0 }
    return exp(-1 / (max(0.01, ms) / 1000 * sampleRate))
}

/// Per-channel delay line used for lookahead.
struct DelayLine {
    private var buffer: [Float]
    private var index = 0
    private(set) var length: Int

    init(length: Int) {
        self.length = max(0, length)
        buffer = [Float](repeating: 0, count: max(1, self.length))
    }

    mutating func reset() {
        for i in 0..<buffer.count { buffer[i] = 0 }
        index = 0
    }

    @inline(__always)
    mutating func push(_ x: Float) -> Float {
        guard length > 0 else { return x }
        let out = buffer[index]
        buffer[index] = x
        index += 1
        if index >= length { index = 0 }
        return out
    }
}

// MARK: - Processors

public final class GainProcessor: AudioEffectProcessing {
    public var settings: GainSettings
    public init(settings: GainSettings) { self.settings = settings }

    public func reset() {}

    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        var gain = Float(pow(10, settings.gainDB / 20))
        if settings.invertPhase { gain = -gain }
        if settings.swapChannels, planes.count > 1 {
            for f in 0..<frames {
                let l = planes[0][f]
                planes[0][f] = planes[1][f]
                planes[1][f] = l
            }
        }
        if settings.monoSum, planes.count > 1 {
            let scale = 1 / Float(planes.count)
            for f in 0..<frames {
                var sum: Float = 0
                for p in planes { sum += p[f] }
                let v = sum * scale
                for p in planes { p[f] = v }
            }
        }
        if gain != 1 {
            for p in planes {
                for f in 0..<frames { p[f] *= gain }
            }
        }
    }
}

/// Feed-forward compressor with soft knee, peak or RMS detection, optional
/// lookahead, sidechain high pass and dry/wet mix. Stereo-linked: one gain curve
/// drives every channel, so the image does not wander.
public final class CompressorProcessor: AudioEffectProcessing {
    public private(set) var settings: CompressorSettings
    public private(set) var reductionDB: Double = 0
    public let sampleRate: Double

    private var envelope: Double = 0
    private var gainDBState: Double = 0
    private var attackCoef: Double = 0
    private var releaseCoef: Double = 0
    private var rmsCoef: Double = 0
    private var delays: [DelayLine] = []
    private var sidechain: [BiquadState] = []
    private var channels: Int

    public init(settings: CompressorSettings, sampleRate: Double = 48_000, channels: Int = 2) {
        self.settings = settings
        self.sampleRate = sampleRate
        self.channels = channels
        configure()
    }

    public var latencyFrames: Int { Int((settings.lookaheadMs / 1000 * sampleRate).rounded()) }

    public func update(settings new: CompressorSettings) {
        let relayout = new.lookaheadMs != settings.lookaheadMs
        settings = new
        configure(resetDelays: relayout)
    }

    public func reset() {
        envelope = 0
        gainDBState = 0
        reductionDB = 0
        for i in 0..<delays.count { delays[i].reset() }
        for i in 0..<sidechain.count { sidechain[i].reset() }
    }

    private func configure(resetDelays: Bool = true) {
        attackCoef = dynamicsCoefficient(ms: settings.attackMs, sampleRate: sampleRate)
        releaseCoef = dynamicsCoefficient(ms: settings.releaseMs, sampleRate: sampleRate)
        rmsCoef = dynamicsCoefficient(ms: 10, sampleRate: sampleRate)
        if resetDelays {
            delays = (0..<channels).map { _ in DelayLine(length: latencyFrames) }
        }
        let hp = settings.sidechainHighPassHz
        if hp > 20 {
            let c = BiquadDesign.highPass(frequency: hp, q: 0.707, sampleRate: sampleRate)
            sidechain = (0..<channels).map { _ in BiquadState(coefficients: c) }
        } else {
            sidechain = []
        }
    }

    private func setChannels(_ n: Int) {
        guard n != channels else { return }
        channels = n
        configure()
    }

    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty else { return }
        if planes.count != channels { setChannels(planes.count) }
        let threshold = settings.thresholdDB
        let ratio = max(1, settings.ratio)
        let knee = max(0, settings.kneeDB)
        let slope = 1 / ratio - 1
        let autoMakeup = settings.autoMakeup ? -threshold * (1 - 1 / ratio) * 0.6 : 0
        let makeup = pow(10, (settings.makeupDB + autoMakeup) / 20)
        let mix = min(max(settings.mix, 0), 1)
        var maxReduction = 0.0

        for f in 0..<frames {
            // Detector: loudest channel after the optional sidechain filter.
            var detect = 0.0
            for (c, p) in planes.enumerated() {
                var v = Double(p[f])
                if c < sidechain.count { v = sidechain[c].process(v) }
                if settings.detection == .peak {
                    detect = max(detect, abs(v))
                } else {
                    detect = max(detect, v * v)
                }
            }
            if settings.detection == .rms {
                envelope = rmsCoef * envelope + (1 - rmsCoef) * detect
                detect = envelope.squareRoot()
            }
            let levelDB = AudioMath.dB(fromLinear: detect)
            let over = levelDB - threshold
            var targetDB: Double
            if knee > 0 && over > -knee / 2 && over < knee / 2 {
                let x = over + knee / 2
                targetDB = slope * x * x / (2 * knee)
            } else if over >= knee / 2 {
                targetDB = slope * over
            } else {
                targetDB = 0
            }
            // Attack when more reduction is called for, release when less.
            let coef = targetDB < gainDBState ? attackCoef : releaseCoef
            gainDBState = coef * gainDBState + (1 - coef) * targetDB
            if gainDBState < maxReduction { maxReduction = gainDBState }
            let g = Float(pow(10, gainDBState / 20)) * Float(makeup)
            for (c, p) in planes.enumerated() {
                let dry = c < delays.count ? delays[c].push(p[f]) : p[f]
                let wet = dry * g
                p[f] = Float(mix) * wet + Float(1 - mix) * dry
            }
        }
        reductionDB = maxReduction
    }
}

/// Noise gate with hysteresis, hold time and a sidechain band, the same controls
/// OBS's gate and Logic's Noise Gate expose.
public final class NoiseGateProcessor: AudioEffectProcessing {
    public private(set) var settings: NoiseGateSettings
    public private(set) var reductionDB: Double = 0
    public private(set) var isOpen = false
    public let sampleRate: Double

    private var gainDBState: Double
    private var holdCounter = 0
    private var attackCoef: Double = 0
    private var releaseCoef: Double = 0
    private var sidechainHP: [BiquadState] = []
    private var sidechainLP: [BiquadState] = []
    private var channels: Int

    public init(settings: NoiseGateSettings, sampleRate: Double = 48_000, channels: Int = 2) {
        self.settings = settings
        self.sampleRate = sampleRate
        self.channels = channels
        gainDBState = settings.rangeDB
        configure()
    }

    public func update(settings new: NoiseGateSettings) {
        settings = new
        configure()
    }

    public func reset() {
        gainDBState = settings.rangeDB
        holdCounter = 0
        isOpen = false
        for i in 0..<sidechainHP.count { sidechainHP[i].reset() }
        for i in 0..<sidechainLP.count { sidechainLP[i].reset() }
    }

    private func configure() {
        attackCoef = dynamicsCoefficient(ms: settings.attackMs, sampleRate: sampleRate)
        releaseCoef = dynamicsCoefficient(ms: settings.releaseMs, sampleRate: sampleRate)
        if settings.sidechainHighPassHz > 20 {
            let c = BiquadDesign.highPass(frequency: settings.sidechainHighPassHz, q: 0.707, sampleRate: sampleRate)
            sidechainHP = (0..<channels).map { _ in BiquadState(coefficients: c) }
        } else { sidechainHP = [] }
        if settings.sidechainLowPassHz > 20 {
            let c = BiquadDesign.lowPass(frequency: settings.sidechainLowPassHz, q: 0.707, sampleRate: sampleRate)
            sidechainLP = (0..<channels).map { _ in BiquadState(coefficients: c) }
        } else { sidechainLP = [] }
    }

    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty else { return }
        if planes.count != channels {
            channels = planes.count
            configure()
        }
        let holdFrames = Int(settings.holdMs / 1000 * sampleRate)
        let floorDB = settings.rangeDB
        var worst = 0.0
        for f in 0..<frames {
            var detect = 0.0
            for (c, p) in planes.enumerated() {
                var v = Double(p[f])
                if c < sidechainHP.count { v = sidechainHP[c].process(v) }
                if c < sidechainLP.count { v = sidechainLP[c].process(v) }
                detect = max(detect, abs(v))
            }
            let levelDB = AudioMath.dB(fromLinear: detect)
            if levelDB >= settings.openThresholdDB {
                isOpen = true
                holdCounter = holdFrames
            } else if levelDB < settings.closeThresholdDB {
                if holdCounter > 0 { holdCounter -= 1 } else { isOpen = false }
            } else if holdCounter > 0 {
                holdCounter -= 1
            }
            let target = isOpen ? 0.0 : floorDB
            let coef = target > gainDBState ? attackCoef : releaseCoef
            gainDBState = coef * gainDBState + (1 - coef) * target
            if gainDBState < worst { worst = gainDBState }
            let g = Float(pow(10, gainDBState / 20))
            for p in planes { p[f] *= g }
        }
        reductionDB = worst
    }
}

/// Lookahead brickwall limiter: the delayed signal can never exceed the ceiling,
/// because the gain is pulled down before the peak arrives.
public final class LimiterProcessor: AudioEffectProcessing {
    public private(set) var settings: LimiterSettings
    public private(set) var reductionDB: Double = 0
    public let sampleRate: Double

    private var delays: [DelayLine] = []
    private var window: [Double] = []
    private var windowIndex = 0
    private var gainState: Double = 1
    private var releaseCoef: Double = 0
    private var channels: Int

    public init(settings: LimiterSettings, sampleRate: Double = 48_000, channels: Int = 2) {
        self.settings = settings
        self.sampleRate = sampleRate
        self.channels = channels
        configure()
    }

    public var latencyFrames: Int { max(1, Int((settings.lookaheadMs / 1000 * sampleRate).rounded())) }

    public func update(settings new: LimiterSettings) {
        settings = new
        configure()
    }

    public func reset() {
        for i in 0..<delays.count { delays[i].reset() }
        for i in 0..<window.count { window[i] = 0 }
        windowIndex = 0
        gainState = 1
        reductionDB = 0
    }

    private func configure() {
        let n = latencyFrames
        delays = (0..<channels).map { _ in DelayLine(length: n) }
        window = [Double](repeating: 0, count: n)
        windowIndex = 0
        releaseCoef = dynamicsCoefficient(ms: settings.releaseMs, sampleRate: sampleRate)
    }

    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty else { return }
        if planes.count != channels {
            channels = planes.count
            configure()
        }
        let ceiling = pow(10, settings.ceilingDB / 20)
        let inputGain = Float(pow(10, settings.inputGainDB / 20))
        var worst = 0.0
        for f in 0..<frames {
            var peak = 0.0
            for p in planes {
                p[f] *= inputGain
                peak = max(peak, abs(Double(p[f])))
            }
            // Sliding max over the lookahead window.
            window[windowIndex] = peak
            windowIndex = (windowIndex + 1) % max(1, window.count)
            var ahead = 0.0
            for v in window where v > ahead { ahead = v }
            let needed = ahead > ceiling ? ceiling / ahead : 1
            if needed < gainState {
                gainState = needed // instant attack: the peak has not been output yet
            } else {
                gainState = releaseCoef * gainState + (1 - releaseCoef) * needed
            }
            let gdb = AudioMath.dB(fromLinear: gainState)
            if gdb < worst { worst = gdb }
            let g = Float(gainState)
            for (c, p) in planes.enumerated() {
                let delayed = c < delays.count ? delays[c].push(p[f]) : p[f]
                var v = delayed * g
                let limit = Float(ceiling)
                if v > limit { v = limit }
                if v < -limit { v = -limit }
                p[f] = v
            }
        }
        reductionDB = worst
    }
}
