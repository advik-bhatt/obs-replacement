import Foundation

/// Anything that can process planar float audio in place: the EQ, the dynamics
/// processors and a whole insert chain all qualify, so the mixer, the offline
/// renderer and the tests drive them through one door.
public protocol AudioEffectProcessing: AnyObject {
    func process(planes: [UnsafeMutablePointer<Float>], frames: Int)
    func reset()
}

extension AudioEffectProcessing {
    /// Offline helper: process arrays instead of raw pointers. Used by the
    /// post-production renderer and the tests, never on the audio thread.
    public func process(buffers: inout [[Float]], frames: Int) {
        guard !buffers.isEmpty, frames > 0 else { return }
        var pointers: [UnsafeMutablePointer<Float>] = []
        for c in 0..<buffers.count {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            let n = min(frames, buffers[c].count)
            for f in 0..<n { p[f] = buffers[c][f] }
            pointers.append(p)
        }
        process(planes: pointers, frames: frames)
        for c in 0..<buffers.count {
            let n = min(frames, buffers[c].count)
            for f in 0..<n { buffers[c][f] = pointers[c][f] }
        }
        pointers.forEach { $0.deallocate() }
    }

    /// Offline helper for one mono buffer.
    public func processed(_ input: [Float]) -> [Float] {
        var buffers = [input]
        process(buffers: &buffers, frames: input.count)
        return buffers[0]
    }
}

/// One slot in a channel strip. The model is codable and lives in the scene
/// collection, so a strip survives a restart; the runtime half
/// (`AudioInsertChainProcessor`) keeps the DSP state keyed by insert id, so
/// reordering or editing a plug-in does not reset the others.
public enum AudioEffectSettings: Codable, Equatable, Hashable, Sendable {
    case gain(GainSettings)
    case channelEQ(ChannelEQSettings)
    case compressor(CompressorSettings)
    case noiseGate(NoiseGateSettings)
    case limiter(LimiterSettings)

    public var displayName: String {
        switch self {
        case .gain: return "Gain"
        case .channelEQ: return "Channel EQ"
        case .compressor: return "Compressor"
        case .noiseGate: return "Noise Gate"
        case .limiter: return "Limiter"
        }
    }

    public var kind: AudioEffectKind {
        switch self {
        case .gain: return .gain
        case .channelEQ: return .channelEQ
        case .compressor: return .compressor
        case .noiseGate: return .noiseGate
        case .limiter: return .limiter
        }
    }
}

public enum AudioEffectKind: String, Codable, CaseIterable, Hashable, Sendable {
    case gain, channelEQ, compressor, noiseGate, limiter

    public var displayName: String { defaults.displayName }

    public var defaults: AudioEffectSettings {
        switch self {
        case .gain: return .gain(GainSettings())
        case .channelEQ: return .channelEQ(ChannelEQSettings())
        case .compressor: return .compressor(CompressorSettings())
        case .noiseGate: return .noiseGate(NoiseGateSettings())
        case .limiter: return .limiter(LimiterSettings())
        }
    }
}

public struct AudioInsert: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var settings: AudioEffectSettings

    public init(id: UUID = UUID(), name: String? = nil, enabled: Bool = true, settings: AudioEffectSettings) {
        self.id = id
        self.name = name ?? settings.displayName
        self.enabled = enabled
        self.settings = settings
    }

    public static func channelEQ(_ eq: ChannelEQSettings = ChannelEQSettings()) -> AudioInsert {
        AudioInsert(settings: .channelEQ(eq))
    }
}

public struct AudioInsertChain: Codable, Equatable, Hashable, Sendable {
    public var inserts: [AudioInsert]

    public init(inserts: [AudioInsert] = []) {
        self.inserts = inserts
    }

    public static let empty = AudioInsertChain()

    public var isEmpty: Bool { inserts.isEmpty }
    public var hasActiveInsert: Bool { inserts.contains { $0.enabled } }

    public subscript(id: UUID) -> AudioInsert? {
        get { inserts.first { $0.id == id } }
        set {
            guard let newValue else {
                inserts.removeAll { $0.id == id }
                return
            }
            if let i = inserts.firstIndex(where: { $0.id == id }) { inserts[i] = newValue } else { inserts.append(newValue) }
        }
    }

    public mutating func add(_ kind: AudioEffectKind) -> AudioInsert {
        let insert = AudioInsert(settings: kind.defaults)
        inserts.append(insert)
        return insert
    }

    public mutating func move(from: Int, to: Int) {
        guard inserts.indices.contains(from), to >= 0, to <= inserts.count else { return }
        let item = inserts.remove(at: from)
        inserts.insert(item, at: min(to, inserts.count))
    }

    /// First Channel EQ in the chain, which is what the EQ window edits by default.
    public var firstChannelEQ: (id: UUID, settings: ChannelEQSettings)? {
        for insert in inserts {
            if case .channelEQ(let eq) = insert.settings { return (insert.id, eq) }
        }
        return nil
    }
}

/// Runs an `AudioInsertChain` in order over planar float audio.
public final class AudioInsertChainProcessor: AudioEffectProcessing {
    public private(set) var chain: AudioInsertChain
    public let sampleRate: Double
    public private(set) var channels: Int

    private var eqs: [UUID: ChannelEQProcessor] = [:]
    private var gains: [UUID: GainProcessor] = [:]
    private var compressors: [UUID: CompressorProcessor] = [:]
    private var gates: [UUID: NoiseGateProcessor] = [:]
    private var limiters: [UUID: LimiterProcessor] = [:]

    public init(chain: AudioInsertChain = .empty, sampleRate: Double = 48_000, channels: Int = 2) {
        self.chain = chain
        self.sampleRate = sampleRate
        self.channels = channels
        sync()
    }

    /// True when at least one insert is enabled, so callers can skip the work entirely.
    public var isActive: Bool { chain.hasActiveInsert }

    /// Total added latency of the enabled inserts, in frames.
    public var latencyFrames: Int {
        var total = 0
        for insert in chain.inserts where insert.enabled {
            switch insert.settings {
            case .channelEQ: total += eqs[insert.id]?.latencyFrames ?? 0
            case .compressor: total += compressors[insert.id]?.latencyFrames ?? 0
            case .limiter: total += limiters[insert.id]?.latencyFrames ?? 0
            case .gain, .noiseGate: break
            }
        }
        return total
    }

    public func update(chain new: AudioInsertChain) {
        guard new != chain else { return }
        chain = new
        sync()
    }

    public func setChannels(_ n: Int) {
        guard n > 0, n != channels else { return }
        channels = n
        eqs.values.forEach { $0.setChannels(n) }
        compressors.removeAll()
        gates.removeAll()
        limiters.removeAll()
        sync()
    }

    public func reset() {
        eqs.values.forEach { $0.reset() }
        compressors.values.forEach { $0.reset() }
        gates.values.forEach { $0.reset() }
        limiters.values.forEach { $0.reset() }
    }

    /// Gain reduction of a dynamics insert in dB (0 when it is not reducing), for metering.
    public func reductionDB(forInsert id: UUID) -> Double? {
        if let c = compressors[id] { return c.reductionDB }
        if let g = gates[id] { return g.reductionDB }
        if let l = limiters[id] { return l.reductionDB }
        return nil
    }

    /// The live EQ processor for an insert, so the UI can read its analyser and latency.
    public func eqProcessor(forInsert id: UUID) -> ChannelEQProcessor? { eqs[id] }

    private func sync() {
        var liveIDs = Set<UUID>()
        for insert in chain.inserts {
            liveIDs.insert(insert.id)
            switch insert.settings {
            case .gain(let s):
                if let p = gains[insert.id] { p.settings = s }
                else { gains[insert.id] = GainProcessor(settings: s) }
            case .channelEQ(let s):
                if let p = eqs[insert.id] { p.update(settings: s) }
                else { eqs[insert.id] = ChannelEQProcessor(settings: s, sampleRate: sampleRate, channels: channels) }
            case .compressor(let s):
                if let p = compressors[insert.id] { p.update(settings: s) }
                else { compressors[insert.id] = CompressorProcessor(settings: s, sampleRate: sampleRate, channels: channels) }
            case .noiseGate(let s):
                if let p = gates[insert.id] { p.update(settings: s) }
                else { gates[insert.id] = NoiseGateProcessor(settings: s, sampleRate: sampleRate, channels: channels) }
            case .limiter(let s):
                if let p = limiters[insert.id] { p.update(settings: s) }
                else { limiters[insert.id] = LimiterProcessor(settings: s, sampleRate: sampleRate, channels: channels) }
            }
        }
        eqs = eqs.filter { liveIDs.contains($0.key) }
        gains = gains.filter { liveIDs.contains($0.key) }
        compressors = compressors.filter { liveIDs.contains($0.key) }
        gates = gates.filter { liveIDs.contains($0.key) }
        limiters = limiters.filter { liveIDs.contains($0.key) }
    }

    public func process(planes: [UnsafeMutablePointer<Float>], frames: Int) {
        guard frames > 0, !planes.isEmpty, chain.hasActiveInsert else { return }
        if planes.count != channels { setChannels(planes.count) }
        for insert in chain.inserts where insert.enabled {
            switch insert.settings {
            case .gain: gains[insert.id]?.process(planes: planes, frames: frames)
            case .channelEQ: eqs[insert.id]?.process(planes: planes, frames: frames)
            case .compressor: compressors[insert.id]?.process(planes: planes, frames: frames)
            case .noiseGate: gates[insert.id]?.process(planes: planes, frames: frames)
            case .limiter: limiters[insert.id]?.process(planes: planes, frames: frames)
            }
        }
    }

}
