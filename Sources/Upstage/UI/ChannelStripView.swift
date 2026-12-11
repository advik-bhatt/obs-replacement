import Combine
import SwiftUI
import UpstageCore

/// The channel strip: an ordered insert rack with the editor for whatever is
/// selected. Channel EQ opens the full EQ; the dynamics show their own controls
/// with a live gain-reduction meter.
struct ChannelStripView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    let target: StripTarget
    @State private var selected: UUID?

    private var chain: AudioInsertChain { state.insertChain(for: target) }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Channel Strip — \(state.stripName(target))").font(.headline)
                Spacer()
                Menu {
                    ForEach(AudioEffectKind.allCases, id: \.self) { kind in
                        Button(kind.displayName) { selected = state.addInsert(kind, to: target) }
                    }
                    Divider()
                    Button("Voice Strip (gate, EQ, compressor, limiter)") { state.addVoiceStrip(to: target) }
                } label: { Label("Add", systemImage: "plus") }
                .menuStyle(.borderlessButton)
                .frame(width: 70)
                Button("Done") { dismiss() }
            }
            HStack(alignment: .top, spacing: 10) {
                rack
                Divider()
                editor
            }
        }
        .padding(12)
        .frame(minWidth: 940, minHeight: 520)
    }

    private var rack: some View {
        VStack(spacing: 4) {
            List(selection: $selected) {
                ForEach(chain.inserts) { insert in
                    HStack(spacing: 6) {
                        Toggle("", isOn: Binding(get: { insert.enabled }, set: { v in
                            var copy = insert
                            copy.enabled = v
                            state.updateInsert(copy, in: target)
                        }))
                        .labelsHidden()
                        VStack(alignment: .leading, spacing: 0) {
                            Text(insert.name).font(.caption)
                            if let reduction = state.stripProcessor(for: target)?.reductionDB(forInsert: insert.id),
                               reduction < -0.1 {
                                Text(String(format: "%.1f dB", reduction))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                    }
                    .tag(insert.id)
                }
            }
            .frame(width: 210, height: 420)
            HStack(spacing: 6) {
                Button(action: { if let s = selected { state.removeInsert(s, from: target); selected = nil } }) {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless).disabled(selected == nil)
                Button(action: { if let s = selected { state.moveInsert(s, in: target, by: -1) } }) {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless).disabled(selected == nil)
                Button(action: { if let s = selected { state.moveInsert(s, in: target, by: 1) } }) {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless).disabled(selected == nil)
                Spacer()
                if state.insertLatencyMs > 0.5 {
                    Text(String(format: "%.0f ms", state.insertLatencyMs))
                        .font(.caption2).foregroundStyle(.orange)
                        .help("Latency the inserts add. Video is not delayed to match yet.")
                }
            }
            .frame(width: 210)
        }
    }

    @ViewBuilder private var editor: some View {
        if let id = selected, let insert = state.insert(id, in: target) {
            switch insert.settings {
            case .channelEQ:
                ChannelEQView(target: target, insertID: id).environmentObject(state)
            case .compressor(let s):
                CompressorEditor(target: target, insertID: id, settings: s).environmentObject(state)
            case .noiseGate(let s):
                NoiseGateEditor(target: target, insertID: id, settings: s).environmentObject(state)
            case .limiter(let s):
                LimiterEditor(target: target, insertID: id, settings: s).environmentObject(state)
            case .gain(let s):
                GainEditor(target: target, insertID: id, settings: s).environmentObject(state)
            }
        } else {
            ContentUnavailableView("No insert selected", systemImage: "slider.horizontal.3",
                                   description: Text("Add a Channel EQ, compressor, gate, limiter or gain, then pick it here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Live gain-reduction readout shared by the dynamics editors.
private struct ReductionMeter: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID
    @State private var reduction: Double = 0
    private let ticker = Timer.publish(every: 1.0 / 20, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 6) {
            Text("Reduction").font(.caption)
            GeometryReader { geo in
                let fraction = min(1, max(0, -reduction / 24))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.3))
                    RoundedRectangle(cornerRadius: 2).fill(Color.orange)
                        .frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 8)
            Text(String(format: "%.1f dB", reduction))
                .font(.system(size: 10, design: .monospaced))
                .frame(width: 60, alignment: .trailing)
        }
        .onReceive(ticker) { _ in
            reduction = state.stripProcessor(for: target)?.reductionDB(forInsert: insertID) ?? 0
        }
    }
}

private struct CompressorEditor: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID
    var settings: CompressorSettings

    private func edit(_ change: (inout CompressorSettings) -> Void) {
        var copy = settings
        change(&copy)
        guard var insert = state.insert(insertID, in: target) else { return }
        insert.settings = .compressor(copy)
        state.updateInsert(insert, in: target)
    }

    var body: some View {
        Form {
            Section("Compressor") {
                slider("Threshold", value: settings.thresholdDB, range: -60...0, unit: "dB") { v in edit { $0.thresholdDB = v } }
                slider("Ratio", value: settings.ratio, range: 1...30, unit: ":1") { v in edit { $0.ratio = v } }
                slider("Attack", value: settings.attackMs, range: 0.1...200, unit: "ms") { v in edit { $0.attackMs = v } }
                slider("Release", value: settings.releaseMs, range: 10...2000, unit: "ms") { v in edit { $0.releaseMs = v } }
                slider("Knee", value: settings.kneeDB, range: 0...24, unit: "dB") { v in edit { $0.kneeDB = v } }
                slider("Make Up", value: settings.makeupDB, range: -12...24, unit: "dB") { v in edit { $0.makeupDB = v } }
                Toggle("Auto Gain", isOn: Binding(get: { settings.autoMakeup }, set: { v in edit { $0.autoMakeup = v } }))
                Picker("Detection", selection: Binding(get: { settings.detection }, set: { v in edit { $0.detection = v } })) {
                    ForEach(DynamicsDetection.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                slider("Lookahead", value: settings.lookaheadMs, range: 0...20, unit: "ms") { v in edit { $0.lookaheadMs = v } }
                slider("Sidechain HP", value: settings.sidechainHighPassHz, range: 0...500, unit: "Hz") { v in edit { $0.sidechainHighPassHz = v } }
                slider("Mix", value: settings.mix * 100, range: 0...100, unit: "%") { v in edit { $0.mix = v / 100 } }
                ReductionMeter(target: target, insertID: insertID).environmentObject(state)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420)
    }
}

private struct NoiseGateEditor: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID
    var settings: NoiseGateSettings

    private func edit(_ change: (inout NoiseGateSettings) -> Void) {
        var copy = settings
        change(&copy)
        guard var insert = state.insert(insertID, in: target) else { return }
        insert.settings = .noiseGate(copy)
        state.updateInsert(insert, in: target)
    }

    var body: some View {
        Form {
            Section("Noise Gate") {
                slider("Open at", value: settings.openThresholdDB, range: -80...0, unit: "dB") { v in edit { $0.openThresholdDB = v } }
                slider("Close at", value: settings.closeThresholdDB, range: -90...0, unit: "dB") { v in edit { $0.closeThresholdDB = v } }
                slider("Attack", value: settings.attackMs, range: 0.1...100, unit: "ms") { v in edit { $0.attackMs = v } }
                slider("Hold", value: settings.holdMs, range: 0...2000, unit: "ms") { v in edit { $0.holdMs = v } }
                slider("Release", value: settings.releaseMs, range: 1...2000, unit: "ms") { v in edit { $0.releaseMs = v } }
                slider("Range", value: settings.rangeDB, range: -90...0, unit: "dB") { v in edit { $0.rangeDB = v } }
                slider("Sidechain HP", value: settings.sidechainHighPassHz, range: 0...800, unit: "Hz") { v in edit { $0.sidechainHighPassHz = v } }
                slider("Sidechain LP", value: settings.sidechainLowPassHz, range: 0...20_000, unit: "Hz") { v in edit { $0.sidechainLowPassHz = v } }
                ReductionMeter(target: target, insertID: insertID).environmentObject(state)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420)
    }
}

private struct LimiterEditor: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID
    var settings: LimiterSettings

    private func edit(_ change: (inout LimiterSettings) -> Void) {
        var copy = settings
        change(&copy)
        guard var insert = state.insert(insertID, in: target) else { return }
        insert.settings = .limiter(copy)
        state.updateInsert(insert, in: target)
    }

    var body: some View {
        Form {
            Section("Limiter") {
                slider("Input Gain", value: settings.inputGainDB, range: -12...24, unit: "dB") { v in edit { $0.inputGainDB = v } }
                slider("Ceiling", value: settings.ceilingDB, range: -12...0, unit: "dB") { v in edit { $0.ceilingDB = v } }
                slider("Release", value: settings.releaseMs, range: 5...1000, unit: "ms") { v in edit { $0.releaseMs = v } }
                slider("Lookahead", value: settings.lookaheadMs, range: 0.5...20, unit: "ms") { v in edit { $0.lookaheadMs = v } }
                ReductionMeter(target: target, insertID: insertID).environmentObject(state)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420)
    }
}

private struct GainEditor: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID
    var settings: GainSettings

    private func edit(_ change: (inout GainSettings) -> Void) {
        var copy = settings
        change(&copy)
        guard var insert = state.insert(insertID, in: target) else { return }
        insert.settings = .gain(copy)
        state.updateInsert(insert, in: target)
    }

    var body: some View {
        Form {
            Section("Gain") {
                slider("Gain", value: settings.gainDB, range: -24...24, unit: "dB") { v in edit { $0.gainDB = v } }
                Toggle("Invert Phase", isOn: Binding(get: { settings.invertPhase }, set: { v in edit { $0.invertPhase = v } }))
                Toggle("Sum to Mono", isOn: Binding(get: { settings.monoSum }, set: { v in edit { $0.monoSum = v } }))
                Toggle("Swap Left and Right", isOn: Binding(get: { settings.swapChannels }, set: { v in edit { $0.swapChannels = v } }))
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420)
    }
}

/// Labelled slider with a numeric readout, used by every dynamics editor.
@ViewBuilder
func slider(_ title: String, value: Double, range: ClosedRange<Double>, unit: String,
            set: @escaping (Double) -> Void) -> some View {
    HStack {
        Text(title).frame(width: 110, alignment: .leading).font(.caption)
        Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, value)) }, set: set), in: range)
        Text(String(format: abs(value) < 10 ? "%.1f %@" : "%.0f %@", value, unit))
            .font(.system(size: 10, design: .monospaced))
            .frame(width: 70, alignment: .trailing)
    }
}
