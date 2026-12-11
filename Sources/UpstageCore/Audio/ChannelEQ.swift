import Foundation

// MARK: - Model

/// Filter shapes a band can take. Logic's Channel EQ fixes band 1 to high pass,
/// band 2 to low shelf, bands 3–6 to parametric bells, band 7 to high shelf and
/// band 8 to low pass; Upstage keeps that default layout but lets any band take
/// any shape, which is the part Logic does not do.
public enum EQBandShape: String, Codable, CaseIterable, Hashable, Sendable {
    case highPass
    case lowShelf
    case peak
    case highShelf
    case lowPass
    case bandPass
    case notch

    public var displayName: String {
        switch self {
        case .highPass: return "High Pass"
        case .lowShelf: return "Low Shelf"
        case .peak: return "Parametric"
        case .highShelf: return "High Shelf"
        case .lowPass: return "Low Pass"
        case .bandPass: return "Band Pass"
        case .notch: return "Notch"
        }
    }

    /// Shapes whose gain field is a slope instead (Logic shows "Slope" there).
    public var usesSlope: Bool { self == .highPass || self == .lowPass }
    public var usesGain: Bool { self == .lowShelf || self == .peak || self == .highShelf }
}

public struct EQBand: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var shape: EQBandShape
    public var enabled: Bool
    /// Hz. 20...20000 in the UI; clamped to the sample rate at design time.
    public var frequency: Double
    /// dB, -30...+30. Ignored by high/low pass, band pass and notch.
    public var gainDB: Double
    /// 0.1...20 like Logic; the engine accepts 0.025...100.
    public var q: Double
    /// dB per octave for high/low pass: 6, 12, 18, 24, 30, 36, 42 or 48.
    public var slopeDBPerOctave: Double

    public init(id: UUID = UUID(), shape: EQBandShape, enabled: Bool = false,
                frequency: Double, gainDB: Double = 0, q: Double = 0.71,
                slopeDBPerOctave: Double = 12) {
        self.id = id
        self.shape = shape
        self.enabled = enabled
        self.frequency = frequency
        self.gainDB = gainDB
        self.q = q
        self.slopeDBPerOctave = slopeDBPerOctave
    }

    public static let frequencyRange: ClosedRange<Double> = 20...20_000
    public static let gainRange: ClosedRange<Double> = -30...30
    public static let qRange: ClosedRange<Double> = 0.1...20
    public static let slopeChoices: [Double] = [6, 12, 18, 24, 30, 36, 42, 48]

    /// The coefficient cascade this band contributes at a sample rate.
    public func coefficients(sampleRate: Double, coupling: EQGainQCoupling) -> [BiquadCoefficients] {
        guard enabled else { return [] }
        let f = frequency
        let effectiveQ = coupling.effectiveQ(q: q, gainDB: shape.usesGain ? gainDB : 0)
        switch shape {
        case .highPass:
            return BiquadDesign.cascade(highPass: true, frequency: f,
                                        slopeDBPerOctave: slopeDBPerOctave, q: q, sampleRate: sampleRate)
        case .lowPass:
            return BiquadDesign.cascade(highPass: false, frequency: f,
                                        slopeDBPerOctave: slopeDBPerOctave, q: q, sampleRate: sampleRate)
        case .lowShelf:
            return [BiquadDesign.lowShelf(frequency: f, gainDB: gainDB, q: effectiveQ, sampleRate: sampleRate)]
        case .highShelf:
            return [BiquadDesign.highShelf(frequency: f, gainDB: gainDB, q: effectiveQ, sampleRate: sampleRate)]
        case .peak:
            return [BiquadDesign.peaking(frequency: f, gainDB: gainDB, q: effectiveQ, sampleRate: sampleRate)]
        case .bandPass:
            return [BiquadDesign.bandPass(frequency: f, q: effectiveQ, sampleRate: sampleRate)]
        case .notch:
            return [BiquadDesign.notch(frequency: f, q: effectiveQ, sampleRate: sampleRate)]
        }
    }
}

/// Logic's Gain-Q coupling: raising the gain of a bell widens its audible skirt, so
/// the Q is nudged up with the gain to keep the perceived bandwidth. The factors here
/// are Upstage's, not read out of Logic.
public enum EQGainQCoupling: String, Codable, CaseIterable, Hashable, Sendable {
    case off, light, medium, strong

    public var factor: Double {
        switch self {
        case .off: return 0
        case .light: return 0.25
        case .medium: return 0.5
        case .strong: return 1
        }
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .light: return "Light"
        case .medium: return "Medium"
        case .strong: return "Strong"
        }
    }

    public func effectiveQ(q: Double, gainDB: Double) -> Double {
        guard factor > 0, abs(gainDB) > 0 else { return q }
        return min(EQBand.qRange.upperBound * 2, q * (1 + factor * abs(gainDB) / 15))
    }
}

public enum EQAnalyzerMode: String, Codable, CaseIterable, Hashable, Sendable {
    case pre, post
    public var displayName: String { self == .pre ? "Pre EQ" : "Post EQ" }
}

public enum EQAnalyzerResolution: String, Codable, CaseIterable, Hashable, Sendable {
    case low, medium, high

    public var fftSize: Int {
        switch self {
        case .low: return 1024
        case .medium: return 2048
        case .high: return 4096
        }
    }

    public var displayName: String {
        switch self {
        case .low: return "Low (1024)"
        case .medium: return "Medium (2048)"
        case .high: return "High (4096)"
        }
    }
}

public struct EQAnalyzerSettings: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var mode: EQAnalyzerMode
    public var resolution: EQAnalyzerResolution
    /// Vertical scale of the graph in dB: Logic offers 12, 30 and 60 dB views.
    public var scaleDB: Double
    /// dB offset applied to the analyser trace only (Logic's Analyzer Range drag).
    public var rangeOffsetDB: Double
    public var peakHold: Bool
    public var decayDBPerSecond: Double

    public init(enabled: Bool = true, mode: EQAnalyzerMode = .post,
                resolution: EQAnalyzerResolution = .medium, scaleDB: Double = 30,
                rangeOffsetDB: Double = 0, peakHold: Bool = true,
                decayDBPerSecond: Double = 24) {
        self.enabled = enabled
        self.mode = mode
        self.resolution = resolution
        self.scaleDB = scaleDB
        self.rangeOffsetDB = rangeOffsetDB
        self.peakHold = peakHold
        self.decayDBPerSecond = decayDBPerSecond
    }

    public static let scaleChoices: [Double] = [12, 30, 60]
}

/// Which part of a stereo signal the EQ touches. Logic's EQs are stereo-only;
/// mid/side and single-side processing is Upstage's addition.
public enum EQChannelMode: String, Codable, CaseIterable, Hashable, Sendable {
    case stereo, left, right, mid, side

    public var displayName: String {
        switch self {
        case .stereo: return "Stereo"
        case .left: return "Left Only"
        case .right: return "Right Only"
        case .mid: return "Mid Only"
        case .side: return "Side Only"
        }
    }
}

public struct ChannelEQSettings: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var bands: [EQBand]
    /// Output gain in dB, -30...+30 (Logic's Gain field, right of the curve).
    public var outputGainDB: Double
    public var gainQCoupling: EQGainQCoupling
    public var analyzer: EQAnalyzerSettings
    /// Zero-phase FIR mode (Logic's separate Linear Phase EQ) with its own latency.
    public var linearPhase: Bool
    /// FIR length in taps when `linearPhase` is on; latency is half of it.
    public var linearPhaseTaps: Int
    public var channelMode: EQChannelMode

    public init(enabled: Bool = true, bands: [EQBand]? = nil, outputGainDB: Double = 0,
                gainQCoupling: EQGainQCoupling = .off,
                analyzer: EQAnalyzerSettings = EQAnalyzerSettings(),
                linearPhase: Bool = false, linearPhaseTaps: Int = 2048,
                channelMode: EQChannelMode = .stereo) {
        self.enabled = enabled
        self.bands = bands ?? ChannelEQSettings.defaultBands()
        self.outputGainDB = outputGainDB
        self.gainQCoupling = gainQCoupling
        self.analyzer = analyzer
        self.linearPhase = linearPhase
        self.linearPhaseTaps = linearPhaseTaps
        self.channelMode = channelMode
    }

    /// Logic's eight-band layout, all bands off so a fresh EQ is flat.
    public static func defaultBands() -> [EQBand] {
        [
            EQBand(shape: .highPass, frequency: 30, q: 0.71, slopeDBPerOctave: 24),
            EQBand(shape: .lowShelf, frequency: 80, gainDB: 0, q: 0.71),
            EQBand(shape: .peak, frequency: 200, gainDB: 0, q: 0.71),
            EQBand(shape: .peak, frequency: 800, gainDB: 0, q: 0.71),
            EQBand(shape: .peak, frequency: 2500, gainDB: 0, q: 0.71),
            EQBand(shape: .peak, frequency: 6000, gainDB: 0, q: 0.71),
            EQBand(shape: .highShelf, frequency: 10_000, gainDB: 0, q: 0.71),
            EQBand(shape: .lowPass, frequency: 18_000, q: 0.71, slopeDBPerOctave: 24),
        ]
    }

    public var isFlat: Bool {
        guard enabled else { return true }
        if abs(outputGainDB) > 1e-9 { return false }
        return !bands.contains { band in
            guard band.enabled else { return false }
            if band.shape.usesGain { return abs(band.gainDB) > 1e-9 }
            return true
        }
    }

    /// Full coefficient cascade for one channel at a sample rate.
    public func coefficients(sampleRate: Double) -> [BiquadCoefficients] {
        guard enabled else { return [] }
        return bands.flatMap { $0.coefficients(sampleRate: sampleRate, coupling: gainQCoupling) }
    }

    /// Magnitude of the whole EQ (bands + output gain) in dB at a frequency in Hz.
    public func magnitudeDB(atFrequency hz: Double, sampleRate: Double) -> Double {
        guard enabled else { return 0 }
        let f = min(max(hz, 0.1), sampleRate / 2 * 0.999) / sampleRate
        var linear = 1.0
        for c in coefficients(sampleRate: sampleRate) {
            linear *= c.magnitude(normalisedFrequency: f)
        }
        return AudioMath.dB(fromLinear: linear) + outputGainDB
    }

    /// Magnitude of a single band in dB, for drawing the per-band curve under the cursor.
    public func magnitudeDB(ofBand index: Int, atFrequency hz: Double, sampleRate: Double) -> Double {
        guard bands.indices.contains(index) else { return 0 }
        let f = min(max(hz, 0.1), sampleRate / 2 * 0.999) / sampleRate
        var linear = 1.0
        for c in bands[index].coefficients(sampleRate: sampleRate, coupling: gainQCoupling) {
            linear *= c.magnitude(normalisedFrequency: f)
        }
        return AudioMath.dB(fromLinear: linear)
    }

    /// Log-spaced curve points for the graph: `(hz, dB)` pairs.
    public func curve(points: Int = 256, from lowHz: Double = 20, to highHz: Double = 20_000,
                      sampleRate: Double) -> [(hz: Double, dB: Double)] {
        guard points > 1 else { return [] }
        let logLow = log10(lowHz), logHigh = log10(highHz)
        return (0..<points).map { i in
            let hz = pow(10, logLow + (logHigh - logLow) * Double(i) / Double(points - 1))
            return (hz, magnitudeDB(atFrequency: hz, sampleRate: sampleRate))
        }
    }
}

// MARK: - Processor

/// Runs a `ChannelEQSettings` over interleaved-by-plane float audio.
///
/// Minimum phase (the default) is a biquad cascade per channel, zero latency.
/// Linear phase converts the same response into a symmetric FIR and convolves it
/// with overlap-add, which costs `linearPhaseTaps / 2` frames of latency; the
/// mixer reports that latency so video stays in sync.
public final class ChannelEQProcessor: AudioEffectProcessing {
    public private(set) var settings: ChannelEQSettings
    public let sampleRate: Double
    public private(set) var channels: Int

    private var chains: [BiquadChain] = []
    private var linear: LinearPhaseFilter?
    private var designedSettings: ChannelEQSettings?

    // The analyser lives with the processor so the UI has one place to read from.
    // The audio thread writes the snapshot under `analyzerLock`; the view reads it.
    private let analyzerLock = NSLock()
    private var analyzer: SpectrumAnalyzer?
    private var analyzerDB: [Double] = []
    private var analyzerPeakDB: [Double] = []
    /// Fixed log-spaced frequency grid the snapshot is reported on.
    public let analyzerGridHz: [Double]
    private static let analyzerPoints = 192

    public init(settings: ChannelEQSettings = ChannelEQSettings(), sampleRate: Double = 48_000, channels: Int = 2) {
        self.settings = settings
        self.sampleRate = sampleRate
        self.channels = channels
        let points = ChannelEQProcessor.analyzerPoints
        let logLow = log10(20.0), logHigh = log10(min(20_000.0, sampleRate / 2))
        analyzerGridHz = (0..<points).map { pow(10, logLow + (logHigh - logLow) * Double($0) / Double(points - 1)) }
        rebuild()
    }

    /// Latest analyser trace: dB per `analyzerGridHz` point, plus the peak-hold trace.
    /// Returns nil until the analyser has run, or when it is switched off.
    public func analyzerSnapshot() -> (db: [Double], peak: [Double])? {
        analyzerLock.lock()
        defer { analyzerLock.unlock() }
        guard !analyzerDB.isEmpty else { return nil }
        return (analyzerDB, analyzerPeakDB)
    }

    public var latencyFrames: Int { linear?.latencyFrames ?? 0 }

    public func update(settings new: ChannelEQSettings) {
        guard new != settings else { return }
        let topologyChanged = new.linearPhase != settings.linearPhase
            || new.linearPhaseTaps != settings.linearPhaseTaps
            || new.bands.count != settings.bands.count
            || zip(new.bands, settings.bands).contains { $0.shape != $1.shape || $0.enabled != $1.enabled }
        settings = new
        if topologyChanged {
            rebuild()
        } else {
            redesign()
        }
    }

    public func setChannels(_ n: Int) {
        guard n != channels, n > 0 else { return }
        channels = n
        rebuild()
    }

    public func reset() {
        for i in 0..<chains.count { chains[i].reset() }
        linear?.reset()
    }

    private func rebuild() {
        let coeffs = settings.coefficients(sampleRate: sampleRate)
        chains = (0..<channels).map { _ in BiquadChain(coeffs) }
        if settings.enabled && settings.linearPhase {
            let taps = PowerOfTwo.atLeast(max(64, min(settings.linearPhaseTaps, 16_384)))
            linear = LinearPhaseFilter(taps: taps, channels: channels,
                                       response: { [settings, sampleRate] hz in
                                           settings.magnitudeDB(atFrequency: hz, sampleRate: sampleRate) - settings.outputGainDB
                                       },
                                       sampleRate: sampleRate)
        } else {
            linear = nil
        }
        designedSettings = settings
    }

    private func redesign() {
        if settings.linearPhase {
            rebuild()
            return
        }
        let coeffs = settings.coefficients(sampleRate: sampleRate)
        for i in 0..<chains.count { chains[i].setCoefficients(coeffs) }
        designedSettings = settings
    }

    /// Process in place. `planes.count` channels of `frames` samples.
    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty else { return }
        if planes.count != channels { setChannels(planes.count) }
        if settings.analyzer.enabled {
            if analyzer == nil || analyzer?.fftSize != settings.analyzer.resolution.fftSize {
                analyzer = SpectrumAnalyzer(fftSize: settings.analyzer.resolution.fftSize,
                                           sampleRate: sampleRate,
                                           decayDBPerSecond: settings.analyzer.decayDBPerSecond)
            }
            if settings.analyzer.mode == .pre { feedAnalyzer(planes: planes, frames: frames) }
        } else if analyzer != nil {
            analyzer = nil
            analyzerLock.lock()
            analyzerDB = []
            analyzerPeakDB = []
            analyzerLock.unlock()
        }
        defer {
            if settings.analyzer.enabled, settings.analyzer.mode == .post {
                feedAnalyzer(planes: planes, frames: frames)
            }
        }
        guard settings.enabled else { return }

        let gain = Float(pow(10, settings.outputGainDB / 20))
        switch settings.channelMode {
        case .stereo:
            for (i, plane) in planes.enumerated() {
                runChain(index: i, plane: plane, frames: frames)
            }
        case .left:
            runChain(index: 0, plane: planes[0], frames: frames)
        case .right:
            if planes.count > 1 { runChain(index: 1, plane: planes[1], frames: frames) }
            else { runChain(index: 0, plane: planes[0], frames: frames) }
        case .mid, .side:
            guard planes.count > 1 else {
                runChain(index: 0, plane: planes[0], frames: frames)
                break
            }
            let l = planes[0], r = planes[1]
            var mid = [Float](repeating: 0, count: frames)
            var side = [Float](repeating: 0, count: frames)
            for f in 0..<frames {
                mid[f] = (l[f] + r[f]) * 0.5
                side[f] = (l[f] - r[f]) * 0.5
            }
            let target = settings.channelMode == .mid ? 0 : 1
            if settings.channelMode == .mid {
                mid.withUnsafeMutableBufferPointer { buf in
                    runChain(index: target, plane: buf.baseAddress!, frames: frames)
                }
            } else {
                side.withUnsafeMutableBufferPointer { buf in
                    runChain(index: target, plane: buf.baseAddress!, frames: frames)
                }
            }
            for f in 0..<frames {
                l[f] = mid[f] + side[f]
                r[f] = mid[f] - side[f]
            }
        }

        if gain != 1 {
            for plane in planes {
                for f in 0..<frames { plane[f] *= gain }
            }
        }
    }

    private func feedAnalyzer(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard let analyzer else { return }
        analyzer.decayDBPerSecond = settings.analyzer.decayDBPerSecond
        analyzer.push(planes: planes, frames: frames)
        let trace = analyzer.trace(points: ChannelEQProcessor.analyzerPoints,
                                   from: analyzerGridHz.first ?? 20,
                                   to: analyzerGridHz.last ?? 20_000)
        let peaks = settings.analyzer.peakHold
            ? analyzer.trace(points: ChannelEQProcessor.analyzerPoints,
                             from: analyzerGridHz.first ?? 20,
                             to: analyzerGridHz.last ?? 20_000, usePeakHold: true)
            : []
        analyzerLock.lock()
        analyzerDB = trace.map { $0.dB + settings.analyzer.rangeOffsetDB }
        analyzerPeakDB = peaks.map { $0.dB + settings.analyzer.rangeOffsetDB }
        analyzerLock.unlock()
    }

    private func runChain(index: Int, plane: UnsafeMutablePointer<Float>, frames: Int) {
        if let linear {
            linear.process(channel: index, plane: plane, frames: frames)
        } else if chains.indices.contains(index) {
            chains[index].process(plane, count: frames)
        }
    }

}
