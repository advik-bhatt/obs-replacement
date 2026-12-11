import Foundation

/// What a probe found in a recorded file.
public struct PostMediaInfo: Codable, Equatable, Hashable, Sendable {
    public var duration: Double
    public var videoSize: Size2D?
    public var frameRate: Double?
    public var audioChannels: Int
    public var audioSampleRate: Double
    public var videoCodecDescription: String?
    public var audioCodecDescription: String?

    public init(duration: Double = 0, videoSize: Size2D? = nil, frameRate: Double? = nil,
                audioChannels: Int = 0, audioSampleRate: Double = 48_000,
                videoCodecDescription: String? = nil, audioCodecDescription: String? = nil) {
        self.duration = duration
        self.videoSize = videoSize
        self.frameRate = frameRate
        self.audioChannels = audioChannels
        self.audioSampleRate = audioSampleRate
        self.videoCodecDescription = videoCodecDescription
        self.audioCodecDescription = audioCodecDescription
    }

    public var hasVideo: Bool { videoSize != nil }
    public var hasAudio: Bool { audioChannels > 0 }
}

public struct PostTrim: Codable, Equatable, Hashable, Sendable {
    /// Seconds from the start of the file.
    public var start: Double
    /// Seconds from the start of the file; nil means "to the end".
    public var end: Double?

    public init(start: Double = 0, end: Double? = nil) {
        self.start = start
        self.end = end
    }

    public static let full = PostTrim()
    public var isFull: Bool { start <= 0 && end == nil }
}

public struct PostOutputSettings: Codable, Equatable, Hashable, Sendable {
    public var container: ContainerFormat
    public var codec: VideoCodec
    public var rateControl: RateControl
    public var keyframeIntervalSeconds: Double
    public var audioBitrateKbps: Int
    /// nil keeps the source size; set it to render a different resolution (upscaled on the GPU).
    public var size: Size2D?
    /// nil keeps the source frame rate.
    public var frameRate: Double?
    /// Appended to the source's file name, before the extension.
    public var filenameSuffix: String

    public init(container: ContainerFormat = .mp4, codec: VideoCodec = .hevc,
                rateControl: RateControl = .bitrate(40_000), keyframeIntervalSeconds: Double = 2,
                audioBitrateKbps: Int = 256, size: Size2D? = nil, frameRate: Double? = nil,
                filenameSuffix: String = " post") {
        self.container = container
        self.codec = codec
        self.rateControl = rateControl
        self.keyframeIntervalSeconds = keyframeIntervalSeconds
        self.audioBitrateKbps = audioBitrateKbps
        self.size = size
        self.frameRate = frameRate
        self.filenameSuffix = filenameSuffix
    }
}

/// A post-production pass over one recorded file: the same video filter chain the
/// live compositor runs and the same audio channel strip the mixer runs, applied
/// offline and baked into a new file. The model is codable so a pass can be saved
/// beside the recording and re-rendered later.
public struct PostProject: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// Absolute path of the recording being worked on.
    public var sourcePath: String
    public var media: PostMediaInfo
    public var trim: PostTrim
    /// Applied to the decoded frame in order, exactly as a source's filters are live.
    public var videoFilters: [FilterDescriptor]
    /// Applied to the decoded audio in order, exactly as a mixer channel strip is live.
    public var audioChain: AudioInsertChain
    public var masterGainDB: Double
    /// Scaler used when the output size differs from the source size.
    public var upscale: UpscaleMode
    public var output: PostOutputSettings

    public init(id: UUID = UUID(), sourcePath: String, media: PostMediaInfo = PostMediaInfo(),
                trim: PostTrim = .full, videoFilters: [FilterDescriptor] = [],
                audioChain: AudioInsertChain = .empty, masterGainDB: Double = 0,
                upscale: UpscaleMode = .auto, output: PostOutputSettings = PostOutputSettings()) {
        self.id = id
        self.sourcePath = sourcePath
        self.media = media
        self.trim = trim
        self.videoFilters = videoFilters
        self.audioChain = audioChain
        self.masterGainDB = masterGainDB
        self.upscale = upscale
        self.output = output
    }

    /// Length of the rendered file in seconds.
    public var renderDuration: Double {
        let end = min(trim.end ?? media.duration, media.duration)
        return max(0, end - max(0, trim.start))
    }

    public var startTime: Double { max(0, min(trim.start, media.duration)) }
    public var endTime: Double { min(trim.end ?? media.duration, media.duration) }

    public mutating func clampTrim() {
        trim.start = max(0, min(trim.start, media.duration))
        if let e = trim.end {
            trim.end = min(max(e, trim.start), media.duration)
            if trim.end == media.duration { trim.end = nil }
        }
    }

    public var activeVideoFilters: [FilterType] {
        videoFilters.filter { $0.enabled }.map { $0.type }
    }

    public var changesVideo: Bool {
        !activeVideoFilters.isEmpty || output.size != nil || output.frameRate != nil
    }

    public var changesAudio: Bool {
        audioChain.hasActiveInsert || abs(masterGainDB) > 1e-9
    }

    /// A pass that would only transcode: worth telling the user before they wait.
    public var isPassThrough: Bool { !changesVideo && !changesAudio && trim.isFull }

    /// Suggested output file name: the source name plus the suffix and the container extension.
    public var suggestedOutputName: String {
        let url = URL(fileURLWithPath: sourcePath)
        let base = url.deletingPathExtension().lastPathComponent
        let ext = output.container == .mov ? "mov" : "mp4"
        return base + output.filenameSuffix + "." + ext
    }

    public var suggestedOutputPath: String {
        URL(fileURLWithPath: sourcePath)
            .deletingLastPathComponent()
            .appendingPathComponent(suggestedOutputName)
            .path
    }

    /// Everything that would stop a render, in words the UI can show.
    public func problems() -> [String] {
        var out: [String] = []
        if sourcePath.isEmpty { out.append("No file chosen.") }
        if media.duration <= 0 { out.append("The file reports no duration; it may still be being written.") }
        if !media.hasVideo && !media.hasAudio { out.append("The file has neither a video nor an audio track.") }
        if renderDuration <= 0 { out.append("The trim range is empty.") }
        if output.codec.isProRes && output.container != .mov {
            out.append("ProRes has to be written into a MOV container.")
        }
        if !media.hasVideo && output.size != nil {
            out.append("The file has no video track, so a render size has no effect.")
        }
        if case .bitrate(let kbps) = output.rateControl, kbps <= 0 {
            out.append("The bitrate has to be above zero.")
        }
        return out
    }

    public var canRender: Bool { problems().isEmpty }
}
