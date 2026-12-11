import Combine
import SwiftUI
import UpstageCore

/// The Channel EQ: analyser behind the curve, eight draggable bands on it, and
/// the full parameter table underneath — the layout and the control set of
/// Logic's Channel EQ, drawn natively, with the engine's own response maths.
struct ChannelEQView: View {
    @EnvironmentObject var state: AppState
    let target: StripTarget
    let insertID: UUID

    @State private var analyzerDB: [Double] = []
    @State private var analyzerPeakDB: [Double] = []
    @State private var selectedBand: Int = 2
    @State private var dragBand: Int?
    @State private var dragOrigin: (frequency: Double, gainDB: Double, q: Double)?

    private let refresh = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
    private static let lowHz = 20.0
    private static let highHz = 20_000.0

    private var eq: ChannelEQSettings { state.channelEQ(insertID, in: target) ?? ChannelEQSettings() }

    private func edit(_ change: (inout ChannelEQSettings) -> Void) {
        var copy = eq
        change(&copy)
        state.setChannelEQ(copy, id: insertID, in: target)
    }

    var body: some View {
        VStack(spacing: 8) {
            header
            graph
                .frame(minHeight: 240)
            bandTable
            footer
        }
        .padding(10)
        .frame(minWidth: 820)
        .onReceive(refresh) { _ in
            guard eq.analyzer.enabled,
                  let processor = state.stripProcessor(for: target)?.eqProcessor(forInsert: insertID),
                  let snapshot = processor.analyzerSnapshot() else {
                if !analyzerDB.isEmpty { analyzerDB = []; analyzerPeakDB = [] }
                return
            }
            analyzerDB = snapshot.db
            analyzerPeakDB = snapshot.peak
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 10) {
            Text("Channel EQ — \(state.stripName(target))").font(.headline)
            Spacer()
            Toggle("Analyzer", isOn: Binding(get: { eq.analyzer.enabled },
                                             set: { v in edit { $0.analyzer.enabled = v } }))
                .toggleStyle(.button)
            Picker("", selection: Binding(get: { eq.analyzer.mode },
                                          set: { v in edit { $0.analyzer.mode = v } })) {
                Text("Pre").tag(EQAnalyzerMode.pre)
                Text("Post").tag(EQAnalyzerMode.post)
            }
            .pickerStyle(.segmented)
            .frame(width: 110)
            .disabled(!eq.analyzer.enabled)
            Picker("", selection: Binding(get: { eq.analyzer.scaleDB },
                                          set: { v in edit { $0.analyzer.scaleDB = v } })) {
                ForEach(EQAnalyzerSettings.scaleChoices, id: \.self) { Text("±\(Int($0 / 2)) dB").tag($0) }
            }
            .frame(width: 110)
            Toggle("Bypass", isOn: Binding(get: { !eq.enabled }, set: { v in edit { $0.enabled = !v } }))
                .toggleStyle(.button)
        }
    }

    // MARK: graph

    private var graph: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
                Canvas { context, canvasSize in
                    drawGrid(&context, size: canvasSize)
                    if eq.analyzer.enabled { drawAnalyzer(&context, size: canvasSize) }
                    drawBandCurves(&context, size: canvasSize)
                    drawCurve(&context, size: canvasSize)
                    drawHandles(&context, size: canvasSize)
                }
                .gesture(dragGesture(size: size))
            }
        }
    }

    private func x(ofHz hz: Double, width: Double) -> Double {
        let low = log10(Self.lowHz), high = log10(Self.highHz)
        let t = (log10(max(Self.lowHz, min(Self.highHz, hz))) - low) / (high - low)
        return t * width
    }

    private func hz(atX px: Double, width: Double) -> Double {
        let low = log10(Self.lowHz), high = log10(Self.highHz)
        let t = max(0, min(1, px / max(1, width)))
        return pow(10, low + t * (high - low))
    }

    private func y(ofDB db: Double, height: Double) -> Double {
        let span = max(6, eq.analyzer.scaleDB)
        return height / 2 - (db / span) * height
    }

    private func dB(atY py: Double, height: Double) -> Double {
        let span = max(6, eq.analyzer.scaleDB)
        return (height / 2 - py) / height * span
    }

    private func drawGrid(_ context: inout GraphicsContext, size: CGSize) {
        let lines: [Double] = [20, 30, 50, 100, 200, 300, 500, 1000, 2000, 3000, 5000, 10_000, 20_000]
        let labelled: Set<Double> = [20, 50, 100, 500, 1000, 5000, 10_000, 20_000]
        for hz in lines {
            let px = x(ofHz: hz, width: size.width)
            var path = Path()
            path.move(to: CGPoint(x: px, y: 0))
            path.addLine(to: CGPoint(x: px, y: size.height))
            context.stroke(path, with: .color(.white.opacity(labelled.contains(hz) ? 0.18 : 0.08)), lineWidth: 1)
            if labelled.contains(hz) {
                let text = hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
                context.draw(Text(text).font(.system(size: 9)).foregroundStyle(.white.opacity(0.45)),
                             at: CGPoint(x: px + 12, y: size.height - 8))
            }
        }
        let span = max(6, eq.analyzer.scaleDB)
        let step: Double = span <= 12 ? 3 : (span <= 30 ? 6 : 12)
        var db = -span / 2
        while db <= span / 2 + 0.001 {
            let py = y(ofDB: db, height: size.height)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: py))
            path.addLine(to: CGPoint(x: size.width, y: py))
            context.stroke(path, with: .color(.white.opacity(abs(db) < 0.001 ? 0.35 : 0.08)), lineWidth: 1)
            if abs(db) > 0.001 {
                context.draw(Text("\(Int(db))").font(.system(size: 9)).foregroundStyle(.white.opacity(0.4)),
                             at: CGPoint(x: 14, y: py - 7))
            }
            db += step
        }
    }

    private func drawAnalyzer(_ context: inout GraphicsContext, size: CGSize) {
        guard !analyzerDB.isEmpty,
              let processor = state.stripProcessor(for: target)?.eqProcessor(forInsert: insertID) else { return }
        let grid = processor.analyzerGridHz
        guard grid.count == analyzerDB.count else { return }
        // The analyser is absolute: -60 dBFS at the bottom of the graph, 0 at the top.
        func analyzerY(_ db: Double) -> Double {
            let t = max(0, min(1, (db + 60) / 60))
            return size.height - t * size.height
        }
        var fill = Path()
        fill.move(to: CGPoint(x: 0, y: size.height))
        for (i, hz) in grid.enumerated() {
            fill.addLine(to: CGPoint(x: x(ofHz: hz, width: size.width), y: analyzerY(analyzerDB[i])))
        }
        fill.addLine(to: CGPoint(x: size.width, y: size.height))
        fill.closeSubpath()
        context.fill(fill, with: .linearGradient(Gradient(colors: [.cyan.opacity(0.35), .cyan.opacity(0.05)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        if eq.analyzer.peakHold, analyzerPeakDB.count == grid.count {
            var peak = Path()
            for (i, hz) in grid.enumerated() {
                let point = CGPoint(x: x(ofHz: hz, width: size.width), y: analyzerY(analyzerPeakDB[i]))
                if i == 0 { peak.move(to: point) } else { peak.addLine(to: point) }
            }
            context.stroke(peak, with: .color(.cyan.opacity(0.4)), lineWidth: 1)
        }
    }

    private func drawBandCurves(_ context: inout GraphicsContext, size: CGSize) {
        for (index, band) in eq.bands.enumerated() where band.enabled {
            var path = Path()
            let points = 128
            for i in 0..<points {
                let hzValue = pow(10, log10(Self.lowHz) + (log10(Self.highHz) - log10(Self.lowHz)) * Double(i) / Double(points - 1))
                let db = eq.magnitudeDB(ofBand: index, atFrequency: hzValue, sampleRate: 48_000)
                let point = CGPoint(x: x(ofHz: hzValue, width: size.width), y: y(ofDB: db, height: size.height))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            let colour = Self.bandColour(index)
            context.stroke(path, with: .color(colour.opacity(index == selectedBand ? 0.75 : 0.3)),
                           lineWidth: index == selectedBand ? 1.5 : 1)
        }
    }

    private func drawCurve(_ context: inout GraphicsContext, size: CGSize) {
        var path = Path()
        let points = 320
        for i in 0..<points {
            let hzValue = pow(10, log10(Self.lowHz) + (log10(Self.highHz) - log10(Self.lowHz)) * Double(i) / Double(points - 1))
            let db = eq.magnitudeDB(atFrequency: hzValue, sampleRate: 48_000)
            let point = CGPoint(x: x(ofHz: hzValue, width: size.width), y: y(ofDB: db, height: size.height))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        context.stroke(path, with: .color(eq.enabled ? .white : .white.opacity(0.25)), lineWidth: 2)
    }

    private func drawHandles(_ context: inout GraphicsContext, size: CGSize) {
        for (index, band) in eq.bands.enumerated() {
            let px = x(ofHz: band.frequency, width: size.width)
            let py = y(ofDB: band.shape.usesGain ? band.gainDB : 0, height: size.height)
            let radius: Double = index == selectedBand ? 7 : 5
            let rect = CGRect(x: px - radius, y: py - radius, width: radius * 2, height: radius * 2)
            let colour = Self.bandColour(index)
            context.fill(Path(ellipseIn: rect), with: .color(band.enabled ? colour : .gray.opacity(0.35)))
            context.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(band.enabled ? 0.9 : 0.3)), lineWidth: 1)
            context.draw(Text("\(index + 1)").font(.system(size: 8, weight: .bold)).foregroundStyle(.black.opacity(0.8)),
                         at: CGPoint(x: px, y: py))
        }
    }

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragBand == nil {
                    // Grab the nearest handle within reach, otherwise the nearest band by frequency.
                    var best: (index: Int, distance: Double)?
                    for (index, band) in eq.bands.enumerated() {
                        let px = x(ofHz: band.frequency, width: size.width)
                        let py = y(ofDB: band.shape.usesGain ? band.gainDB : 0, height: size.height)
                        let d = hypot(px - value.startLocation.x, py - value.startLocation.y)
                        if best == nil || d < best!.distance { best = (index, d) }
                    }
                    guard let best, best.distance < 44 else { return }
                    dragBand = best.index
                    selectedBand = best.index
                    let band = eq.bands[best.index]
                    dragOrigin = (band.frequency, band.gainDB, band.q)
                }
                guard let index = dragBand else { return }
                let newHz = hz(atX: value.location.x, width: size.width)
                let newDB = dB(atY: value.location.y, height: size.height)
                edit { settings in
                    settings.bands[index].frequency = min(EQBand.frequencyRange.upperBound,
                                                          max(EQBand.frequencyRange.lowerBound, newHz))
                    if settings.bands[index].shape.usesGain {
                        settings.bands[index].gainDB = min(EQBand.gainRange.upperBound,
                                                           max(EQBand.gainRange.lowerBound, newDB))
                    }
                    if !settings.bands[index].enabled { settings.bands[index].enabled = true }
                }
            }
            .onEnded { _ in
                dragBand = nil
                dragOrigin = nil
            }
    }

    static func bandColour(_ index: Int) -> Color {
        let hues: [Double] = [0.56, 0.47, 0.33, 0.16, 0.08, 0.95, 0.83, 0.70]
        return Color(hue: hues[index % hues.count], saturation: 0.75, brightness: 0.95)
    }

    // MARK: band table

    private var bandTable: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(Array(eq.bands.enumerated()), id: \.element.id) { index, band in
                bandColumn(index: index, band: band)
            }
        }
    }

    private func bandColumn(index: Int, band: EQBand) -> some View {
        VStack(spacing: 4) {
            Button(action: { edit { $0.bands[index].enabled.toggle() } }) {
                Circle()
                    .fill(band.enabled ? Self.bandColour(index) : Color.gray.opacity(0.3))
                    .frame(width: 14, height: 14)
                    .overlay(Text("\(index + 1)").font(.system(size: 8, weight: .bold)).foregroundStyle(.black.opacity(0.75)))
            }
            .buttonStyle(.plain)
            .help(band.enabled ? "Band on" : "Band off")

            Menu(shortName(band.shape)) {
                ForEach(EQBandShape.allCases, id: \.self) { shape in
                    Button(shape.displayName) { edit { $0.bands[index].shape = shape } }
                }
            }
            .menuStyle(.borderlessButton)
            .font(.caption2)
            .frame(width: 86)

            numberField(value: band.frequency, suffix: "Hz", format: band.frequency >= 1000 ? "%.2f" : "%.0f",
                        divisor: band.frequency >= 1000 ? 1000 : 1,
                        unit: band.frequency >= 1000 ? "kHz" : "Hz") { v in
                edit { $0.bands[index].frequency = min(EQBand.frequencyRange.upperBound, max(EQBand.frequencyRange.lowerBound, v)) }
            }

            if band.shape.usesSlope {
                Menu("\(Int(band.slopeDBPerOctave)) dB/oct") {
                    ForEach(EQBand.slopeChoices, id: \.self) { slope in
                        Button("\(Int(slope)) dB/oct") { edit { $0.bands[index].slopeDBPerOctave = slope } }
                    }
                }
                .menuStyle(.borderlessButton)
                .font(.caption2)
                .frame(width: 86)
            } else if band.shape.usesGain {
                numberField(value: band.gainDB, suffix: "dB", format: "%.1f", divisor: 1, unit: "dB") { v in
                    edit { $0.bands[index].gainDB = min(EQBand.gainRange.upperBound, max(EQBand.gainRange.lowerBound, v)) }
                }
            } else {
                Text("—").font(.caption2).foregroundStyle(.secondary).frame(height: 20)
            }

            numberField(value: band.q, suffix: "Q", format: "%.2f", divisor: 1, unit: "Q") { v in
                edit { $0.bands[index].q = min(EQBand.qRange.upperBound, max(EQBand.qRange.lowerBound, v)) }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 5)
            .fill(index == selectedBand ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
        .onTapGesture { selectedBand = index }
    }

    private func shortName(_ shape: EQBandShape) -> String {
        switch shape {
        case .highPass: return "High Pass"
        case .lowShelf: return "Low Shelf"
        case .peak: return "Bell"
        case .highShelf: return "High Shelf"
        case .lowPass: return "Low Pass"
        case .bandPass: return "Band Pass"
        case .notch: return "Notch"
        }
    }

    /// A compact numeric field that commits on return and shows its unit.
    private func numberField(value: Double, suffix: String, format: String, divisor: Double,
                             unit: String, commit: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 2) {
            TextField("", text: Binding(
                get: { String(format: format, value / divisor) },
                set: { text in
                    if let v = Double(text.replacingOccurrences(of: ",", with: ".")) { commit(v * divisor) }
                }))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 10, design: .monospaced))
            Text(unit).font(.system(size: 8)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.18)))
        .frame(width: 86)
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Text("Gain").font(.caption)
                numberField(value: eq.outputGainDB, suffix: "dB", format: "%.1f", divisor: 1, unit: "dB") { v in
                    edit { $0.outputGainDB = min(30, max(-30, v)) }
                }
            }
            Picker("Gain-Q", selection: Binding(get: { eq.gainQCoupling },
                                                set: { v in edit { $0.gainQCoupling = v } })) {
                ForEach(EQGainQCoupling.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .frame(width: 160)
            Picker("Mode", selection: Binding(get: { eq.channelMode },
                                              set: { v in edit { $0.channelMode = v } })) {
                ForEach(EQChannelMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .frame(width: 180)
            Toggle("Linear Phase", isOn: Binding(get: { eq.linearPhase },
                                                 set: { v in edit { $0.linearPhase = v } }))
                .toggleStyle(.checkbox)
            if eq.linearPhase {
                Picker("", selection: Binding(get: { eq.linearPhaseTaps },
                                              set: { v in edit { $0.linearPhaseTaps = v } })) {
                    ForEach([1024, 2048, 4096, 8192], id: \.self) { Text("\($0) taps").tag($0) }
                }
                .frame(width: 110)
                Text(String(format: "+%.0f ms latency", state.insertLatencyMs))
                    .font(.caption2).foregroundStyle(.orange)
            }
            Spacer()
            Button("Flat") { edit { $0.bands = ChannelEQSettings.defaultBands(); $0.outputGainDB = 0 } }
        }
    }
}
