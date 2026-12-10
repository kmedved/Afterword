import AVFAudio
import SwiftUI
import UIKit
#if AFTERWORD_MODEL_FIXTURES
import AfterwordCore
import Darwin
#endif

// Built only by duo-dictation-bench.py under a separate application identifier.
// The test uses the shipping recognizers with fixture audio and its own files.
@main
struct DuoFixtureApp: App {
    #if AFTERWORD_MODEL_FIXTURES
    @State private var status = "Waiting for fixtures"
    @State private var enteredBackground = false
    #endif

    var body: some Scene {
        WindowGroup {
            #if AFTERWORD_MODEL_FIXTURES
            if let run = ProcessInfo.processInfo.environment["AFTERWORD_FIXTURE_RUN"] {
                Text(status)
                    .padding()
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                        enteredBackground = true
                    }
                    .task { await measure(run: run) }
            } else {
                KeyboardFixtureView()
            }
            #else
            KeyboardFixtureView()
            #endif
        }
    }

    #if AFTERWORD_MODEL_FIXTURES
    @MainActor
    private func measure(run: String) async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        let documents = URL.documentsDirectory
        let folder = Bundle.main.bundleURL.appendingPathComponent("Fixtures", isDirectory: true)
        let log = AppLog(rootURL: documents, filename: "fixture.log", subsystem: "local.afterword.duobench")
        let model = ParakeetModelCatalog.fluidSpeechProID
        let models = ParakeetModelStore(modelsRootURL: documents.appendingPathComponent("Models"), log: log)
        let locale = Locale(identifier: "en-US")
        var report = Report(run: run, os: UIDevice.current.systemVersion)

        do {
            let cases = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: folder.appendingPathComponent("index.json")))

            status = "Preparing Apple Speech"
            var preparation = ContinuousClock.now
            if await KeyboardSpeechEngine.readiness() != .installed {
                let first = folder.appendingPathComponent(cases[0].file)
                do {
                    _ = try await AppleSpeechTranscriptionEngine().transcribe(recordingId: UUID(), audioURL: first, locale: locale)
                } catch {
                    report.setupErrors["apple-speech"] = error.localizedDescription
                }
            }
            report.preparationMs["apple-speech"] = milliseconds(preparation.duration(to: .now))

            status = "Measuring Apple Speech"
            for (index, fixture) in cases.enumerated() {
                try Task.checkCancellation()
                let url = folder.appendingPathComponent(fixture.file)
                let row = await measure(fixture, engine: "apple-speech", first: index == 0) {
                    do {
                        return try await KeyboardSpeechEngine.transcribe(url, hints: [])
                    } catch KeyboardSpeechEngine.Failure.empty {
                        return ""
                    } catch KeyboardSpeechEngine.Failure.needsApp {
                        throw FixtureFailure.appleAssetsMissing
                    } catch KeyboardSpeechEngine.Failure.unavailable {
                        throw FixtureFailure.appleUnavailable
                    }
                }
                report.rows.append(row)
            }

            status = "Preparing Fluid Speech Pro"
            preparation = .now
            do {
                if !(await models.installedVariants()).contains(model) {
                    _ = try await models.downloadModel(variant: model, progressHandler: { _ in })
                }
            } catch {
                report.setupErrors[model] = error.localizedDescription
            }
            report.preparationMs[model] = milliseconds(preparation.duration(to: .now))

            if report.setupErrors[model] == nil {
                status = "Measuring Fluid Speech Pro"
                for (index, fixture) in cases.enumerated() {
                    try Task.checkCancellation()
                    let url = folder.appendingPathComponent(fixture.file)
                    let row = await measure(fixture, engine: model, first: index == 0) {
                        try await models.transcribe(recordingId: UUID(), audioURL: url, locale: locale, variant: model).plainText
                    }
                    report.rows.append(row)
                }
            }
        } catch {
            report.setupErrors["fixtures"] = error.localizedDescription
        }

        do {
            report.enteredBackground = enteredBackground
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: documents.appendingPathComponent("duo-report.json"), options: .atomic)
            status = "Finished \(report.rows.count) fixture runs"
        } catch {
            status = "Could not write the report: \(error.localizedDescription)"
        }
    }

    private func measure(
        _ fixture: Fixture, engine: String, first: Bool, recognize: () async throws -> String
    ) async -> Row {
        let sampler = Task.detached(priority: .utility) {
            var peak = physicalFootprint()
            while !Task.isCancelled {
                peak = max(peak, physicalFootprint())
                try? await Task.sleep(for: .milliseconds(10))
            }
            return max(peak, physicalFootprint())
        }
        let start = ContinuousClock.now
        var raw: String?
        var errorMessage: String?
        do { raw = try await recognize() }
        catch { errorMessage = error.localizedDescription }
        let recognitionMs = milliseconds(start.duration(to: .now))
        let formatted = raw.map { DictationFormatter.format($0, style: .polished) }
        let elapsedMs = milliseconds(start.duration(to: .now))
        sampler.cancel()
        let peak = await sampler.value
        return Row(
            fixture: fixture.id, engine: engine, firstInProcess: first,
            audioSeconds: fixture.seconds, recognitionMs: recognitionMs, formattedMs: elapsedMs,
            sampledPeakMiB: Double(peak) / 1_048_576, raw: raw, formatted: formatted, error: errorMessage
        )
    }
    #endif
}

private struct KeyboardFixtureView: View {
    @State private var input = ""
    @State private var playback = "Ready"
    @State private var player: AVAudioPlayer?
    @State private var playbackCount = 0
    @State private var backgrounds = 0

    var body: some View {
        VStack(spacing: 16) {
            // Keep fixture controls clear of transient iOS notification banners at the top edge.
            Spacer().frame(height: 84)
            TextField("Fixture input", text: $input)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("fixture-input")
            HStack {
                Button("Play short") { Task { await playFixture("quick-message") } }
                    .accessibilityIdentifier("play-quick-message")
                Button("Play long") { Task { await playFixture("keyboard-long") } }
                    .accessibilityIdentifier("play-keyboard-long")
                if Bundle.main.url(forResource: "silence", withExtension: "wav", subdirectory: "Fixtures") != nil {
                    Button("Play silence") { Task { await playFixture("silence") } }
                        .accessibilityIdentifier("play-silence")
                }
                if Bundle.main.url(forResource: "fast-local-correction", withExtension: "wav", subdirectory: "Fixtures") != nil {
                    Button("Play fast local") { Task { await playFixture("fast-local-correction") } }
                        .accessibilityIdentifier("play-fast-local-correction")
                }
            }
            .disabled(player != nil)
            Button("Clear fixture field") { input = "" }
                .accessibilityIdentifier("fixture-clear")
            Text(playback).accessibilityIdentifier("fixture-playback")
            Text("Background transitions \(backgrounds)").accessibilityIdentifier("fixture-backgrounds")
            Spacer()
        }
        .padding()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            backgrounds += 1
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            let parked = ProcessInfo.processInfo.environment["AFTERWORD_FIXTURE_KEEP_AWAKE"] == "1"
            try? await Task.sleep(for: .seconds(parked ? 900 : 205))
        }
    }

    @MainActor
    private func playFixture(_ id: String) async {
        playbackCount += 1
        let play = "\(id) #\(playbackCount)"
        let session = AVAudioSession.sharedInstance()
        defer {
            player = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            let audio = Bundle.main.bundleURL.appendingPathComponent("Fixtures/\(id).wav")
            let clip = try AVAudioPlayer(contentsOf: audio)
            guard clip.play() else {
                playback = "Playback failed to start"
                return
            }
            player = clip
            let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ", ")
            playback = "Playing \(play) via \(route)"
            try await Task.sleep(for: .seconds(clip.duration + 0.25))
            playback = "Finished \(play) via \(route), volume \(session.outputVolume)"
        } catch {
            playback = "Playback failed: \(error.localizedDescription)"
        }
    }
}

#if AFTERWORD_MODEL_FIXTURES
private enum FixtureFailure: LocalizedError {
    case appleAssetsMissing
    case appleUnavailable

    var errorDescription: String? {
        switch self {
        case .appleAssetsMissing: "The Apple Speech language assets are missing."
        case .appleUnavailable: "Apple Speech is unavailable for this device or locale."
        }
    }
}

private struct Fixture: Decodable {
    let id: String
    let file: String
    let seconds: Double
}

private struct Row: Encodable {
    let fixture: String
    let engine: String
    let firstInProcess: Bool
    let audioSeconds: Double
    let recognitionMs: Double
    let formattedMs: Double
    let sampledPeakMiB: Double
    let raw: String?
    let formatted: String?
    let error: String?
}

private struct Report: Encodable {
    let run: String
    let os: String
    var enteredBackground = false
    var preparationMs: [String: Double] = [:]
    var setupErrors: [String: String] = [:]
    var rows: [Row] = []
}

private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
}

private func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}
#endif
