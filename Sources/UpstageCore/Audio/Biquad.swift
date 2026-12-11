import Foundation

/// Normalised biquad coefficients for `y[n] = b0 x[n] + b1 x[n-1] + b2 x[n-2] - a1 y[n-1] - a2 y[n-2]`.
///
/// The design functions follow the Audio EQ Cookbook (Robert Bristow-Johnson),
/// the same bilinear-transform forms used by every open-source EQ worth copying
/// (SoX, Pure Data, JUCE, Web Audio). A first-order section is expressed as a
/// biquad with `b2 == a2 == 0` so one cascade type covers 6 dB/oct slopes too.
public struct BiquadCoefficients: Equatable, Sendable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    /// Unity gain, no filtering.
    public static let identity = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// Complex magnitude of the transfer function at a normalised frequency (cycles/sample, 0...0.5).
    public func magnitude(normalisedFrequency f: Double) -> Double {
        let w = 2 * Double.pi * f
        let cosw = cos(w), sinw = sin(w)
        let cos2w = cos(2 * w), sin2w = sin(2 * w)
        let numRe = b0 + b1 * cosw + b2 * cos2w
        let numIm = -(b1 * sinw + b2 * sin2w)
        let denRe = 1 + a1 * cosw + a2 * cos2w
        let denIm = -(a1 * sinw + a2 * sin2w)
        let num = (numRe * numRe + numIm * numIm).squareRoot()
        let den = (denRe * denRe + denIm * denIm).squareRoot()
        guard den > 0 else { return 0 }
        return num / den
    }

    public func magnitudeDB(normalisedFrequency f: Double) -> Double {
        AudioMath.dB(fromLinear: magnitude(normalisedFrequency: f))
    }

    /// True when every coefficient is finite and the poles are inside the unit circle.
    public var isStable: Bool {
        guard b0.isFinite, b1.isFinite, b2.isFinite, a1.isFinite, a2.isFinite else { return false }
        // Jury stability test for a second-order denominator 1 + a1 z^-1 + a2 z^-2.
        return abs(a2) < 1 && abs(a1) < 1 + a2
    }
}

public enum BiquadDesign {
    /// Clamp a frequency into the usable band for a sample rate (DC and Nyquist both blow up the bilinear forms).
    public static func clampFrequency(_ f: Double, sampleRate: Double) -> Double {
        let nyquist = sampleRate / 2
        return min(max(f, 1), nyquist * 0.999)
    }

    public static func clampQ(_ q: Double) -> Double { min(max(q, 0.025), 100) }

    private struct Common {
        let w0: Double
        let cosw0: Double
        let alpha: Double
    }

    private static func common(frequency: Double, q: Double, sampleRate: Double) -> Common {
        let f = clampFrequency(frequency, sampleRate: sampleRate)
        let w0 = 2 * Double.pi * f / sampleRate
        return Common(w0: w0, cosw0: cos(w0), alpha: sin(w0) / (2 * clampQ(q)))
    }

    private static func normalise(b0: Double, b1: Double, b2: Double,
                                  a0: Double, a1: Double, a2: Double) -> BiquadCoefficients {
        guard a0 != 0, a0.isFinite else { return .identity }
        let c = BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
        return c.isStable ? c : .identity
    }

    public static func lowPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        let b1 = 1 - c.cosw0
        return normalise(b0: b1 / 2, b1: b1, b2: b1 / 2,
                         a0: 1 + c.alpha, a1: -2 * c.cosw0, a2: 1 - c.alpha)
    }

    public static func highPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        let b0 = (1 + c.cosw0) / 2
        return normalise(b0: b0, b1: -(1 + c.cosw0), b2: b0,
                         a0: 1 + c.alpha, a1: -2 * c.cosw0, a2: 1 - c.alpha)
    }

    /// First-order low pass (6 dB/oct), bilinear transform of `1/(1 + s/w)`.
    public static func lowPassFirstOrder(frequency: Double, sampleRate: Double) -> BiquadCoefficients {
        let f = clampFrequency(frequency, sampleRate: sampleRate)
        let w = tan(Double.pi * f / sampleRate)
        let d = 1 + w
        return BiquadCoefficients(b0: w / d, b1: w / d, b2: 0, a1: (w - 1) / d, a2: 0)
    }

    /// First-order high pass (6 dB/oct).
    public static func highPassFirstOrder(frequency: Double, sampleRate: Double) -> BiquadCoefficients {
        let f = clampFrequency(frequency, sampleRate: sampleRate)
        let w = tan(Double.pi * f / sampleRate)
        let d = 1 + w
        return BiquadCoefficients(b0: 1 / d, b1: -1 / d, b2: 0, a1: (w - 1) / d, a2: 0)
    }

    public static func peaking(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard abs(gainDB) > 1e-9 else { return .identity }
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        let a = pow(10, gainDB / 40)
        return normalise(b0: 1 + c.alpha * a, b1: -2 * c.cosw0, b2: 1 - c.alpha * a,
                         a0: 1 + c.alpha / a, a1: -2 * c.cosw0, a2: 1 - c.alpha / a)
    }

    public static func lowShelf(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard abs(gainDB) > 1e-9 else { return .identity }
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        let a = pow(10, gainDB / 40)
        let sqA2alpha = 2 * a.squareRoot() * c.alpha
        return normalise(
            b0: a * ((a + 1) - (a - 1) * c.cosw0 + sqA2alpha),
            b1: 2 * a * ((a - 1) - (a + 1) * c.cosw0),
            b2: a * ((a + 1) - (a - 1) * c.cosw0 - sqA2alpha),
            a0: (a + 1) + (a - 1) * c.cosw0 + sqA2alpha,
            a1: -2 * ((a - 1) + (a + 1) * c.cosw0),
            a2: (a + 1) + (a - 1) * c.cosw0 - sqA2alpha)
    }

    public static func highShelf(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        guard abs(gainDB) > 1e-9 else { return .identity }
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        let a = pow(10, gainDB / 40)
        let sqA2alpha = 2 * a.squareRoot() * c.alpha
        return normalise(
            b0: a * ((a + 1) + (a - 1) * c.cosw0 + sqA2alpha),
            b1: -2 * a * ((a - 1) + (a + 1) * c.cosw0),
            b2: a * ((a + 1) + (a - 1) * c.cosw0 - sqA2alpha),
            a0: (a + 1) - (a - 1) * c.cosw0 + sqA2alpha,
            a1: 2 * ((a - 1) - (a + 1) * c.cosw0),
            a2: (a + 1) - (a - 1) * c.cosw0 - sqA2alpha)
    }

    /// Constant skirt-gain band pass normalised to 0 dB at the centre frequency.
    public static func bandPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        return normalise(b0: c.alpha, b1: 0, b2: -c.alpha,
                         a0: 1 + c.alpha, a1: -2 * c.cosw0, a2: 1 - c.alpha)
    }

    public static func notch(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        return normalise(b0: 1, b1: -2 * c.cosw0, b2: 1,
                         a0: 1 + c.alpha, a1: -2 * c.cosw0, a2: 1 - c.alpha)
    }

    public static func allPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let c = common(frequency: frequency, q: q, sampleRate: sampleRate)
        return normalise(b0: 1 - c.alpha, b1: -2 * c.cosw0, b2: 1 + c.alpha,
                         a0: 1 + c.alpha, a1: -2 * c.cosw0, a2: 1 - c.alpha)
    }

    /// Q values of the second-order sections of a Butterworth filter of this order,
    /// plus whether a leading first-order section is needed (odd orders).
    public static func butterworthSections(order: Int) -> (firstOrder: Bool, qs: [Double]) {
        let n = min(max(order, 1), 16)
        if n == 1 { return (true, []) }
        if n % 2 == 0 {
            let m = n / 2
            let qs = (0..<m).map { i in 1 / (2 * cos(Double(2 * i + 1) * Double.pi / Double(2 * n))) }
            return (false, qs)
        } else {
            let m = (n - 1) / 2
            let qs = (0..<m).map { i in 1 / (2 * cos(Double(i + 1) * Double.pi / Double(n))) }
            return (true, qs)
        }
    }

    /// Cascade of sections giving a Butterworth roll-off of `slopeDBPerOctave` (6...96 in 6 dB steps).
    public static func cascade(highPass: Bool, frequency: Double, slopeDBPerOctave: Double,
                               sampleRate: Double) -> [BiquadCoefficients] {
        let order = max(1, Int((slopeDBPerOctave / 6).rounded()))
        let layout = butterworthSections(order: order)
        var out: [BiquadCoefficients] = []
        if layout.firstOrder {
            out.append(highPass
                ? highPassFirstOrder(frequency: frequency, sampleRate: sampleRate)
                : lowPassFirstOrder(frequency: frequency, sampleRate: sampleRate))
        }
        for q in layout.qs {
            out.append(highPass
                ? self.highPass(frequency: frequency, q: q, sampleRate: sampleRate)
                : self.lowPass(frequency: frequency, q: q, sampleRate: sampleRate))
        }
        return out
    }

    /// Resonant single-section slope (Logic's band 1/8 behave this way when Q is raised): a
    /// 12 dB/oct section keeps its Q, higher orders stay Butterworth but take the Q on the
    /// section nearest the corner so a raised Q still produces the usual peak.
    public static func cascade(highPass: Bool, frequency: Double, slopeDBPerOctave: Double,
                               q: Double, sampleRate: Double) -> [BiquadCoefficients] {
        var sections = cascade(highPass: highPass, frequency: frequency,
                               slopeDBPerOctave: slopeDBPerOctave, sampleRate: sampleRate)
        let resonance = clampQ(q)
        guard resonance > 0.7072, !sections.isEmpty else { return sections }
        // Replace the lowest-Q second-order section with one at the requested Q.
        let order = max(1, Int((slopeDBPerOctave / 6).rounded()))
        let layout = butterworthSections(order: order)
        guard !layout.qs.isEmpty else { return sections }
        let index = layout.firstOrder ? 1 : 0
        sections[index] = highPass
            ? self.highPass(frequency: frequency, q: resonance, sampleRate: sampleRate)
            : self.lowPass(frequency: frequency, q: resonance, sampleRate: sampleRate)
        return sections
    }
}

/// Transposed direct form II biquad state: two registers, good numerical behaviour at low frequencies.
public struct BiquadState {
    public var coefficients: BiquadCoefficients
    private var z1: Double = 0
    private var z2: Double = 0

    public init(coefficients: BiquadCoefficients = .identity) {
        self.coefficients = coefficients
    }

    public mutating func reset() {
        z1 = 0
        z2 = 0
    }

    @inline(__always)
    public mutating func process(_ x: Double) -> Double {
        let c = coefficients
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        if !y.isFinite {
            reset()
            return 0
        }
        return y
    }

    /// Swap coefficients without a click: the state registers are kept, which is what every
    /// real-time EQ does for small parameter moves.
    public mutating func setCoefficients(_ c: BiquadCoefficients) {
        coefficients = c
    }

    public mutating func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            samples[i] = Float(process(Double(samples[i])))
        }
    }
}

/// A cascade of biquads applied to one channel.
public struct BiquadChain {
    public private(set) var sections: [BiquadState]

    public init(_ coefficients: [BiquadCoefficients] = []) {
        sections = coefficients.map { BiquadState(coefficients: $0) }
    }

    public var isEmpty: Bool { sections.isEmpty }

    public mutating func setCoefficients(_ coefficients: [BiquadCoefficients]) {
        if sections.count == coefficients.count {
            for i in 0..<sections.count { sections[i].setCoefficients(coefficients[i]) }
        } else {
            // A different section count means a different topology; start clean.
            sections = coefficients.map { BiquadState(coefficients: $0) }
        }
    }

    public mutating func reset() {
        for i in 0..<sections.count { sections[i].reset() }
    }

    @inline(__always)
    public mutating func process(_ x: Double) -> Double {
        var v = x
        for i in 0..<sections.count { v = sections[i].process(v) }
        return v
    }

    public mutating func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard !sections.isEmpty else { return }
        for i in 0..<count {
            samples[i] = Float(process(Double(samples[i])))
        }
    }
}
