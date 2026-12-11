import XCTest
@testable import UpstageCore

private let fs = 48_000.0

/// Steady-state gain of a processor at one frequency, measured the way a bench
/// measurement would: feed a sine, discard the transient, compare RMS in to out.
private func measuredGainDB(frequency: Double, process: ([Float]) -> [Float],
                            seconds: Double = 0.5, skip: Double = 0.25) -> Double {
    let n = Int(fs * seconds)
    let input = (0..<n).map { Float(sin(2 * Double.pi * frequency * Double($0) / fs)) }
    let output = process(input)
    let start = Int(fs * skip)
    var inAcc = 0.0, outAcc = 0.0
    for i in start..<n {
        inAcc += Double(input[i]) * Double(input[i])
        outAcc += Double(output[i]) * Double(output[i])
    }
    let inRMS = (inAcc / Double(n - start)).squareRoot()
    let outRMS = (outAcc / Double(n - start)).squareRoot()
    return 20 * log10(outRMS / inRMS)
}

final class BiquadTests: XCTestCase {
    func testPeakingBandHitsItsGainAtCentreAndIsFlatFarAway() {
        let c = BiquadDesign.peaking(frequency: 1000, gainDB: 6, q: 1, sampleRate: fs)
        XCTAssertEqual(c.magnitudeDB(normalisedFrequency: 1000 / fs), 6, accuracy: 0.05)
        XCTAssertEqual(c.magnitudeDB(normalisedFrequency: 50 / fs), 0, accuracy: 0.3)
        XCTAssertEqual(c.magnitudeDB(normalisedFrequency: 18_000 / fs), 0, accuracy: 0.6)
        XCTAssertTrue(c.isStable)
    }

    func testHigherQIsNarrower() {
        let wide = BiquadDesign.peaking(frequency: 1000, gainDB: 12, q: 0.5, sampleRate: fs)
        let narrow = BiquadDesign.peaking(frequency: 1000, gainDB: 12, q: 8, sampleRate: fs)
        XCTAssertEqual(wide.magnitudeDB(normalisedFrequency: 1000 / fs), 12, accuracy: 0.05)
        XCTAssertEqual(narrow.magnitudeDB(normalisedFrequency: 1000 / fs), 12, accuracy: 0.05)
        // One octave up the wide band is still lifting, the narrow one has let go.
        XCTAssertGreaterThan(wide.magnitudeDB(normalisedFrequency: 2000 / fs),
                             narrow.magnitudeDB(normalisedFrequency: 2000 / fs) + 3)
    }

    func testShelvesReachTheirGainAndLeaveTheOtherEndAlone() {
        let low = BiquadDesign.lowShelf(frequency: 200, gainDB: 9, q: 0.707, sampleRate: fs)
        XCTAssertEqual(low.magnitudeDB(normalisedFrequency: 20 / fs), 9, accuracy: 0.4)
        XCTAssertEqual(low.magnitudeDB(normalisedFrequency: 8000 / fs), 0, accuracy: 0.2)
        let high = BiquadDesign.highShelf(frequency: 4000, gainDB: -9, q: 0.707, sampleRate: fs)
        XCTAssertEqual(high.magnitudeDB(normalisedFrequency: 20_000 / fs), -9, accuracy: 0.6)
        XCTAssertEqual(high.magnitudeDB(normalisedFrequency: 100 / fs), 0, accuracy: 0.2)
    }

    func testButterworthSlopesMatchTheoryOneOctaveBelowTheCorner() {
        for slope in EQBand.slopeChoices {
            let order = Int(slope / 6)
            let sections = BiquadDesign.cascade(highPass: true, frequency: 1000,
                                                slopeDBPerOctave: slope, sampleRate: fs)
            var atCorner = 0.0
            var octaveBelow = 0.0
            for s in sections {
                atCorner += s.magnitudeDB(normalisedFrequency: 1000 / fs)
                octaveBelow += s.magnitudeDB(normalisedFrequency: 500 / fs)
            }
            // Butterworth magnitude: 1/sqrt(1 + (fc/f)^(2n)) for a high pass.
            let expected = -10 * log10(1 + pow(2, 2 * Double(order)))
            XCTAssertEqual(atCorner, -3.0103, accuracy: 0.35, "corner, slope \(slope)")
            XCTAssertEqual(octaveBelow, expected, accuracy: 0.8, "octave below, slope \(slope)")
        }
    }

    func testLowPassCascadeIsTheMirrorImage() {
        for slope in [12.0, 24.0, 48.0] {
            let order = Int(slope / 6)
            let sections = BiquadDesign.cascade(highPass: false, frequency: 1000,
                                                slopeDBPerOctave: slope, sampleRate: fs)
            var octaveAbove = 0.0
            for s in sections { octaveAbove += s.magnitudeDB(normalisedFrequency: 2000 / fs) }
            let expected = -10 * log10(1 + pow(2, 2 * Double(order)))
            XCTAssertEqual(octaveAbove, expected, accuracy: 1.0, "slope \(slope)")
        }
    }

    func testEverySettingInRangeStaysStable() {
        for shape in EQBandShape.allCases {
            for hz in [20.0, 100, 1000, 10_000, 20_000] {
                for gain in [-30.0, -6, 0, 6, 30] {
                    for q in [0.1, 0.707, 4.0, 20.0] {
                        let band = EQBand(shape: shape, enabled: true, frequency: hz,
                                          gainDB: gain, q: q, slopeDBPerOctave: 48)
                        let coeffs = band.coefficients(sampleRate: fs, coupling: .off)
                        for c in coeffs {
                            XCTAssertTrue(c.isStable, "\(shape) \(hz)Hz \(gain)dB Q\(q)")
                        }
                    }
                }
            }
        }
    }

    func testRunningAudioThroughABandMatchesTheDesignedResponse() {
        var chain = BiquadChain([BiquadDesign.peaking(frequency: 1000, gainDB: 6, q: 1, sampleRate: fs)])
        let gain = measuredGainDB(frequency: 1000) { input in
            var out = input
            out.withUnsafeMutableBufferPointer { buf in
                chain.process(buf.baseAddress!, count: buf.count)
            }
            return out
        }
        XCTAssertEqual(gain, 6, accuracy: 0.2)
    }
}

final class ChannelEQTests: XCTestCase {
    func testDefaultEQIsFlatAndPassesAudioUntouched() {
        let eq = ChannelEQSettings()
        XCTAssertTrue(eq.isFlat)
        for hz in [20.0, 100, 1000, 10_000, 20_000] {
            XCTAssertEqual(eq.magnitudeDB(atFrequency: hz, sampleRate: fs), 0, accuracy: 1e-9)
        }
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 1)
        let input: [Float] = (0..<1000).map { Float(sin(Double($0) * 0.1)) }
        let output = processor.processed(input)
        for i in 0..<input.count {
            XCTAssertEqual(output[i], input[i], accuracy: 1e-6)
        }
    }

    func testEightBandsStackIntoOneCurve() {
        var eq = ChannelEQSettings()
        eq.bands[1].enabled = true          // low shelf 80 Hz
        eq.bands[1].gainDB = 4
        eq.bands[3].enabled = true          // parametric 800 Hz
        eq.bands[3].gainDB = -6
        eq.bands[3].q = 2
        eq.bands[6].enabled = true          // high shelf 10 kHz
        eq.bands[6].gainDB = 3
        XCTAssertFalse(eq.isFlat)
        XCTAssertEqual(eq.magnitudeDB(atFrequency: 30, sampleRate: fs), 4, accuracy: 0.5)
        XCTAssertEqual(eq.magnitudeDB(atFrequency: 800, sampleRate: fs), -6, accuracy: 0.3)
        XCTAssertEqual(eq.magnitudeDB(atFrequency: 19_000, sampleRate: fs), 3, accuracy: 0.6)
        // And the sum of the single-band curves is the whole curve.
        let total = eq.magnitudeDB(atFrequency: 800, sampleRate: fs)
        var sum = 0.0
        for i in eq.bands.indices { sum += eq.magnitudeDB(ofBand: i, atFrequency: 800, sampleRate: fs) }
        XCTAssertEqual(total, sum, accuracy: 1e-6)
    }

    func testOutputGainShiftsTheWholeCurve() {
        var eq = ChannelEQSettings()
        eq.outputGainDB = -4
        XCTAssertEqual(eq.magnitudeDB(atFrequency: 1000, sampleRate: fs), -4, accuracy: 1e-9)
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 1)
        let gain = measuredGainDB(frequency: 1000) { processor.processed($0) }
        XCTAssertEqual(gain, -4, accuracy: 0.05)
    }

    func testBypassIsExactlyBypass() {
        var eq = ChannelEQSettings()
        eq.bands[2].enabled = true
        eq.bands[2].gainDB = 12
        eq.enabled = false
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 1)
        let input: [Float] = (0..<500).map { Float(sin(Double($0) * 0.05)) }
        XCTAssertEqual(processor.processed(input), input)
    }

    func testHighPassActuallyRemovesLowFrequencyEnergy() {
        var eq = ChannelEQSettings()
        eq.bands[0].enabled = true
        eq.bands[0].frequency = 200
        eq.bands[0].slopeDBPerOctave = 24
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 1)
        let low = measuredGainDB(frequency: 50) { processor.processed($0) }
        processor.reset()
        let high = measuredGainDB(frequency: 2000) { processor.processed($0) }
        XCTAssertLessThan(low, -40)
        XCTAssertEqual(high, 0, accuracy: 0.3)
    }

    func testGainQCouplingNarrowsTheBandAsGainRises() {
        let q = 1.0
        XCTAssertEqual(EQGainQCoupling.off.effectiveQ(q: q, gainDB: 12), q)
        let light = EQGainQCoupling.light.effectiveQ(q: q, gainDB: 12)
        let strong = EQGainQCoupling.strong.effectiveQ(q: q, gainDB: 12)
        XCTAssertGreaterThan(light, q)
        XCTAssertGreaterThan(strong, light)
        XCTAssertEqual(EQGainQCoupling.strong.effectiveQ(q: q, gainDB: 0), q)
    }

    func testChannelModesTouchOnlyTheirOwnSignal() {
        var eq = ChannelEQSettings()
        eq.bands[3].enabled = true
        eq.bands[3].gainDB = 12
        eq.channelMode = .left
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 2)
        var left = [Float](repeating: 0, count: 2048)
        var right = [Float](repeating: 0, count: 2048)
        for i in 0..<2048 {
            let v = Float(sin(2 * Double.pi * 800 * Double(i) / fs))
            left[i] = v
            right[i] = v
        }
        let original = right
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                processor.process(planes: [l.baseAddress!, r.baseAddress!], frames: 2048)
            }
        }
        XCTAssertEqual(right, original)
        var changed = false
        for i in 1024..<2048 where abs(left[i] - original[i]) > 0.05 { changed = true }
        XCTAssertTrue(changed)
    }

    func testSettingsSurviveACodableRoundTrip() throws {
        var eq = ChannelEQSettings()
        eq.bands[0].enabled = true
        eq.bands[0].slopeDBPerOctave = 48
        eq.gainQCoupling = .strong
        eq.analyzer.resolution = .high
        eq.analyzer.scaleDB = 60
        eq.linearPhase = true
        eq.channelMode = .side
        eq.outputGainDB = -3.5
        let data = try JSONEncoder().encode(eq)
        let back = try JSONDecoder().decode(ChannelEQSettings.self, from: data)
        XCTAssertEqual(back, eq)
    }

    func testEditingAParameterDoesNotRebuildTheWorld() {
        var eq = ChannelEQSettings()
        eq.bands[2].enabled = true
        eq.bands[2].gainDB = 3
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 2)
        eq.bands[2].gainDB = 9
        processor.update(settings: eq)
        XCTAssertEqual(processor.settings.bands[2].gainDB, 9)
        let gain = measuredGainDB(frequency: 200) { processor.processed($0) }
        XCTAssertEqual(gain, 9, accuracy: 0.3)
    }
}

final class FFTTests: XCTestCase {
    func testRoundTripReturnsTheInput() {
        let fft = FFT(size: 256)
        var re = (0..<256).map { sin(Double($0) * 0.37) + 0.3 * cos(Double($0) * 1.1) }
        var im = [Double](repeating: 0, count: 256)
        let original = re
        fft.forward(real: &re, imag: &im)
        fft.inverse(real: &re, imag: &im)
        for i in 0..<256 {
            XCTAssertEqual(re[i], original[i], accuracy: 1e-9)
            XCTAssertEqual(im[i], 0, accuracy: 1e-9)
        }
    }

    func testMatchesANaiveDFT() {
        let n = 64
        let fft = FFT(size: n)
        let input = (0..<n).map { Double(($0 * 37) % 17) / 17 - 0.5 }
        var re = input
        var im = [Double](repeating: 0, count: n)
        fft.forward(real: &re, imag: &im)
        for k in [0, 1, 7, 31] {
            var dr = 0.0, di = 0.0
            for t in 0..<n {
                let a = -2 * Double.pi * Double(k * t) / Double(n)
                dr += input[t] * cos(a)
                di += input[t] * sin(a)
            }
            XCTAssertEqual(re[k], dr, accuracy: 1e-9)
            XCTAssertEqual(im[k], di, accuracy: 1e-9)
        }
    }

    func testSineLandsInItsOwnBin() {
        let n = 1024
        let fft = FFT(size: n)
        let bin = 64
        let input = (0..<n).map { sin(2 * Double.pi * Double(bin) * Double($0) / Double(n)) }
        let mags = fft.magnitudes(real: input)
        let loudest = mags.enumerated().max { $0.element < $1.element }?.offset
        XCTAssertEqual(loudest, bin)
    }
}

final class AnalyzerTests: XCTestCase {
    func testAnalyzerReportsTheRightFrequencyAndLevel() {
        let analyzer = SpectrumAnalyzer(fftSize: 4096, sampleRate: fs)
        let amplitude = 0.5 // -6.02 dBFS
        let hz = 1000.0
        var block = [Float](repeating: 0, count: 48_000)
        for i in 0..<block.count {
            block[i] = Float(amplitude * sin(2 * Double.pi * hz * Double(i) / fs))
        }
        analyzer.push(block)
        let loudest = analyzer.binsDB.enumerated().max { $0.element < $1.element }
        XCTAssertNotNil(loudest)
        let peakHz = analyzer.frequency(ofBin: loudest!.offset)
        XCTAssertEqual(peakHz, hz, accuracy: fs / 4096)
        XCTAssertEqual(loudest!.element, -6.02, accuracy: 1.0)
        let trace = analyzer.trace(points: 128)
        XCTAssertEqual(trace.count, 128)
        XCTAssertTrue(trace.allSatisfy { $0.dB <= 0.5 })
    }

    func testResolutionChoicesMapToFFTSizes() {
        XCTAssertEqual(EQAnalyzerResolution.low.fftSize, 1024)
        XCTAssertEqual(EQAnalyzerResolution.medium.fftSize, 2048)
        XCTAssertEqual(EQAnalyzerResolution.high.fftSize, 4096)
    }
}

final class LinearPhaseTests: XCTestCase {
    func testImpulseResponseIsSymmetricSoPhaseIsLinear() {
        let filter = LinearPhaseFilter(taps: 512, channels: 1,
                                       response: { hz in hz < 1000 ? 6 : 0 }, sampleRate: fs)
        let h = filter.impulseResponse
        for i in 1..<(h.count / 2) {
            XCTAssertEqual(h[h.count / 2 + i], h[h.count / 2 - i], accuracy: 1e-9)
        }
    }

    func testDesignedCurveMatchesTheTargetAwayFromTheTransition() {
        var eq = ChannelEQSettings()
        eq.bands[4].enabled = true      // 2.5 kHz parametric
        eq.bands[4].gainDB = 6
        eq.bands[4].q = 1
        let filter = LinearPhaseFilter(taps: 4096, channels: 1,
                                       response: { eq.magnitudeDB(atFrequency: $0, sampleRate: fs) },
                                       sampleRate: fs)
        XCTAssertEqual(filter.magnitudeDB(atFrequency: 2500, sampleRate: fs), 6, accuracy: 0.6)
        XCTAssertEqual(filter.magnitudeDB(atFrequency: 300, sampleRate: fs), 0, accuracy: 0.6)
    }

    func testReportedLatencyIsTheRealLatency() {
        let taps = 512
        let filter = LinearPhaseFilter(taps: taps, channels: 1, response: { _ in 0 }, sampleRate: fs)
        var signal = [Float](repeating: 0, count: 8192)
        signal[0] = 1
        signal.withUnsafeMutableBufferPointer { buf in
            filter.process(channel: 0, plane: buf.baseAddress!, frames: buf.count)
        }
        let peak = signal.enumerated().max { abs($0.element) < abs($1.element) }?.offset ?? -1
        XCTAssertEqual(peak, filter.latencyFrames)
        XCTAssertEqual(filter.latencyFrames, filter.hop + taps / 2)
    }

    func testLinearPhaseEQProcessesAudioAtTheRequestedGain() {
        var eq = ChannelEQSettings()
        eq.linearPhase = true
        eq.linearPhaseTaps = 2048
        eq.bands[3].enabled = true      // 800 Hz
        eq.bands[3].gainDB = -8
        eq.bands[3].q = 1
        let processor = ChannelEQProcessor(settings: eq, sampleRate: fs, channels: 1)
        XCTAssertGreaterThan(processor.latencyFrames, 1024)
        let gain = measuredGainDB(frequency: 800, process: { processor.processed($0) }, seconds: 1.0, skip: 0.5)
        XCTAssertEqual(gain, -8, accuracy: 0.7)
    }
}

final class DynamicsTests: XCTestCase {
    private func run(_ body: (inout [[Float]], Int) -> Void, channels: Int = 1, frames: Int,
                     fill: (Int) -> Float) -> [[Float]] {
        var buffers = (0..<channels).map { _ in (0..<frames).map(fill) }
        body(&buffers, frames)
        return buffers
    }

    func testCompressorAppliesTheRatioAboveThreshold() {
        let comp = CompressorProcessor(settings: CompressorSettings(thresholdDB: -20, ratio: 4,
                                                                    attackMs: 1, releaseMs: 50,
                                                                    kneeDB: 0, detection: .peak),
                                        sampleRate: fs, channels: 1)
        let amplitude = pow(10.0, -6.0 / 20)   // -6 dBFS sine
        let gain = measuredGainDB(frequency: 440, process: { input in
            var buf = [input.map { $0 * Float(amplitude) }]
            comp.process(buffers: &buf, frames: input.count)
            return buf[0].map { $0 / Float(amplitude) }
        }, seconds: 1.0, skip: 0.5)
        // Peak detector sees -6 dBFS: 14 dB over threshold becomes 3.5 dB over.
        XCTAssertEqual(gain, -10.5, accuracy: 1.0)
        XCTAssertLessThan(comp.reductionDB, -8)
    }

    func testCompressorLeavesQuietAudioAlone() {
        let comp = CompressorProcessor(settings: CompressorSettings(thresholdDB: -10, ratio: 8,
                                                                    attackMs: 5, releaseMs: 80,
                                                                    kneeDB: 0),
                                        sampleRate: fs, channels: 1)
        let amplitude = Float(pow(10.0, -30.0 / 20))
        var buf = [(0..<4800).map { Float(sin(2 * Double.pi * 200 * Double($0) / fs)) * amplitude }]
        let original = buf[0]
        comp.process(buffers: &buf, frames: 4800)
        for i in 2400..<4800 {
            XCTAssertEqual(buf[0][i], original[i], accuracy: 1e-4)
        }
        XCTAssertEqual(comp.reductionDB, 0, accuracy: 0.01)
    }

    func testLimiterNeverLetsAPeakThrough() {
        let limiter = LimiterProcessor(settings: LimiterSettings(ceilingDB: -1, releaseMs: 50, lookaheadMs: 3),
                                        sampleRate: fs, channels: 1)
        var buf = [(0..<9600).map { i -> Float in
            let t = Double(i) / fs
            let env: Double = i > 2400 && i < 4800 ? 4.0 : 0.2
            return Float(sin(2 * Double.pi * 100 * t) * env)
        }]
        limiter.process(buffers: &buf, frames: 9600)
        let ceiling = Float(pow(10.0, -1.0 / 20)) + 1e-4
        for v in buf[0] { XCTAssertLessThanOrEqual(abs(v), ceiling) }
        XCTAssertLessThan(limiter.reductionDB, -10)
    }

    func testGateClosesOnSilenceAndOpensOnSignal() {
        let gate = NoiseGateProcessor(settings: NoiseGateSettings(openThresholdDB: -30, closeThresholdDB: -40,
                                                                   attackMs: 1, holdMs: 10, releaseMs: 10,
                                                                   rangeDB: -60),
                                       sampleRate: fs, channels: 1)
        // 100 ms of noise floor, then 100 ms of signal.
        var buf = [(0..<9600).map { i -> Float in
            let t = Double(i) / fs
            let amp = i < 4800 ? pow(10.0, -60.0 / 20) : 0.5
            return Float(sin(2 * Double.pi * 300 * t) * amp)
        }]
        gate.process(buffers: &buf, frames: 9600)
        var closedPeak: Float = 0
        for i in 2400..<4700 { closedPeak = max(closedPeak, abs(buf[0][i])) }
        var openPeak: Float = 0
        for i in 7000..<9600 { openPeak = max(openPeak, abs(buf[0][i])) }
        XCTAssertLessThan(closedPeak, Float(pow(10.0, -80.0 / 20)))
        XCTAssertGreaterThan(openPeak, 0.4)
        XCTAssertTrue(gate.isOpen)
    }

    func testGainPluginInvertsPhaseAndSumsToMono() {
        let gain = GainProcessor(settings: GainSettings(gainDB: -6, invertPhase: true, monoSum: true))
        var buffers: [[Float]] = [[1, 1, 1, 1], [-1, -1, -1, -1]]
        var pointers: [UnsafeMutablePointer<Float>] = []
        for c in 0..<2 {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 4)
            for f in 0..<4 { p[f] = buffers[c][f] }
            pointers.append(p)
        }
        gain.process(planes: pointers, frames: 4)
        for p in pointers {
            for f in 0..<4 { XCTAssertEqual(p[f], 0, accuracy: 1e-6) }  // mono sum of L and -L is silence
        }
        pointers.forEach { $0.deallocate() }
        buffers = []
    }
}

final class AudioInsertChainTests: XCTestCase {
    func testChainRunsInOrderAndReportsLatency() {
        var chain = AudioInsertChain()
        var eq = ChannelEQSettings()
        eq.bands[3].enabled = true
        eq.bands[3].gainDB = 6
        chain.inserts.append(AudioInsert(settings: .channelEQ(eq)))
        chain.inserts.append(AudioInsert(settings: .limiter(LimiterSettings(ceilingDB: -1, lookaheadMs: 2))))
        let processor = AudioInsertChainProcessor(chain: chain, sampleRate: fs, channels: 1)
        XCTAssertEqual(processor.latencyFrames, Int(0.002 * fs))
        var buf = [(0..<4800).map { Float(sin(2 * Double.pi * 800 * Double($0) / fs)) * 0.9 }]
        processor.process(buffers: &buf, frames: 4800)
        let ceiling = Float(pow(10.0, -1.0 / 20)) + 1e-4
        for v in buf[0] { XCTAssertLessThanOrEqual(abs(v), ceiling) }
    }

    func testDisabledInsertIsSkipped() {
        var chain = AudioInsertChain()
        var eq = ChannelEQSettings()
        eq.bands[3].enabled = true
        eq.bands[3].gainDB = 12
        chain.inserts.append(AudioInsert(enabled: false, settings: .channelEQ(eq)))
        let processor = AudioInsertChainProcessor(chain: chain, sampleRate: fs, channels: 1)
        var buf = [(0..<1024).map { Float(sin(2 * Double.pi * 800 * Double($0) / fs)) }]
        let original = buf[0]
        processor.process(buffers: &buf, frames: 1024)
        XCTAssertEqual(buf[0], original)
    }

    func testReorderingKeepsTheProcessorsAlive() {
        var chain = AudioInsertChain()
        let eqInsert = AudioInsert(settings: .channelEQ(ChannelEQSettings()))
        let compInsert = AudioInsert(settings: .compressor(CompressorSettings()))
        chain.inserts = [eqInsert, compInsert]
        let processor = AudioInsertChainProcessor(chain: chain, sampleRate: fs, channels: 2)
        let eqRef = processor.eqProcessor(forInsert: eqInsert.id)
        XCTAssertNotNil(eqRef)
        chain.move(from: 0, to: 1)
        processor.update(chain: chain)
        var buffers: [[Float]] = Array(repeating: [Float](repeating: 0, count: 480), count: 2)
        processor.process(buffers: &buffers, frames: 480)
        XCTAssertEqual(chain.inserts.first?.id, compInsert.id)
        XCTAssertEqual(processor.chain.inserts.first?.id, compInsert.id)
        XCTAssertTrue(processor.eqProcessor(forInsert: eqInsert.id) === eqRef)
    }

    func testRemovedInsertIsTornDownAtTheNextBlock() {
        var chain = AudioInsertChain()
        let eqInsert = AudioInsert(settings: .channelEQ(ChannelEQSettings()))
        chain.inserts = [eqInsert]
        let processor = AudioInsertChainProcessor(chain: chain, sampleRate: fs, channels: 2)
        chain.inserts = []
        processor.update(chain: chain)
        // Edits are parked for the audio thread, so the old processor lives until
        // the next block adopts the new chain.
        XCTAssertNotNil(processor.eqProcessor(forInsert: eqInsert.id))
        var buffers: [[Float]] = Array(repeating: [Float](repeating: 0, count: 480), count: 2)
        processor.process(buffers: &buffers, frames: 480)
        XCTAssertNil(processor.eqProcessor(forInsert: eqInsert.id))
        XCTAssertTrue(processor.chain.isEmpty)
    }

    func testEveryEffectTypeSurvivesACodableRoundTrip() throws {
        var chain = AudioInsertChain()
        for kind in AudioEffectKind.allCases { _ = chain.add(kind) }
        let data = try JSONEncoder().encode(chain)
        let back = try JSONDecoder().decode(AudioInsertChain.self, from: data)
        XCTAssertEqual(back, chain)
        XCTAssertEqual(back.inserts.count, AudioEffectKind.allCases.count)
        XCTAssertNotNil(back.firstChannelEQ)
    }
}

final class InsertChainConcurrencyTests: XCTestCase {
    /// The UI edits the chain while the audio thread processes it. The processor
    /// parks edits and adopts them at a block boundary, so this must neither crash
    /// nor produce anything but finite audio.
    func testEditingTheChainWhileItRunsIsSafe() {
        var chain = AudioInsertChain()
        var eq = ChannelEQSettings()
        eq.bands[3].enabled = true
        let eqInsert = AudioInsert(settings: .channelEQ(eq))
        chain.inserts = [eqInsert, AudioInsert(settings: .compressor(CompressorSettings()))]
        let processor = AudioInsertChainProcessor(chain: chain, sampleRate: 48_000, channels: 2)

        let audio = DispatchQueue(label: "test.audio")
        let ui = DispatchQueue(label: "test.ui")
        let blocks = 400
        let done = expectation(description: "audio finished")
        let edits = expectation(description: "edits finished")

        audio.async {
            var buffers: [[Float]] = Array(repeating: [Float](repeating: 0, count: 480), count: 2)
            for b in 0..<blocks {
                for c in 0..<2 {
                    for f in 0..<480 {
                        buffers[c][f] = Float(sin(Double(b * 480 + f) * 0.01)) * 0.5
                    }
                }
                processor.process(buffers: &buffers, frames: 480)
                for c in 0..<2 {
                    for f in 0..<480 { XCTAssertTrue(buffers[c][f].isFinite) }
                }
            }
            done.fulfill()
        }
        ui.async {
            for i in 0..<blocks {
                var edited = chain
                var settings = eq
                settings.bands[3].gainDB = Double(i % 24) - 12
                settings.bands[3].frequency = 200 + Double(i % 1000)
                edited[eqInsert.id] = AudioInsert(id: eqInsert.id, settings: .channelEQ(settings))
                if i % 50 == 0 { _ = edited.add(.limiter) }
                processor.update(chain: edited)
                _ = processor.latencyFrames
                _ = processor.reductionDB(forInsert: eqInsert.id)
                _ = processor.isActive
            }
            edits.fulfill()
        }
        wait(for: [done, edits], timeout: 30)
    }
}
