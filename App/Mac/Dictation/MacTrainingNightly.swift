#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import Foundation

/// Personal builds only: `Afterword-Mac --training-nightly …` runs the Training Capture nightly
/// pass headless and exits, before any window, menu bar item, hotkey or sync starts
/// (`docs/TRAINING_CAPTURE.md`). `scripts/training-pull.py nightly` calls it.
///
/// ```
/// --training-nightly
///   [--vault <dir>]                 default ~/Library/Application Support/Afterword/TrainingVault
///   [--engines cohere-2b,parakeet]  Studio transcripts to make (default both; "" for none)
///   [--no-retranscribe] [--weekly] [--no-daily]
///   [--g2-corpus <tsv>]             reference sentences proposals must leave unchanged
///   [--max-clips <n>] [--parakeet-variant <id>] [--models-root <dir>]
/// ```
/// Prints one JSON line (`TrainingNightly.Result` plus `ok`) and exits 0, or 1 on a bad argument, a
/// Parakeet variant asked for by name that isn't installed, or a report it couldn't write.
enum MacTrainingNightly {
    static let flag = "--training-nightly"

    /// Runs and exits when the flag is present; returns at once otherwise.
    static func runIfRequested(_ arguments: [String] = CommandLine.arguments) {
        guard arguments.contains(flag) else { return }
        Task.detached {
            let status = await run(Array(arguments.dropFirst()))
            fflush(stdout)
            exit(status)
        }
        dispatchMain()
    }

    private static func value(_ name: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
        return args[index + 1]
    }

    private static func run(_ args: [String]) async -> Int32 {
        let support = URL.applicationSupportDirectory.appendingPathComponent("Afterword", isDirectory: true)
        let vaultURL = value("--vault", in: args).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? support.appendingPathComponent("TrainingVault", isDirectory: true)
        let modelsRoot = value("--models-root", in: args).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? support.appendingPathComponent("Models", isDirectory: true)
        let engines = (value("--engines", in: args) ?? TrainingNightly.defaultEngines.joined(separator: ","))
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let unknown = engines.first(where: { !TrainingNightly.defaultEngines.contains($0) }) {
            fputs("[training] unknown engine '\(unknown)' (cohere-2b, parakeet)\n", stderr)
            return 1
        }
        var maxClips: Int?
        if let raw = value("--max-clips", in: args) {
            guard let parsed = Int(raw), parsed >= 0 else {
                fputs("[training] --max-clips needs a number\n", stderr)
                return 1
            }
            maxClips = parsed
        }
        var benchReferences: [String] = []
        if let path = value("--g2-corpus", in: args) {
            guard let tsv = try? String(contentsOfFile: path, encoding: .utf8) else {
                fputs("[training] can't read --g2-corpus \(path)\n", stderr)
                return 1
            }
            benchReferences = TrainingBenchCorpus.g2References(tsv: tsv)
        }

        guard FileManager.default.fileExists(atPath: vaultURL.path) else {
            print(#"{"ok":true,"noop":true,"reason":"no vault"}"#)
            return 0
        }
        let options = TrainingNightly.Options(
            engines: engines,
            retranscribe: !args.contains("--no-retranscribe"),
            daily: !args.contains("--no-daily"),
            weekly: args.contains("--weekly"),
            benchReferences: benchReferences,
            maxClips: maxClips,
            isCommonWord: TrainingCommonWords.load()
        )
        let parakeetVariant = value("--parakeet-variant", in: args)
        if let parakeetVariant, engines.contains("parakeet"), options.retranscribe {
            // Asked for by name: checked now, even when every clip already has a Parakeet transcript.
            let installed = ParakeetModelStore(
                modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
                log: AppLog(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordTraining", isDirectory: true))
            ).installedVariantsForDictation()
            guard installed.contains(parakeetVariant) else {
                fputs("[training] Parakeet \(parakeetVariant) isn't installed\n", stderr)
                return 1
            }
        }
        let runner = MacTrainingEngines(modelsRoot: modelsRoot, parakeetVariant: parakeetVariant)
        let result = await TrainingNightly.run(
            vault: TrainingVault(root: vaultURL),
            options: options,
            transcribe: { engine, audio in try await runner.transcribe(engine: engine, audio: audio) },
            log: { fputs("\($0)\n", stderr) }
        )
        await runner.unload()
        var object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(result))) as? [String: Any] ?? [:]
        object["ok"] = result.errors.isEmpty
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            print(String(decoding: data, as: UTF8.self))
        }
        for error in result.errors { fputs("[training] \(error)\n", stderr) }
        return result.errors.isEmpty ? 0 : 1
    }
}

/// Loads each Studio engine on first use, from installed models only: it never downloads, and
/// never upgrades an installed model (a running app may be using it).
private actor MacTrainingEngines {
    private let modelsRoot: URL
    private let parakeetVariantOverride: String?
    private let log: AppLog
    private var cohere: CohereModelStore?
    private var parakeet: (store: ParakeetModelStore, variant: String)?
    private static let english = Locale(identifier: "en_US")

    init(modelsRoot: URL, parakeetVariant: String?) {
        self.modelsRoot = modelsRoot
        self.parakeetVariantOverride = parakeetVariant
        self.log = AppLog(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordTraining", isDirectory: true))
    }

    func transcribe(engine: String, audio: URL) async throws -> String {
        switch engine {
        case "cohere-2b":
            let store = try await cohereStore()
            let samples = try MacDictationAudioFile.read16kMono(audio)
            do {
                // Any length, on the Metal 4 runner loaded above: never a download, never Core ML.
                return try await store.transcribeInstalledClip(
                    samples: samples, locale: Self.english, variant: CohereModelCatalog.cohere2BID, backend: .metal4
                )
            } catch TranscriptionError.engineUnavailable(let reason) {
                throw TrainingEngineUnavailable(reason)
            }
        case "parakeet":
            let (store, variant) = try await parakeetStore()
            var samples = try MacDictationAudioFile.read16kMono(audio)
            if samples.count < ParakeetModelStore.dictationMinimumSamples {
                samples += [Float](repeating: 0, count: ParakeetModelStore.dictationMinimumSamples - samples.count)
            }
            return try await store.transcribeDictationSamples(samples, locale: Self.english, variant: variant, compute: .neuralEngine)
        default:
            throw TrainingEngineUnavailable("unknown engine")
        }
    }

    func unload() async {
        if let parakeet { _ = await parakeet.store.unloadDictationModel() }
    }

    private func cohereStore() async throws -> CohereModelStore {
        if let cohere { return cohere }
        let store = CohereModelStore(
            modelsRootURL: modelsRoot.appendingPathComponent("Cohere", isDirectory: true),
            metalModelsRootURL: modelsRoot.appendingPathComponent("CohereMetal", isDirectory: true),
            quantizedUpgrade: .off,
            log: log
        )
        let backend: CohereRuntimeBackend
        do {
            backend = try await store.loadInstalledForDictation(variant: CohereModelCatalog.cohere2BID)
        } catch {
            throw TrainingEngineUnavailable("Cohere 2.0 (2B) isn't installed or didn't load (\(error.localizedDescription))")
        }
        guard backend == .metal4 else {
            throw TrainingEngineUnavailable("Cohere 2.0 (2B) loaded on \(backend.displayName), not Metal 4")
        }
        cohere = store
        return store
    }

    private func parakeetStore() async throws -> (ParakeetModelStore, String) {
        if let parakeet { return parakeet }
        let store = ParakeetModelStore(modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true), log: log)
        let installed = store.installedVariantsForDictation()
        let variant: String
        if let requested = parakeetVariantOverride {
            // An engine asked for by name is used or reported missing, never swapped for another.
            guard installed.contains(requested) else { throw TrainingEngineUnavailable("Parakeet \(requested) isn't installed") }
            variant = requested
        } else if let found = installed.contains(ParakeetModelCatalog.recommendedMacDefault)
            ? ParakeetModelCatalog.recommendedMacDefault : installed.sorted().first {
            variant = found
        } else {
            throw TrainingEngineUnavailable("no Parakeet model is installed")
        }
        do {
            try await store.loadInstalledForDictation(variant: variant, compute: .neuralEngine)
        } catch {
            throw TrainingEngineUnavailable("Parakeet \(variant) didn't load (\(error.localizedDescription))")
        }
        parakeet = (store, variant)
        return (store, variant)
    }
}
#endif
