#if !os(watchOS)
import AfterwordCore
import Foundation
@preconcurrency import WhisperKit

/// Thread-safe cancellation flag shared across detached WhisperKit decoding callbacks.
private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Manages locally stored CoreML WhisperKit models and caches the loaded `WhisperKit` pipeline
/// across macOS and iOS so transcription runs completely in-process with zero external app dependencies.
actor WhisperKitModelStore {
    let modelsRootURL: URL
    private let log: AppLog
    private var loadedVariant: String?
    private var loadedPipeline: WhisperKit?
    private var busyVariants: Set<String> = []
    /// Variant whose CoreML weights are being loaded right now (`loadedVariant` is still nil meanwhile).
    private var loadingVariant: String?
    /// Number of in-flight `transcribe` calls. Guards `removeModel`/`unloadCachedPipeline` against actor
    /// reentrancy releasing or deleting the pipeline while a suspended transcription still uses it.
    private var activeTranscriptionCount: Int = 0

    var isTranscribing: Bool { activeTranscriptionCount > 0 }

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)
    }

    /// iPhone decodes VAD chunks serially so only one decoder KV cache is resident at a time
    /// (bounds peak memory under jetsam limits); Mac keeps WhisperKit's default parallelism.
    private static var concurrentWorkerCount: Int? {
        #if os(iOS)
        return 1
        #else
        return nil
        #endif
    }

    /// Maps an Afterword preset variant ID to WhisperKit's `ModelVariant` for tokenizer resolution.
    static func whisperModelVariant(for variant: String) -> ModelVariant {
        let lower = variant.lowercased()
        if lower.contains("large-v3") { return .largev3 }
        if lower.contains("large-v2") { return .largev2 }
        if lower.contains("large") { return .large }
        if lower.contains("medium.en") { return .mediumEn }
        if lower.contains("medium") { return .medium }
        if lower.contains("small.en") { return .smallEn }
        if lower.contains("small") { return .small }
        if lower.contains("base.en") { return .baseEn }
        if lower.contains("base") { return .base }
        if lower.contains("tiny.en") { return .tinyEn }
        if lower.contains("tiny") { return .tiny }
        return .largev3
    }

    private static func tokenizerRepoRelativePath(for variant: String) -> String {
        switch whisperModelVariant(for: variant) {
        case .tiny: return "models/openai/whisper-tiny"
        case .tinyEn: return "models/openai/whisper-tiny.en"
        case .base: return "models/openai/whisper-base"
        case .baseEn: return "models/openai/whisper-base.en"
        case .small: return "models/openai/whisper-small"
        case .smallEn: return "models/openai/whisper-small.en"
        case .medium: return "models/openai/whisper-medium"
        case .mediumEn: return "models/openai/whisper-medium.en"
        case .large: return "models/openai/whisper-large"
        case .largev2: return "models/openai/whisper-large-v2"
        case .largev3: return "models/openai/whisper-large-v3"
        }
    }

    private func hasLocalTokenizer(for variant: String, modelFolder: URL) -> Bool {
        let fm = FileManager.default
        let inModelFolder = modelFolder.appendingPathComponent("tokenizer.json")
        if fm.fileExists(atPath: inModelFolder.path) { return true }
        let inHubCache = modelsRootURL
            .appendingPathComponent(Self.tokenizerRepoRelativePath(for: variant), isDirectory: true)
            .appendingPathComponent("tokenizer.json")
        if fm.fileExists(atPath: inHubCache.path) { return true }
        let atRoot = modelsRootURL.appendingPathComponent("tokenizer.json")
        return fm.fileExists(atPath: atRoot.path)
    }

    /// Scans `modelsRootURL` for fully installed (CoreML weights + local tokenizer) WhisperKit models.
    func installedVariants() -> Set<String> {
        var found: Set<String> = []
        for preset in WhisperModelCatalog.presets {
            if let folder = modelFolderURL(for: preset.id),
               hasLocalTokenizer(for: preset.id, modelFolder: folder) {
                found.insert(preset.id)
            }
        }
        return found
    }

    /// Files a single-model ("root layout") Core ML Whisper repo needs: the three compiled models, config and
    /// tokenizer JSON, BPE merges, and the license. Anything else a revision carries is not downloaded.
    /// (`fnmatch` without `FNM_PATHNAME`, so `*` also matches inside the `.mlmodelc` folders.)
    static let rootLayoutDownloadGlobs = [
        "AudioEncoder.mlmodelc/*", "MelSpectrogram.mlmodelc/*", "TextDecoder.mlmodelc/*",
        "*.json", "merges.txt", "LICENSE*",
    ]

    /// Records which pinned revision a root-layout folder was downloaded at.
    private static let revisionMarkerName = ".afterword-revision"

    /// Revisions installed before `revisionMarkerName` existed (dd4eeec shipped only this pin).
    private static let revisionsBeforeMarker = [
        WhisperModelCatalog.theWhisperTurboID: "5823379d8e53f2f33dfb9bf60fa4dc958ec132ae",
    ]

    private static func installedRevision(of folder: URL, variant: String) -> String? {
        if let data = try? Data(contentsOf: folder.appendingPathComponent(revisionMarkerName)),
           let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return revisionsBeforeMarker[variant]
    }

    private func isCompleteModelFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        let contents = Set((try? fm.contentsOfDirectory(atPath: url.path)) ?? [])
        let requiredArtifacts = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc", "config.json"]
        // An interrupted download can leave an `.mlmodelc` folder without its compiled weights.
        return requiredArtifacts.allSatisfy { artifact in
            guard contents.contains(artifact) else { return false }
            guard artifact.hasSuffix(".mlmodelc") else { return true }
            return fm.fileExists(atPath: url.appendingPathComponent(artifact).appendingPathComponent("coremldata.bin").path)
        }
    }

    /// The complete local folder for `variant`. With `requireCurrentRevision` (the default), a pinned preset's
    /// folder counts only if it was downloaded at the current pin; `removeModel` passes `false` so an outdated
    /// download can still be deleted.
    func modelFolderURL(for variant: String, requireCurrentRevision: Bool = true) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelsRootURL.path) else { return nil }

        if let preset = WhisperModelCatalog.preset(for: variant), preset.isRootLayout {
            let hubRepo = HubApiWrapper(downloadBase: modelsRootURL)
                .localRepoLocation(HubApiWrapper.Repo(id: preset.repository, type: .models))
            let directVariant = modelsRootURL.appendingPathComponent(variant, isDirectory: true)
            for candidate in [hubRepo, directVariant] where isCompleteModelFolder(candidate) {
                // A pinned preset whose pin moved since this folder was downloaded counts as not installed, so
                // the next download fetches the new revision's files over it.
                if requireCurrentRevision, let pinned = preset.revision,
                   Self.installedRevision(of: candidate, variant: variant) != pinned {
                    continue
                }
                return candidate
            }
            return nil
        }

        guard let enumerator = fm.enumerator(
            at: modelsRootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let targetSuffix = "openai_whisper-\(variant)"
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if (name == targetSuffix || name == variant), isCompleteModelFolder(url) {
                return url
            }
        }
        return nil
    }

    /// Downloads a WhisperKit CoreML model AND warms its Hugging Face tokenizer locally into `modelsRootURL`
    /// so the model is guaranteed 100% offline-ready before being reported as installed.
    func downloadModel(
        variant: String,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        // Another caller (Settings, or a job's auto-download) is already fetching this variant: wait for it,
        // then continue below, which returns quickly once the files are on disk.
        while busyVariants.contains(variant) {
            try await Task.sleep(for: .milliseconds(250))
        }
        busyVariants.insert(variant)
        defer { busyVariants.remove(variant) }

        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)

        log.info("Downloading WhisperKit model '\(variant)' into \(modelsRootURL.lastPathComponent)")
        let folder: URL
        if let existing = modelFolderURL(for: variant) {
            folder = existing
            progressHandler(0.95)
        } else if let preset = WhisperModelCatalog.preset(for: variant), preset.isRootLayout {
            let hubApi = HubApiWrapper(downloadBase: modelsRootURL, useBackgroundSession: false)
            let repo = HubApiWrapper.Repo(id: preset.repository, type: .models)
            let downloaded = try await hubApi.snapshot(
                from: repo,
                revision: preset.revision ?? "main",
                matching: Self.rootLayoutDownloadGlobs
            ) { progress in
                let scaled = min(max(progress.fractionCompleted, 0), 1) * 0.95
                progressHandler(scaled)
            }
            guard isCompleteModelFolder(downloaded) else {
                throw TranscriptionError.failed(reason: "Downloaded Whisper model '\(variant)' is missing required CoreML artifacts.")
            }
            if let pinned = preset.revision {
                try Data(pinned.utf8).write(to: downloaded.appendingPathComponent(Self.revisionMarkerName), options: .atomic)
            }
            folder = downloaded
        } else {
            let repo = WhisperModelCatalog.preset(for: variant)?.repository ?? WhisperModelCatalog.modelRepository
            folder = try await WhisperKit.download(
                variant: variant,
                downloadBase: modelsRootURL,
                useBackgroundSession: false,
                from: repo,
                progressCallback: { progress in
                    // Reserve 95%-100% for local tokenizer warm-download so UI never shows 100% prematurely.
                    let scaled = min(max(progress.fractionCompleted, 0), 1) * 0.95
                    progressHandler(scaled)
                }
            )
        }

        // Warm & validate the tokenizer locally so first offline transcription never needs network access.
        if !hasLocalTokenizer(for: variant, modelFolder: folder) {
            log.info("Downloading WhisperKit tokenizer for '\(variant)'")
            _ = try await ModelUtilities.loadTokenizer(
                for: Self.whisperModelVariant(for: variant),
                tokenizerFolder: modelsRootURL,
                additionalSearchPaths: [folder],
                useBackgroundSession: false
            )
        }
        guard hasLocalTokenizer(for: variant, modelFolder: folder) else {
            throw TranscriptionError.failed(reason: "Whisper tokenizer could not be cached locally for '\(variant)'.")
        }

        progressHandler(1.0)
        log.info("Downloaded WhisperKit model + tokenizer for '\(variant)' at \(folder.lastPathComponent)")
        return folder
    }

    func removeModel(variant: String) throws {
        guard !busyVariants.contains(variant),
              loadingVariant != variant,
              !(activeTranscriptionCount > 0 && loadedVariant == variant) else {
            throw TranscriptionError.failed(reason: "Whisper model '\(variant)' is currently in use.")
        }
        if loadedVariant == variant {
            loadedPipeline = nil
            loadedVariant = nil
        }
        guard let folder = modelFolderURL(for: variant, requireCurrentRevision: false) else { return }
        try FileManager.default.removeItem(at: folder)
        log.info("Removed downloaded WhisperKit model '\(variant)'")
    }

    func unloadCachedPipeline() {
        guard activeTranscriptionCount == 0 else { return }
        loadedPipeline = nil
        loadedVariant = nil
    }

    /// Loads (and caches) a `WhisperKit` pipeline for `variant`, downloading it first if not yet on disk,
    /// and runs transcription strictly inside the actor so the non-`Sendable` pipeline never crosses isolation boundaries.
    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Transcript {
        guard WhisperModelCatalog.supportsLocale(locale, for: variant) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        activeTranscriptionCount += 1
        defer { activeTranscriptionCount = max(0, activeTranscriptionCount - 1) }

        let pipe: WhisperKit
        do {
            pipe = try await loadPipeline(for: variant, progressHandler: progressHandler)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch let txError as TranscriptionError {
            throw txError
        } catch {
            if Task.isCancelled {
                throw TranscriptionError.cancelled
            }
            throw TranscriptionError.failed(reason: "Could not load Whisper model '\(variant)': \(error.localizedDescription)")
        }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        let languageCode = WhisperModelCatalog.whisperLanguageCode(for: locale)
        let decodeOptions = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: languageCode,
            usePrefillPrompt: true,
            detectLanguage: languageCode == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: false,
            concurrentWorkerCount: Self.concurrentWorkerCount,
            chunkingStrategy: .vad
        )

        // Stream audio in bounded-memory chunks so multi-hour recordings work smoothly on both Mac and iPhone.
        let audioOptions = AudioInputOptions(audioLoadingMode: .incremental)

        // WhisperKit invokes its decoding callback inside a detached task, so bridge Swift Task cancellation
        // explicitly through a shared thread-safe flag.
        let cancelFlag = CancellationFlag()
        let results: [TranscriptionResult]
        do {
            results = try await withTaskCancellationHandler {
                try await pipe.transcribe(
                    audioPath: audioURL.path,
                    audioInputOptions: audioOptions,
                    decodeOptions: decodeOptions,
                    callback: { _ in
                        return !cancelFlag.isCancelled
                    }
                )
            } onCancel: {
                cancelFlag.cancel()
            }
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            if cancelFlag.isCancelled || Task.isCancelled {
                throw TranscriptionError.cancelled
            }
            throw TranscriptionError.failed(reason: error.localizedDescription)
        }

        if cancelFlag.isCancelled || Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        var pieces: [TimedTextPiece] = []
        for result in results {
            for segment in result.segments {
                let cleaned = WhisperModelCatalog.cleanSegmentText(segment.text)
                guard !cleaned.isEmpty else { continue }
                let rawStart = Double(segment.start)
                let rawEnd = Double(segment.end)
                let startMs = rawStart.isFinite ? max(0, Int((rawStart * 1_000.0).rounded())) : 0
                let endMs = rawEnd.isFinite ? max(startMs, Int((rawEnd * 1_000.0).rounded())) : startMs
                pieces.append(TimedTextPiece(startMs: startMs, endMs: endMs, text: cleaned))
            }
        }

        let segments = TranscriptSegmentBuilder.buildSegments(from: pieces)
        let requestedLocaleID = locale?.identifier.isEmpty == false ? locale?.identifier : nil
        let detectedLanguage = results.first?.language.isEmpty == false ? results.first?.language : nil
        let detectedLocale = requestedLocaleID
            ?? detectedLanguage
            ?? (WhisperModelCatalog.preset(for: variant)?.isMultilingual == false ? "en_US" : "auto")

        return Transcript(
            recordingId: recordingId,
            engine: WhisperModelCatalog.engineID,
            model: variant,
            localeIdentifier: detectedLocale,
            completedAt: Date(),
            segments: segments
        )
    }

    private func loadPipeline(
        for variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> WhisperKit {
        if let loadedPipeline, loadedVariant == variant {
            return loadedPipeline
        }

        let folderURL: URL
        if let existing = modelFolderURL(for: variant),
           hasLocalTokenizer(for: variant, modelFolder: existing) {
            folderURL = existing
        } else {
            folderURL = try await downloadModel(variant: variant) { fraction in
                progressHandler?(fraction)
            }
        }

        try Task.checkCancellation()

        // Release previous variant before loading a new one to keep peak memory bounded on iPhone & Mac.
        loadedPipeline = nil
        loadedVariant = nil
        loadingVariant = variant
        defer { loadingVariant = nil }

        log.info("Loading WhisperKit CoreML model '\(variant)'")
        let tokenizerFolderURL: URL = FileManager.default.fileExists(
            atPath: folderURL.appendingPathComponent("tokenizer.json").path
        ) ? folderURL : modelsRootURL
        let config = WhisperKitConfig(
            downloadBase: modelsRootURL,
            modelFolder: folderURL.path,
            tokenizerFolder: tokenizerFolderURL,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        )
        let pipe = try await WhisperKit(config)
        try Task.checkCancellation()

        loadedPipeline = pipe
        loadedVariant = variant
        return pipe
    }
}

/// Built-in on-device Whisper engine backed by Apple Silicon CoreML (`WhisperKit`).
/// Runs completely in-process on both macOS and iOS — zero external app dependency.
struct WhisperKitTranscriptionEngine: TranscriptionEngine, Sendable {
    let modelVariant: String
    private let modelStore: WhisperKitModelStore
    private let downloadProgressHandler: (@Sendable (String, Double) -> Void)?

    init(
        modelVariant: String,
        modelStore: WhisperKitModelStore,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) {
        self.modelVariant = modelVariant
        self.modelStore = modelStore
        self.downloadProgressHandler = downloadProgressHandler
    }

    var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: WhisperModelCatalog.engineID,
            displayName: "Whisper (Built-in)",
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
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw TranscriptionError.unreadableAudio(reason: "Audio file does not exist at \(audioURL.path).")
        }

        let variant = modelVariant
        let progressCallback = downloadProgressHandler
        return try await modelStore.transcribe(
            recordingId: recordingId,
            audioURL: audioURL,
            locale: locale,
            variant: variant
        ) { fraction in
            progressCallback?(variant, fraction)
        }
    }
}
#endif

#if os(macOS) && DEBUG
/// Debug-only harness for `--verify-asr-bench`: one WhisperKit model folder (for example a
/// whisperkittools conversion of a fine-tuned Whisper) over in-memory 16 kHz samples, English,
/// greedy, no timestamps, optionally primed with a dictionary prompt.
final class WhisperKitBenchRunner: @unchecked Sendable {
    private let pipe: WhisperKit
    private let options: DecodingOptions
    let promptTokenCount: Int

    init(modelFolder: URL, prompt: String?) async throws {
        let config = WhisperKitConfig(
            modelFolder: modelFolder.path,
            tokenizerFolder: modelFolder,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        )
        let pipe = try await WhisperKit(config)
        var promptTokens: [Int]?
        if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty,
           let tokenizer = pipe.tokenizer {
            promptTokens = tokenizer.encode(text: " " + prompt)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        self.pipe = pipe
        self.promptTokenCount = promptTokens?.count ?? 0
        self.options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: "en",
            temperature: 0,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            wordTimestamps: false,
            promptTokens: promptTokens,
            chunkingStrategy: .vad
        )
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        return results.map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
