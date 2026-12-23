#if os(macOS)
import AfterwordCore
import Darwin
import Foundation
import os

struct CohereWindowResult: Sendable {
    let text: String
    let words: [TimedTextPiece]
    /// The decoder ran out of tokens before the end of the speech.
    let capped: Bool
}

// MARK: - Cohere Model Store

/// Manages downloaded Cohere Transcribe 2 & 2.0 Nano models for the native Metal 4 GPU engine
/// (`Application Support/Afterword/Models/CohereMetal/`, `isExcludedFromBackup = true`), with separate batch vs
/// dictation runner slots.
actor CohereModelStore {
    /// What a store does with an installed FP16 (or `0a2d1c2`-layout) Metal 4 folder on an M3-or-newer GPU.
    enum QuantizedUpgradePolicy: Sendable, Equatable {
        /// Never modify installed folders (the default, and CLI verifiers without `--quantize-cohere-metal`).
        case off
        /// Load what is installed now; upgrade to Q8/Q4 on a background queue under the upgrade lock, then
        /// reload on the next use after the swap (the app's dictation, coordinator, and live-recording stores).
        case background
        /// Upgrade before loading, waiting for the lock (`--quantize-cohere-metal` verifiers and benches).
        case synchronous
    }

    /// The policy for the app's own stores (dictation, transcription queue, live recording). Only an installed
    /// Release app upgrades the shared models folder. A DEBUG build (including every `--verify-*` run, which
    /// also starts these stores) never does unless launched with `--cohere-background-upgrade`, because a newer
    /// build upgrading the shared folder would stop an older installed app from loading it.
    static var appDefaultPolicy: QuantizedUpgradePolicy {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--cohere-background-upgrade") ? .background : .off
        #else
        return .background
        #endif
    }

    /// One loaded runner. The library's and dictation's are apart, so neither replaces the other's model.
    private struct Slot {
        let role: String
        var variant: String?
        var runner: CohereMetalRunner?
        /// The files `runner` was loaded from, so a swapped folder is picked up on next use.
        var files: FilesIdentity?
        /// Transcriptions in flight, whose runner must not be removed or unloaded between their windows.
        var active = 0

        mutating func unload() {
            guard active == 0 else { return }
            variant = nil
            runner = nil
        }
    }

    /// Where the retired Core ML backend kept its models; `removeModel` still deletes a leftover folder.
    private let coreMLModelsRootURL: URL
    private let modelsRootURL: URL
    private let log: AppLog
    private let quantizedUpgrade: QuantizedUpgradePolicy

    /// Model folders with a Q8/Q4 upgrade queued or running in this process (shared by every store).
    private static let upgradesInFlight = OSAllocatedUnfairLock(initialState: Set<String>())

    private var batch = Slot(role: "batch")
    private var dictation = Slot(role: "dictation")
    private var downloadingVariants: Set<String> = []

    init(
        modelsRootURL: URL,
        metalModelsRootURL: URL? = nil,
        quantizedUpgrade: QuantizedUpgradePolicy = .off,
        log: AppLog
    ) {
        self.coreMLModelsRootURL = modelsRootURL
        self.modelsRootURL = metalModelsRootURL
            ?? modelsRootURL.deletingLastPathComponent().appendingPathComponent("CohereMetal", isDirectory: true)
        self.quantizedUpgrade = quantizedUpgrade
        self.log = log
        try? self.modelsRootURL.createBackupExcludedDirectory()
    }

    nonisolated func metalModelDirectory(for variant: String) -> URL {
        modelsRootURL.appendingPathComponent(CohereModelCatalog.preset(for: variant)?.folderName ?? variant, isDirectory: true)
    }

    /// Whether `variant`'s files are on disk and this Mac can run them. Installs swap in a complete folder, and
    /// loading validates every tensor, so this only looks (push-to-talk asks at every key press).
    nonisolated func isInstalled(variant: String) -> Bool {
        guard CohereModelCatalog.preset(for: variant) != nil, CohereMetalAvailability.isSupported else { return false }
        let directory = metalModelDirectory(for: variant)
        return CohereMetalModelConverter.requiredOutputFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    func installedVariants() -> Set<String> {
        Set(CohereModelCatalog.presets.map(\.id).filter { isInstalled(variant: $0) })
    }

    // MARK: Install & remove

    func downloadModel(
        variant: String,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let preset = CohereModelCatalog.preset(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Unknown Cohere model variant '\(variant)'.")
        }
        if isInstalled(variant: variant) {
            progressHandler(1.0)
            return metalModelDirectory(for: variant)
        }
        guard CohereMetalAvailability.canCompileShaders else {
            throw TranscriptionError.engineUnavailable(reason: "Cohere needs Metal 4, which this Mac's GPU doesn't support.")
        }
        guard downloadingVariants.insert(variant).inserted else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' download is already in progress.")
        }
        defer { downloadingVariants.remove(variant) }

        try modelsRootURL.createBackupExcludedDirectory()
        let snapshot = try modelsRootURL.replacementDirectory()
        defer { try? FileManager.default.removeItem(at: snapshot) }
        log.info("Downloading official Cohere '\(preset.repoID)' for Metal 4 conversion")
        let required = ["config.json", "processor_config.json", "tokenizer.json", "model.safetensors"]
        let wanted = Set(required + ["generation_config.json", "alignment_tokenizer/tokenizer.json"])
        try await HuggingFaceSnapshot.download(preset.repoID, into: snapshot, required: required, where: wanted.contains) {
            progressHandler(0.80 * $0)
        }
        try Task.checkCancellation()
        log.info("Converting Cohere '\(variant)' safetensors to Metal 4 weights.bin")
        let installed = try installMetalModel(fromLocalSnapshot: snapshot, variant: variant) { progressHandler(0.80 + 0.19 * $0) }
        progressHandler(1.0)
        return installed
    }

    /// Converts a local HuggingFace snapshot directory (`model.safetensors`, `config.json`, etc.)
    /// directly into the Metal 4 store in pure Swift (zero Python).
    func installMetalModel(
        fromLocalSnapshot snapshotDir: URL,
        variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) throws -> URL {
        guard let preset = CohereModelCatalog.preset(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Unknown Cohere model variant '\(variant)'.")
        }
        let converted = try modelsRootURL.replacementDirectory()
        defer { try? FileManager.default.removeItem(at: converted) }
        let quantization: CohereMetalModelConverter.QuantizationMode =
            CohereMetalAvailability.supportsQuantizedWeights ? .q8q4 : .fp16
        let index = try CohereMetalModelConverter.convert(
            sourceDirectory: snapshotDir,
            outputDirectory: converted,
            modelID: preset.repoID,
            quantization: quantization,
            progressHandler: progressHandler
        )
        converted.excludeFromBackup()

        // Let go of cached runners for this variant before swapping files on disk.
        if batch.variant == variant { batch.unload() }
        if dictation.variant == variant { dictation.unload() }
        let target = metalModelDirectory(for: variant)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: converted)
        } else {
            try FileManager.default.moveItem(at: converted, to: target)
        }
        log.info("Installed Cohere Metal 4 '\(variant)' (\(quantization.rawValue), \(index.tensors.count) tensors, align=\(index.config.alignment != nil))")
        return target
    }

    func removeModel(variant: String) throws {
        guard !downloadingVariants.contains(variant) else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' is currently downloading.")
        }
        guard batch.variant != variant || batch.active == 0 else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' is currently transcribing.")
        }
        guard releaseDictationModel(variant: variant) else {
            throw TranscriptionError.failed(reason: "Dictation is using Cohere '\(variant)' right now.")
        }
        if batch.variant == variant { batch.unload() }
        let folder = metalModelDirectory(for: variant)
        for folder in [folder, coreMLModelsRootURL.appendingPathComponent(folder.lastPathComponent, isDirectory: true)]
        where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        log.info("Removed Cohere model '\(variant)'")
    }

    // MARK: Library transcription

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]? = nil,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) async throws -> Transcript {
        guard CohereModelCatalog.supportsLocale(locale) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        if !isInstalled(variant: variant) {
            _ = try await downloadModel(variant: variant) { downloadProgressHandler?(variant, $0) }
        }
        let words = try await transcribeWords(audioURL: audioURL, locale: locale, variant: variant)
        return Self.transcript(
            of: SpeakerAlignment.assignSpeakers(to: words, turns: diarizedTurns ?? []),
            recordingId: recordingId, locale: locale, variant: variant
        )
    }

    /// The words `transcribe` builds its segments from, with 10 ms alignment-head timings.
    func transcribeWords(audioURL: URL, locale: Locale?, variant: String) async throws -> [TimedTextPiece] {
        try Task.checkCancellation()
        batch.active += 1
        defer { batch.active -= 1 }
        // Off the actor, like every window it yields between: other calls on this store get through meanwhile.
        let samples = try await Task.detached { try Audio16kReader.load(audioURL) }.value
        return try await words(in: samples, on: runner(for: variant, in: &batch), locale: locale)
    }

    func unloadCachedRunner() {
        batch.unload()
    }

    // MARK: Dictation

    func loadInstalledForDictation(variant: String) throws {
        _ = try runner(for: variant, in: &dictation)
    }

    func unloadDictationModel() {
        dictation.unload()
    }

    /// False while a dictation decode is using `variant`.
    func releaseDictationModel(variant: String) -> Bool {
        guard dictation.variant == variant else { return true }
        dictation.unload()
        return dictation.runner == nil
    }

    /// Wakes GPU clocks with a ~1–2 ms silent pass on push-to-talk key-down.
    func wakeDictationGPU(variant: String) {
        guard dictation.variant == variant else { return }
        dictation.runner?.wakeGPUClocks()
    }

    /// `verbatim` keeps the fillers ("um", "you know") Cohere's clean mode leaves out.
    func transcribeDictationWindow(
        samples: [Float],
        locale: Locale?,
        variant: String = CohereModelCatalog.cohereNanoID,
        includeTiming: Bool = false,
        verbatim: Bool = false
    ) throws -> CohereWindowResult {
        try runner(for: variant, in: &dictation).transcribeGuarded(
            samples[...],
            langKey: CohereModelCatalog.languageKey(for: locale),
            modeKey: verbatim ? "verbatim" : "clean",
            includeTiming: includeTiming
        )
    }

    /// A clip of any length on the dictation runner, from installed weights only (never downloads): one guarded
    /// window up to 30 s, longer clips cut into windows like `transcribe`.
    func transcribeInstalledClip(samples: [Float], locale: Locale?, variant: String) async throws -> String {
        dictation.active += 1
        defer { dictation.active -= 1 }
        let text: String
        if samples.count <= 30 * Audio16kReader.sampleRate {
            text = try transcribeDictationWindow(samples: samples, locale: locale, variant: variant).text
        } else {
            let words = try await words(in: samples, on: runner(for: variant, in: &dictation), locale: locale)
            text = Self.transcript(of: words, recordingId: UUID(), locale: locale, variant: variant).plainText
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Private

    private func words(in samples: [Float], on runner: CohereMetalRunner, locale: Locale?) async throws -> [TimedTextPiece] {
        let langKey = CohereModelCatalog.languageKey(for: locale)
        return try await CohereChunker.transcribe(samples) { window, offsetMs in
            try runner.transcribeGuarded(window, langKey: langKey, modeKey: "clean", offsetMs: offsetMs, includeTiming: true).words
        }
    }

    private static func transcript(of words: [TimedTextPiece], recordingId: UUID, locale: Locale?, variant: String) -> Transcript {
        Transcript(
            recordingId: recordingId,
            engine: CohereModelCatalog.engineID,
            model: variant,
            localeIdentifier: locale?.identifier ?? "auto",
            completedAt: Date(),
            segments: TranscriptSegmentBuilder.buildSegments(from: words)
        )
    }

    /// `variant`'s runner in `slot`: the loaded one, or a new one when another variant is loaded or its folder was
    /// swapped since (Q8/Q4 upgrade, re-download).
    private func runner(for variant: String, in slot: inout Slot) throws -> CohereMetalRunner {
        let files = FilesIdentity(metalModelDirectory(for: variant))
        if let loaded = slot.runner, slot.variant == variant {
            guard let files, files != slot.files else { return loaded }
            slot.files = files // a folder that doesn't load is tried once
            do {
                slot.runner = try loadRunner(variant: variant, role: slot.role)
            } catch {
                log.warning("Cohere '\(variant)' files changed but reload failed; keeping the loaded runner: \(error.localizedDescription)")
            }
            return slot.runner ?? loaded
        }
        let runner = try loadRunner(variant: variant, role: slot.role)
        slot.variant = variant
        slot.runner = runner
        slot.files = files
        return runner
    }

    private func loadRunner(variant: String, role: String) throws -> CohereMetalRunner {
        guard isInstalled(variant: variant) else {
            throw TranscriptionError.engineUnavailable(
                reason: "Cohere '\(CohereModelCatalog.displayName(for: variant))' is not downloaded."
            )
        }
        let modelDir = metalModelDirectory(for: variant)
        if quantizedUpgrade == .synchronous {
            Self.upgradeQuantizedWeights(variant: variant, modelDir: modelDir, lockMode: .wait, log: log)
        }
        let start = ContinuousClock.now
        let runner = try CohereMetalRunner(modelDir: modelDir)
        log.info("Loaded Cohere '\(variant)' \(role) runner (\(CohereModelCatalog.backendName)) in \(Self.milliseconds(since: start)) ms")
        if quantizedUpgrade == .background {
            upgradeQuantizedWeightsInBackground(variant: variant, modelDir: modelDir)
        }
        return runner
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    // MARK: Q8/Q4 upgrade

    /// Inode identity of a model folder's `index.json` + `weights.bin`; changes when the folder is swapped
    /// (Q8/Q4 upgrade, re-download) or `index.json` is re-keyed.
    private struct FilesIdentity: Equatable {
        private let inodes: [UInt64]

        init?(_ folder: URL) {
            var inodes: [UInt64] = []
            for name in ["index.json", "weights.bin"] {
                var info = stat()
                guard stat(folder.appendingPathComponent(name).path, &info) == 0 else { return nil }
                inodes += [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
            }
            self.inodes = inodes
        }
    }

    /// Serves what is installed meanwhile; the upgraded folder is picked up on the next use after the swap. At most
    /// one upgrade per folder runs in this process, and the converter's `flock` keeps other processes out.
    private func upgradeQuantizedWeightsInBackground(variant: String, modelDir: URL) {
        let key = modelDir.standardizedFileURL.path
        guard Self.upgradesInFlight.withLock({ $0.insert(key).inserted }) else { return }
        let log = self.log
        DispatchQueue.global(qos: .utility).async {
            Self.upgradeQuantizedWeights(variant: variant, modelDir: modelDir, lockMode: .skipIfBusy, log: log)
            _ = Self.upgradesInFlight.withLock { $0.remove(key) }
        }
    }

    /// Upgrades an FP16 folder to Q8/Q4 (or re-keys a `0a2d1c2` one) in place, on M3-or-newer GPUs only.
    private static func upgradeQuantizedWeights(
        variant: String,
        modelDir: URL,
        lockMode: CohereMetalModelConverter.UpgradeLockMode,
        log: AppLog
    ) {
        guard CohereMetalAvailability.supportsQuantizedWeights else { return }
        func weightsMiB() -> Double {
            let attributes = try? FileManager.default.attributesOfItem(atPath: modelDir.appendingPathComponent("weights.bin").path)
            return Double((attributes?[.size] as? Int) ?? 0) / 1_048_576
        }
        let before = weightsMiB()
        let start = ContinuousClock.now
        do {
            switch try CohereMetalModelConverter.upgradeInstalledDirectory(modelDir, lockMode: lockMode) {
            case .quantized:
                log.info(String(
                    format: "Upgraded Cohere '%@' Metal 4 weights to Q8/Q4 in %d ms (%.1f MiB -> %.1f MiB)",
                    variant, milliseconds(since: start), before, weightsMiB()
                ))
            case .rekeyed:
                log.info("Re-keyed Cohere '\(variant)' Q8/Q4 index to .i8/.q4 tensor names in \(milliseconds(since: start)) ms")
            case .busy:
                log.info("Cohere '\(variant)' Q8/Q4 upgrade is already running elsewhere; will retry on a later load")
            case .alreadyQuantized:
                break
            }
        } catch {
            log.warning("Cohere '\(variant)' Q8/Q4 upgrade skipped (keeping current weights): \(error.localizedDescription)")
        }
    }
}

extension CohereMetalRunner {
    /// One window with repetition-loop recovery and silence gating (`CohereLoopGuard`): a silent window skips the
    /// model; a window that hits the token cap or loops on a phrase is split at its quietest point near the middle
    /// and both halves are transcribed again, keeping word times absolute through `offsetMs`.
    fileprivate func transcribeGuarded(
        _ audio: ArraySlice<Float>,
        langKey: String,
        modeKey: String,
        offsetMs: Int = 0,
        includeTiming: Bool,
        depth: Int = 0
    ) throws -> CohereWindowResult {
        if CohereLoopGuard.isSilent(audio) {
            return CohereWindowResult(text: "", words: [], capped: false)
        }
        let result = try transcribeWindow(
            audio: Array(audio), langKey: langKey, modeKey: modeKey, offsetMs: offsetMs, includeTiming: includeTiming
        )
        guard CohereLoopGuard.shouldSplit(text: result.text, capped: result.capped, sampleCount: audio.count, depth: depth) else {
            return result
        }
        let cut = CohereLoopGuard.quietSplitIndex(audio)
        let cutMs = (cut - audio.startIndex) * 1_000 / CohereLoopGuard.sampleRate
        let halves = try [(audio[..<cut], offsetMs), (audio[cut...], offsetMs + cutMs)].map { half, offsetMs in
            try transcribeGuarded(
                half, langKey: langKey, modeKey: modeKey, offsetMs: offsetMs, includeTiming: includeTiming, depth: depth + 1
            )
        }
        return CohereWindowResult(
            text: halves.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " "),
            words: halves.flatMap(\.words),
            capped: halves.contains(where: \.capped)
        )
    }
}

// MARK: - TranscriptionEngine Conformance

struct CohereTranscriptionEngine: TranscriptionEngine, Sendable {
    let modelVariant: String
    private let modelStore: CohereModelStore
    private let downloadProgressHandler: (@Sendable (String, Double) -> Void)?

    init(
        modelVariant: String,
        modelStore: CohereModelStore,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) {
        self.modelVariant = modelVariant
        self.modelStore = modelStore
        self.downloadProgressHandler = downloadProgressHandler
    }

    var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: CohereModelCatalog.engineID,
            displayName: "Cohere (\(CohereModelCatalog.shortName(for: modelVariant)))",
            kind: .inProcessModel,
            supportsOffline: true,
            supportsAutomaticLanguageDetection: true
        )
    }

    func isAvailable() async -> Bool {
        true
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?
    ) async throws -> Transcript {
        try await transcribe(recordingId: recordingId, audioURL: audioURL, locale: locale, diarizedTurns: nil)
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        diarizedTurns: [DiarizedTurn]?
    ) async throws -> Transcript {
        try await modelStore.transcribe(
            recordingId: recordingId,
            audioURL: audioURL,
            locale: locale,
            variant: modelVariant,
            diarizedTurns: diarizedTurns,
            downloadProgressHandler: downloadProgressHandler
        )
    }
}
#endif
