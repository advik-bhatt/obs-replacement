import AppKit
import SwiftUI
import UpstageCore

/// Post-production: open a recording, scrub it, stack the same video filters and
/// the same audio channel strip the live mixer uses, and render a new file with
/// both baked in. The preview frame is produced by the same shaders the renderer
/// will use, so what is on screen is what lands in the file.
struct PostView: View {
    @EnvironmentObject var state: AppState
    @State private var selectedFilter: UUID?
    @State private var selectedInsert: UUID?

    var body: some View {
        VStack(spacing: 10) {
            if let project = state.postProject {
                header(project)
                HSplitView {
                    VStack(spacing: 8) {
                        preview(project)
                        timeline(project)
                    }
                    .frame(minWidth: 420)
                    inspector(project)
                        .frame(minWidth: 380)
                }
                footer(project)
            } else {
                ContentUnavailableView {
                    Label("No file open", systemImage: "wand.and.stars")
                } description: {
                    Text(describeIdle())
                } actions: {
                    HStack {
                        Button("Open Recording…") { state.chooseFileForPost() }
                        if let latest = state.latestRecording() {
                            Button("Last Take (\(latest.lastPathComponent))") { state.openPost(url: latest) }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 900, minHeight: 620)
    }

    private func describeIdle() -> String {
        switch state.postPhase {
        case .failed(let message): return message
        case .probing: return "Reading the file…"
        default: return "Pick a recording to grade, filter, EQ and re-render."
        }
    }

    private func header(_ project: PostProject) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: project.sourcePath).lastPathComponent).font(.headline)
                Text(sourceSummary(project)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open…") { state.chooseFileForPost() }
            Button("Reveal") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.sourcePath)])
            }
        }
    }

    private func sourceSummary(_ project: PostProject) -> String {
        var parts: [String] = []
        if let size = project.media.videoSize {
            var v = "\(size.width)×\(size.height)"
            if let fps = project.media.frameRate { v += String(format: " @ %.0f fps", fps) }
            if let codec = project.media.videoCodecDescription { v += " \(codec)" }
            parts.append(v)
        }
        if project.media.hasAudio {
            var a = "\(project.media.audioChannels) ch \(Int(project.media.audioSampleRate / 1000)) kHz"
            if let codec = project.media.audioCodecDescription { a += " \(codec)" }
            parts.append(a)
        }
        parts.append(String(format: "%.1f s", project.media.duration))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func preview(_ project: PostProject) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.black)
            if let image = state.postPreview {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if project.media.hasVideo {
                ProgressView().controlSize(.small)
            } else {
                Label("Audio only", systemImage: "waveform").foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 260)
    }

    private func timeline(_ project: PostProject) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(timecode(state.postPreviewTime)).font(.system(size: 10, design: .monospaced))
                Slider(value: Binding(get: { state.postPreviewTime },
                                      set: { v in
                                          state.postPreviewTime = v
                                          state.refreshPostPreview()
                                      }),
                       in: 0...max(0.1, project.media.duration))
                Text(timecode(project.media.duration)).font(.system(size: 10, design: .monospaced))
            }
            HStack(spacing: 8) {
                Text("Trim").font(.caption)
                Button("Set In") {
                    state.updatePostProject { $0.trim.start = state.postPreviewTime }
                }
                Button("Set Out") {
                    state.updatePostProject { $0.trim.end = state.postPreviewTime }
                }
                Button("Clear") { state.updatePostProject { $0.trim = .full } }
                Spacer()
                Text("\(timecode(project.startTime)) → \(timecode(project.endTime))  (\(timecode(project.renderDuration)))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00.0" }
        let m = Int(seconds) / 60
        let s = seconds - Double(m * 60)
        return String(format: "%02d:%04.1f", m, s)
    }

    private func inspector(_ project: PostProject) -> some View {
        TabView {
            videoTab(project).tabItem { Text("Video") }
            audioTab(project).tabItem { Text("Audio") }
            outputTab(project).tabItem { Text("Output") }
        }
    }

    private func videoTab(_ project: PostProject) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text("Filters").font(.caption.weight(.semibold))
                Spacer()
                Menu {
                    ForEach(Array(FilterType.allDefaults.enumerated()), id: \.offset) { _, type in
                        Button(type.displayName) {
                            state.updatePostProject { $0.videoFilters.append(FilterDescriptor(type: type)) }
                        }
                    }
                } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton).frame(width: 30)
                Button(action: {
                    if let id = selectedFilter {
                        state.updatePostProject { $0.videoFilters.removeAll { $0.id == id } }
                        selectedFilter = nil
                    }
                }) { Image(systemName: "minus") }
                .buttonStyle(.borderless).disabled(selectedFilter == nil)
                Button(action: { moveFilter(by: -1) }) { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).disabled(selectedFilter == nil)
                Button(action: { moveFilter(by: 1) }) { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).disabled(selectedFilter == nil)
            }
            List(selection: $selectedFilter) {
                ForEach(project.videoFilters) { filter in
                    HStack {
                        Toggle("", isOn: Binding(get: { filter.enabled }, set: { v in
                            state.updatePostProject { p in
                                if let i = p.videoFilters.firstIndex(where: { $0.id == filter.id }) {
                                    p.videoFilters[i].enabled = v
                                }
                            }
                        }))
                        .labelsHidden()
                        Text(filter.name).font(.caption)
                    }
                    .tag(filter.id)
                }
            }
            .frame(height: 140)
            if let id = selectedFilter, let filter = project.videoFilters.first(where: { $0.id == id }) {
                PostFilterEditor(filter: filter).environmentObject(state)
            } else {
                Text("Filters run in order on every decoded frame, with the compositor's own shaders.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer()
        }
        .padding(8)
    }

    private func moveFilter(by offset: Int) {
        guard let id = selectedFilter else { return }
        state.updatePostProject { p in
            guard let i = p.videoFilters.firstIndex(where: { $0.id == id }) else { return }
            let to = max(0, min(p.videoFilters.count - 1, i + offset))
            guard to != i else { return }
            let item = p.videoFilters.remove(at: i)
            p.videoFilters.insert(item, at: to)
        }
    }

    private func audioTab(_ project: PostProject) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text("Channel strip").font(.caption.weight(.semibold))
                Spacer()
                Menu {
                    ForEach(AudioEffectKind.allCases, id: \.self) { kind in
                        Button(kind.displayName) {
                            state.updatePostProject { p in
                                selectedInsert = p.audioChain.add(kind).id
                            }
                        }
                    }
                    Divider()
                    ForEach(state.mixerSources) { source in
                        Button("Copy from \(source.name)") { state.copyStripIntoPost(from: .source(source.id)) }
                    }
                    Button("Copy from Master") { state.copyStripIntoPost(from: .master) }
                } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton).frame(width: 30)
                Button(action: {
                    if let id = selectedInsert {
                        state.updatePostProject { $0.audioChain.inserts.removeAll { $0.id == id } }
                        selectedInsert = nil
                    }
                }) { Image(systemName: "minus") }
                .buttonStyle(.borderless).disabled(selectedInsert == nil)
            }
            List(selection: $selectedInsert) {
                ForEach(project.audioChain.inserts) { insert in
                    HStack {
                        Toggle("", isOn: Binding(get: { insert.enabled }, set: { v in
                            state.updatePostProject { p in
                                if var copy = p.audioChain[insert.id] {
                                    copy.enabled = v
                                    p.audioChain[insert.id] = copy
                                }
                            }
                        }))
                        .labelsHidden()
                        Text(insert.name).font(.caption)
                    }
                    .tag(insert.id)
                }
            }
            .frame(height: 140)
            if let id = selectedInsert, let insert = project.audioChain[id] {
                PostInsertEditor(insert: insert).environmentObject(state)
            } else {
                Text("The same DSP the mixer runs live, applied to the file's audio when it renders.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button(state.postAuditioning ? "Stop" : "Hear 12 s") {
                    if state.postAuditioning { state.stopPostAudition() } else { state.auditionPostAudio() }
                }
                .disabled(!project.media.hasAudio)
                .help("Renders a short slice through this chain and plays it")
                if state.postAuditioning && state.postAuditionPlayer == nil {
                    ProgressView().controlSize(.small)
                }
                Spacer()
            }
            HStack {
                Text("Master Gain").font(.caption)
                Slider(value: Binding(get: { project.masterGainDB },
                                      set: { v in state.updatePostProject { $0.masterGainDB = v } }), in: -24...12)
                Text(String(format: "%.1f dB", project.masterGainDB))
                    .font(.system(size: 10, design: .monospaced)).frame(width: 60, alignment: .trailing)
            }
            Spacer()
        }
        .padding(8)
    }

    private func outputTab(_ project: PostProject) -> some View {
        Form {
            Section("Output") {
                Picker("Container", selection: Binding(get: { project.output.container },
                                                       set: { v in state.updatePostProject { $0.output.container = v } })) {
                    ForEach(ContainerFormat.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Codec", selection: Binding(get: { project.output.codec },
                                                   set: { v in state.updatePostProject { p in
                                                       p.output.codec = v
                                                       if v.isProRes { p.output.container = .mov }
                                                   } })) {
                    ForEach(VideoCodec.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if !project.output.codec.isProRes {
                    HStack {
                        Text("Bitrate")
                        Spacer()
                        TextField("", value: Binding(get: {
                            if case .bitrate(let kbps) = project.output.rateControl { return kbps } else { return 40_000 }
                        }, set: { v in state.updatePostProject { $0.output.rateControl = .bitrate(max(500, v)) } }),
                                  format: .number)
                        .frame(width: 90).multilineTextAlignment(.trailing)
                        Text("kbps").foregroundStyle(.secondary)
                    }
                }
                Picker("Resolution", selection: Binding(get: { project.output.size },
                                                        set: { v in state.updatePostProject { $0.output.size = v } })) {
                    Text("Same as source").tag(Size2D?.none)
                    Text("3840×2160").tag(Size2D?.some(Size2D(3840, 2160)))
                    Text("2560×1440").tag(Size2D?.some(Size2D(2560, 1440)))
                    Text("1920×1080").tag(Size2D?.some(Size2D(1920, 1080)))
                    Text("2160×3840 (portrait)").tag(Size2D?.some(Size2D(2160, 3840)))
                    Text("1080×1920 (portrait)").tag(Size2D?.some(Size2D(1080, 1920)))
                }
                Picker("Scaler", selection: Binding(get: { project.upscale },
                                                    set: { v in state.updatePostProject { $0.upscale = v } })) {
                    ForEach(UpscaleMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Frame rate", selection: Binding(get: { project.output.frameRate },
                                                        set: { v in state.updatePostProject { $0.output.frameRate = v } })) {
                    Text("Same as source").tag(Double?.none)
                    Text("60").tag(Double?.some(60))
                    Text("30").tag(Double?.some(30))
                    Text("24").tag(Double?.some(24))
                }
                HStack {
                    Text("Audio bitrate")
                    Spacer()
                    TextField("", value: Binding(get: { project.output.audioBitrateKbps },
                                                 set: { v in state.updatePostProject { $0.output.audioBitrateKbps = max(64, v) } }),
                              format: .number)
                    .frame(width: 70).multilineTextAlignment(.trailing)
                    Text("kbps").foregroundStyle(.secondary)
                }
                HStack {
                    Text("File name")
                    Spacer()
                    Text(project.suggestedOutputName).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func footer(_ project: PostProject) -> some View {
        HStack(spacing: 10) {
            switch state.postPhase {
            case .rendering(let fraction):
                ProgressView(value: fraction).frame(width: 220)
                Text("\(Int(fraction * 100)) %").font(.caption.monospacedDigit())
                Button("Cancel") { state.cancelPostRender() }
            case .finished(let url):
                Label("Rendered \(url.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.caption)
                Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption).lineLimit(2)
            case .probing:
                ProgressView().controlSize(.small)
            case .idle:
                if project.isPassThrough {
                    Text("Nothing to apply yet — add a filter, an insert or a trim.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(summary(project)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Render…") {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = project.suggestedOutputName
                panel.directoryURL = URL(fileURLWithPath: project.sourcePath).deletingLastPathComponent()
                if panel.runModal() == .OK, let url = panel.url { state.startPostRender(to: url) }
            }
            .disabled(state.postPhase.isRendering)
            Button("Render Beside Source") { state.startPostRender() }
                .keyboardShortcut(.return)
                .disabled(state.postPhase.isRendering)
        }
    }

    private func summary(_ project: PostProject) -> String {
        var parts: [String] = []
        let filters = project.activeVideoFilters.count
        if filters > 0 { parts.append("\(filters) video filter\(filters == 1 ? "" : "s")") }
        let inserts = project.audioChain.inserts.filter { $0.enabled }.count
        if inserts > 0 { parts.append("\(inserts) audio insert\(inserts == 1 ? "" : "s")") }
        if !project.trim.isFull { parts.append("trimmed") }
        if project.output.size != nil { parts.append("rescaled") }
        return parts.isEmpty ? "" : "Will bake: " + parts.joined(separator: ", ")
    }
}

/// Editors for a post pass's filters and inserts: the same parameters as live,
/// written back into the project so the preview and the render both see them.
private struct PostFilterEditor: View {
    @EnvironmentObject var state: AppState
    let filter: FilterDescriptor

    private func update(_ type: FilterType) {
        state.updatePostProject { p in
            if let i = p.videoFilters.firstIndex(where: { $0.id == filter.id }) {
                p.videoFilters[i].type = type
            }
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            switch filter.type {
            case .colorCorrection(let c):
                slider("Brightness", value: c.brightness, range: -1...1, unit: "") { v in
                    var copy = c; copy.brightness = v; update(.colorCorrection(copy))
                }
                slider("Contrast", value: c.contrast, range: 0...4, unit: "") { v in
                    var copy = c; copy.contrast = v; update(.colorCorrection(copy))
                }
                slider("Saturation", value: c.saturation, range: 0...4, unit: "") { v in
                    var copy = c; copy.saturation = v; update(.colorCorrection(copy))
                }
                slider("Gamma", value: c.gamma, range: 0.1...4, unit: "") { v in
                    var copy = c; copy.gamma = v; update(.colorCorrection(copy))
                }
                slider("Hue", value: c.hueShift, range: -180...180, unit: "°") { v in
                    var copy = c; copy.hueShift = v; update(.colorCorrection(copy))
                }
                slider("Opacity", value: c.opacity, range: 0...1, unit: "") { v in
                    var copy = c; copy.opacity = v; update(.colorCorrection(copy))
                }
            case .sharpen(let s):
                slider("Amount", value: s.amount, range: 0...1, unit: "") { v in
                    update(.sharpen(SharpenFilter(amount: v)))
                }
            case .blur(let b):
                slider("Radius", value: b.radius, range: 0...64, unit: "px") { v in
                    update(.blur(BlurFilter(radius: v)))
                }
            case .lumaKey(let k):
                slider("Luma min", value: k.lumaMin, range: 0...1, unit: "") { v in
                    var copy = k; copy.lumaMin = v; update(.lumaKey(copy))
                }
                slider("Luma max", value: k.lumaMax, range: 0...1, unit: "") { v in
                    var copy = k; copy.lumaMax = v; update(.lumaKey(copy))
                }
                slider("Smooth", value: k.smooth, range: 0...0.5, unit: "") { v in
                    var copy = k; copy.smooth = v; update(.lumaKey(copy))
                }
            case .chromaKey(let k):
                slider("Similarity", value: k.similarity, range: 0...1, unit: "") { v in
                    var copy = k; copy.similarity = v; update(.chromaKey(copy))
                }
                slider("Smoothness", value: k.smoothness, range: 0...0.5, unit: "") { v in
                    var copy = k; copy.smoothness = v; update(.chromaKey(copy))
                }
                slider("Spill", value: k.spillReduction, range: 0...1, unit: "") { v in
                    var copy = k; copy.spillReduction = v; update(.chromaKey(copy))
                }
            case .cropPad:
                Text("Crop is applied by the compositor's UV rect; use the output resolution for framing.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PostInsertEditor: View {
    @EnvironmentObject var state: AppState
    let insert: AudioInsert

    private func update(_ settings: AudioEffectSettings) {
        state.updatePostProject { p in
            if var copy = p.audioChain[insert.id] {
                copy.settings = settings
                p.audioChain[insert.id] = copy
            }
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            switch insert.settings {
            case .channelEQ(let eq):
                PostChannelEQEditor(eq: eq) { update(.channelEQ($0)) }
            case .compressor(let c):
                slider("Threshold", value: c.thresholdDB, range: -60...0, unit: "dB") { v in
                    var copy = c; copy.thresholdDB = v; update(.compressor(copy))
                }
                slider("Ratio", value: c.ratio, range: 1...30, unit: ":1") { v in
                    var copy = c; copy.ratio = v; update(.compressor(copy))
                }
                slider("Attack", value: c.attackMs, range: 0.1...200, unit: "ms") { v in
                    var copy = c; copy.attackMs = v; update(.compressor(copy))
                }
                slider("Release", value: c.releaseMs, range: 10...2000, unit: "ms") { v in
                    var copy = c; copy.releaseMs = v; update(.compressor(copy))
                }
            case .noiseGate(let g):
                slider("Open at", value: g.openThresholdDB, range: -80...0, unit: "dB") { v in
                    var copy = g; copy.openThresholdDB = v; update(.noiseGate(copy))
                }
                slider("Close at", value: g.closeThresholdDB, range: -90...0, unit: "dB") { v in
                    var copy = g; copy.closeThresholdDB = v; update(.noiseGate(copy))
                }
                slider("Range", value: g.rangeDB, range: -90...0, unit: "dB") { v in
                    var copy = g; copy.rangeDB = v; update(.noiseGate(copy))
                }
            case .limiter(let l):
                slider("Ceiling", value: l.ceilingDB, range: -12...0, unit: "dB") { v in
                    var copy = l; copy.ceilingDB = v; update(.limiter(copy))
                }
                slider("Release", value: l.releaseMs, range: 5...1000, unit: "ms") { v in
                    var copy = l; copy.releaseMs = v; update(.limiter(copy))
                }
            case .gain(let g):
                slider("Gain", value: g.gainDB, range: -24...24, unit: "dB") { v in
                    var copy = g; copy.gainDB = v; update(.gain(copy))
                }
                Toggle("Invert Phase", isOn: Binding(get: { g.invertPhase }, set: { v in
                    var copy = g; copy.invertPhase = v; update(.gain(copy))
                }))
            }
        }
    }
}

/// Compact eight-band editor for a post pass: the same model as the live EQ,
/// without the analyser (there is no live signal to analyse in a file).
private struct PostChannelEQEditor: View {
    let eq: ChannelEQSettings
    let commit: (ChannelEQSettings) -> Void

    var body: some View {
        VStack(spacing: 3) {
            ForEach(Array(eq.bands.enumerated()), id: \.element.id) { index, band in
                HStack(spacing: 4) {
                    Toggle("", isOn: Binding(get: { band.enabled }, set: { v in
                        var copy = eq; copy.bands[index].enabled = v; commit(copy)
                    }))
                    .labelsHidden()
                    Text(band.shape.displayName).font(.system(size: 9)).frame(width: 74, alignment: .leading)
                    TextField("", value: Binding(get: { band.frequency }, set: { v in
                        var copy = eq
                        copy.bands[index].frequency = min(EQBand.frequencyRange.upperBound,
                                                          max(EQBand.frequencyRange.lowerBound, v))
                        commit(copy)
                    }), format: .number)
                    .frame(width: 60).font(.system(size: 9, design: .monospaced))
                    if band.shape.usesSlope {
                        Picker("", selection: Binding(get: { band.slopeDBPerOctave }, set: { v in
                            var copy = eq; copy.bands[index].slopeDBPerOctave = v; commit(copy)
                        })) {
                            ForEach(EQBand.slopeChoices, id: \.self) { Text("\(Int($0))").tag($0) }
                        }
                        .frame(width: 64)
                    } else {
                        TextField("", value: Binding(get: { band.gainDB }, set: { v in
                            var copy = eq
                            copy.bands[index].gainDB = min(EQBand.gainRange.upperBound,
                                                           max(EQBand.gainRange.lowerBound, v))
                            commit(copy)
                        }), format: .number)
                        .frame(width: 50).font(.system(size: 9, design: .monospaced))
                    }
                    TextField("", value: Binding(get: { band.q }, set: { v in
                        var copy = eq
                        copy.bands[index].q = min(EQBand.qRange.upperBound, max(EQBand.qRange.lowerBound, v))
                        commit(copy)
                    }), format: .number)
                    .frame(width: 44).font(.system(size: 9, design: .monospaced))
                }
            }
            HStack {
                Text("Output").font(.system(size: 9))
                Slider(value: Binding(get: { eq.outputGainDB }, set: { v in
                    var copy = eq; copy.outputGainDB = v; commit(copy)
                }), in: -24...24)
                Toggle("Linear Phase", isOn: Binding(get: { eq.linearPhase }, set: { v in
                    var copy = eq; copy.linearPhase = v; commit(copy)
                }))
                .font(.system(size: 9))
            }
        }
    }
}
