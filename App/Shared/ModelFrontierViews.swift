import AfterwordCore
import Charts
import SwiftUI

/// The Speed vs accuracy chart shared by Mac Settings and iPhone Settings: every measured model as a
/// dot (errors per 100 words up, speed right on a log scale), the recommended frontier as a line,
/// and the measured device named underneath. Numbers come from `ModelBenchmarks` only.
struct ModelFrontierChart: View {
    let list: ModelChoiceList
    /// The model this surface uses now (ringed).
    var inUse: ASRModelRef?

    @State private var selected: ASRModelRef?

    /// Whisper Base/Tiny (10–14 errors per 100 words) would squash the models that matter; anything
    /// above this sits on the bottom edge as a triangle, with its real value in the detail line.
    private nonisolated static let errorCeiling = 8.0

    private struct Dot: Identifiable {
        let choice: ModelChoice
        let speed: Double
        let wer: Double
        var id: String { choice.id }
        var plottedWER: Double { min(wer, ModelFrontierChart.errorCeiling) }
        var isOffScale: Bool { wer > ModelFrontierChart.errorCeiling }
    }

    private var dots: [Dot] {
        list.all.compactMap { choice in
            guard let speed = choice.speed, let wer = choice.wer else { return nil }
            if case .ineligible = choice.verdict { return nil }
            return Dot(choice: choice, speed: speed, wer: wer)
        }
    }

    private var frontierDots: [Dot] {
        dots.filter { $0.choice.verdict.isFrontier }.sorted { $0.speed < $1.speed }
    }

    private var focus: Dot? {
        let ref = selected ?? inUse
        return dots.first { $0.choice.ref == ref } ?? frontierDots.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dots.isEmpty {
                Text("No measurements for this job on this kind of device yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                chart
                    .frame(height: 230)
                if let focus {
                    detail(for: focus)
                }
            }
            caption
        }
    }

    // Plain linear axes on transformed values (no reversed log scale): x = -log10(speed), so faster
    // is to the right on a log scale; y = -errors, so fewer errors is up. Labels map back.
    private static func plotX(_ speed: Double) -> Double { -log10(max(speed, 0.001)) }
    private static func plotY(_ wer: Double) -> Double { -wer }

    private var xTicks: [Double] {
        let candidates: [Double] = list.job.speedUnit == .milliseconds
            ? [10, 20, 50, 100, 200, 500, 1000, 2000, 5000]
            : [5, 10, 20, 30, 60, 120, 300, 600]
        guard let lo = dots.map(\.speed).min(), let hi = dots.map(\.speed).max() else { return [] }
        return candidates.filter { $0 >= lo / 1.6 && $0 <= hi * 1.6 }
    }

    private var yTicks: [Double] {
        guard let lo = dots.map(\.plottedWER).min(), let hi = dots.map(\.plottedWER).max() else { return [] }
        return Array(stride(from: floor(lo), through: ceil(hi), by: 1))
    }

    private var chart: some View {
        Chart {
            ForEach(frontierDots) { dot in
                LineMark(x: .value("Speed", Self.plotX(dot.speed)), y: .value("Errors per 100 words", Self.plotY(dot.plottedWER)), series: .value("Line", "Frontier"))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            ForEach(dots) { dot in
                let isFrontier = dot.choice.verdict.isFrontier
                PointMark(x: .value("Speed", Self.plotX(dot.speed)), y: .value("Errors per 100 words", Self.plotY(dot.plottedWER)))
                    .symbol(dot.isOffScale ? .triangle : .circle)
                    .symbolSize(isFrontier ? 90 : 50)
                    .foregroundStyle(isFrontier ? Color.accentColor : Color.secondary)
                    .annotation(position: .top, spacing: 4) {
                        if isFrontier || dot.choice.ref == inUse || dot.choice.ref == selected {
                            Text(dot.choice.ref.shortName)
                                .font(.caption2.weight(isFrontier ? .semibold : .regular))
                                .foregroundStyle(isFrontier ? .primary : .secondary)
                        }
                    }
                if dot.choice.ref == inUse {
                    PointMark(x: .value("Speed", Self.plotX(dot.speed)), y: .value("Errors per 100 words", Self.plotY(dot.plottedWER)))
                        .symbol {
                            Circle()
                                .strokeBorder(Color.primary, lineWidth: 2)
                                .frame(width: 18, height: 18)
                        }
                }
            }
        }
        .chartXScale(domain: xDomain)
        .chartYScale(domain: yDomain)
        .chartXAxis {
            AxisMarks(values: xTicks.map(Self.plotX)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let x = value.as(Double.self) {
                        Text(list.job.speedUnit.format(pow(10, -x)).replacingOccurrences(of: " per hour", with: ""))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: yTicks.map(Self.plotY)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let y = value.as(Double.self) { Text("\(Int((-y).rounded()))") }
                }
            }
        }
        .chartXAxisLabel("Faster \u{2192}  \(list.device?.job(list.job)?.axisLabel ?? "Speed")", alignment: .center)
        .chartYAxisLabel("Fewer errors \u{2191}  (per 100 words)")
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    #if os(macOS)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location): selected = nearest(to: location, proxy: proxy, geometry: geometry)
                        case .ended: selected = nil
                        }
                    }
                    #else
                    .gesture(SpatialTapGesture().onEnded { tap in
                        selected = nearest(to: tap.location, proxy: proxy, geometry: geometry)
                    })
                    #endif
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Speed vs accuracy, measured on \(list.device?.label ?? "this device")")
    }

    private var xDomain: ClosedRange<Double> {
        let speeds = dots.map(\.speed)
        guard let lo = speeds.min(), let hi = speeds.max() else { return -1...0 }
        return Self.plotX(hi * 1.4)...Self.plotX(lo / 1.4)
    }

    private var yDomain: ClosedRange<Double> {
        let wers = dots.map(\.plottedWER)
        guard let lo = wers.min(), let hi = wers.max() else { return -1...0 }
        return Self.plotY(hi + 0.4)...Self.plotY(max(0, lo - 0.4))
    }

    private func nearest(to location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> ASRModelRef? {
        guard let plot = proxy.plotFrame else { return nil }
        let origin = geometry[plot].origin
        var best: (ASRModelRef, CGFloat)?
        for dot in dots {
            guard let x = proxy.position(forX: Self.plotX(dot.speed)), let y = proxy.position(forY: Self.plotY(dot.plottedWER)) else { continue }
            let dx = x + origin.x - location.x, dy = y + origin.y - location.y
            let distance = (dx * dx + dy * dy).squareRoot()
            if distance < 28, distance < (best?.1 ?? .infinity) { best = (dot.choice.ref, distance) }
        }
        return best?.0
    }

    private func detail(for dot: Dot) -> some View {
        let speed = list.job.speedUnit.format(dot.speed, long: true)
        return VStack(alignment: .leading, spacing: 2) {
            Text(dot.choice.ref.displayName).font(.callout.weight(.semibold))
            Text(String(format: "%.2f errors per 100 words \u{B7} %@", dot.wer, speed) + (dot.choice.detail.map { " \u{B7} \($0)" } ?? ""))
                .font(.caption.monospacedDigit())
            Text(ModelGuide.explanation(for: dot.choice.verdict, job: list.job, deviceLabel: list.device?.label))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let device = list.device {
                Text(ModelGuide.provenance(device: device, job: list.job))
            }
            if list.accuracyIsEnglishOnly {
                Text("Accuracy was measured on English speech; for other languages the order is an estimate.")
            }
            let missing = list.notMeasured.map(\.ref.shortName)
            if !missing.isEmpty {
                Text("Not measured here yet: \(missing.joined(separator: ", ")).")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Use when" plus the frontier verdict, under a model's name in a list.
struct ModelChoiceCaption: View {
    let choice: ModelChoice
    let list: ModelChoiceList

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ModelGuide.useWhen(choice.ref))
                .font(.caption)
                .foregroundStyle(.primary)
            if !choice.verdict.isFrontier, choice.ref != .appleSpeech {
                Text(ModelGuide.explanation(for: choice.verdict, job: list.job, deviceLabel: list.device?.label))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(helpText)
    }

    private var helpText: String {
        var parts = [ModelGuide.useWhen(choice.ref), ModelGuide.explanation(for: choice.verdict, job: list.job, deviceLabel: list.device?.label)]
        if let wer = choice.wer {
            parts.append(String(format: "%.2f errors per 100 words", wer)
                + (choice.speed.map { " \u{B7} " + list.job.speedUnit.format($0, long: true) } ?? ""))
        }
        return parts.joined(separator: "\n")
    }
}

/// Frontier badge text for a row, or nil.
func modelFrontierBadge(_ choice: ModelChoice) -> String? {
    if case .frontier(let role) = choice.verdict { return ModelGuide.badge(for: role) }
    return nil
}

extension AfterwordSettings {
    /// The model picked for `engineID`.
    func selectedModel(_ engineID: String) -> ASRModelRef {
        switch engineID {
        case CohereModelCatalog.engineID: .cohere(effectiveCohereModelVariant)
        case ParakeetModelCatalog.engineID: .parakeet(effectiveParakeetModelVariant)
        case WhisperModelCatalog.engineID: .whisper(effectiveWhisperModelVariant)
        default: .appleSpeech
        }
    }

    /// Makes `ref` the model new transcriptions use: its engine's model and, explicitly, its engine, so a later download
    /// can't make Automatic switch away from what the user picked.
    func use(_ ref: ASRModelRef) {
        if let variant = ref.variant {
            switch ref.engine {
            case CohereModelCatalog.engineID: cohereModelVariant = variant
            case ParakeetModelCatalog.engineID: parakeetModelVariant = variant
            default: whisperModelVariant = variant
            }
        }
        defaultEngineID = ref.engine
    }
}

extension AfterwordStore {
    /// The model `engineID` runs now: the one picked in Settings or, on Automatic, the installed one standing in for it.
    func modelInUse(_ engineID: String) -> ASRModelRef {
        transcription?.modelInUse(engineID) ?? settings.selectedModel(engineID)
    }

    /// `(engine, model)` pairs that produced a transcript in this library, so their models stay listed.
    var modelsUsedByTranscripts: Set<ASRModelRef> {
        var refs = Set<ASRModelRef>()
        for recording in liveRecordings + trashedRecordings {
            for transcript in recording.transcriptsByEngine.values {
                if transcript.engine == ASRModelRef.appleSpeechEngineID {
                    refs.insert(.appleSpeech)
                } else if let model = transcript.model, !model.isEmpty {
                    refs.insert(ASRModelRef(engine: transcript.engine, variant: model))
                }
            }
        }
        return refs
    }
}
