import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import UpstageCore

/// Which strip the channel-strip window is editing.
enum StripTarget: Hashable, Identifiable {
    case source(UUID)
    case master

    var id: String {
        switch self {
        case .source(let id): return id.uuidString
        case .master: return "master"
        }
    }
}

enum PostPhase: Equatable {
    case idle
    case probing
    case rendering(Double)
    case finished(URL)
    case failed(String)

    var isRendering: Bool { if case .rendering = self { return true }; return false }
}

// MARK: - Channel strips

extension AppState {
    func stripName(_ target: StripTarget) -> String {
        switch target {
        case .master: return "Master"
        case .source(let id): return collection.source(id)?.name ?? "Source"
        }
    }

    func insertChain(for target: StripTarget) -> AudioInsertChain {
        switch target {
        case .master: return profile.audio.masterInserts
        case .source(let id): return collection.source(id)?.audio.inserts ?? .empty
        }
    }

    func setInsertChain(_ chain: AudioInsertChain, for target: StripTarget) {
        switch target {
        case .master:
            profile.audio.masterInserts = chain
        case .source(let id):
            guard var d = collection.source(id) else { return }
            d.audio.inserts = chain
            collection.updateSource(d)
        }
    }

    @discardableResult
    func addInsert(_ kind: AudioEffectKind, to target: StripTarget) -> UUID {
        var chain = insertChain(for: target)
        let insert = chain.add(kind)
        setInsertChain(chain, for: target)
        return insert.id
    }

    func removeInsert(_ id: UUID, from target: StripTarget) {
        var chain = insertChain(for: target)
        chain.inserts.removeAll { $0.id == id }
        setInsertChain(chain, for: target)
    }

    func moveInsert(_ id: UUID, in target: StripTarget, by offset: Int) {
        var chain = insertChain(for: target)
        guard let index = chain.inserts.firstIndex(where: { $0.id == id }) else { return }
        let to = max(0, min(chain.inserts.count - 1, index + offset))
        guard to != index else { return }
        chain.move(from: index, to: to)
        setInsertChain(chain, for: target)
    }

    func updateInsert(_ insert: AudioInsert, in target: StripTarget) {
        var chain = insertChain(for: target)
        chain[insert.id] = insert
        setInsertChain(chain, for: target)
    }

    func insert(_ id: UUID, in target: StripTarget) -> AudioInsert? {
        insertChain(for: target)[id]
    }

    /// Read/write access to one insert's Channel EQ settings, for the EQ window.
    func channelEQ(_ id: UUID, in target: StripTarget) -> ChannelEQSettings? {
        guard let insert = insert(id, in: target), case .channelEQ(let eq) = insert.settings else { return nil }
        return eq
    }

    func setChannelEQ(_ eq: ChannelEQSettings, id: UUID, in target: StripTarget) {
        guard var insert = insert(id, in: target) else { return }
        insert.settings = .channelEQ(eq)
        updateInsert(insert, in: target)
    }

    /// The live processor, so the EQ window can draw the analyser and the dynamics
    /// rows can show gain reduction.
    func stripProcessor(for target: StripTarget) -> AudioInsertChainProcessor? {
        guard let engine else { return nil }
        switch target {
        case .master: return engine.mixer.stripProcessor(for: nil)
        case .source(let id): return engine.mixer.stripProcessor(for: id)
        }
    }

    /// Latency the enabled inserts add anywhere in the mixer, in milliseconds.
    var insertLatencyMs: Double {
        guard let engine else { return 0 }
        return Double(engine.mixer.insertLatencyFrames()) / 48_000 * 1000
    }

    /// A ready-made voice strip: EQ with a high pass, gate, compressor, limiter.
    func addVoiceStrip(to target: StripTarget) {
        var chain = insertChain(for: target)
        var eq = ChannelEQSettings()
        eq.bands[0].enabled = true           // high pass
        eq.bands[0].frequency = 80
        eq.bands[0].slopeDBPerOctave = 24
        eq.bands[2].enabled = true           // tame the boxiness
        eq.bands[2].frequency = 300
        eq.bands[2].gainDB = -2.5
        eq.bands[2].q = 1.2
        eq.bands[5].enabled = true           // presence
        eq.bands[5].frequency = 5000
        eq.bands[5].gainDB = 2
        eq.bands[5].q = 0.8
        chain.inserts.append(AudioInsert(name: "Noise Gate", settings: .noiseGate(
            NoiseGateSettings(openThresholdDB: -38, closeThresholdDB: -48, attackMs: 2,
                              holdMs: 180, releaseMs: 150, rangeDB: -45, sidechainHighPassHz: 120))))
        chain.inserts.append(AudioInsert(name: "Channel EQ", settings: .channelEQ(eq)))
        chain.inserts.append(AudioInsert(name: "Compressor", settings: .compressor(
            CompressorSettings(thresholdDB: -18, ratio: 3, attackMs: 12, releaseMs: 120,
                               kneeDB: 6, autoMakeup: true, detection: .rms, sidechainHighPassHz: 100))))
        chain.inserts.append(AudioInsert(name: "Limiter", settings: .limiter(
            LimiterSettings(ceilingDB: -1.5, releaseMs: 80, lookaheadMs: 3))))
        setInsertChain(chain, for: target)
    }
}

// MARK: - Post-production

extension AppState {
    var recordingsDirectory: URL {
        URL(fileURLWithPath: (profile.recording.directory as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Newest file in the recordings folder, which is what "post the last take" means.
    func latestRecording() -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: recordingsDirectory,
                                                      includingPropertiesForKeys: [.contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return nil }
        let media = items.filter { ["mp4", "mov", "m4a", "wav"].contains($0.pathExtension.lowercased()) }
        return media.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }

    func chooseFileForPost() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = recordingsDirectory
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .audio]
        if panel.runModal() == .OK, let url = panel.url {
            openPost(url: url)
        }
    }

    func openPost(url: URL) {
        postPhase = .probing
        postPreview = nil
        postPreviewTime = 0
        Task { @MainActor in
            do {
                let info = try await PostRenderer.probe(url: url)
                var project = PostProject(sourcePath: url.path, media: info)
                // Default the output to the source's own shape and the profile's codec.
                project.output.container = profile.recording.container
                project.output.codec = profile.recording.codec
                project.output.rateControl = profile.recording.rateControl
                project.output.audioBitrateKbps = profile.recording.audioBitrateKbps
                if project.output.codec.isProRes { project.output.container = .mov }
                postProject = project
                postPhase = .idle
                refreshPostPreview()
            } catch {
                postProject = nil
                postPhase = .failed(error.localizedDescription)
            }
        }
    }

    /// Re-render the still at the scrub position through the current filter chain.
    func refreshPostPreview() {
        guard let project = postProject, project.media.hasVideo, let device = engine?.renderer.device else { return }
        let time = min(max(project.startTime, postPreviewTime), max(project.startTime, project.endTime))
        postPreviewTask?.cancel()
        postPreviewTask = Task { @MainActor in
            // Coalesce rapid slider moves.
            try? await Task.sleep(nanoseconds: 60_000_000)
            if Task.isCancelled { return }
            let image = try? await PostRenderer.previewImage(project: project, at: time, device: device)
            if Task.isCancelled { return }
            postPreview = image
        }
    }

    func updatePostProject(_ change: (inout PostProject) -> Void) {
        guard var project = postProject else { return }
        let beforeFilters = project.videoFilters
        let beforeTrim = project.trim
        change(&project)
        project.clampTrim()
        postProject = project
        if project.videoFilters != beforeFilters || project.trim != beforeTrim {
            refreshPostPreview()
        }
    }

    /// Bake the pass into a new file. The video filters run on the GPU with the
    /// compositor's shaders and the audio runs through the mixer's channel strip,
    /// so the rendered file is what the preview showed.
    func startPostRender(to destination: URL? = nil) {
        guard let project = postProject, let device = engine?.renderer.device else { return }
        guard project.canRender else {
            alert = AppAlert(title: "Cannot render", message: project.problems().joined(separator: "\n"))
            return
        }
        let outputURL = destination ?? URL(fileURLWithPath: project.suggestedOutputPath)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            let panel = NSAlert()
            panel.messageText = "\(outputURL.lastPathComponent) already exists."
            panel.informativeText = "Replace it?"
            panel.addButton(withTitle: "Replace")
            panel.addButton(withTitle: "Cancel")
            guard panel.runModal() == .alertFirstButtonReturn else { return }
        }
        let renderer = PostRenderer()
        postRenderer = renderer
        postPhase = .rendering(0)
        Task { @MainActor in
            do {
                let url = try await renderer.render(project: project, to: outputURL, device: device) { fraction in
                    Task { @MainActor in
                        if self.postPhase.isRendering { self.postPhase = .rendering(fraction) }
                    }
                }
                postPhase = .finished(url)
            } catch {
                postPhase = .failed(error.localizedDescription)
            }
            postRenderer = nil
        }
    }

    func cancelPostRender() {
        postRenderer?.cancel()
        postRenderer = nil
        postPhase = .idle
    }

    /// Render ~12 s of the processed audio from the playhead and play it, so the
    /// chain can be heard before a full render. Uses the render path, not a second one.
    func auditionPostAudio(seconds: Double = 12) {
        guard let project = postProject, project.media.hasAudio else { return }
        stopPostAudition()
        let renderer = PostRenderer()
        postAuditionRenderer = renderer
        postAuditioning = true
        let start = max(project.startTime, min(postPreviewTime, project.endTime))
        Task { @MainActor in
            do {
                let url = try await renderer.auditionAudio(project: project, from: start, seconds: seconds)
                let player = try AVAudioPlayer(contentsOf: url)
                player.play()
                postAuditionPlayer = player
            } catch {
                alert = AppAlert(title: "Could not preview the audio", message: error.localizedDescription)
                postAuditioning = false
            }
            postAuditionRenderer = nil
        }
    }

    func stopPostAudition() {
        postAuditionRenderer?.cancel()
        postAuditionRenderer = nil
        postAuditionPlayer?.stop()
        postAuditionPlayer = nil
        postAuditioning = false
    }

    /// Copy a source's live channel strip into the post pass, which is the usual
    /// starting point: the same processing that was monitored, applied to the file.
    func copyStripIntoPost(from target: StripTarget) {
        let chain = insertChain(for: target)
        updatePostProject { project in
            project.audioChain = chain
        }
    }
}
