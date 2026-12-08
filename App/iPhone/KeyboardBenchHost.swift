#if os(iOS) && AFTERWORD_BENCH
import AfterwordCore
import SwiftUI
import UIKit

/// Bench builds only (`AFTERWORD_BENCH`). Launched with `AFTERWORD_BENCH_HOST=1` by
/// `scripts/keyboard-bench`, Afterword downloads the Parakeet models and Cohere Nano
/// (`cohere-nano`) the waiting `bench/command.json` names into the App Group (the keyboard's
/// shared models), makes sure Apple Speech's English model is installed, writes what it found to
/// `bench/host-<run>.json`, and focuses a text field, so the Afterword keyboard opens and runs the
/// bench (`KeyboardBench`).
enum KeyboardBenchHost {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["AFTERWORD_BENCH_HOST"] == "1"
    }

    static var root: URL? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
            .map { $0.appendingPathComponent("Library/Application Support/bench", isDirectory: true) }
    }
}

struct KeyboardBenchHostView: View {
    @ObservedObject var store: AfterwordStore
    @State private var status = "Preparing the keyboard bench"
    @State private var showsField = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Afterword keyboard bench").font(.headline)
            Text(status)
                .font(.subheadline)
                .accessibilityIdentifier("bench-status")
            if showsField {
                BenchField()
                    .frame(height: 44)
                    .accessibilityIdentifier("bench-field")
            }
            Spacer()
        }
        .padding()
        .task { await prepare() }
    }

    private struct Command: Decodable {
        let run: String
        let engines: [String]
        /// Instead of a bench: tidy up after one (`run.py --maintenance`).
        let maintenance: Maintenance?
    }

    /// Removes Parakeet models a bench downloaded and the bench's own files, and sets keyboard
    /// dictation's engine, through the same code Settings uses. Reports to
    /// `Library/Application Support/bench-maintenance-<run>.json` (the bench folder goes).
    private struct Maintenance: Decodable {
        let removeModels: [String]?
        let removeBench: Bool?
        let warmEngine: WarmSessionEngine?
        let parakeetVariant: String?
    }

    private func maintain(_ maintenance: Maintenance, run: String, root: URL) async {
        var report: [String: Any] = ["run": run]
        if let shared = SharedSpeechModels.parakeetRoot {
            let models = ParakeetModelStore(modelsRootURL: shared, log: store.log)
            var removed: [String: String] = [:]
            for variant in maintenance.removeModels ?? [] {
                status = "Removing \(variant)"
                do {
                    try await models.removeModel(variant: variant)
                    removed[variant] = "removed"
                } catch {
                    removed[variant] = "not removed: \(error.localizedDescription)"
                }
            }
            report["models"] = removed
            report["remaining"] = Array(await models.installedVariants()).sorted()
        }
        if maintenance.warmEngine != nil || maintenance.parakeetVariant != nil,
           let bridge = store.dictationSession?.bridge ?? KeyboardBridge.shared() {
            let stored = bridge.updatePreferences { preferences in
                if let engine = maintenance.warmEngine { preferences.warmEngine = engine }
                if let variant = maintenance.parakeetVariant { preferences.parakeetVariant = variant }
            }
            KeyboardBridgeSignal.preferences.post()
            report["warmEngine"] = stored.warmEngine.rawValue
            report["parakeetVariant"] = stored.parakeetVariant
        }
        if maintenance.removeBench == true {
            try? FileManager.default.removeItem(at: root)
            report["bench"] = FileManager.default.fileExists(atPath: root.path) ? "not removed" : "removed"
        }
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: root.deletingLastPathComponent().appendingPathComponent("bench-maintenance-\(run).json"), options: .atomic)
        }
        await store.transcription?.refreshEngines()
        status = "Maintenance \(run) done"
    }

    private func prepare() async {
        UIApplication.shared.isIdleTimerDisabled = true
        guard let root = KeyboardBenchHost.root,
              let data = try? Data(contentsOf: root.appendingPathComponent("command.json")),
              let command = try? JSONDecoder().decode(Command.self, from: data) else {
            status = "No bench command in the App Group"
            return
        }
        if let maintenance = command.maintenance {
            await maintain(maintenance, run: command.run, root: root)
            return
        }
        var report: [String: Any] = ["run": command.run]
        var models: [String: String] = [:]
        if let shared = SharedSpeechModels.parakeetRoot {
            let models_ = ParakeetModelStore(modelsRootURL: shared, log: store.log)
            for variant in command.engines where ParakeetModelCatalog.preset(for: variant) != nil {
                status = "Downloading \(ParakeetModelCatalog.shortName(for: variant))"
                do {
                    _ = try await models_.downloadModel(variant: variant) { _ in }
                    models[variant] = models_.isMarkedComplete(variant: variant) ? "installed" : "not marked complete"
                } catch {
                    models[variant] = "download failed: \(error.localizedDescription)"
                }
            }
        } else {
            models["*"] = "no App Group"
        }
        if command.engines.contains("cohere-nano") {
            status = "Downloading Cohere Nano"
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try await CohereNanoInstaller.install()
                }.value
                // A keyboard that set a load aside in an earlier run tries this copy.
                CohereNanoModelStore.keyboardLoadGuard()?.forget()
                models["cohere-nano"] = CohereNanoModelStore.isInstalled() ? "installed" : "not marked complete"
            } catch {
                models["cohere-nano"] = "download failed: \(error.localizedDescription)"
            }
        }
        report["models"] = models
        if #available(iOS 26.0, *), command.engines.contains("apple-speech") {
            status = "Checking Apple Speech's English model"
            let readiness = await AppleSpeechTranscriptionEngine.modelReadiness(
                locale: Locale(identifier: "en_US"), installIfNeeded: true
            )
            report["appleSpeech"] = "\(readiness)"
        }
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: root.appendingPathComponent("host-\(command.run).json"), options: .atomic)
        }
        status = "Waiting for the Afterword keyboard to finish run \(command.run)"
        showsField = true
    }
}

/// A text field that takes focus as soon as it's on screen, so the current keyboard opens.
private struct BenchField: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.placeholder = "Bench field"
        field.autocorrectionType = .no
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { field.becomeFirstResponder() }
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {}
}
#endif
