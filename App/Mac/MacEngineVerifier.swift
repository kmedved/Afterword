#if DEBUG
import AfterwordCore
import AppKit
import AVFoundation

/// Headless benches and checks in Debug builds, run by `scripts/` with real models and audio. Each prints its
/// results and exits; none adds a recording to the library or downloads a model it wasn't asked to.
///
/// - `--verify-dictation <wav>`: push-to-talk latency (`scripts/dictation-bench.sh`).
/// - `--verify-dictation-g2 <manifest>`: coding accuracy (`scripts/dictation-g2-bench.sh`).
/// - `--verify-cleanup`: the cleanup models end to end.
/// - `--verify-aac-crash <path>`: crash-safe capture (`scripts/verify-mac-aac-crash.sh`).
/// - `--verify-asr-bench <manifest>`: speech engines over a suite (`scripts/asr-bench`).
@MainActor
enum MacEngineVerifier {
    struct VerificationError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }
    }

    private static let modelsRoot = URL.applicationSupportDirectory.appendingPathComponent("Afterword/Models", isDirectory: true)
    private static let log = AppLog(
        rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordVerify", isDirectory: true)
    )
    private static let english = Locale(identifier: "en_US")

    static func runIfRequested() async -> Int32? {
        let checks: [(flag: String, run: (URL) async throws -> Void)] = [
            ("--verify-dictation", verifyDictation),
            ("--verify-dictation-g2", verifyDictationG2),
            ("--verify-aac-crash", verifyAACCrash),
            ("--verify-asr-bench", verifyASRBench),
        ]
        let requested = checks.filter { has($0.flag) }
        guard !requested.isEmpty || has("--verify-cleanup") else { return nil }
        // Scripts read these lines from a pipe while the run goes on, and one of them kills it.
        setlinebuf(stdout)

        var status: Int32 = 0
        func run(_ flag: String, _ body: () async throws -> Void) async {
            do {
                try await body()
            } catch {
                print("[FAIL] \(flag) \(error.localizedDescription)")
                status = 1
            }
        }
        if has("--verify-cleanup") {
            print("=== Afterword --verify-cleanup ===")
            await run("--verify-cleanup", verifyCleanup)
        }
        for check in requested {
            await run(check.flag) {
                let url = URL(fileURLWithPath: try value(check.flag) ?? "")
                print("=== Afterword \(check.flag) \(url.path) ===")
                try await check.run(url)
            }
        }
        return status
    }

    // MARK: - Arguments and small helpers

    private static func has(_ flag: String) -> Bool { ProcessInfo.processInfo.arguments.contains(flag) }

    private static func value(_ flag: String) throws -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: flag) else { return nil }
        guard args.indices.contains(index + 1), !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--") else {
            throw VerificationError("Missing value for \(flag).")
        }
        return args[index + 1]
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        (ContinuousClock.now - start) / .seconds(1)
    }

    private static func ms(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now) -> Int {
        Int((end - start) / .milliseconds(1))
    }

    /// This process's physical footprint in MB (what memory limits count), now and at its peak.
    private static func footprintMB() -> (current: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    private static func parakeetStore() -> ParakeetModelStore {
        ParakeetModelStore(modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true), log: log)
    }

    /// Cohere's models under `--cohere-models-root` or the app's folder. Verifiers never modify an installed model
    /// unless asked: a newer verifier upgrading the shared folder under an older running app would break its next load.
    private static func cohereStore() throws -> CohereModelStore {
        let root = try cohereModelsRoot()
        return CohereModelStore(
            modelsRootURL: root.appendingPathComponent("Cohere", isDirectory: true),
            metalModelsRootURL: root.appendingPathComponent("CohereMetal", isDirectory: true),
            quantizedUpgrade: has("--quantize-cohere-metal") ? .synchronous
                : has("--cohere-background-upgrade") ? .background : .off,
            log: log
        )
    }

    private static func cohereModelsRoot() throws -> URL {
        try value("--cohere-models-root").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? modelsRoot
    }

    private static func dictationEngines(default name: String) throws -> [MacDictationEngineChoice] {
        switch try value("--dictation-engine") ?? name {
        case "parakeet": [.parakeet]
        case "cohere-2b", "cohere2B", "cohere-2.0": [.cohere2B]
        case "cohere", "cohere-nano", "cohereNano": [.cohereNano]
        case "apple-speech", "appleSpeech": [.appleSpeech]
        case "all": [.parakeet, .cohereNano, .cohere2B]
        case let other:
            throw VerificationError("Unknown --dictation-engine '\(other)' (parakeet, cohere-2b, cohere-nano, apple-speech, or all).")
        }
    }

    // MARK: - Push-to-talk latency (gate G1)

    /// Replays `sourceURL` through a real dictation session in 100 ms chunks paced in real time (so phrase decoding
    /// behaves as with a live microphone), then times the release. No microphone, no insertion.
    ///
    /// `--runs N` (5), `--dictation-engine parakeet|cohere-2b|cohere-nano|apple-speech`, `--parakeet-variant ID`,
    /// `--locale ID`, `--dictation-via-capture` (through `MacDictationAudioCapture` and its adaptive tail),
    /// `--release-before-end-ms N` (with it: release while still speaking), and `--dictation-contend <file>` with
    /// `--contend-variant ID` (a library-style Parakeet transcription looping for the whole bench, as the hub's queue would).
    private static func verifyDictation(_ sourceURL: URL) async throws {
        let runs = try value("--runs").map { Int($0) ?? 0 } ?? 5
        guard runs > 0 else { throw VerificationError("--runs must be a positive integer.") }
        let parakeetVariant = try value("--parakeet-variant") ?? ParakeetModelCatalog.recommendedMacDefault
        let engines = try dictationEngines(default: "parakeet")
        guard engines.count == 1, let engine = engines.first else {
            throw VerificationError("--verify-dictation takes one --dictation-engine.")
        }
        // Release this long before the file ends (still speaking), so the adaptive tail runs.
        let releaseBeforeEndMs = try value("--release-before-end-ms").flatMap { Int($0) } ?? 0
        let locale = try value("--locale").map { Locale(identifier: $0) }
        let samples = try MacDictationAudioFile.read16kMono(sourceURL)
        let audioMs = samples.count / 16
        print("[OK] Loaded \(audioMs) ms of 16 kHz mono audio")

        let transcriber = MacDictationTranscriber(
            parakeetModelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
            cohereQuantizedUpgrade: has("--quantize-cohere-metal") ? .synchronous : .off,
            log: log
        )
        let installed = await transcriber.installedParakeetVariants()
        print("[Dictation] Installed Parakeet models: \(installed.sorted().joined(separator: ", "))")
        let label: String
        if let variant = engine.cohereVariantID {
            let backend = await transcriber.installedCohereBackends()[variant]?.displayName ?? "unknown"
            label = "\(variant) [\(backend)] (live)"
        } else if engine == .parakeet {
            let compute = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_COMPUTE"] ?? MacDictationTranscriber.defaultCompute.rawValue
            label = "parakeet \(parakeetVariant) [\(compute)]"
        } else {
            label = "apple-speech"
        }

        var contention: Task<Void, Never>?
        defer { contention?.cancel() }
        if let contendPath = try value("--dictation-contend") {
            let contendVariant = try value("--contend-variant") ?? ParakeetModelCatalog.recommendedMacDefault
            guard installed.contains(contendVariant) else {
                throw VerificationError("Contention model '\(contendVariant)' isn't installed (the bench never downloads).")
            }
            let library = ParakeetTranscriptionEngine(modelVariant: contendVariant, modelStore: parakeetStore())
            let contendURL = URL(fileURLWithPath: contendPath)
            contention = Task.detached(priority: .utility) {
                var passes = 0
                while !Task.isCancelled {
                    let start = ContinuousClock.now
                    do {
                        _ = try await library.transcribe(recordingId: UUID(), audioURL: contendURL, locale: nil)
                    } catch {
                        if !Task.isCancelled { print("[WARN] Contention pass failed: \(error.localizedDescription)") }
                        break
                    }
                    passes += 1
                    print("[Contend] library pass \(passes) (\(Int((ContinuousClock.now - start) / .milliseconds(1))) ms)")
                }
            }
            print("[Dictation] Contention: library Parakeet '\(contendVariant)' looping on \(contendURL.lastPathComponent)")
            try await Task.sleep(for: .seconds(4))
        }

        let warmUpStart = ContinuousClock.now
        try await transcriber.warmUp(engine: engine, parakeetVariant: parakeetVariant, locale: locale)
        print("[Dictation] warmUp \(ms(from: warmUpStart)) ms → \(await transcriber.status())")

        // `--dictation-via-capture`: feed through `MacDictationAudioCapture`'s DEBUG fixture path
        // (requires AFTERWORD_DICTATION_FIXTURE set to the same file) instead of direct appends.
        var capture: MacDictationAudioCapture?
        if has("--dictation-via-capture") {
            guard let fixture = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"],
                  URL(fileURLWithPath: fixture).standardizedFileURL == sourceURL.standardizedFileURL else {
                throw VerificationError("--dictation-via-capture needs AFTERWORD_DICTATION_FIXTURE=\(sourceURL.path).")
            }
            capture = MacDictationAudioCapture(log: log)
        }
        defer { capture?.shutdown() }

        var finishTimes: [Int] = []
        // G1: key-up → paste posted (tail + finish + pipeline + paste) and capture end → paste posted.
        var keyUpToPasteTimes: [Int] = []
        var captureEndToPasteTimes: [Int] = []
        var emptyRuns = 0
        var pipelinePreferences = MacDictationPreferences()
        pipelinePreferences.engine = engine
        pipelinePreferences.parakeetVariant = parakeetVariant
        let benchPasteboard = NSPasteboard(name: NSPasteboard.Name("com.kmedved.afterword.dictation-bench"))
        defer { benchPasteboard.releaseGlobally() }
        for run in 1...runs {
            let beginStart = ContinuousClock.now
            let session = try await transcriber.beginSession(
                engine: engine,
                parakeetVariant: parakeetVariant,
                context: MacDictationRecognitionContext(locale: locale, contextualStrings: [])
            )
            let beginMs = ms(from: beginStart)
            let partialCount = Task.detached { () -> Int in
                var count = 0
                if let partials = session.partials {
                    for await _ in partials { count += 1 }
                }
                return count
            }

            var captureDetail = ""
            let keyUp: ContinuousClock.Instant
            let captureEnd: ContinuousClock.Instant
            if let capture {
                // The capture's DEBUG fixture feeds the file (then silence) in real time; release
                // when the file has played, then the adaptive tail runs as on a real release.
                let levels = LevelCount()
                capture.onLevel = { _ in levels.count += 1 }
                try await capture.begin(sink: session)
                try await Task.sleep(for: .milliseconds(max(0, audioMs - releaseBeforeEndMs)))
                keyUp = .now
                let summary = await capture.finish(tailMs: 250)
                captureEnd = .now
                captureDetail = ", adaptive tail \(ms(from: keyUp, to: captureEnd)) ms, captured \(summary.durationMs) ms, "
                    + "peak \(String(format: "%.2f", summary.peakLevel)), levels \(levels.count), device \(summary.deviceName ?? "-")"
            } else {
                let start = ContinuousClock.now
                for (chunk, index) in stride(from: 0, to: samples.count, by: 1_600).enumerated() {
                    // A live tap delivers each chunk once its audio has been captured.
                    try await Task.sleep(until: start.advanced(by: .milliseconds(100 * (chunk + 1))), clock: .continuous)
                    session.append(Array(samples[index..<min(samples.count, index + 1_600)]))
                }
                keyUp = .now
                captureEnd = keyUp
            }
            let finishStart = ContinuousClock.now
            let result = try await session.finish()
            let finishMs = ms(from: finishStart)
            finishTimes.append(finishMs)

            // The rest of the release path, as the controller runs it for a prompt box (T3 Code):
            // pipeline, then the paste's pasteboard write and ⌘V events (on a private pasteboard,
            // events built but not posted, so nothing reaches the focused app).
            let output = await DictationPipeline.process(DictationPipeline.Input(
                rawText: result.rawText, appBundleID: "com.t3tools.t3code",
                textBefore: nil, textAfter: nil, preferences: pipelinePreferences
            ))
            let item = NSPasteboardItem()
            item.setString(output.insertionText, forType: .string)
            benchPasteboard.clearContents()
            _ = benchPasteboard.writeObjects([item])
            let source = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)
                event?.flags = .maskCommand
            }
            let pastePosted = ContinuousClock.now
            let keyUpToPaste = ms(from: keyUp, to: pastePosted)
            let captureEndToPaste = ms(from: captureEnd, to: pastePosted)
            if output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyRuns += 1
            } else {
                keyUpToPasteTimes.append(keyUpToPaste)
                captureEndToPasteTimes.append(captureEndToPaste)
            }

            print("[Run \(run)/\(runs)] key-up→paste \(keyUpToPaste) ms, capture-end→paste \(captureEndToPaste) ms, finish \(finishMs) ms (session \(result.finishMs) ms), pipeline \(output.formatMs) ms, begin \(beginMs) ms, audio \(result.audioDurationMs) ms, partials \(await partialCount.value)\(captureDetail)")
            // Never the transcript itself: bench logs end up on disk.
            print("    text \(result.rawText.count) chars\(result.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? " (EMPTY — counts as a failed run)" : "")")
        }

        func percentile(_ values: [Int], _ p: Double) -> Int {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return Int.max }
            return sorted[max(0, min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
        }
        func summary(_ values: [Int]) -> String {
            "p50 \(percentile(values, 0.5)) ms, p95 \(percentile(values, 0.95)) ms, max \(values.max() ?? 0) ms"
        }
        let mode = capture == nil ? "direct" : "via-capture"
        print("[Dictation \(label)] \(audioMs) ms audio × \(runs) runs (\(mode)): finish \(summary(finishTimes))")
        // Component latency: release → adaptive tail → recognition → pipeline → paste payload
        // written and ⌘V built. The production focus check and event post add a few ms and are
        // measured live by the app's own stage timings (Settings → Dictation → Performance).
        let gatePass = emptyRuns == 0 && !keyUpToPasteTimes.isEmpty && percentile(keyUpToPasteTimes, 0.95) < 300
        print("[G1 \(label)] \(sourceURL.lastPathComponent) \(audioMs) ms × \(runs) (\(mode), component): key-up→paste \(summary(keyUpToPasteTimes)); capture-end→paste \(summary(captureEndToPasteTimes)); empty runs \(emptyRuns); gate p95 < 300 ms: \(gatePass ? "PASS" : "FAIL")")
        await transcriber.unload()
    }

    private final class LevelCount {
        var count = 0
    }

    // MARK: - Coding accuracy (gate G2)

    private struct G2Manifest: Decodable {
        struct Clip: Decodable {
            let id: String
            let file: String
            let appBundleID: String?
        }
        let terms: [String]
        let replacements: [[String]]
        let projectFolders: [String]
        let clips: [Clip]
    }

    /// Runs `--dictation-engine parakeet|cohere-2b|cohere-nano|all` over the G2 clips and writes each clip's raw text,
    /// its text with plain formatting (`baselineText`) and with the dictionary, project symbols and app profile
    /// (`phase2Text`), and the timings to `--json-out`. `scripts/dictation-g2-score.py` scores them.
    private static func verifyDictationG2(_ manifestURL: URL) async throws {
        let manifest = try JSONDecoder().decode(G2Manifest.self, from: Data(contentsOf: manifestURL))
        guard let outPath = try value("--json-out") else {
            throw VerificationError("--verify-dictation-g2 needs --json-out <rows.json>.")
        }
        let parakeetVariant = try value("--parakeet-variant") ?? ParakeetModelCatalog.recommendedMacDefault
        let engines = try dictationEngines(default: "parakeet")

        let scan = ProjectVocabularyScanner.scan(folderPaths: manifest.projectFolders)
        print("[G2] Scanned \(scan.foldersScanned) project folder(s): \(scan.symbols.count) multi-part symbols from \(scan.scannedFiles) files")
        let vocab = DictationVocabulary(
            terms: manifest.terms,
            replacements: manifest.replacements.compactMap { pair in
                pair.count == 2 ? DictationReplacement(from: pair[0], to: pair[1]) : nil
            }
        )
        let booster = MacVocabularyBooster(modelsRootURL: modelsRoot.appendingPathComponent("VocabularyBoost", isDirectory: true), log: log)
        if has("--download-ctc") && !booster.isInstalled() {
            print("[G2] Downloading Parakeet CTC 110M vocabulary boosting model…")
            try await booster.downloadModel { _ in }
        }
        let ctcInstalled = booster.isInstalled()
        let boostingTerms = vocab.boostingTerms(projectSymbols: scan.symbols)
        if ctcInstalled && engines.contains(.parakeet) {
            await booster.warmUp(terms: boostingTerms)
        }
        print("[G2] CTC boosting installed=\(ctcInstalled), personal terms=\(vocab.cleanedTerms.count), boosting terms=\(boostingTerms.count)")

        // Preload audio samples once so all engines decode identical float buffers without disk noise.
        let folder = manifestURL.deletingLastPathComponent()
        let clips = try manifest.clips.map {
            (clip: $0, samples: try MacDictationAudioFile.read16kMono(folder.appendingPathComponent($0.file)))
        }
        var baselinePrefs = MacDictationPreferences()
        baselinePrefs.perAppProfiles = false
        baselinePrefs.style = .clean

        var reports: [[String: Any]] = []
        for engine in engines {
            var phase2Prefs = MacDictationPreferences()
            phase2Prefs.perAppProfiles = true
            phase2Prefs.vocabulary = vocab
            phase2Prefs.vocabularyBoostingEnabled = engine == .parakeet && ctcInstalled

            let decoder = try await g2Decoder(
                engine, parakeetVariant: parakeetVariant, warmUp: clips.first?.samples,
                booster: ctcInstalled ? booster : nil, terms: boostingTerms
            )
            print("[G2] Running engine=\(engine.rawValue) variant=\(decoder.variant) backend=\(decoder.backend) across \(clips.count) clips…")

            var rows: [[String: Any]] = []
            for (clip, samples) in clips {
                let decoded = try await decoder.decode(samples)
                let baseline = await DictationPipeline.process(DictationPipeline.Input(
                    rawText: decoded.raw, appBundleID: "com.example.plain",
                    textBefore: nil, textAfter: nil, preferences: baselinePrefs
                ))
                let formatStart = ContinuousClock.now
                let phase2 = await DictationPipeline.process(DictationPipeline.Input(
                    rawText: decoded.boosted, appBundleID: clip.appBundleID ?? "com.t3tools.t3code",
                    textBefore: nil, textAfter: nil, preferences: phase2Prefs, projectSymbols: scan.symbols
                ))
                rows.append([
                    "id": clip.id, "audioMs": samples.count / 16,
                    "rawText": decoded.raw, "baselineText": baseline.insertionText, "phase2Text": phase2.insertionText,
                    "asrMs": decoded.asrMs, "boostMs": decoded.boostMs, "fmtMs": ms(from: formatStart),
                ])
            }
            await decoder.unload()
            reports.append([
                "engine": engine.rawValue, "variant": decoder.variant, "backend": decoder.backend,
                "ctcInstalled": engine == .parakeet && ctcInstalled, "clips": rows,
            ])
        }
        try JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: outPath), options: .atomic)
    }

    private struct G2Decoder {
        let variant: String
        let backend: String
        /// The raw text, the text after vocabulary boosting, and how long each took.
        let decode: ([Float]) async throws -> (raw: String, boosted: String, asrMs: Int, boostMs: Int)
        let unload: () async -> Void
    }

    /// Loads one engine's warm dictation decoder.
    private static func g2Decoder(
        _ engine: MacDictationEngineChoice,
        parakeetVariant: String,
        warmUp: [Float]?,
        booster: MacVocabularyBooster?,
        terms: [String]
    ) async throws -> G2Decoder {
        guard let variant = engine.cohereVariantID else {
            guard engine == .parakeet else { throw VerificationError("G2 doesn't run \(engine.rawValue).") }
            let store = parakeetStore()
            let compute = MacDictationTranscriber.defaultCompute
            try await store.loadInstalledForDictation(variant: parakeetVariant, compute: compute)
            // Warm up once before timing clips.
            _ = try? await store.transcribeDictationSamples([Float](repeating: 0, count: 16_000), locale: nil, variant: parakeetVariant, compute: compute)
            return G2Decoder(variant: parakeetVariant, backend: compute.rawValue, decode: { samples in
                let start = ContinuousClock.now
                let decoded = try await store.transcribeDictationSamplesWithTimings(samples, locale: nil, variant: parakeetVariant, compute: compute)
                let boostStart = ContinuousClock.now
                let boosted = await booster?.rescoreIfApplicable(
                    text: decoded.text, tokenTimings: decoded.tokenTimings, audioSamples: samples, terms: terms
                ) ?? decoded.text
                return (decoded.text, boosted, ms(from: start, to: boostStart), ms(from: boostStart))
            }, unload: { await store.unloadDictationModel() })
        }
        let store = try cohereStore()
        let backend = try await store.loadInstalledForDictation(variant: variant)
        func window(_ samples: [Float]) async throws -> String {
            try await store.transcribeDictationWindow(samples: samples, locale: nil, variant: variant, includeTiming: false)
                .text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Warm up once on real speech before timing clips. Silence would not warm anything: the silence
        // gate (`CohereLoopGuard.isSilent`) returns before the model runs.
        if let warmUp { _ = try? await window(warmUp) }
        return G2Decoder(variant: variant, backend: backend.displayName, decode: { samples in
            await store.wakeDictationGPU(variant: variant)
            let start = ContinuousClock.now
            var parts: [String] = []
            let maxWindow = 20 * 16_000
            for cursor in stride(from: 0, to: samples.count, by: maxWindow) {
                let part = try await window(Array(samples[cursor..<min(samples.count, cursor + maxWindow)]))
                if !part.isEmpty { parts.append(part) }
            }
            let text = parts.joined(separator: " ")
            return (text, text, ms(from: start), 0)
        }, unload: { await store.unloadDictationModel() })
    }

    // MARK: - Cleanup models

    private static func verifyCleanup() async throws {
        try await verifyFastLocalCleanup()

        let availability = FoundationModelsCleanupStage.availabilityDescription()
        print("[Cleanup] Apple Foundation Models availability: available=\(availability.available) (\(availability.label))")
        if availability.available {
            try await verifyFoundationModelsCleanup()
        } else {
            print("[INFO] Skipping live Foundation Models inference on this Mac (\(availability.label))")
        }

        let key = ProcessInfo.processInfo.environment["AFTERWORD_VERIFY_GEMINI_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if key.isEmpty {
            print("[INFO] Skipping live BYOK Gemini check (set AFTERWORD_VERIFY_GEMINI_KEY to run)")
        } else {
            try await verifyGeminiCleanup(key: key)
        }
    }

    /// Fast Local (Hex's CleanupTaggerV3.1): installs it if it's missing, then loads and runs it.
    private static func verifyFastLocalCleanup() async throws {
        let root = MacCleanupTaggerService.modelRoot
        let installStart = ContinuousClock.now
        try await CleanupTaggerModel.install(root: root)
        print("[OK] Fast Local model installed at \(CleanupTaggerModel.directory(in: root).path) (\(ms(from: installStart)) ms)")
        let tagger = MacCleanupTaggerService.sharedTagger
        tagger.unload()
        try await Task.sleep(for: .milliseconds(50))
        let before = footprintMB().current
        let loadStart = ContinuousClock.now
        guard await tagger.warm() else { throw VerificationError("Fast Local model did not load") }
        let loadMs = ms(from: loadStart), after = footprintMB().current
        print(String(format: "[OK] Fast Local loaded in %d ms; footprint %.1f -> %.1f MB (+%.1f MB)", loadMs, before, after, after - before))

        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .localTagger
        let notes = MacDictationCleanupFactory.resolve(
            preferences: prefs, targetBundleID: "com.apple.Notes", isSecure: false, hasSelectionForEdit: false
        )
        guard notes.stage is CleanupTaggerStage else { throw VerificationError("Fast Local isn't what Notes gets") }
        for (raw, expected) in [
            ("um so we can uh ship today", "So we can ship today."),
            ("send the report on Tuesday, no wait, Wednesday", "Send the report on Wednesday."),
            ("turn off the feature flag, wait, no, leave it on but lower the rollout to ten percent", nil),
        ] as [(String, String?)] {
            let start = ContinuousClock.now
            let output = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: raw, appBundleID: "com.apple.Notes", textBefore: nil, textAfter: nil,
                    preferences: prefs, applyCleanupGuards: true
                ),
                cleanup: notes.stage,
                cleanupDeadline: notes.deadline
            )
            print("[Fast Local] \(ms(from: start)) ms total, cleanup \(output.cleanupMs) ms, \(output.cleanup.rawValue): \"\(output.insertionText)\"")
            if let expected, output.insertionText != expected {
                throw VerificationError("Fast Local produced \"\(output.insertionText)\", expected \"\(expected)\"")
            }
            if expected == nil, output.insertionText.localizedCaseInsensitiveContains("feature Leave") {
                throw VerificationError("Fast Local cut a self-correction short: \(output.insertionText)")
            }
        }
        print("[OK] Fast Local cleaned fillers and a self-correction, and kept a misbounded correction as spoken")
    }

    private static func verifyFoundationModelsCleanup() async throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .foundationModels
        prefs.vocabulary = DictationVocabulary(terms: ["Afterword", "CloudKit"])
        prefs.editModeEnabled = true
        for (label, raw, bundleID, selection) in [
            ("self-correction", "let's ship Afterword on Tuesday, actually make that Wednesday at three", "com.apple.mail", nil),
            ("Select-to-Rewrite", "make this shorter and more direct", "com.apple.TextEdit",
             "I was just writing to let you know that I think we might possibly want to consider moving the meeting to Thursday afternoon if everyone is okay with that."),
        ] as [(String, String, String, String?)] {
            let start = ContinuousClock.now
            let output = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: raw, appBundleID: bundleID, textBefore: nil, textAfter: nil,
                    selectedText: selection, isSecureTarget: false, preferences: prefs
                ),
                cleanup: FoundationModelsCleanupStage(),
                cleanupDeadline: .seconds(8)
            )
            guard output.cleanup == .applied else {
                throw VerificationError("Foundation Models \(label) did not apply (outcome=\(output.cleanup.rawValue))")
            }
            print("[OK] Foundation Models \(label) (\(ms(from: start)) ms): \"\(output.insertionText)\"")
        }
    }

    private static func verifyGeminiCleanup(key: String) async throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .automatic
        prefs.cloudCleanup = DictationCloudCleanupConfig(model: .gemini35FlashLite, useCloudInAutomatic: true)
        prefs.vocabulary = DictationVocabulary(terms: ["Afterword", "CloudKit"])
        let start = ContinuousClock.now
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "um let's ship Afterword on Tuesday, actually make that Wednesday and double check their coming too",
                appBundleID: "com.apple.Notes", textBefore: nil, textAfter: nil, preferences: prefs
            ),
            cleanup: CloudCleanupStage(
                config: prefs.cloudCleanup, extraDeniedBundleIDs: [], apiKeyProvider: { $0 == .google ? key : nil }
            ),
            cleanupDeadline: .seconds(6)
        )
        guard output.cleanup == .applied, output.insertionText.contains("Wednesday"), output.insertionText.contains("Afterword") else {
            throw VerificationError("Live BYOK Gemini cleanup failed (outcome=\(output.cleanup.rawValue)): \"\(output.insertionText)\"")
        }
        print("[OK] Live BYOK Gemini 3.5 Flash-Lite (\(ms(from: start)) ms): \"\(output.insertionText)\"")
    }
}

// MARK: - Crash-safe ADTS capture (`--verify-aac-crash`)

/// Invariant 1 (never capture only into a close-written-index format), checked against a real `SIGKILL`.
/// `scripts/verify-mac-aac-crash.sh` runs both phases:
///
/// - `--verify-aac-crash <path> --aac-crash-phase record [--aac-source tone|mic]
///   [--aac-record-seconds N]` writes ADTS AAC with `AudioCaptureConfiguration`'s capture
///   settings, through `AVAudioFile` from a synthetic tone (the `AVAudioEngine` backend's writer, no
///   microphone needed) or through `AVAudioRecorder` from the microphone (the Mac's primary
///   backend), never closing the file, and prints `[AAC] PROGRESS` lines until it's killed.
/// - `--verify-aac-crash <path> [--aac-crash-phase verify] [--aac-min-duration-ms N]
///   [--aac-expect-signal]` treats the killed file as launch recovery does (empty-draft policy,
///   `AVAudioFile` length), decodes every frame, and opens it with `AVURLAsset`.
extension MacEngineVerifier {
    private static func verifyAACCrash(_ url: URL) async throws {
        switch try value("--aac-crash-phase") ?? "verify" {
        case "record":
            try await recordAACUntilKilled(url)
        case "verify":
            try await verifyRecoveredAAC(url)
        case let other:
            throw VerificationError("Unknown --aac-crash-phase '\(other)' (record or verify).")
        }
    }

    private static func recordAACUntilKilled(_ url: URL) async throws {
        let source = try value("--aac-source") ?? "tone"
        let maxSeconds = try value("--aac-record-seconds").flatMap(Double.init) ?? 30
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.removeItem(at: url)

        let settings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings()
        var toneFile: AVAudioFile?
        var recorder: AVAudioRecorder?
        switch source {
        case "tone":
            toneFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        case "mic":
            let micRecorder = try AVAudioRecorder(url: url, settings: settings)
            guard micRecorder.prepareToRecord(), micRecorder.record() else {
                throw VerificationError("AVAudioRecorder ADTS did not start (microphone permission?).")
            }
            recorder = micRecorder
        default:
            throw VerificationError("Unknown --aac-source '\(source)' (tone or mic).")
        }
        print("[AAC] RECORDING pid=\(getpid()) source=\(source) \(url.path)")

        let start = ContinuousClock.now
        var writtenFrames: Int64 = 0
        while ContinuousClock.now - start < .seconds(maxSeconds) {
            if let toneFile {
                // 100 ms of a two-tone signal per tick, written in real time like a live tap.
                let format = toneFile.processingFormat
                let frames = AVAudioFrameCount(format.sampleRate / 10)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                      let channel = buffer.floatChannelData?[0] else {
                    throw VerificationError("Could not allocate a tone buffer.")
                }
                buffer.frameLength = frames
                for index in 0..<Int(frames) {
                    let t = Double(writtenFrames + Int64(index)) / format.sampleRate
                    channel[index] = Float(0.25 * sin(2 * .pi * 440 * t) + 0.1 * sin(2 * .pi * 660 * t))
                }
                try toneFile.write(from: buffer)
                writtenFrames += Int64(frames)
            }
            try await Task.sleep(for: .milliseconds(100))
            let bytes = ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            print("[AAC] PROGRESS bytes=\(bytes) ms=\(ms(from: start))")
        }
        recorder?.stop()
        throw VerificationError(
            "Recorded \(Int(maxSeconds)) s without being killed; scripts/verify-mac-aac-crash.sh sends SIGKILL mid-recording."
        )
    }

    private static func verifyRecoveredAAC(_ url: URL) async throws {
        let minDurationMs = try value("--aac-min-duration-ms").flatMap(Int.init) ?? 500
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw VerificationError("No recording at \(url.path).")
        }
        let byteCount = ((try fileManager.attributesOfItem(atPath: url.path))[.size] as? NSNumber)?.int64Value ?? 0

        // The ADTS stream itself: frame-by-frame sync words, so a killed writer leaves at most one
        // partial frame at the end and nothing unreadable before it.
        let scan = scanADTS(try Data(contentsOf: url, options: .mappedIfSafe))
        guard scan.frames > 0 else {
            throw VerificationError("No complete ADTS frames in \(byteCount) bytes (sync lost at byte \(scan.validBytes)).")
        }
        let streamMs = scan.sampleRate.map { scan.frames * 1_024 * 1_000 / $0 } ?? 0
        print("[OK] ADTS stream: \(scan.frames) complete frames (~\(streamMs) ms at \(scan.sampleRate ?? 0) Hz), \(byteCount - Int64(scan.validBytes)) trailing bytes after the last complete frame")

        // Exactly what launch recovery does with a killed draft.
        guard !CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: byteCount, knownWrittenFrames: nil) else {
            throw VerificationError("Recovery would discard this draft as empty (\(byteCount) bytes).")
        }
        let audioFile = try AVAudioFile(forReading: url)
        let sampleRate = audioFile.processingFormat.sampleRate
        guard audioFile.length > 0, sampleRate > 0 else {
            throw VerificationError("AVAudioFile reports no audio frames.")
        }
        let durationMs = Int((Double(audioFile.length) / sampleRate * 1_000.0).rounded())
        guard durationMs >= minDurationMs else {
            throw VerificationError("Recovered only \(durationMs) ms (expected at least \(minDurationMs) ms).")
        }
        print("[OK] AVAudioFile: \(audioFile.length) frames at \(Int(sampleRate)) Hz = \(durationMs) ms (\(byteCount) bytes)")

        // Decode every frame, as playback and transcription read it.
        guard let chunk = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: 4_096) else {
            throw VerificationError("Could not allocate a decode buffer.")
        }
        var decodedFrames: Int64 = 0
        var sumSquares = 0.0
        while audioFile.framePosition < audioFile.length {
            try audioFile.read(into: chunk)
            guard chunk.frameLength > 0 else { break }
            if let samples = chunk.floatChannelData?[0] {
                for index in 0..<Int(chunk.frameLength) {
                    sumSquares += Double(samples[index]) * Double(samples[index])
                }
            }
            decodedFrames += Int64(chunk.frameLength)
        }
        let rms = decodedFrames > 0 ? (sumSquares / Double(decodedFrames)).squareRoot() : 0
        guard decodedFrames == audioFile.length else {
            throw VerificationError("Decoded \(decodedFrames) of \(audioFile.length) frames.")
        }
        print(String(format: "[OK] Decoded all %lld frames (RMS %.3f)", decodedFrames, rms))
        if has("--aac-expect-signal"), rms < 0.02 {
            throw VerificationError(String(format: "Decoded audio is near-silent (RMS %.4f); the tone did not survive.", rms))
        }

        let asset = AVURLAsset(url: url)
        let assetDuration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let assetMs = Int((assetDuration.seconds * 1_000).rounded())
        guard assetDuration.seconds.isFinite, assetMs > 0, !tracks.isEmpty else {
            throw VerificationError("AVURLAsset reports \(assetMs) ms and \(tracks.count) audio track(s).")
        }
        print("[OK] AVURLAsset: \(assetMs) ms, \(tracks.count) audio track(s)")
        print("[AAC-CRASH] PASS: SIGKILL-truncated ADTS .aac recovered (\(durationMs) ms)")
    }

    /// Walks ADTS frame headers from the start: complete frames, the sample rate of the first, and
    /// how many bytes they cover (the rest is a partial frame cut off by the kill, or lost sync).
    private static func scanADTS(_ data: Data) -> (frames: Int, validBytes: Int, sampleRate: Int?) {
        let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            var frames = 0
            var sampleRate: Int?
            while offset + 7 <= bytes.count {
                // 12-bit sync word, layer 00.
                guard bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0 else { break }
                let length = (Int(bytes[offset + 3] & 0x03) << 11) | (Int(bytes[offset + 4]) << 3) | (Int(bytes[offset + 5]) >> 5)
                guard length >= 7, offset + length <= bytes.count else { break }
                if sampleRate == nil {
                    let index = Int((bytes[offset + 2] >> 2) & 0x0F)
                    sampleRate = index < rates.count ? rates[index] : nil
                }
                frames += 1
                offset += length
            }
            return (frames, offset, sampleRate)
        }
    }
}

// MARK: - Speech-engine bench (`--verify-asr-bench`, scripts/asr-bench, docs/ASR_BENCH.md)

/// `--verify-asr-bench <manifest.jsonl> --bench-engine ENGINE --json-out <rows.jsonl>`
///
/// Transcribes each `{"id", "wav"}` clip in English after one warm-up, and writes one row per clip (`id`, `hyp`,
/// `dur`, `proc_s`, `times_s`, `distinct_hyps`, `path`, ...) plus `<rows.jsonl>.meta.json` (engine, load time,
/// footprint). `proc_s` is wall clock around one transcription. A clip that fails writes `{"id", "error", "path"}`
/// and the bench goes on; the scorer counts it as all deletions.
///
/// - `--bench-engine`: any catalog preset or shorthand `ASRBenchEngineID` knows. Installed models only.
/// - `--bench-path dictation|recording`. Without it (`auto`), 16 kHz samples in memory: Cohere's dictation window up
///   to 30 s and its recording path beyond, the file for Parakeet and Apple Speech. `dictation`: the warm push-to-talk
///   decoders. `recording`: each file is handed whole to the engine's `TranscriptionEngine.transcribe(audioURL:)`,
///   as the library queue reads a recording.
/// - `--bench-denoise [--denoise-quality v1.3|v1.2]` and `--bench-diarize` (recording path): the library queue's
///   LocalVQE and speaker stages before/around recognition; rows then carry `segments` and `turns` with speakers.
/// - `--bench-repeats N`: each clip N times back to back; `distinct_hyps` counts the different texts (1 = deterministic).
/// - `--bench-timing` (Cohere): rows carry `words` from the 10 ms alignment heads. It changes what is measured.
/// - `--cohere-models-root DIR`: `Cohere/` and `CohereMetal/` from another folder.
/// - `--bench-describe`: writes the resolved engine and its model folder to `--json-out` and exits (no load).
/// - `--bench-scratch-dir DIR`: denoised audio goes under DIR instead of the system temp folder and the recording
///   path warms up on synthetic audio written there (never a copy of a clip); echoed as `scratch_dir`, so callers can
///   refuse builds without it. The private gold set (`scripts/asr-bench/vault.py`) always passes it.
/// - `--bench-encode`: the manifest's `{"id", "wav", "out"}` rows are imported through `AudioImportService`
///   (24 kHz mono 48 kbps ADTS AAC, the capture format) and moved to `out`; one result row per clip.
extension MacEngineVerifier {
    private enum BenchPath: String { case auto, dictation, recording }

    private struct BenchClip: Decodable {
        let id: String
        let wav: String
        /// `--bench-encode` only.
        let out: String?
        var url: URL { URL(fileURLWithPath: wav) }
    }

    /// One transcription: its text and time, and what else the clip's row reports.
    private struct BenchOutput {
        var text: String
        var path: String
        var seconds: Double
        var fields: [String: Any] = [:]
    }

    private enum BenchEngine {
        /// 16 kHz samples in memory (`auto` and `dictation`), with the file for engines that only read files.
        case samples(([Float], URL) async throws -> (text: String, path: String, words: [TimedTextPiece]?))
        /// The whole file (`recording`). `confirm` runs after the warm-up, once the engine has loaded.
        case file(any TranscriptionEngine, confirm: () async throws -> Void = {})
    }

    private struct BenchTarget {
        /// `engine_id`, `canonical`, `variant`, `installed`, `backend` and `model_dir`.
        let description: [String: Any]
        /// Loads it, adding what only loading shows to the run's metadata.
        let load: @MainActor (_ meta: inout [String: Any]) async throws -> BenchEngine
    }

    private static func verifyASRBench(_ manifestURL: URL) async throws {
        guard let outPath = try value("--json-out") else {
            throw VerificationError("--verify-asr-bench needs --json-out <rows.jsonl>.")
        }
        let clips = has("--bench-describe") ? [] : try String(contentsOf: manifestURL, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(BenchClip.self, from: Data($0.utf8)) }
        if has("--bench-encode") {
            try await benchEncode(clips, outPath: outPath)
            return
        }
        let name = try value("--bench-engine") ?? "cohere-nano"
        let path = try value("--bench-path").map { raw in
            guard let path = BenchPath(rawValue: raw), path != .auto else {
                throw VerificationError("--bench-path must be dictation or recording.")
            }
            return path
        } ?? .auto
        if path != .recording, has("--bench-denoise") || has("--bench-diarize") {
            throw VerificationError("--bench-denoise and --bench-diarize need --bench-path recording; the dictation path has no such stages.")
        }
        let repeats = max(1, try value("--bench-repeats").flatMap { Int($0) } ?? 1)
        let scratch = try value("--bench-scratch-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let scratch {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let target = try await benchTarget(name, path: path)
        var meta = target.description
        meta["scratch_dir"] = scratch?.path
        if has("--bench-denoise") {
            meta["denoise"] = ["quality": try benchDenoiseQuality().rawValue, "model_dir": benchModels("Denoiser").path]
        }
        if has("--bench-diarize") {
            meta["diarize"] = ["model_dir": benchModels("Diarizer").path]
        }
        if has("--bench-describe") {
            try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: outPath))
            return
        }
        guard meta["installed"] as? Bool != false else {
            throw VerificationError("'\(name)' is not installed; the bench never downloads models.")
        }

        // Decoded ahead of the timing. The recording path hands each file to the engine whole.
        let samples: [Result<[Float], any Error>] = clips.map { clip in
            path == .recording ? .success([]) : Result { try MacDictationAudioFile.read16kMono(clip.url) }
        }

        meta["footprint_before_load_mb"] = footprintMB().current
        meta["thermal_pre"] = benchThermalState()
        let loadStart = ContinuousClock.now
        let engine = try await target.load(&meta)
        let transcribe: (BenchClip, [Float]) async throws -> BenchOutput
        let confirmLoaded: () async throws -> Void
        switch engine {
        case .samples(let run):
            transcribe = { clip, samples in
                let start = ContinuousClock.now
                let out = try await run(samples, clip.url)
                let elapsed = seconds(since: start)
                var fields: [String: Any] = ["dur": Double(samples.count) / 16_000]
                fields["words"] = out.words?.map { ["w": $0.text, "s": $0.startMs, "e": $0.endMs] as [String: Any] }
                return BenchOutput(text: out.text, path: out.path, seconds: elapsed, fields: fields)
            }
            confirmLoaded = {}
        case .file(let recognizer, let confirm):
            let pipeline = try await benchPipeline(recognizer, scratch: scratch)
            transcribe = { clip, _ in try await pipeline(clip.url) }
            confirmLoaded = confirm
        }
        let loadSeconds = seconds(since: loadStart)
        meta["load_s"] = loadSeconds
        meta["footprint_after_load_mb"] = footprintMB().current

        // One warm-up so shader compilation and first-use allocation stay out of every clip's time. The recording
        // path's models load lazily, so their load lands here rather than in load_s.
        let warmupStart = ContinuousClock.now
        if path == .recording, !clips.isEmpty {
            // A missing or unreadable clip gets its own error row below; it must not stop the warm-up. With a
            // scratch folder (private clips) the warm-up never copies a clip: synthetic audio, in that folder.
            var warm: URL?
            if scratch == nil {
                for clip in clips {
                    warm = try? benchWarmupFile(from: clip.url, seconds: 4)
                    if warm != nil { break }
                }
            }
            let warmURL = try warm ?? benchSyntheticWarmupFile(seconds: 4, in: scratch)
            defer { try? FileManager.default.removeItem(at: warmURL) }
            meta["warmup_source"] = scratch == nil ? "first readable clip" : "synthetic"
            _ = try await transcribe(BenchClip(id: "warmup", wav: warmURL.path, out: nil), [])
            try await confirmLoaded()
        } else if let first = samples.firstIndex(where: { (try? $0.get())?.isEmpty == false }) {
            _ = try await transcribe(clips[first], Array(samples[first].get().prefix(4 * 16_000)))
        }
        meta["warmup_s"] = seconds(since: warmupStart)

        let rows = try BenchRows(path: outPath)
        var audioSeconds = 0.0, processSeconds = 0.0, nondeterministic = 0, failed = 0
        for (index, clip) in clips.enumerated() {
            do {
                let clipSamples = try samples[index].get()
                var outputs: [BenchOutput] = []
                for _ in 0..<repeats { outputs.append(try await transcribe(clip, clipSamples)) }
                let distinct = Set(outputs.map(\.text)).count
                if distinct > 1 { nondeterministic += 1 }
                audioSeconds += outputs[0].fields["dur"] as? Double ?? 0
                processSeconds += outputs[0].seconds
                try rows.write(outputs[0].fields.merging([
                    "id": clip.id, "hyp": outputs[0].text, "path": outputs[0].path, "proc_s": outputs[0].seconds,
                    "times_s": outputs.map(\.seconds), "distinct_hyps": distinct,
                ]) { $1 })
            } catch {
                failed += 1
                try rows.write(["id": clip.id, "error": benchDescription(of: error), "path": path.rawValue])
            }
            if (index + 1) % 50 == 0 || index + 1 == clips.count {
                print("[ASR bench \(name)] \(index + 1)/\(clips.count) clips")
            }
        }

        let footprint = footprintMB()
        let info = Bundle.main.infoDictionary ?? [:]
        meta.merge([
            "engine": name, "bench_path": path.rawValue, "clips": clips.count, "repeats": repeats,
            "word_timing": has("--bench-timing"), "failed_clips": failed, "nondeterministic_clips": nondeterministic,
            "audio_s": audioSeconds, "proc_s": processSeconds, "thermal_post": benchThermalState(),
            "footprint_end_mb": footprint.current, "footprint_peak_mb": footprint.peak,
            "timing": path == .recording
                ? "wall clock around the recording pipeline on the whole file (stages_s per stage)"
                : "wall clock around one transcription of 16 kHz samples in memory",
            // What the run was built with, for `run.json`'s timing gate.
            "build_configuration": "Debug",
            "swift_optimization": benchIsUnoptimized() ? "-Onone" : "optimized",
            "app_version": "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))",
            "app_executable": Bundle.main.executablePath ?? "",
        ]) { $1 }
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: outPath + ".meta.json"))
        print(String(
            format: "[ASR bench %@] %d clips, %.0f s of audio in %.2f s (%.0fx real time); load %.2f s; footprint peak %.0f MB; nondeterministic clips %d",
            name, clips.count, audioSeconds, processSeconds, audioSeconds / max(processSeconds, 1e-9),
            loadSeconds, footprint.peak, nondeterministic
        ))
    }

    /// One JSON object per line.
    private struct BenchRows {
        private let handle: FileHandle

        init(path: String) throws {
            FileManager.default.createFile(atPath: path, contents: nil)
            handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        }

        func write(_ row: [String: Any]) throws {
            try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data("\n".utf8))
        }
    }

    private static func benchDescription(of error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    private static func benchModels(_ folder: String) -> URL { modelsRoot.appendingPathComponent(folder, isDirectory: true) }

    /// `-Onone` keeps the debug assert configuration; any optimized build drops it.
    private static func benchIsUnoptimized() -> Bool { _isDebugAssertConfiguration() }

    private static func benchThermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// The engine `name` means, described without loading anything.
    private static func benchTarget(_ name: String, path: BenchPath) async throws -> BenchTarget {
        guard let id = ASRBenchEngineID.resolve(name) else {
            throw VerificationError("Unknown --bench-engine '\(name)'. Known: \(ASRBenchEngineID.allCanonicalIDs.joined(separator: ", ")).")
        }
        let variant = id.variant ?? "system"
        func describe(installed: Bool, backend: String?, modelDirectory: URL?) -> [String: Any] {
            ["engine_id": id.family.rawValue, "canonical": id.canonical, "variant": variant, "installed": installed,
             "backend": backend ?? NSNull(), "model_dir": modelDirectory?.path ?? NSNull()]
        }
        /// An engine that only reads files, on the `auto` path.
        func reading(_ engine: any TranscriptionEngine) -> BenchEngine {
            path == .recording ? .file(engine) : .samples { _, url in
                let transcript = try await engine.transcribe(recordingId: UUID(), audioURL: url, locale: english)
                return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), id.family.rawValue, nil)
            }
        }
        switch id.family {
        case .cohere:
            return try benchCohere(variant, path: path, describe: describe)
        case .parakeet:
            let store = parakeetStore()
            return BenchTarget(description: describe(
                installed: store.isInstalledForDictation(variant: variant), backend: "Core ML",
                modelDirectory: try ParakeetModelStore.directory(for: variant, in: benchModels("Parakeet"))
            )) { meta in
                guard path == .dictation else {
                    return reading(ParakeetTranscriptionEngine(modelVariant: variant, modelStore: store))
                }
                let compute = MacDictationTranscriber.defaultCompute
                try await store.loadInstalledForDictation(variant: variant, compute: compute)
                meta["backend"] = "Core ML (\(compute.rawValue))"
                return .samples { samples, _ in
                    // Push-to-talk pads clips shorter than FluidAudio's minimum the same way.
                    let padding = max(0, ParakeetModelStore.dictationMinimumSamples - samples.count)
                    let clip = samples + [Float](repeating: 0, count: padding)
                    let text = try await store.transcribeDictationSamples(clip, locale: english, variant: variant, compute: compute)
                    return (text, "dictation", nil)
                }
            }
        case .whisperkit:
            let store = WhisperKitModelStore(modelsRootURL: benchModels("WhisperKit"), log: log)
            let folder = await store.modelFolderURL(for: variant)
            return BenchTarget(description: describe(installed: folder != nil, backend: "Core ML", modelDirectory: folder)) { _ in
                guard path != .recording, let folder else {
                    return .file(WhisperKitTranscriptionEngine(modelVariant: variant, modelStore: store))
                }
                let runner = try await WhisperKitBenchRunner(modelFolder: folder, prompt: nil)
                return .samples { samples, _ in (try await runner.transcribe(samples), "whisperkit", nil) }
            }
        case .appleSpeech:
            // Checked without starting an install: the en_US model must already be on this Mac.
            let readiness = await AppleSpeechTranscriptionEngine.modelReadiness(locale: english, installIfNeeded: false)
            return BenchTarget(description: describe(installed: readiness == .installed, backend: "SpeechAnalyzer", modelDirectory: nil)) { _ in
                reading(AppleSpeechTranscriptionEngine(automaticallyDownloadsModel: false))
            }
        }
    }

    private static func benchCohere(
        _ variant: String,
        path: BenchPath,
        describe: (_ installed: Bool, _ backend: String?, _ modelDirectory: URL?) -> [String: Any]
    ) throws -> BenchTarget {
        let store = try cohereStore()
        let root = try cohereModelsRoot()
        let installed = store.installedBackend(for: variant)
        let directory = installed == .coreML ? store.modelDirectory(for: variant) : store.metalModelDirectory(for: variant)
        return BenchTarget(description: describe(installed != nil, installed?.displayName, directory)) { meta in
            func requireMetal(_ backend: CohereRuntimeBackend?) throws {
                guard backend == .metal4 else {
                    throw VerificationError("Cohere '\(variant)' runs on \(backend?.displayName ?? "nothing"), not Metal 4.")
                }
            }
            // On the recording path the library queue's batch runner loads on first use.
            try requireMetal(path == .recording ? installed : await store.loadInstalledForDictation(variant: variant))
            meta["models_root"] = root.path
            let indexURL = store.metalModelDirectory(for: variant).appendingPathComponent("index.json")
            if let index = try? JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: indexURL)) {
                meta["metal_weight_layout"] = CohereMetalModelConverter.weightLayout(index).rawValue
            }
            guard path != .recording else {
                return .file(CohereTranscriptionEngine(modelVariant: variant, modelStore: store)) {
                    try requireMetal(await store.batchRunnerBackend(for: variant))
                }
            }
            let timing = has("--bench-timing")
            return .samples { samples, url in
                if samples.count <= 30 * 16_000 {
                    let out = try await store.transcribeDictationWindow(
                        samples: samples, locale: english, variant: variant, includeTiming: timing
                    )
                    return (out.text.trimmingCharacters(in: .whitespacesAndNewlines), "dictation", timing ? out.words : nil)
                }
                guard path == .auto else {
                    throw VerificationError("\(samples.count / 16_000) s is longer than Cohere's 30 s dictation window.")
                }
                if timing {
                    let words = try await store.transcribeWords(audioURL: url, locale: english, variant: variant)
                    let text = words.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    return (text, "recording", words)
                }
                let transcript = try await store.transcribe(recordingId: UUID(), audioURL: url, locale: english, variant: variant)
                return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "recording", nil)
            }
        }
    }

    private static func benchDenoiseQuality() throws -> DenoiseQuality {
        guard let quality = DenoiseQuality(rawValue: try value("--denoise-quality") ?? DenoiseQuality.best.rawValue) else {
            throw VerificationError("--denoise-quality must be v1.3 or v1.2.")
        }
        return quality
    }

    /// One recording through the library queue's stages, as `TranscriptionCoordinator` runs them: `--bench-denoise`,
    /// `--bench-diarize`, then `engine`, which reads the file itself.
    private static func benchPipeline(_ engine: any TranscriptionEngine, scratch: URL?) async throws -> (URL) async throws -> BenchOutput {
        var denoiser: (service: AudioDenoiseService, quality: DenoiseQuality)?
        if has("--bench-denoise") {
            let service = AudioDenoiseService(modelsRootURL: benchModels("Denoiser"), log: log), quality = try benchDenoiseQuality()
            guard await service.isModelInstalled(quality: quality) else {
                throw VerificationError("--bench-denoise needs the \(quality.rawValue) noise cleaner installed (the bench never downloads).")
            }
            denoiser = (service, quality)
        }
        var diarizer: SpeakerDiarizationService?
        if has("--bench-diarize") {
            let service = SpeakerDiarizationService(modelsRootURL: benchModels("Diarizer"), log: log)
            guard await service.isModelInstalled() else {
                throw VerificationError("--bench-diarize needs speaker identification installed (the bench never downloads).")
            }
            diarizer = service
        }
        return { [denoiser, diarizer] url in
            let file = try AVAudioFile(forReading: url)
            var fields: [String: Any] = ["dur": Double(file.length) / max(1, file.fileFormat.sampleRate)]
            var stages: [String: Double] = [:]
            let start = ContinuousClock.now
            var workingURL = url
            var tempDirectory: URL?
            defer { tempDirectory.map { try? FileManager.default.removeItem(at: $0) } }
            if let denoiser {
                let cleaned = try await denoiser.service.denoiseToTemporaryWAV(from: url, quality: denoiser.quality, temporaryRoot: scratch)
                tempDirectory = cleaned.tempDirectoryURL
                workingURL = cleaned.audioURL
                // LocalVQE's safety check may have kept the original audio.
                fields["denoise_fallback"] = cleaned.usedFallbackOriginalPCM
                stages["denoise"] = seconds(since: start)
            }
            var turns: [DiarizedTurn] = []
            if let diarizer {
                let stage = ContinuousClock.now
                turns = try await diarizer.diarize(audioURL: workingURL)
                stages["diarize"] = seconds(since: stage)
            }
            let stage = ContinuousClock.now
            var transcript: Transcript
            if !turns.isEmpty, let parakeet = engine as? ParakeetTranscriptionEngine {
                transcript = try await parakeet.transcribe(recordingId: UUID(), audioURL: workingURL, locale: english, diarizedTurns: turns)
            } else if !turns.isEmpty, let cohere = engine as? CohereTranscriptionEngine {
                transcript = try await cohere.transcribe(recordingId: UUID(), audioURL: workingURL, locale: english, diarizedTurns: turns)
            } else {
                transcript = try await engine.transcribe(recordingId: UUID(), audioURL: workingURL, locale: english)
                if !turns.isEmpty {
                    transcript = transcript.withSegments(SpeakerAlignment.assignSpeakers(to: transcript.segments, turns: turns))
                }
            }
            stages["asr"] = seconds(since: stage)
            let elapsed = seconds(since: start)
            // `proc_s` is the whole pipeline.
            fields["stages_s"] = stages
            fields["segments"] = transcript.segments.map { segment -> [String: Any] in
                var row: [String: Any] = ["s": segment.startMs, "e": segment.endMs, "text": segment.text]
                row["spk"] = segment.speaker
                return row
            }
            if diarizer != nil {
                fields["turns"] = turns.map { ["spk": $0.speakerId, "s": $0.startMs, "e": $0.endMs] as [String: Any] }
            }
            return BenchOutput(text: transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines),
                               path: "recording", seconds: elapsed, fields: fields)
        }
    }

    /// A short temporary copy of `url`'s first seconds, to warm the recording path without paying for a whole meeting.
    private static func benchWarmupFile(from url: URL, seconds: Double) throws -> URL {
        let source = try AVAudioFile(forReading: url)
        let frames = AVAudioFrameCount(min(Double(source.length), seconds * source.processingFormat.sampleRate))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames) else {
            throw VerificationError("Could not read \(url.lastPathComponent) for warm-up.")
        }
        try source.read(into: buffer, frameCount: frames)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("afterword-bench-warmup-\(UUID().uuidString).caf")
        let writer = try AVAudioFile(
            forWriting: out, settings: source.processingFormat.settings,
            commonFormat: source.processingFormat.commonFormat, interleaved: source.processingFormat.isInterleaved
        )
        try writer.write(from: buffer)
        return out
    }

    /// Quiet deterministic noise, for warming the recording path when no clip is readable.
    private static func benchSyntheticWarmupFile(seconds: Double, in directory: URL? = nil) throws -> URL {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 16_000)),
              let channel = buffer.floatChannelData?[0] else {
            throw VerificationError("Could not make synthetic warm-up audio.")
        }
        buffer.frameLength = buffer.frameCapacity
        var state: UInt32 = 0x2545_F491
        for index in 0..<Int(buffer.frameLength) {
            state = state &* 1_664_525 &+ 1_013_904_223
            channel[index] = (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        let out = (directory ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("afterword-bench-warmup-\(UUID().uuidString).caf")
        let writer = try AVAudioFile(forWriting: out, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try writer.write(from: buffer)
        return out
    }

    /// `--bench-encode`: each input through the importer's real transcoder, so bench clips match imported audio.
    private static func benchEncode(_ clips: [BenchClip], outPath: String) async throws {
        let rows = try BenchRows(path: outPath)
        var failed = 0
        for (index, clip) in clips.enumerated() {
            do {
                guard let out = clip.out else { throw VerificationError("The row has no \"out\".") }
                let destination = URL(fileURLWithPath: out)
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    throw VerificationError("\(destination.path) already exists.")
                }
                let prepared = try await AudioImportService.prepareImport(from: clip.url, device: .mac)
                defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }
                let manifest = prepared.manifest
                guard manifest.audioFilename == AudioCaptureConfiguration.adtsAACFilename else {
                    throw VerificationError("\(clip.wav) was archived as \(manifest.audioFilename), not re-encoded; pass WAV/FLAC input.")
                }
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: prepared.audioURL, to: destination)
                try rows.write(["id": clip.id, "out": destination.path, "bytes": manifest.audioByteCount,
                                "duration_ms": manifest.durationMs, "sha256": manifest.audioSHA256])
            } catch {
                failed += 1
                try rows.write(["id": clip.id, "error": benchDescription(of: error)])
            }
            if (index + 1) % 25 == 0 || index + 1 == clips.count {
                print("[ASR bench encode] \(index + 1)/\(clips.count) clips, \(failed) failed")
            }
        }
        let config = AudioCaptureConfiguration.voiceDefault
        print("[ASR bench encode] ADTS AAC \(Int(config.sampleRateHz)) Hz, \(config.channelCount) ch, \(config.bitRateBps) bps via AudioImportService")
        if failed > 0 { throw VerificationError("\(failed) of \(clips.count) clips failed to encode.") }
    }
}
#endif
