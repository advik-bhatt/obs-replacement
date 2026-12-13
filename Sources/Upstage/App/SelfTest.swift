import AVFoundation
import AppKit
import CoreMedia
import CoreVideo
import Metal
import SwiftUI
import UpstageCore

/// Headless self-test: `Upstage --selftest`.
///
/// There is no Mac in the sessions this app is written from, so everything the
/// compiler cannot check — runtime shader compilation, the Metal pipelines, the
/// AVFoundation writers and readers, the VideoToolbox encoders, and whether the
/// SwiftUI views can even be laid out — used to be unverified guesswork. This
/// runs all of it in one process with no window, no capture and no device
/// permissions, so a CI machine can prove the engine works before anyone
/// downloads a build.
///
/// It deliberately avoids anything the TCC database gates (screen recording,
/// camera, microphone): those still need a real Mac with a human to grant them.
enum UpstageSelfTest {
    private static var failures: [String] = []
    private static var skips: [String] = []
    private static var passes = 0

    static func run() -> Int32 {
        // CI pipes stdout, so Swift buffers it and a crash takes the whole log
        // with it. Unbuffered output means the last line printed is the line
        // that died.
        setvbuf(stdout, nil, _IONBF, 0)
        print("Upstage \(UpstageVersion.string) self-test")
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        // SwiftUI hosting needs an application object, but not a run loop or a window.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        // Each phase can be run on its own, so a crash can be bisected from CI
        // without a Mac: --selftest=metal,recording and so on.
        let only = phasesRequested()
        if only.contains("metal") { metalChecks() }
        var recorded: URL?
        if only.contains("recording") { recorded = recordingChecks() }
        // Post needs a file to work on; in its own process it records one first.
        if only.contains("post") { postChecks(recorded ?? recordingChecks()) }
        if only.contains("encoders") { encoderChecks() }
        if only.contains("audio") { audioChecks() }
        if only.contains("ui") { uiChecks() }

        print("")
        print("passed \(passes), failed \(failures.count), skipped \(skips.count)")
        for s in skips { print("  skip: \(s)") }
        for f in failures { print("  FAIL: \(f)") }
        return failures.isEmpty ? 0 : 1
    }

    private static let allPhases = ["metal", "recording", "post", "encoders", "audio", "ui"]

    /// `--selftest` runs everything; `--selftest=metal,ui` runs only those phases.
    private static func phasesRequested() -> Set<String> {
        for arg in CommandLine.arguments where arg.hasPrefix("--selftest=") {
            let names = arg.dropFirst("--selftest=".count)
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !names.isEmpty { return Set(names) }
        }
        return Set(allPhases)
    }

    // MARK: harness

    private static func check(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
            passes += 1
            print("  ok   \(name)")
        } catch {
            failures.append("\(name): \(error)")
            print("  FAIL \(name): \(error)")
        }
    }

    private static func skip(_ name: String, _ why: String) {
        skips.append("\(name) (\(why))")
        print("  skip \(name): \(why)")
    }

    /// The encoder calls back on its own queue; this keeps the count honest.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw Failure(message()) }
    }

    // MARK: Metal

    private static var device: MTLDevice?
    private static var renderer: Renderer?

    /// Each phase runs in its own process, so each one needs its own renderer.
    @discardableResult
    private static func ensureRenderer() -> Bool {
        if renderer != nil { return true }
        guard let d = MTLCreateSystemDefaultDevice() else { return false }
        device = d
        renderer = try? Renderer(device: d)
        return renderer != nil
    }

    /// A transform that lands an item of `size` over the whole canvas: the model
    /// matrix centres the quad on `position`, so the centre of the canvas is the
    /// identity placement, not the origin.
    private static func centred(in canvas: Size2D) -> Transform {
        Transform(position: Vec2(Double(canvas.width) / 2, Double(canvas.height) / 2))
    }

    private static func metalChecks() {
        print("\nMetal")
        check("Metal device") {
            guard let d = MTLCreateSystemDefaultDevice() else { throw Failure("no system default device") }
            device = d
            print("       device: \(d.name)")
        }
        guard let device else { return }

        check("compile shaders and build pipelines") {
            renderer = try Renderer(device: device)
        }
        guard let renderer else { return }

        check("composite a colour source and read the pixels back") {
            let canvas = Size2D(width: 320, height: 180)
            guard let target = renderer.makeTexture(size: canvas, label: "selftest.target") else {
                throw Failure("could not make a render target")
            }
            let item = RenderItem(sourceID: UUID(), texture: nil,
                                  solidColor: RGBA(r: 1, g: 0, b: 0, a: 1),
                                  displayedSize: canvas, quarterTurns: 0, mirror: false,
                                  transform: centred(in: canvas), filters: [], upscale: .auto)
            guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
            renderer.render(cb, scene: RenderScene(items: [item], canvasSize: canvas), into: target)
            cb.commit()
            cb.waitUntilCompleted()
            if let e = cb.error { throw Failure("command buffer: \(e)") }

            let centre = try readPixel(target, x: canvas.width / 2, y: canvas.height / 2, renderer: renderer)
            // BGRA8Unorm: red source means b=0, g=0, r=255.
            try expect(centre.2 > 200 && centre.1 < 60 && centre.0 < 60,
                       "centre pixel is bgra \(centre), expected red")
        }

        check("every filter runs on the GPU") {
            let size = Size2D(width: 256, height: 144)
            for filter in FilterType.allDefaults {
                guard let target = renderer.makeTexture(size: size, label: "selftest.filter") else {
                    throw Failure("no target")
                }
                let item = RenderItem(sourceID: UUID(), texture: nil,
                                      solidColor: RGBA(r: 0.2, g: 0.6, b: 0.4, a: 1),
                                      displayedSize: size, quarterTurns: 0, mirror: false,
                                      transform: centred(in: size), filters: [filter], upscale: .auto)
                guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
                renderer.render(cb, scene: RenderScene(items: [item], canvasSize: size), into: target)
                cb.commit()
                cb.waitUntilCompleted()
                if let e = cb.error { throw Failure("\(filter.displayName): \(e)") }
                // Keys and crops can legitimately erase the frame; the rest must draw.
                switch filter {
                case .chromaKey, .lumaKey, .cropPad: break
                default:
                    let px = try readPixel(target, x: size.width / 2, y: size.height / 2, renderer: renderer)
                    try expect(px.0 > 8 || px.1 > 8 || px.2 > 8,
                               "\(filter.displayName) left the centre pixel at bgra \(px)")
                }
            }
        }

        check("scale the canvas to a different output size") {
            let base = Size2D(width: 640, height: 360)
            let out = Size2D(width: 1280, height: 720)
            guard let src = renderer.makeTexture(size: base, label: "selftest.src"),
                  let dst = renderer.makeTexture(size: out, label: "selftest.dst") else {
                throw Failure("no textures")
            }
            guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
            renderer.drawFitted(cb, texture: src, into: dst)
            cb.commit()
            cb.waitUntilCompleted()
            if let e = cb.error { throw Failure("command buffer: \(e)") }
        }

        for mode in [UpscaleMode.auto, .metalFX, .lanczos, .off] {
            check("scale a source up with \(mode.rawValue)") {
                let canvas = Size2D(width: 640, height: 360)
                let source = Size2D(width: 160, height: 90)
                guard let target = renderer.makeTexture(size: canvas, label: "selftest.upscale") else {
                    throw Failure("no target")
                }
                let item = RenderItem(sourceID: UUID(), texture: nil,
                                      solidColor: RGBA(r: 0.1, g: 0.8, b: 0.3, a: 1),
                                      displayedSize: source, quarterTurns: 0, mirror: false,
                                      transform: Transform(position: Vec2(320, 180),
                                                           scale: Vec2(4, 4)),
                                      filters: [], upscale: mode)
                guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
                renderer.render(cb, scene: RenderScene(items: [item], canvasSize: canvas), into: target)
                cb.commit()
                cb.waitUntilCompleted()
                if let e = cb.error { throw Failure("\(mode.rawValue): \(e)") }
                let px = try readPixel(target, x: canvas.width / 2, y: canvas.height / 2, renderer: renderer)
                try expect(px.1 > 8, "\(mode.rawValue) left the centre pixel at bgra \(px)")
            }
        }

        check("pixel buffer pool and Metal texture cache") {
            let size = Size2D(width: 320, height: 180)
            guard let pool = PixelBufferPool(size: size) else { throw Failure("pool could not be created") }
            guard let pb = pool.makeBuffer() else { throw Failure("pool gave no buffer") }
            let cache = TextureCache(device: device)
            guard cache.texture(from: pb) != nil else { throw Failure("no texture from the pixel buffer") }
        }
    }

    /// The compositor's textures live in private storage, which the CPU cannot
    /// read at all — `getBytes` on one segfaults. Blit the frame into a shared
    /// texture first, then read that.
    private static func readPixel(_ texture: MTLTexture, x: Int, y: Int,
                                  renderer: Renderer) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat,
                                                         width: texture.width,
                                                         height: texture.height,
                                                         mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .managed
        guard let staging = renderer.device.makeTexture(descriptor: d) else {
            throw Failure("could not make a readback texture")
        }
        guard let cb = renderer.commandQueue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else { throw Failure("no blit encoder") }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: staging, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.synchronize(resource: staging)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let e = cb.error { throw Failure("readback: \(e)") }

        var px = [UInt8](repeating: 0, count: 4)
        px.withUnsafeMutableBytes { raw in
            staging.getBytes(raw.baseAddress!, bytesPerRow: 4,
                             from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        }
        return (px[0], px[1], px[2], px[3])
    }

    // MARK: recording

    private static func recordingChecks() -> URL? {
        print("\nRecording")
        guard ensureRenderer(), let device, let renderer else { skip("recording", "no renderer"); return nil }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("upstage-selftest-\(UUID().uuidString)", isDirectory: true)
        var written: URL?

        check("record a synthetic scene to a real file") {
            let size = Size2D(width: 640, height: 360)
            let settings = RecordingSettings(directory: dir.path, filenameFormat: "selftest",
                                             container: .mp4, codec: .h264,
                                             rateControl: .bitrate(4_000), audioBitrateKbps: 128)
            let video = VideoSettings(baseSize: size, outputSize: size, frameRate: 30)
            let recorder = try Recorder(settings: settings, video: video, sceneName: "SelfTest")
            try recorder.start()

            guard let pool = PixelBufferPool(size: size) else { throw Failure("no pixel buffer pool") }
            let cache = TextureCache(device: device)
            let frames = 30
            for i in 0..<frames {
                // The pool caps how many buffers can be outstanding, and the writer
                // holds each frame until it has consumed it. A real engine paces
                // itself at the frame rate; this loop has to wait for a buffer
                // rather than demand one, or it exhausts the pool in a burst.
                var buffer: CVPixelBuffer?
                for _ in 0..<200 {
                    if let pb = pool.makeBuffer() { buffer = pb; break }
                    usleep(5_000)
                }
                guard let pb = buffer, let dst = cache.texture(from: pb) else {
                    throw Failure("no destination texture for frame \(i) after waiting for the pool")
                }
                let shade = Double(i) / Double(frames)
                let item = RenderItem(sourceID: UUID(), texture: nil,
                                      solidColor: RGBA(r: shade, g: 0.3, b: 1 - shade, a: 1),
                                      displayedSize: size, quarterTurns: 0, mirror: false,
                                      transform: centred(in: size), filters: [], upscale: .auto)
                guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
                renderer.render(cb, scene: RenderScene(items: [item], canvasSize: size), into: dst.0)
                cb.commit()
                cb.waitUntilCompleted()
                if let e = cb.error { throw Failure("frame \(i): \(e)") }
                recorder.receiveVideo(pb, pts: Double(i) / 30)

                // A 440 Hz tone in both channels, in blocks that line up with the frames.
                let n = 1600
                var plane = [Float](repeating: 0, count: n)
                for s in 0..<n {
                    let t = Double(i * n + s) / 48_000
                    plane[s] = Float(0.25 * sin(2 * .pi * 440 * t))
                }
                recorder.receiveAudio(MixedAudioBlock(planes: [plane, plane], frames: n,
                                                      sampleRate: 48_000,
                                                      timestamp: Double(i) / 30,
                                                      trackMask: 1))
                // Roughly real time, so the writer is not asked to swallow a
                // second of video in a few milliseconds.
                usleep(8_000)
            }

            let done = DispatchSemaphore(value: 0)
            var stopError: Error?
            recorder.stop { e in stopError = e; done.signal() }
            if done.wait(timeout: .now() + 60) == .timedOut { throw Failure("stop() never completed") }
            if let stopError { throw Failure("stop: \(stopError)") }

            let url = recorder.url
            try expect(FileManager.default.fileExists(atPath: url.path), "no file at \(url.path)")
            let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            try expect(bytes > 10_000, "file is only \(bytes) bytes")
            written = url
            print("       wrote \(url.lastPathComponent), \(bytes) bytes, \(recorder.videoFramesWritten) frames")
        }

        if let written {
            check("the recording has a video and an audio track that play back") {
                let asset = AVURLAsset(url: written)
                let sem = DispatchSemaphore(value: 0)
                var duration = 0.0
                var videoTracks = 0, audioTracks = 0
                var loadError: Error?
                Task {
                    do {
                        duration = try await CMTimeGetSeconds(asset.load(.duration))
                        videoTracks = try await asset.loadTracks(withMediaType: .video).count
                        audioTracks = try await asset.loadTracks(withMediaType: .audio).count
                    } catch { loadError = error }
                    sem.signal()
                }
                if sem.wait(timeout: .now() + 60) == .timedOut { throw Failure("loading the asset timed out") }
                if let loadError { throw Failure("load: \(loadError)") }
                try expect(videoTracks == 1, "\(videoTracks) video tracks")
                try expect(audioTracks == 1, "\(audioTracks) audio tracks")
                try expect(duration > 0.5, "duration is \(duration) s")
                print("       \(String(format: "%.2f", duration)) s, \(videoTracks) video, \(audioTracks) audio")
            }
        }
        return written
    }

    // MARK: post-production

    private static func postChecks(_ source: URL?) {
        print("\nPost-production")
        guard ensureRenderer(), let device else { skip("post", "no Metal device"); return }
        guard let source else { skip("post", "nothing was recorded to work on"); return }

        var project: PostProject?
        check("probe the recording") {
            let probed = try await60 { try await PostRenderer.probe(url: source) }
            try expect(probed.hasVideo && probed.hasAudio, "probe says video \(probed.hasVideo), audio \(probed.hasAudio)")
            try expect(probed.duration > 0.5, "probe duration \(probed.duration)")
            var p = PostProject(sourcePath: source.path, media: probed)
            p.output = PostOutputSettings(container: .mp4, codec: .h264, rateControl: .bitrate(4_000),
                                          audioBitrateKbps: 128)
            // One video filter and one real audio insert, so both paths do work.
            p.videoFilters = [FilterDescriptor(type: .colorCorrection(ColorCorrectionFilter(saturation: 0.2)))]
            var eq = ChannelEQSettings()
            eq.enabled = true
            eq.bands[3].enabled = true
            eq.bands[3].gainDB = -6
            let eqInsert = p.audioChain.add(.channelEQ)
            p.audioChain[eqInsert.id]?.settings = .channelEQ(eq)
            p.masterGainDB = -3
            project = p
        }
        guard let project else { return }

        check("render the pass and bake it into a new file") {
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("upstage-selftest-post-\(UUID().uuidString).mp4")
            let renderer = PostRenderer()
            let url = try await60 { try await renderer.render(project: project, to: out, device: device, progress: { _ in }) }
            try expect(FileManager.default.fileExists(atPath: url.path), "no output at \(url.path)")
            let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            try expect(bytes > 2_000, "output is only \(bytes) bytes")

            let probed = try await60 { try await PostRenderer.probe(url: url) }
            try expect(probed.hasVideo && probed.hasAudio, "output has video \(probed.hasVideo), audio \(probed.hasAudio)")
            try expect(abs(probed.duration - project.renderDuration) < 0.35,
                       "output is \(probed.duration) s, source pass is \(project.renderDuration) s")
            print("       \(url.lastPathComponent), \(bytes) bytes, \(String(format: "%.2f", probed.duration)) s")
        }

        check("audition the processed audio") {
            let renderer = PostRenderer()
            let url = try await60 { try await renderer.auditionAudio(project: project, from: 0, seconds: 0.5) }
            try expect(FileManager.default.fileExists(atPath: url.path), "no audition file")
            let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            try expect(bytes > 1_000, "audition file is only \(bytes) bytes")
        }

        check("render a still through the filter chain") {
            let image = try await60 { try await PostRenderer.previewImage(project: project, at: 0.2, device: device) }
            guard let image else { throw Failure("no preview image") }
            try expect(image.width > 0 && image.height > 0, "preview is \(image.width)x\(image.height)")
        }
    }

    /// Runs an async throwing body from this synchronous test and waits for it.
    private static func await60<T>(_ body: @escaping () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        Task {
            do { result = .success(try await body()) } catch { result = .failure(error) }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 120) == .timedOut { throw Failure("timed out after 120 s") }
        switch result! {
        case .success(let v): return v
        case .failure(let e): throw e
        }
    }

    // MARK: encoders

    private static func encoderChecks() {
        print("\nEncoders")
        guard ensureRenderer(), let device, let renderer else { skip("encoders", "no renderer"); return }
        for codec in [VideoCodec.h264, .hevc] {
            check("VideoToolbox \(codec)") {
                let size = Size2D(width: 640, height: 360)
                guard let encoder = VideoEncoder(codec: codec, size: size, frameRate: 30,
                                                 rateControl: .bitrate(4_000), keyframeIntervalSeconds: 2) else {
                    throw Failure("the compression session could not be created")
                }
                let counter = Counter()
                encoder.onFrame = { _ in counter.bump() }
                guard let pool = PixelBufferPool(size: size) else { throw Failure("no pixel buffer pool") }
                let cache = TextureCache(device: device)
                for i in 0..<10 {
                    guard let pb = pool.makeBuffer(), let dst = cache.texture(from: pb) else { throw Failure("no texture") }
                    let item = RenderItem(sourceID: UUID(), texture: nil,
                                          solidColor: RGBA(r: Double(i) / 10, g: 0.5, b: 0.5, a: 1),
                                          displayedSize: size, quarterTurns: 0, mirror: false,
                                          transform: Transform(), filters: [], upscale: .auto)
                    guard let cb = renderer.commandQueue.makeCommandBuffer() else { throw Failure("no command buffer") }
                    renderer.render(cb, scene: RenderScene(items: [item], canvasSize: size), into: dst.0)
                    cb.commit()
                    cb.waitUntilCompleted()
                    encoder.encode(pb, pts: Double(i) / 30)
                }
                encoder.flush()
                // The callback is asynchronous; give the session a moment to drain.
                let deadline = Date().addingTimeInterval(10)
                while counter.value == 0 && Date() < deadline { usleep(50_000) }
                try expect(counter.value > 0, "the encoder produced no frames")
                print("       \(counter.value) frame(s), \(encoder.framesIn) in, \(encoder.framesOut) out")
            }
        }
    }

    // MARK: audio

    private static func audioChecks() {
        print("\nAudio")
        check("enumerate audio devices") {
            let devices = CoreAudioDevices.all()
            print("       \(devices.count) device(s): \(devices.prefix(4).map(\.name).joined(separator: ", "))")
        }
        check("the mixer runs a channel strip over a synthetic block") {
            let mixer = AudioMixer()
            var settings = SourceAudioSettings()
            var eq = ChannelEQSettings()
            eq.enabled = true
            eq.bands[0].enabled = true
            let eqInsert = settings.inserts.add(.channelEQ)
            settings.inserts[eqInsert.id]?.settings = .channelEQ(eq)
            _ = settings.inserts.add(.compressor)
            let id = UUID()
            mixer.addSource(id, output: AudioSourceOutput(), audio: settings)
            guard let strip = mixer.stripProcessor(for: id) else { throw Failure("no strip for the source") }
            var left = [Float](repeating: 0, count: 480)
            var right = [Float](repeating: 0, count: 480)
            for i in 0..<480 { left[i] = Float(sin(Double(i) * 0.07)); right[i] = left[i] }
            var buffers = [left, right]
            strip.setChannels(2)
            strip.process(buffers: &buffers, frames: 480)
            for plane in buffers {
                for v in plane { try expect(v.isFinite, "the strip produced a non-finite sample") }
            }
        }
    }

    // MARK: SwiftUI

    private static func uiChecks() {
        print("\nUser interface")
        let state = AppState()
        // Lay each window's root view out off-screen. SwiftUI evaluates every body
        // and resolves every binding, so a view that cannot be built fails here
        // instead of on someone's desk.
        layout("MainView", MainView().environmentObject(state), size: CGSize(width: 1400, height: 900))
        let eqInsert = state.addInsert(.channelEQ, to: .master)
        layout("ChannelEQView", ChannelEQView(target: .master, insertID: eqInsert).environmentObject(state),
               size: CGSize(width: 900, height: 620))
        layout("ChannelStripView", ChannelStripView(target: .master).environmentObject(state),
               size: CGSize(width: 520, height: 700))
        layout("PostView", PostView().environmentObject(state), size: CGSize(width: 1200, height: 800))
        layout("SettingsView", SettingsView().environmentObject(state), size: CGSize(width: 900, height: 700))
    }

    private static func layout<V: View>(_ name: String, _ view: V, size: CGSize) {
        check("lay out \(name)") {
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw Failure("no bitmap representation")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            try expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0,
                       "rendered \(rep.pixelsWide)x\(rep.pixelsHigh)")
        }
    }
}
