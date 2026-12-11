import Foundation

/// Real-time spectrum analyser for the EQ display: Hann-windowed FFT with 50 %
/// overlap, per-bin decay and peak hold, read by the UI at frame rate.
public final class SpectrumAnalyzer {
    public let fftSize: Int
    public let sampleRate: Double
    public private(set) var binsDB: [Double]
    public private(set) var peakDB: [Double]
    public var decayDBPerSecond: Double
    public var peakHoldSeconds: Double = 2

    private let fft: FFT
    private let window: [Double]
    private let windowGain: Double
    private var ring: [Double]
    private var writeIndex = 0
    private var sinceLastFrame = 0
    private var peakAge: [Double]

    public init(fftSize: Int = 2048, sampleRate: Double = 48_000, decayDBPerSecond: Double = 24) {
        let n = PowerOfTwo.atLeast(max(64, fftSize))
        self.fftSize = n
        self.sampleRate = sampleRate
        self.decayDBPerSecond = decayDBPerSecond
        fft = FFT(size: n)
        window = AudioWindow.hann(n)
        windowGain = AudioWindow.coherentGain(window)
        ring = [Double](repeating: 0, count: n)
        binsDB = [Double](repeating: AudioMath.silenceDB, count: n / 2 + 1)
        peakDB = [Double](repeating: AudioMath.silenceDB, count: n / 2 + 1)
        peakAge = [Double](repeating: 0, count: n / 2 + 1)
    }

    public func reset() {
        ring = [Double](repeating: 0, count: fftSize)
        writeIndex = 0
        sinceLastFrame = 0
        binsDB = [Double](repeating: AudioMath.silenceDB, count: fftSize / 2 + 1)
        peakDB = binsDB
        peakAge = [Double](repeating: 0, count: fftSize / 2 + 1)
    }

    /// Feed a block. Channels are summed to mono (what Logic's analyser shows for a stereo track).
    public func push(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty else { return }
        let scale = 1.0 / Double(planes.count)
        for f in 0..<frames {
            var sum = 0.0
            for p in planes { sum += Double(p[f]) }
            ring[writeIndex] = sum * scale
            writeIndex = (writeIndex + 1) % fftSize
            sinceLastFrame += 1
        }
        let hop = fftSize / 2
        while sinceLastFrame >= hop {
            sinceLastFrame -= hop
            analyse(elapsed: Double(hop) / sampleRate)
        }
    }

    public func push(_ samples: [Float]) {
        var copy = samples
        copy.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            push(planes: [base], frames: buf.count)
        }
    }

    private func analyse(elapsed: Double) {
        var re = [Double](repeating: 0, count: fftSize)
        var im = [Double](repeating: 0, count: fftSize)
        for i in 0..<fftSize {
            let idx = (writeIndex + i) % fftSize
            re[i] = ring[idx] * window[i]
        }
        fft.forward(real: &re, imag: &im)
        let norm = 2.0 / (Double(fftSize) * windowGain)
        let fall = decayDBPerSecond * elapsed
        for k in 0...(fftSize / 2) {
            let mag = (re[k] * re[k] + im[k] * im[k]).squareRoot() * norm
            let db = AudioMath.dB(fromLinear: mag)
            let fallen = max(AudioMath.silenceDB, binsDB[k] - fall)
            binsDB[k] = max(fallen, db)
            if db >= peakDB[k] {
                peakDB[k] = db
                peakAge[k] = 0
            } else {
                peakAge[k] += elapsed
                if peakAge[k] > peakHoldSeconds {
                    peakDB[k] = max(AudioMath.silenceDB, peakDB[k] - fall)
                }
            }
        }
    }

    public func frequency(ofBin k: Int) -> Double {
        Double(k) * sampleRate / Double(fftSize)
    }

    /// Log-spaced trace for drawing: `count` points between `lowHz` and `highHz`,
    /// each the loudest bin that falls inside the point's band.
    public func trace(points count: Int = 192, from lowHz: Double = 20, to highHz: Double = 20_000,
                      usePeakHold: Bool = false) -> [(hz: Double, dB: Double)] {
        guard count > 1 else { return [] }
        let source = usePeakHold ? peakDB : binsDB
        let logLow = log10(lowHz), logHigh = log10(min(highHz, sampleRate / 2))
        let binHz = sampleRate / Double(fftSize)
        var out: [(hz: Double, dB: Double)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let t0 = logLow + (logHigh - logLow) * (Double(i) - 0.5) / Double(count - 1)
            let t1 = logLow + (logHigh - logLow) * (Double(i) + 0.5) / Double(count - 1)
            let hz = pow(10, logLow + (logHigh - logLow) * Double(i) / Double(count - 1))
            let k0 = max(0, Int((pow(10, t0) / binHz).rounded(.down)))
            let k1 = min(source.count - 1, max(k0, Int((pow(10, t1) / binHz).rounded(.up))))
            var best = AudioMath.silenceDB
            if k0 < source.count {
                for k in k0...k1 where source[k] > best { best = source[k] }
            }
            out.append((hz, best))
        }
        return out
    }
}
