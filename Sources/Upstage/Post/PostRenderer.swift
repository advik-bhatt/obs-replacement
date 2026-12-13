import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import UpstageCore

enum PostRenderError: LocalizedError {
    case noTracks
    case reader(String)
    case writer(String)
    case renderer(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noTracks: return "The file has no video or audio track Upstage can read."
        case .reader(let m): return "Could not read the file: \(m)"
        case .writer(let m): return "Could not write the file: \(m)"
        case .renderer(let m): return "The GPU render failed: \(m)"
        case .cancelled: return "Render cancelled."
        }
    }
}

/// Offline pass over a recorded file: decode, run the live video filter chain on
/// the GPU and the live audio channel strip on the samples, encode a new file.
/// The point is that nothing here is a second implementation — the shaders are
/// the compositor's shaders and the DSP is the mixer's DSP, so what is heard and
/// seen in the preview is what lands in the rendered file.
final class PostRenderer {
    private let queue = DispatchQueue(label: "upstage.post.render", qos: .userInitiated)
    private let cancelLock = NSLock()
    private var cancelled = false

    func cancel() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
    }

    private var isCancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelled
    }

    // MARK: probing

    /// Read what is in a file so a `PostProject` can describe it.
    static func probe(url: URL) async throws -> PostMediaInfo {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty || !audioTracks.isEmpty else { throw PostRenderError.noTracks }

        var info = PostMediaInfo(duration: CMTimeGetSeconds(duration))
        if let v = videoTracks.first {
            let size = try await v.load(.naturalSize)
            let transform = try await v.load(.preferredTransform)
            let fps = try await v.load(.nominalFrameRate)
            let applied = size.applying(transform)
            info.videoSize = Size2D(Int(abs(applied.width).rounded()), Int(abs(applied.height).rounded()))
            info.frameRate = fps > 0 ? Double(fps) : nil
            if let desc = try await v.load(.formatDescriptions).first {
                info.videoCodecDescription = fourCC(CMFormatDescriptionGetMediaSubType(desc))
            }
        }
        if let a = audioTracks.first {
            let descs = try await a.load(.formatDescriptions)
            if let desc = descs.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                info.audioChannels = Int(asbd.mChannelsPerFrame)
                info.audioSampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48_000
                info.audioCodecDescription = fourCC(asbd.mFormatID)
            } else {
                info.audioChannels = 2
            }
        }
        return info
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        let s = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
        return s.isEmpty ? String(code) : s
    }

    // MARK: render

    /// Render `project` to `outputURL`. `progress` is called on an arbitrary queue
    /// with 0...1 and is only ever monotonic.
    func render(project: PostProject, to outputURL: URL,
                device: MTLDevice,
                progress: @escaping (Double) -> Void) async throws -> URL {
        let source = URL(fileURLWithPath: project.sourcePath)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty || !audioTracks.isEmpty else { throw PostRenderError.noTracks }

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try runPass(project: project, asset: asset,
                                videoTrack: videoTracks.first, audioTrack: audioTracks.first,
                                outputURL: outputURL, device: device, progress: progress)
                    continuation.resume(returning: outputURL)
                } catch {
                    try? FileManager.default.removeItem(at: outputURL)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runPass(project: PostProject, asset: AVURLAsset,
                         videoTrack: AVAssetTrack?, audioTrack: AVAssetTrack?,
                         outputURL: URL, device: MTLDevice,
                         progress: @escaping (Double) -> Void) throws {
        let sampleRate = 48_000.0
        let channels = 2
        let start = CMTime(seconds: project.startTime, preferredTimescale: 90_000)
        let duration = CMTime(seconds: max(0.001, project.renderDuration), preferredTimescale: 90_000)

        // Reader: BGRA frames and interleaved 32-bit float audio.
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw PostRenderError.reader("\(error)") }
        reader.timeRange = CMTimeRange(start: start, duration: duration)

        var videoOutput: AVAssetReaderTrackOutput?
        if let videoTrack {
            let out = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) { reader.add(out); videoOutput = out }
        }
        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
            ])
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) { reader.add(out); audioOutput = out }
        }

        // Writer.
        let fileType: AVFileType = project.output.container == .mov ? .mov : .mp4
        try? FileManager.default.removeItem(at: outputURL)
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType) }
        catch { throw PostRenderError.writer("\(error)") }

        let sourceSize = project.media.videoSize ?? Size2D(1920, 1080)
        let outSize = project.output.size ?? sourceSize
        let sourceFPS = project.media.frameRate ?? 60
        let targetFPS = project.output.frameRate ?? sourceFPS

        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        if videoOutput != nil {
            var settings: [String: Any] = [AVVideoWidthKey: outSize.width, AVVideoHeightKey: outSize.height]
            var compression: [String: Any] = [:]
            switch project.output.codec {
            case .h264:
                settings[AVVideoCodecKey] = AVVideoCodecType.h264
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                compression[AVVideoAllowFrameReorderingKey] = true
            case .hevc:
                settings[AVVideoCodecKey] = AVVideoCodecType.hevc
                compression[AVVideoAllowFrameReorderingKey] = true
            case .proRes422:
                settings[AVVideoCodecKey] = AVVideoCodecType.proRes422
            case .proRes4444:
                settings[AVVideoCodecKey] = AVVideoCodecType.proRes4444
            }
            if !project.output.codec.isProRes {
                switch project.output.rateControl {
                case .bitrate(let kbps): compression[AVVideoAverageBitRateKey] = kbps * 1000
                case .quality(let q): compression[AVVideoQualityKey] = q
                }
                compression[AVVideoMaxKeyFrameIntervalKey] = max(1, Int(targetFPS * project.output.keyframeIntervalSeconds))
                compression[AVVideoExpectedSourceFrameRateKey] = targetFPS
                settings[AVVideoCompressionPropertiesKey] = compression
            }
            guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
                throw PostRenderError.writer("\(project.output.codec.label) is not supported in \(project.output.container.label)")
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outSize.width,
                kCVPixelBufferHeightKey as String: outSize.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
            guard writer.canAdd(input) else { throw PostRenderError.writer("cannot add the video track") }
            writer.add(input)
            videoInput = input
            adaptor = ad
        }

        var audioInput: AVAssetWriterInput?
        var audioFormat: CMAudioFormatDescription?
        if audioOutput != nil {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: project.output.audioBitrateKbps * 1000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
            var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                                   mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                   mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
                                                   mBytesPerFrame: UInt32(4 * channels),
                                                   mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32,
                                                   mReserved: 0)
            var fd: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                           formatDescriptionOut: &fd)
            audioFormat = fd
        }

        guard writer.startWriting() else {
            throw PostRenderError.writer(writer.error?.localizedDescription ?? "startWriting failed")
        }
        guard reader.startReading() else {
            throw PostRenderError.reader(reader.error?.localizedDescription ?? "startReading failed")
        }
        writer.startSession(atSourceTime: .zero)

        // GPU side: its own renderer so the live compositor's scratch textures are untouched.
        var renderer: Renderer?
        var textureCache: TextureCache?
        var pool: PixelBufferPool?
        let filters = project.activeVideoFilters
        if videoInput != nil {
            do { renderer = try Renderer(device: device) } catch { throw PostRenderError.renderer("\(error)") }
            textureCache = TextureCache(device: device)
            pool = PixelBufferPool(size: outSize)
            if pool == nil { throw PostRenderError.renderer("could not allocate the output pixel buffer pool") }
        }

        // Audio side: the mixer's own channel strip, offline.
        let strip = AudioInsertChainProcessor(chain: project.audioChain, sampleRate: sampleRate, channels: channels)
        let masterGain = Float(pow(10, project.masterGainDB / 20))

        let totalSeconds = max(0.001, project.renderDuration)
        var audioFramesWritten: Int64 = 0
        var videoDone = videoOutput == nil
        var audioDone = audioOutput == nil
        var nextVideoOutputTime = 0.0
        // Only thin frames when the target really is lower than the source: a variable
        // frame rate recording jitters, and gating at the source rate would drop frames
        // that arrived a hair early.
        let thinningFrames = project.output.frameRate != nil && targetFPS < sourceFPS - 0.01
        let frameInterval = thinningFrames && targetFPS > 0 ? 1 / targetFPS : 0
        var lastProgress = 0.0

        while !videoDone || !audioDone {
            if isCancelled {
                reader.cancelReading()
                writer.cancelWriting()
                throw PostRenderError.cancelled
            }
            if writer.status == .failed {
                throw PostRenderError.writer(writer.error?.localizedDescription ?? "writer failed")
            }

            if !videoDone, let out = videoOutput, let input = videoInput, let adaptor,
               let renderer, let textureCache, let pool {
                if input.isReadyForMoreMediaData {
                    if let sample = out.copyNextSampleBuffer() {
                        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) - project.startTime
                        if let pixelBuffer = CMSampleBufferGetImageBuffer(sample) {
                            // Frame rate reduction: keep the first frame of each output slot.
                            if frameInterval > 0, pts + 1e-6 < nextVideoOutputTime {
                                // skipped
                            } else {
                                if frameInterval > 0 { nextVideoOutputTime = max(nextVideoOutputTime + frameInterval, pts) }
                                if let processed = Self.processFrame(pixelBuffer: pixelBuffer, filters: filters,
                                                                    outSize: outSize, upscale: project.upscale,
                                                                    renderer: renderer, textureCache: textureCache,
                                                                    pool: pool) {
                                    let time = CMTime(seconds: max(0, pts), preferredTimescale: 90_000)
                                    if !adaptor.append(processed, withPresentationTime: time) {
                                        throw PostRenderError.writer(writer.error?.localizedDescription ?? "appending a frame failed")
                                    }
                                }
                            }
                        }
                        let fraction = min(1, max(0, pts / totalSeconds))
                        if fraction > lastProgress + 0.002 {
                            lastProgress = fraction
                            progress(fraction)
                        }
                    } else {
                        input.markAsFinished()
                        videoDone = true
                    }
                }
            }

            if !audioDone, let out = audioOutput, let input = audioInput, let audioFormat {
                if input.isReadyForMoreMediaData {
                    if let sample = out.copyNextSampleBuffer() {
                        if let processed = Self.processAudio(sample: sample, strip: strip, masterGain: masterGain,
                                                            channels: channels, sampleRate: sampleRate,
                                                            format: audioFormat, framesWritten: &audioFramesWritten) {
                            if !input.append(processed) {
                                throw PostRenderError.writer(writer.error?.localizedDescription ?? "appending audio failed")
                            }
                        }
                        if videoDone {
                            let fraction = min(1, Double(audioFramesWritten) / sampleRate / totalSeconds)
                            if fraction > lastProgress + 0.002 {
                                lastProgress = fraction
                                progress(fraction)
                            }
                        }
                    } else {
                        input.markAsFinished()
                        audioDone = true
                    }
                }
            }

            if reader.status == .failed {
                throw PostRenderError.reader(reader.error?.localizedDescription ?? "read failed")
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        if writer.status == .failed {
            throw PostRenderError.writer(writer.error?.localizedDescription ?? "finishWriting failed")
        }
        progress(1)
    }

    // MARK: frame and sample work

    /// One decoded frame through the filter chain and the scaler, into a pooled buffer.
    static func processFrame(pixelBuffer: CVPixelBuffer, filters: [FilterType], outSize: Size2D,
                            upscale: UpscaleMode, renderer: Renderer, textureCache: TextureCache,
                            pool: PixelBufferPool) -> CVPixelBuffer? {
        guard let source = textureCache.texture(from: pixelBuffer) else { return nil }
        let sourceTexture = source.0
        guard let cb = renderer.commandQueue.makeCommandBuffer() else { return nil }
        var texture = renderer.applyFilters(cb, filters: filters, keyPrefix: "post", input: sourceTexture)
        let size = Renderer.size(of: texture)
        if size != outSize {
            if let scaled = renderer.upscale(cb, input: texture, to: outSize, mode: upscale, key: "post.scale") {
                texture = scaled
            } else if let scaled = renderer.lanczos(cb, input: texture, to: outSize, key: "post.lanczos") {
                texture = scaled
            }
        }
        guard let destination = pool.makeBuffer(),
              let destPair = textureCache.texture(from: destination) else { return nil }
        let destTexture = destPair.0
        if Renderer.size(of: texture) == Renderer.size(of: destTexture) {
            guard let blit = cb.makeBlitCommandEncoder() else { return nil }
            blit.copy(from: texture, to: destTexture)
            blit.endEncoding()
        } else {
            renderer.drawFitted(cb, texture: texture, into: destTexture,
                                background: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))
        }
        cb.commit()
        cb.waitUntilCompleted()
        return destination
    }

    /// One audio sample buffer through the channel strip. `framesWritten` keeps the
    /// output timeline continuous so the render starts at zero however the file was trimmed.
    static func processAudio(sample: CMSampleBuffer, strip: AudioInsertChainProcessor, masterGain: Float,
                            channels: Int, sampleRate: Double, format: CMAudioFormatDescription,
                            framesWritten: inout Int64) -> CMSampleBuffer? {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, let blockBuffer = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var length = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
              let dataPointer else { return nil }
        let available = length / (4 * channels)
        let count = min(frames, available)
        guard count > 0 else { return nil }

        let interleaved = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: Float.self)
        var planes = (0..<channels).map { c in
            (0..<count).map { f in interleaved[f * channels + c] }
        }
        strip.process(buffers: &planes, frames: count)
        if masterGain != 1 {
            for c in 0..<channels {
                for f in 0..<count { planes[c][f] *= masterGain }
            }
        }
        var output = [Float](repeating: 0, count: count * channels)
        for f in 0..<count {
            for c in 0..<channels { output[f * channels + c] = planes[c][f] }
        }

        let byteCount = count * channels * 4
        var outBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                                                 flags: 0, blockBufferOut: &outBlock) == noErr,
              let outBlock else { return nil }
        let status = output.withUnsafeBytes { src in
            CMBlockBufferReplaceDataBytes(with: src.baseAddress!, blockBuffer: outBlock,
                                          offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard status == noErr else { return nil }

        let pts = CMTime(value: framesWritten, timescale: CMTimeScale(sampleRate))
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: outBlock, dataReady: true,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                   sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out) == noErr else {
            return nil
        }
        framesWritten += Int64(count)
        return out
    }

    // MARK: audition

    /// Render a short slice of the processed audio to a temporary m4a so the pass
    /// can be heard before committing to a full render. Same DSP as the render.
    func auditionAudio(project: PostProject, from start: Double, seconds: Double) async throws -> URL {
        let source = URL(fileURLWithPath: project.sourcePath)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else { throw PostRenderError.noTracks }
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("upstage-audition-\(UUID().uuidString).m4a")

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try runAudition(project: project, asset: asset, track: track, start: start,
                                    seconds: seconds, outputURL: outputURL)
                    continuation.resume(returning: outputURL)
                } catch {
                    try? FileManager.default.removeItem(at: outputURL)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runAudition(project: PostProject, asset: AVURLAsset, track: AVAssetTrack,
                             start: Double, seconds: Double, outputURL: URL) throws {
        let sampleRate = 48_000.0
        let channels = 2
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw PostRenderError.reader("\(error)") }
        let begin = max(0, min(start, max(0, project.media.duration - 0.1)))
        reader.timeRange = CMTimeRange(start: CMTime(seconds: begin, preferredTimescale: 90_000),
                                       duration: CMTime(seconds: max(0.5, seconds), preferredTimescale: 90_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ])
        guard reader.canAdd(output) else { throw PostRenderError.reader("cannot read the audio track") }
        reader.add(output)

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a) }
        catch { throw PostRenderError.writer("\(error)") }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 256_000,
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw PostRenderError.writer("cannot add the audio track") }
        writer.add(input)

        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1,
                                               mBytesPerFrame: UInt32(4 * channels),
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32,
                                               mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        guard let format else { throw PostRenderError.writer("could not describe the audio format") }
        guard writer.startWriting(), reader.startReading() else {
            throw PostRenderError.writer(writer.error?.localizedDescription ?? "could not start")
        }
        writer.startSession(atSourceTime: .zero)

        let strip = AudioInsertChainProcessor(chain: project.audioChain, sampleRate: sampleRate, channels: channels)
        let masterGain = Float(pow(10, project.masterGainDB / 20))
        var framesWritten: Int64 = 0
        var done = false
        while !done {
            if isCancelled { reader.cancelReading(); writer.cancelWriting(); throw PostRenderError.cancelled }
            guard input.isReadyForMoreMediaData else { continue }
            if let sample = output.copyNextSampleBuffer() {
                if let processed = Self.processAudio(sample: sample, strip: strip, masterGain: masterGain,
                                                    channels: channels, sampleRate: sampleRate,
                                                    format: format, framesWritten: &framesWritten) {
                    if !input.append(processed) {
                        throw PostRenderError.writer(writer.error?.localizedDescription ?? "appending audio failed")
                    }
                }
            } else {
                input.markAsFinished()
                done = true
            }
        }
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        if writer.status == .failed {
            throw PostRenderError.writer(writer.error?.localizedDescription ?? "finishWriting failed")
        }
    }

    // MARK: preview

    /// A single frame at `time`, with the filter chain applied, for the preview pane.
    static func previewImage(project: PostProject, at time: Double, device: MTLDevice) async throws -> CGImage? {
        let source = URL(fileURLWithPath: project.sourcePath)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        if let size = project.media.videoSize {
            generator.maximumSize = CGSize(width: min(1920, size.width), height: min(1080, size.height))
        }
        let at = CMTime(seconds: max(0, time), preferredTimescale: 600)
        let (raw, _) = try await generator.image(at: at)
        let filters = project.activeVideoFilters
        guard !filters.isEmpty else { return raw }
        return applyFiltersToImage(raw, filters: filters, device: device) ?? raw
    }

    /// Upload a CGImage, run the chain, read it back. Only the preview uses this.
    static func applyFiltersToImage(_ image: CGImage, filters: [FilterType], device: MTLDevice) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let renderer = try? Renderer(device: device) else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        pixels.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .bgra8Unorm
        descriptor.width = width
        descriptor.height = height
        descriptor.usage = [.shaderRead, .renderTarget]
        descriptor.storageMode = .managed
        guard let input = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { raw in
            input.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                          withBytes: raw.baseAddress!, bytesPerRow: bytesPerRow)
        }
        guard let cb = renderer.commandQueue.makeCommandBuffer() else { return nil }
        let filtered = renderer.applyFilters(cb, filters: filters, keyPrefix: "post.preview", input: input)
        // The readback texture must be CPU-readable: the renderer's own textures
        // are private storage, and getBytes on one of those is a crash, not an
        // error. Managed storage works on Apple silicon and on Intel, as long as
        // the blit is synchronised before the CPU looks at it.
        let readbackDescriptor = MTLTextureDescriptor()
        readbackDescriptor.pixelFormat = Renderer.pixelFormat
        readbackDescriptor.width = width
        readbackDescriptor.height = height
        readbackDescriptor.usage = [.shaderRead]
        readbackDescriptor.storageMode = .managed
        guard let readback = device.makeTexture(descriptor: readbackDescriptor) else { return nil }
        readback.label = "post.preview.readback"
        if let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: filtered, to: readback)
            blit.synchronize(resource: readback)
            blit.endEncoding()
        }
        cb.commit()
        cb.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: bytesPerRow * height)
        out.withUnsafeMutableBytes { raw in
            readback.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow,
                              from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
