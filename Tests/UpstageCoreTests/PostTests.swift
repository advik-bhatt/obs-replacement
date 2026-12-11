import XCTest
@testable import UpstageCore

final class PostProjectTests: XCTestCase {
    private func project() -> PostProject {
        PostProject(sourcePath: "/Users/a/Movies/Upstage/2026-12-11 10-00-00.mp4",
                    media: PostMediaInfo(duration: 120, videoSize: Size2D(1920, 1080), frameRate: 60,
                                         audioChannels: 2, audioSampleRate: 48_000))
    }

    func testRenderDurationFollowsTheTrim() {
        var p = project()
        XCTAssertEqual(p.renderDuration, 120)
        p.trim = PostTrim(start: 10, end: 40)
        XCTAssertEqual(p.renderDuration, 30)
        XCTAssertEqual(p.startTime, 10)
        XCTAssertEqual(p.endTime, 40)
    }

    func testTrimIsClampedToTheFile() {
        var p = project()
        p.trim = PostTrim(start: -5, end: 500)
        p.clampTrim()
        XCTAssertEqual(p.trim.start, 0)
        XCTAssertNil(p.trim.end)          // the end of the file is stored as nil
        XCTAssertEqual(p.renderDuration, 120)

        p.trim = PostTrim(start: 90, end: 30)
        p.clampTrim()
        XCTAssertEqual(p.trim.start, 90)
        XCTAssertEqual(p.trim.end, 90)
        XCTAssertEqual(p.renderDuration, 0)
    }

    func testKnowsWhetherItWouldChangeAnything() {
        var p = project()
        XCTAssertTrue(p.isPassThrough)
        p.videoFilters = [FilterDescriptor(type: .sharpen(SharpenFilter(amount: 0.5)))]
        XCTAssertTrue(p.changesVideo)
        XCTAssertFalse(p.isPassThrough)

        var q = project()
        var eq = ChannelEQSettings()
        eq.bands[3].enabled = true
        eq.bands[3].gainDB = -4
        q.audioChain.inserts.append(AudioInsert(settings: .channelEQ(eq)))
        XCTAssertTrue(q.changesAudio)
        XCTAssertFalse(q.changesVideo)

        var r = project()
        r.videoFilters = [FilterDescriptor(enabled: false, type: .blur(BlurFilter()))]
        XCTAssertFalse(r.changesVideo)
        XCTAssertTrue(r.activeVideoFilters.isEmpty)
    }

    func testSuggestedOutputSitsNextToTheSource() {
        var p = project()
        XCTAssertEqual(p.suggestedOutputName, "2026-12-11 10-00-00 post.mp4")
        XCTAssertEqual(p.suggestedOutputPath, "/Users/a/Movies/Upstage/2026-12-11 10-00-00 post.mp4")
        p.output.container = .mov
        p.output.filenameSuffix = " graded"
        XCTAssertEqual(p.suggestedOutputName, "2026-12-11 10-00-00 graded.mov")
    }

    func testProblemsCatchTheObviousMistakes() {
        var p = project()
        XCTAssertTrue(p.canRender)
        p.output.codec = .proRes4444
        p.output.container = .mp4
        XCTAssertFalse(p.canRender)
        XCTAssertTrue(p.problems().contains { $0.contains("ProRes") })

        var empty = PostProject(sourcePath: "")
        XCTAssertFalse(empty.canRender)
        XCTAssertEqual(empty.problems().count, 4)
        empty.sourcePath = "/tmp/x.mp4"
        XCTAssertTrue(empty.problems().contains { $0.contains("duration") })

        var audioOnly = PostProject(sourcePath: "/tmp/a.m4a",
                                    media: PostMediaInfo(duration: 30, audioChannels: 2))
        audioOnly.output.size = Size2D(3840, 2160)
        XCTAssertTrue(audioOnly.problems().contains { $0.contains("no video track") })
    }

    func testTheWholePassSurvivesACodableRoundTrip() throws {
        var p = project()
        p.trim = PostTrim(start: 2, end: 60)
        p.videoFilters = [
            FilterDescriptor(type: .colorCorrection(ColorCorrectionFilter(brightness: 0.05, contrast: 1.1))),
            FilterDescriptor(enabled: false, type: .blur(BlurFilter(radius: 12))),
        ]
        var eq = ChannelEQSettings()
        eq.bands[0].enabled = true
        eq.bands[6].enabled = true
        eq.bands[6].gainDB = 2.5
        p.audioChain.inserts = [
            AudioInsert(settings: .channelEQ(eq)),
            AudioInsert(settings: .compressor(CompressorSettings(thresholdDB: -14, ratio: 3))),
            AudioInsert(settings: .limiter(LimiterSettings())),
        ]
        p.masterGainDB = -1.5
        p.output = PostOutputSettings(container: .mov, codec: .proRes422, rateControl: .quality(0.7),
                                      keyframeIntervalSeconds: 1, audioBitrateKbps: 320,
                                      size: Size2D(3840, 2160), frameRate: 30, filenameSuffix: " 4K")
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(PostProject.self, from: data)
        XCTAssertEqual(back, p)
    }
}

final class AudioSettingsCompatibilityTests: XCTestCase {
    func testASourceSavedBeforeChannelStripsStillLoads() throws {
        let json = """
        {"volumeDB": -3.5, "muted": true, "monitoring": "monitorOnly", "syncOffsetMs": 40, "tracks": 3}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SourceAudioSettings.self, from: json)
        XCTAssertEqual(decoded.volumeDB, -3.5)
        XCTAssertTrue(decoded.muted)
        XCTAssertEqual(decoded.monitoring, .monitorOnly)
        XCTAssertEqual(decoded.syncOffsetMs, 40)
        XCTAssertEqual(decoded.tracks, 3)
        XCTAssertTrue(decoded.inserts.isEmpty)
    }

    func testAProfileSavedBeforeTheMasterStripStillLoads() throws {
        let json = """
        {"sampleRate": 48000, "layout": "stereo", "meterDecayDBPerSecond": 23.53}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(GlobalAudioSettings.self, from: json)
        XCTAssertEqual(decoded.sampleRate, 48_000)
        XCTAssertTrue(decoded.masterInserts.isEmpty)
    }

    func testChannelStripsRoundTripInsideASourceDescriptor() throws {
        var audio = SourceAudioSettings()
        _ = audio.inserts.add(.channelEQ)
        _ = audio.inserts.add(.compressor)
        let data = try JSONEncoder().encode(audio)
        let back = try JSONDecoder().decode(SourceAudioSettings.self, from: data)
        XCTAssertEqual(back, audio)
        XCTAssertEqual(back.inserts.inserts.count, 2)
    }
}
