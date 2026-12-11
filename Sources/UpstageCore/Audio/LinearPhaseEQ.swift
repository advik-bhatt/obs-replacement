import Foundation

/// Zero-phase FIR filter built from a magnitude response, convolved with overlap-add.
///
/// This is how a linear-phase EQ works anywhere you find one (Logic's Linear Phase
/// EQ, FabFilter's LP mode, the `firwin`/`fftconvolve` pair in SciPy): sample the
/// target magnitude on an FFT grid with zero phase, inverse-transform it into a
/// symmetric impulse response, window it, and convolve. Phase is untouched at every
/// frequency, and the price is `hop + taps / 2` frames of latency.
public final class LinearPhaseFilter {
    public let taps: Int
    public let hop: Int
    /// Reported to the mixer so video can be delayed to match.
    public let latencyFrames: Int

    private let fftSize: Int
    private let fft: FFT
    private let hRe: [Double]
    private let hIm: [Double]
    /// The designed impulse response, kept for tests and for drawing the realised curve.
    public let impulseResponse: [Double]

    private final class ChannelState {
        var inBuf: [Double]
        var inFill = 0
        var overlap: [Double]
        var fifo: [Float]
        var fifoRead = 0

        init(hop: Int, overlapCount: Int, prime: Int) {
            inBuf = [Double](repeating: 0, count: hop)
            overlap = [Double](repeating: 0, count: max(0, overlapCount))
            fifo = [Float](repeating: 0, count: prime)
        }
    }

    private var states: [ChannelState]

    public init(taps: Int, channels: Int, response: (Double) -> Double, sampleRate: Double,
                hop: Int? = nil) {
        let n = PowerOfTwo.atLeast(max(16, taps))
        self.taps = n
        let h = hop ?? max(64, n / 4)
        self.hop = h
        let m = PowerOfTwo.atLeast(n + h)
        fftSize = m
        fft = FFT(size: m)
        latencyFrames = h + n / 2

        // Frequency sampling: magnitude on the design grid, zero phase.
        let design = FFT(size: n)
        var re = [Double](repeating: 0, count: n)
        var im = [Double](repeating: 0, count: n)
        for k in 0...(n / 2) {
            let hz = Double(k) * sampleRate / Double(n)
            let mag = pow(10, response(hz) / 20)
            re[k] = mag
            if k > 0 && k < n / 2 { re[n - k] = mag }
        }
        design.inverse(real: &re, imag: &im)
        // Rotate the circularly symmetric response to the centre and taper it.
        let window = AudioWindow.hannPeriodic(n)
        var fir = [Double](repeating: 0, count: n)
        for i in 0..<n {
            fir[i] = re[(i + n / 2) % n] * window[i]
        }
        impulseResponse = fir

        var fr = [Double](repeating: 0, count: m)
        var fi = [Double](repeating: 0, count: m)
        for i in 0..<n { fr[i] = fir[i] }
        fft.forward(real: &fr, imag: &fi)
        hRe = fr
        hIm = fi

        states = (0..<max(1, channels)).map { _ in
            ChannelState(hop: h, overlapCount: m - h, prime: h)
        }
    }

    public func reset() {
        for s in states {
            s.inBuf = [Double](repeating: 0, count: hop)
            s.inFill = 0
            s.overlap = [Double](repeating: 0, count: fftSize - hop)
            s.fifo = [Float](repeating: 0, count: hop)
            s.fifoRead = 0
        }
    }

    public func setChannels(_ n: Int) {
        guard n > states.count else { return }
        while states.count < n {
            states.append(ChannelState(hop: hop, overlapCount: fftSize - hop, prime: hop))
        }
    }

    /// Filter `frames` samples in place for one channel.
    public func process(channel: Int, plane: UnsafeMutablePointer<Float>, frames: Int) {
        if channel >= states.count { setChannels(channel + 1) }
        let s = states[channel]
        var i = 0
        while i < frames {
            let room = hop - s.inFill
            let take = min(room, frames - i)
            for k in 0..<take { s.inBuf[s.inFill + k] = Double(plane[i + k]) }
            s.inFill += take
            i += take
            if s.inFill == hop {
                runBlock(s)
                s.inFill = 0
            }
        }
        // Drain the FIFO back into the caller's buffer.
        for f in 0..<frames {
            if s.fifoRead < s.fifo.count {
                plane[f] = s.fifo[s.fifoRead]
                s.fifoRead += 1
            } else {
                plane[f] = 0
            }
        }
        if s.fifoRead > 0 {
            s.fifo.removeFirst(min(s.fifoRead, s.fifo.count))
            s.fifoRead = 0
        }
    }

    private func runBlock(_ s: ChannelState) {
        var xr = [Double](repeating: 0, count: fftSize)
        var xi = [Double](repeating: 0, count: fftSize)
        for k in 0..<hop { xr[k] = s.inBuf[k] }
        fft.forward(real: &xr, imag: &xi)
        for k in 0..<fftSize {
            let re = xr[k] * hRe[k] - xi[k] * hIm[k]
            let im = xr[k] * hIm[k] + xi[k] * hRe[k]
            xr[k] = re
            xi[k] = im
        }
        fft.inverse(real: &xr, imag: &xi)
        // First `hop` samples (plus the stored tail) are output; the rest is the new tail.
        s.fifo.reserveCapacity(s.fifo.count + hop)
        for k in 0..<hop {
            let v = xr[k] + (k < s.overlap.count ? s.overlap[k] : 0)
            s.fifo.append(Float(v))
        }
        let tailCount = fftSize - hop
        var newTail = [Double](repeating: 0, count: tailCount)
        for k in 0..<tailCount {
            let shifted = k + hop
            let prev = shifted < s.overlap.count ? s.overlap[shifted] : 0
            newTail[k] = xr[shifted] + prev
        }
        s.overlap = newTail
    }

    /// Magnitude of the realised FIR in dB at a frequency, for verifying the design.
    public func magnitudeDB(atFrequency hz: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * hz / sampleRate
        var re = 0.0, im = 0.0
        for (n, c) in impulseResponse.enumerated() {
            re += c * cos(w * Double(n))
            im -= c * sin(w * Double(n))
        }
        return AudioMath.dB(fromLinear: (re * re + im * im).squareRoot())
    }
}
