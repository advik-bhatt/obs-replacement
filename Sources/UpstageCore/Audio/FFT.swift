import Foundation

/// Minimal radix-2 complex FFT (iterative Cooley–Tukey, precomputed twiddles).
///
/// Accelerate's vDSP is faster on Apple silicon, but the analyser and the
/// linear-phase convolver have to run in `UpstageCore`, which is tested on
/// Linux, so the transform lives here and the macOS code calls it. Sizes are
/// powers of two; `FFT` instances are reusable and allocation-free per call.
public final class FFT {
    public let size: Int
    private let levels: Int
    private var cosTable: [Double]
    private var sinTable: [Double]
    private var reversed: [Int]

    public init(size: Int) {
        precondition(size >= 2 && (size & (size - 1)) == 0, "FFT size must be a power of two")
        self.size = size
        levels = Int(log2(Double(size)).rounded())
        let half = size / 2
        cosTable = [Double](repeating: 0, count: half)
        sinTable = [Double](repeating: 0, count: half)
        for i in 0..<half {
            let angle = 2 * Double.pi * Double(i) / Double(size)
            cosTable[i] = cos(angle)
            sinTable[i] = sin(angle)
        }
        reversed = [Int](repeating: 0, count: size)
        for i in 0..<size {
            var x = i
            var r = 0
            for _ in 0..<levels {
                r = (r << 1) | (x & 1)
                x >>= 1
            }
            reversed[i] = r
        }
    }

    /// In-place forward transform. `real`/`imag` must both hold `size` samples.
    public func forward(real: inout [Double], imag: inout [Double]) {
        transform(&real, &imag, inverse: false)
    }

    /// In-place inverse transform, scaled by 1/size so `inverse(forward(x)) == x`.
    public func inverse(real: inout [Double], imag: inout [Double]) {
        transform(&real, &imag, inverse: true)
        let scale = 1 / Double(size)
        for i in 0..<size {
            real[i] *= scale
            imag[i] *= scale
        }
    }

    private func transform(_ real: inout [Double], _ imag: inout [Double], inverse: Bool) {
        precondition(real.count == size && imag.count == size)
        for i in 0..<size {
            let j = reversed[i]
            if j > i {
                real.swapAt(i, j)
                imag.swapAt(i, j)
            }
        }
        var span = 2
        while span <= size {
            let half = span / 2
            let step = size / span
            var start = 0
            while start < size {
                var k = 0
                for i in start..<(start + half) {
                    let c = cosTable[k]
                    let s = inverse ? sinTable[k] : -sinTable[k]
                    let j = i + half
                    let tre = real[j] * c - imag[j] * s
                    let tim = real[j] * s + imag[j] * c
                    real[j] = real[i] - tre
                    imag[j] = imag[i] - tim
                    real[i] += tre
                    imag[i] += tim
                    k += step
                }
                start += span
            }
            span <<= 1
        }
    }

    /// Magnitude spectrum of a real signal, bins `0...size/2`.
    public func magnitudes(real input: [Double]) -> [Double] {
        var re = input
        var im = [Double](repeating: 0, count: size)
        if re.count < size { re.append(contentsOf: [Double](repeating: 0, count: size - re.count)) }
        if re.count > size { re.removeLast(re.count - size) }
        forward(real: &re, imag: &im)
        var out = [Double](repeating: 0, count: size / 2 + 1)
        for i in 0...(size / 2) {
            out[i] = (re[i] * re[i] + im[i] * im[i]).squareRoot()
        }
        return out
    }
}

public enum AudioWindow {
    public static func hann(_ n: Int) -> [Double] {
        guard n > 1 else { return [1] }
        return (0..<n).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n - 1)) }
    }

    /// Periodic Hann, symmetric about `n / 2` rather than `(n - 1) / 2`. A zero-phase
    /// FIR is centred on `n / 2`, so this is the taper that keeps it exactly symmetric.
    public static func hannPeriodic(_ n: Int) -> [Double] {
        guard n > 1 else { return [1] }
        return (0..<n).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(n)) }
    }

    public static func hamming(_ n: Int) -> [Double] {
        guard n > 1 else { return [1] }
        return (0..<n).map { 0.54 - 0.46 * cos(2 * Double.pi * Double($0) / Double(n - 1)) }
    }

    public static func blackmanHarris(_ n: Int) -> [Double] {
        guard n > 1 else { return [1] }
        let a0 = 0.35875, a1 = 0.48829, a2 = 0.14128, a3 = 0.01168
        return (0..<n).map { i in
            let t = 2 * Double.pi * Double(i) / Double(n - 1)
            return a0 - a1 * cos(t) + a2 * cos(2 * t) - a3 * cos(3 * t)
        }
    }

    /// Sum of the window, used to normalise FFT magnitudes back to signal amplitude.
    public static func coherentGain(_ w: [Double]) -> Double {
        guard !w.isEmpty else { return 1 }
        return w.reduce(0, +) / Double(w.count)
    }
}

public enum PowerOfTwo {
    public static func atLeast(_ n: Int) -> Int {
        var v = 1
        while v < n { v <<= 1 }
        return max(2, v)
    }
}
