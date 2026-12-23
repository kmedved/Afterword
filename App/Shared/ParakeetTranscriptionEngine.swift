#if !os(watchOS)
import AfterwordCore
@preconcurrency import CoreML
import FluidAudio
import Foundation

/// Turns FluidAudio's per-component `0...1` download callbacks into one monotonic fraction (`0.0 ... 0.99`). It stays
/// below 1 until the awaited download itself returns with every file verified.
final class ModelDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let componentCount: Int
    private var completedComponents = 0
    private var lastFraction = 0.0
    private var highest = 0.0

    init(componentCount: Int) {
        self.componentCount = componentCount
    }

    func update(componentFraction raw: Double) -> Double {
        let fraction = min(max(raw.isFinite ? raw : 0, 0), 1)
        lock.lock()
        defer { lock.unlock() }
        // The fraction starting over means the next component began.
        if lastFraction >= 0.85, fraction + 0.05 < lastFraction {
            completedComponents = min(componentCount - 1, completedComponents + 1)
        }
        lastFraction = fraction
        highest = max(highest, min((Double(completedComponents) + fraction) / Double(componentCount), 0.99))
        return highest
    }
}

/// Where a Parakeet model's per-token decoder and joint run; the encoder is always on the Neural Engine.
enum ParakeetDictationCompute: String, Sendable {
    /// The library's placement.
    case neuralEngine = "ane"
    case cpuDecoder = "ane-cpu"

    var decoderUnits: MLComputeUnits { self == .cpuDecoder ? .cpuOnly : .cpuAndNeuralEngine }
}

typealias ParakeetTranscriptionEngine = LocalModelEngine<ParakeetModelStore>

/// Manages locally stored CoreML NVIDIA Parakeet TDT models (`FluidAudio`) and caches the loaded
/// `AsrManager` across macOS and iOS so Parakeet runs completely offline on the Apple Neural Engine.
actor ParakeetModelStore: LocalModelStore {
    private struct LoadKey: Equatable {
        let variant: String
        let compute: ParakeetDictationCompute
    }

    private struct Loaded {
        let key: LoadKey
        let manager: AsrManager
        let decoderLayers: Int
    }

    let modelsRootURL: URL
    private let log: AppLog
    private let asrConfig: ASRConfig
    private let mirrorToSharedSpeech: Bool
    private var loaded: Loaded?
    /// The model being loaded right now (`loaded` is nil meanwhile).
    private var loading: LoadKey?
    /// Variants being downloaded or removed.
    private var busyVariants: Set<String> = []
    private var activeTranscriptionCount = 0

    /// `asrConfig`: the keyboard decodes one chunk at a time (`parallelChunkConcurrency: 1`), so a
    /// long dictation never holds several chunks' buffers inside its memory limit.
    init(
        modelsRootURL: URL,
        log: AppLog,
        asrConfig: ASRConfig = .default,
        mirrorToSharedSpeech: Bool = false
    ) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        self.asrConfig = asrConfig
        self.mirrorToSharedSpeech = mirrorToSharedSpeech
        // Keep FluidAudio internal debug logs (which may contain transcript tokens) quiet.
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        try? modelsRootURL.createBackupExcludedDirectory()
    }

    static func descriptor(for variant: String) -> TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: ParakeetModelCatalog.engineID, displayName: "Parakeet (Built-in)", supportsAutomaticLanguageDetection: true
        )
    }

    static let supportsWordSpeakers = true

    static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool {
        ParakeetModelCatalog.supportsLocale(locale, for: variant)
    }

    // MARK: Folders

    static func isFluidSpeechPro(_ variant: String) -> Bool {
        variant == ParakeetModelCatalog.fluidSpeechProID
    }

    static func modelVersion(for variant: String) throws -> AsrModelVersion {
        switch variant {
        case ParakeetModelCatalog.fluidSpeechProID: return .v3
        case "parakeet-tdt-v2": return .v2
        case "parakeet-ultra": return .ultra
        case "parakeet-redux": return .redux
        case "parakeet-tdt-v3": return .v3
        default:
            throw TranscriptionError.engineUnavailable(reason: "Unknown Parakeet model variant '\(variant)'.")
        }
    }

    static func directory(for variant: String, in modelsRootURL: URL) throws -> URL {
        let folderName = isFluidSpeechPro(variant)
            ? FluidSpeechPro.folderName
            : AsrModels.defaultCacheDirectory(for: try modelVersion(for: variant)).lastPathComponent
        return modelsRootURL.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Allowlisted on-disk folder names for every Parakeet preset in `ParakeetModelCatalog`.
    static var knownFolderNames: Set<String> {
        let placeholderRoot = URL(fileURLWithPath: "/", isDirectory: true)
        return Set(ParakeetModelCatalog.presets.compactMap { try? directory(for: $0.id, in: placeholderRoot).lastPathComponent })
    }

    /// Whether `variant`'s complete bundle is on disk. Nonisolated, so it answers at once even while this store is
    /// busy loading a model.
    nonisolated func isInstalledForDictation(variant: String) -> Bool {
        guard let version = try? Self.modelVersion(for: variant),
              let directory = try? Self.directory(for: variant, in: modelsRootURL) else { return false }
        return Self.isFluidSpeechPro(variant)
            ? FluidSpeechPro.isComplete(at: directory)
            : AsrModels.modelsExist(at: directory, version: version)
    }

    /// Every installed variant (nonisolated; see `isInstalledForDictation`).
    nonisolated func installedVariantsForDictation() -> Set<String> {
        Set(ParakeetModelCatalog.presets.map(\.id).filter { isInstalledForDictation(variant: $0) })
    }

    func installedVariants() -> Set<String> {
        installedVariantsForDictation()
    }

    // MARK: Completion marker

    /// Written in a variant's folder once every file is on disk (a finished download, or a
    /// complete folder found by `markInstalledVariantsComplete`). The keyboard, which can't tell a
    /// download in progress from a finished one, loads only a marked folder.
    static let completeMarkerName = ".afterword-complete"

    private nonisolated func markerURL(for variant: String) -> URL? {
        try? Self.directory(for: variant, in: modelsRootURL).appendingPathComponent(Self.completeMarkerName)
    }

    /// Whether `variant`'s folder carries the completion marker (nonisolated: the keyboard asks
    /// while nothing else runs on this store).
    nonisolated func isMarkedComplete(variant: String) -> Bool {
        markerURL(for: variant).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Marks every complete installed variant (models downloaded before the marker existed).
    func markInstalledVariantsComplete() {
        for variant in installedVariants() where !isMarkedComplete(variant: variant) {
            markComplete(variant: variant)
        }
    }

    private func markComplete(variant: String) {
        guard let marker = markerURL(for: variant) else { return }
        FileManager.default.createFile(atPath: marker.path, contents: Data())
    }

    private func clearComplete(variant: String) {
        guard let marker = markerURL(for: variant) else { return }
        try? FileManager.default.removeItem(at: marker)
    }

    // MARK: Download & remove

    /// Downloads (and compile-warms) a Parakeet CoreML model into `modelsRootURL` with monotonic progress updates.
    func downloadModel(
        variant: String,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        // Another caller (Settings, or a job's auto-download) is already fetching this variant: wait for it. The
        // download below then returns quickly because the files are already present.
        while busyVariants.contains(variant) {
            try await Task.sleep(for: .milliseconds(250))
        }
        let version = try Self.modelVersion(for: variant)
        let directory = try Self.directory(for: variant, in: modelsRootURL)
        busyVariants.insert(variant)
        defer { busyVariants.remove(variant) }

        try modelsRootURL.createBackupExcludedDirectory()
        let wasInstalled = isInstalledForDictation(variant: variant)
        if !wasInstalled { clearComplete(variant: variant) }
        log.info("Downloading Parakeet model '\(variant)' into \(directory.lastPathComponent)")
        if !Self.isFluidSpeechPro(variant) {
            let overall = ModelDownloadProgress(componentCount: version.hasFusedEncoder ? 3 : 4)
            _ = try await AsrModels.download(to: directory, force: false, version: version) {
                progressHandler(overall.update(componentFraction: $0.fractionCompleted))
            }
        } else if !wasInstalled {
            try await FluidSpeechPro.download(to: directory) { progressHandler(min(0.99, $0)) }
        }
        if isInstalledForDictation(variant: variant) {
            markComplete(variant: variant)
            #if os(iOS)
            if mirrorToSharedSpeech {
                await SharedSpeechModels.parakeetMirror.mirrorVariant(
                    folderName: directory.lastPathComponent,
                    from: modelsRootURL,
                    forceRefresh: true,
                    log: log
                )
            }
            #endif
        }
        progressHandler(1.0)
        log.info("Downloaded Parakeet model '\(variant)' at \(directory.lastPathComponent)")
        return directory
    }

    func removeModel(variant: String) async throws {
        guard !busyVariants.contains(variant),
              loading?.variant != variant,
              !(activeTranscriptionCount > 0 && loaded?.key.variant == variant) else {
            throw TranscriptionError.failed(reason: "Parakeet model '\(variant)' is currently in use.")
        }
        // Mark the variant busy before any suspension, so a load can't claim the directory while it is being
        // cleaned up and removed.
        busyVariants.insert(variant)
        defer { busyVariants.remove(variant) }
        if loaded?.key.variant == variant { await unloadManager() }
        // The keyboard stops treating the folder as loadable before any file goes.
        clearComplete(variant: variant)
        let directory = try Self.directory(for: variant, in: modelsRootURL)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
            log.info("Removed downloaded Parakeet model '\(variant)'")
        }
        #if os(iOS)
        if mirrorToSharedSpeech {
            await SharedSpeechModels.parakeetMirror.removeVariant(folderName: directory.lastPathComponent, log: log)
        }
        #endif
    }

    func unloadCachedManager() async {
        guard activeTranscriptionCount == 0, loading == nil else { return }
        await unloadManager()
    }

    private func unloadManager() async {
        // Detach before awaiting cleanup so a transcription starting meanwhile can't pick up a manager
        // that is being torn down.
        let manager = loaded?.manager
        loaded = nil
        await manager?.cleanup()
    }

    // MARK: Library transcription

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]? = nil,
        downloadProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Transcript {
        let result: ASRResult
        do {
            result = try await decode(variant, on: .neuralEngine, locale: locale, downloading: downloadProgress) {
                try await $0.transcribe(audioURL, decoderState: &$1, language: $2)
            }
            try Task.checkCancellation()
        } catch {
            throw TranscriptionError.wrapping(error)
        }

        var segments = TranscriptSegmentBuilder.buildSegments(
            from: SpeakerAlignment.assignSpeakers(to: Self.words(from: result.tokenTimings ?? []), turns: diarizedTurns ?? [])
        )
        // Preserve non-empty engine text even if token/word timings were absent or unusable.
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if segments.isEmpty, !text.isEmpty {
            let endMs = result.duration.isFinite ? max(0, Int((result.duration * 1_000).rounded())) : 0
            segments = [TranscriptSegment(index: 0, startMs: 0, endMs: endMs, text: text)]
        }

        let requestedLocale = locale?.identifier ?? ""
        let automaticLocale = variant == "parakeet-tdt-v2" ? "en_US" : "auto"
        return Transcript(
            recordingId: recordingId,
            engine: ParakeetModelCatalog.engineID,
            model: variant,
            localeIdentifier: requestedLocale.isEmpty ? automaticLocale : requestedLocale,
            completedAt: Date(),
            segments: segments
        )
    }

    /// Whole words with their times, from Parakeet's sub-word tokens.
    static func words(from tokens: [TokenTiming]) -> [TimedTextPiece] {
        buildWordTimings(from: tokens).compactMap { word in
            let text = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, word.startTime.isFinite, word.endTime.isFinite else { return nil }
            return TimedTextPiece(
                startMs: Int((word.startTime * 1_000).rounded()),
                endMs: Int((word.endTime * 1_000).rounded()),
                text: text
            )
        }
    }

    // MARK: Loading & decoding

    /// Runs `body` on `variant`'s manager with a fresh decoder state and the language hint. `downloading` nil: from
    /// installed files only.
    private func decode(
        _ variant: String,
        on compute: ParakeetDictationCompute,
        locale: Locale?,
        downloading progress: (@Sendable (Double) -> Void)? = nil,
        _ body: (AsrManager, inout TdtDecoderState, Language?) async throws -> ASRResult
    ) async throws -> ASRResult {
        guard Self.supportsLocale(locale, for: variant) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        let model = try await acquire(LoadKey(variant: variant, compute: compute), downloading: progress)
        defer { activeTranscriptionCount -= 1 }
        // Fluid Speech Pro's JointDecision emits (token_id, token_prob, duration) without top_k_ids, and detects all
        // 25 European languages by itself.
        let language = Self.isFluidSpeechPro(variant)
            ? nil
            : locale?.language.languageCode.flatMap { Language(rawValue: $0.identifier.lowercased()) }
        var state = try TdtDecoderState(decoderLayers: model.decoderLayers)
        return try await body(model.manager, &state, language)
    }

    /// The loaded model for `key`, counted in `activeTranscriptionCount` until the caller is done with it. Never
    /// tears down or overlaps with an active transcription of another variant.
    ///
    /// Without `downloading` (dictation), only an installed model is loaded, straight from its folder; a missing one
    /// throws `ParakeetDictationModelError.notInstalled`.
    private func acquire(_ key: LoadKey, downloading progress: (@Sendable (Double) -> Void)?) async throws -> Loaded {
        while true {
            try Task.checkCancellation()
            if let loaded, loaded.key == key, loading == nil {
                activeTranscriptionCount += 1
                return loaded
            }
            // Wait out a load, decodes with another model, and a download or removal of this variant.
            if loading == nil, activeTranscriptionCount == 0, !busyVariants.contains(key.variant) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Reserve loading before any suspension so another variant can't race in.
        loading = key
        defer { loading = nil }
        let isInstalled = isInstalledForDictation(variant: key.variant)
        guard isInstalled || progress != nil else { throw ParakeetDictationModelError.notInstalled(variant: key.variant) }
        let version = try Self.modelVersion(for: key.variant)
        let models: AsrModels
        do {
            if !isInstalled, let progress { _ = try await downloadModel(variant: key.variant, progressHandler: progress) }
            try Task.checkCancellation()
            // Release any previous model before loading a new one to bound peak memory on iPhone & Mac.
            await unloadManager()
            log.info("Loading Parakeet CoreML model '\(key.variant)' (\(key.compute.rawValue))")
            models = try await Self.loadModels(
                key, version: version, from: Self.directory(for: key.variant, in: modelsRootURL), canRepair: progress != nil
            )
            try Task.checkCancellation()
        } catch {
            let name = ParakeetModelCatalog.displayName(for: key.variant)
            let failure = TranscriptionError.wrapping(error, "Couldn't load \(name)")
            if failure == .cancelled { throw CancellationError() }
            log.error("Could not load Parakeet '\(key.variant)' (\(key.compute.rawValue)): \(failure)")
            throw failure
        }
        let model = Loaded(key: key, manager: AsrManager(config: asrConfig, models: models), decoderLayers: version.decoderLayers)
        loaded = model
        activeTranscriptionCount += 1
        return model
    }

    /// `canRepair`: `AsrModels.load` goes through `ModelHub.loadModels`, which re-downloads on a revision mismatch
    /// and, when CoreML fails to load a bundle, purges it and downloads it again. Dictation never deletes or
    /// downloads, so it loads strictly locally; a failure there is reported, and Settings → Transcription re-downloads.
    private static func loadModels(
        _ key: LoadKey,
        version: AsrModelVersion,
        from directory: URL,
        canRepair: Bool
    ) async throws -> AsrModels {
        if isFluidSpeechPro(key.variant) {
            return try FluidSpeechPro.load(from: directory, compute: key.compute)
        }
        if canRepair {
            return try await AsrModels.load(from: directory, version: version)
        }
        return try AsrModels.loadLocal(
            from: directory,
            version: version,
            configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: key.compute.decoderUnits),
            encoderComputeUnits: .cpuAndNeuralEngine
        )
    }
}

// MARK: - Dictation (read-only)

/// A dictation asked for a Parakeet model that isn't on disk. Dictation never downloads one.
enum ParakeetDictationModelError: Error, Equatable {
    case notInstalled(variant: String)
}

/// The read-only surface dictation uses on its own, dedicated `ParakeetModelStore`: it only loads a model that is
/// already installed, straight from its folder, and never downloads, purges, removes, or switches to another one
/// (Invariant 5). It decodes in-memory 16 kHz samples; nothing touches disk.
extension ParakeetModelStore {
    /// Model input rate.
    static let dictationSampleRate = ASRConstants.sampleRate
    /// The shortest clip FluidAudio accepts (0.3 s); shorter input throws `invalidAudioData`.
    static let dictationMinimumSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)

    /// Loads an installed `variant` and runs one silent warm-up decode so the first dictation
    /// doesn't pay CoreML's first-prediction cost. Throws `ParakeetDictationModelError.notInstalled`
    /// when it isn't installed; never downloads.
    func loadInstalledForDictation(variant: String, compute: ParakeetDictationCompute) async throws {
        let key = LoadKey(variant: variant, compute: compute)
        let wasLoaded = loading == nil && loaded?.key == key
        let model = try await acquire(key, downloading: nil)
        defer { activeTranscriptionCount -= 1 }
        guard !wasLoaded else { return }
        let silence = [Float](repeating: 0, count: Self.dictationSampleRate)
        var decoderState = try TdtDecoderState(decoderLayers: model.decoderLayers)
        _ = try? await model.manager.transcribe(silence, decoderState: &decoderState, language: nil)
    }

    /// Decodes one in-memory 16 kHz mono clip with an installed `variant` and returns its text.
    /// Clips shorter than `dictationMinimumSamples` are the caller's to pad.
    func transcribeDictationSamples(
        _ samples: [Float],
        locale: Locale?,
        variant: String,
        compute: ParakeetDictationCompute
    ) async throws -> String {
        try await transcribeDictationSamplesWithTimings(samples, locale: locale, variant: variant, compute: compute).text
    }

    /// Decodes one in-memory 16 kHz mono clip and returns both the trimmed text and raw token
    /// timings (used by optional CTC `VocabularyBoostingSession` rescoring).
    func transcribeDictationSamplesWithTimings(
        _ samples: [Float],
        locale: Locale?,
        variant: String,
        compute: ParakeetDictationCompute
    ) async throws -> (text: String, tokenTimings: [TokenTiming]) {
        let result = try await decode(variant, on: compute, locale: locale) {
            try await $0.transcribe(samples, decoderState: &$1, language: $2)
        }
        return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), result.tokenTimings ?? [])
    }

    /// Frees the loaded model once in-flight dictation decodes and loads finish (waits up to
    /// `timeout`). Returns true only when nothing is loaded afterwards; false when in-flight work
    /// outlasted the timeout (or the caller was cancelled), with the model left as it was.
    @discardableResult
    func unloadDictationModel(timeout: Duration = .seconds(10)) async -> Bool {
        await unload(where: { _ in true }, timeout: timeout)
    }

    /// Settings is about to delete `variant`'s files: frees it if this store has it loaded (or is
    /// loading it), waiting up to `timeout` for in-flight work on it. A different loaded variant
    /// is left alone. Returns false when that work outlasted the timeout (nothing released).
    /// The caller must already keep new loads of `variant` away (dictation's removal fence).
    func releaseDictationModel(variant: String, timeout: Duration = .seconds(10)) async -> Bool {
        await unload(where: { $0 == variant }, timeout: timeout)
    }

    private func unload(where matches: (String) -> Bool, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            let isLoading = loading.map { matches($0.variant) } ?? false
            guard isLoading || loaded.map({ matches($0.key.variant) }) ?? false else { return true }
            if !isLoading, activeTranscriptionCount == 0 {
                await unloadManager()
                return true
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                log.warning("Dictation model unload timed out waiting for in-flight work")
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Fluid Speech Pro (CC BY 4.0)

/// Fluid Speech Pro's files, which FluidAudio doesn't download or check itself.
private enum FluidSpeechPro {
    static let folderName = "fluid-speech-pro-coreml"
    private static let repoID = "FluidVoice-Labs/fluid-speech-pro-coreml"
    private static let components = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc"]
    /// Every compiled component must contain all four files, non-empty: CoreML can segfault in MIL compilation if a
    /// weights blob is missing.
    private static let componentFiles = ["coremldata.bin", "model.mil", "metadata.json", "weights/weight.bin"]
    private static let vocabularyName = "parakeet_vocab.json"
    private static let manifestName = ".afterword-manifest.json"

    private static var requiredFiles: [String] {
        components.flatMap { component in componentFiles.map { "\(component)/\($0)" } } + [vocabularyName]
    }

    private struct Manifest: Codable {
        let files: [String: Int64]
    }

    /// Whether every required file is there and, when a manifest was written, has the size it had when downloaded.
    static func isComplete(at directory: URL) -> Bool {
        func size(_ path: String) -> Int64 {
            let values = try? directory.appendingPathComponent(path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return values?.isRegularFile == true ? Int64(values?.fileSize ?? 0) : 0
        }
        guard requiredFiles.allSatisfy({ size($0) > 0 }) else { return false }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(manifestName)) else { return true }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data), !manifest.files.isEmpty else { return false }
        return manifest.files.allSatisfy { $0.value > 0 && size($0.key) == $0.value }
    }

    static func download(to directory: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let staging = directory.deletingLastPathComponent()
            .appendingPathComponent("\(folderName).staging-\(UUID().uuidString)", isDirectory: true)
        try staging.createBackupExcludedDirectory()
        defer { try? fm.removeItem(at: staging) }

        let sizes = try await HuggingFaceSnapshot.download(repoID, into: staging, required: requiredFiles, where: { path in
            [vocabularyName, "config.json", "LICENSE", "NOTICE"].contains(path)
                || components.contains { path.hasPrefix("\($0)/") }
        }, progress: progress)
        try JSONEncoder().encode(Manifest(files: sizes)).write(to: staging.appendingPathComponent(manifestName), options: .atomic)
        guard isComplete(at: staging) else {
            throw TranscriptionError.failed(reason: "Downloaded Fluid Speech Pro bundle was incomplete.")
        }
        _ = try vocabulary(in: staging)

        if fm.fileExists(atPath: directory.path) {
            _ = try fm.replaceItemAt(directory, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: directory)
        }
    }

    static func load(from directory: URL, compute: ParakeetDictationCompute) throws -> AsrModels {
        guard isComplete(at: directory) else {
            throw TranscriptionError.failed(reason: "Fluid Speech Pro model files are incomplete. Re-download the model in Settings.")
        }
        func component(_ name: String, on units: MLComputeUnits) throws -> MLModel {
            try MLModel(
                contentsOf: directory.appendingPathComponent(name),
                configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: units)
            )
        }
        return AsrModels(
            encoder: try component("Encoder.mlmodelc", on: .cpuAndNeuralEngine),
            preprocessor: try component("Preprocessor.mlmodelc", on: .cpuOnly),
            decoder: try component("Decoder.mlmodelc", on: compute.decoderUnits),
            joint: try component("JointDecision.mlmodelc", on: compute.decoderUnits),
            configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: compute.decoderUnits),
            vocabulary: try vocabulary(in: directory),
            version: .v3
        )
    }

    private static func vocabulary(in directory: URL) throws -> [Int: String] {
        let data = try Data(contentsOf: directory.appendingPathComponent(vocabularyName))
        let tokens = try JSONDecoder().decode([String: String].self, from: data)
        let vocabulary = tokens.reduce(into: [Int: String]()) { vocabulary, entry in
            if let id = Int(entry.key) { vocabulary[id] = entry.value }
        }
        guard (0..<AsrModelVersion.v3.blankId).allSatisfy({ vocabulary[$0] != nil }) else {
            throw TranscriptionError.failed(reason: "Fluid Speech Pro vocabulary is incomplete.")
        }
        return vocabulary
    }
}
#endif
