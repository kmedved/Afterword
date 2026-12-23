#if !os(watchOS)
import AfterwordCore
import Foundation
import os
@preconcurrency import WhisperKit

typealias WhisperKitTranscriptionEngine = LocalModelEngine<WhisperKitModelStore>

/// Manages locally stored CoreML WhisperKit models and caches the loaded `WhisperKit` pipeline
/// across macOS and iOS so transcription runs completely in-process with zero external app dependencies.
actor WhisperKitModelStore: LocalModelStore {
    private let modelsRootURL: URL
    private let log: AppLog
    private var loadedVariant: String?
    private var loadedPipeline: WhisperKit?
    private var busyVariants: Set<String> = []
    /// Variant whose CoreML weights are being loaded right now (`loadedVariant` is still nil meanwhile).
    private var loadingVariant: String?
    /// Number of in-flight `transcribe` calls. Guards `removeModel`/`unloadCachedPipeline` against actor
    /// reentrancy releasing or deleting the pipeline while a suspended transcription still uses it.
    private var activeTranscriptionCount = 0

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? modelsRootURL.createBackupExcludedDirectory()
    }

    static func descriptor(for variant: String) -> TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: WhisperModelCatalog.engineID, displayName: "Whisper (Built-in)", supportsAutomaticLanguageDetection: true
        )
    }

    static let supportsWordSpeakers = false

    static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool {
        WhisperModelCatalog.supportsLocale(locale, for: variant)
    }

    // MARK: Installed models

    /// WhisperKit's name for an Afterword variant, which picks its tokenizer: the longest one it contains
    /// ("base.en" before "base").
    private static func whisperModelVariant(for variant: String) -> ModelVariant {
        ModelVariant.allCases
            .sorted { $0.description.count > $1.description.count }
            .first { variant.lowercased().contains($0.description) } ?? .largev3
    }

    private func hasLocalTokenizer(for variant: String, modelFolder: URL) -> Bool {
        let hubCache = modelsRootURL.appendingPathComponent(
            "models/openai/whisper-\(Self.whisperModelVariant(for: variant))", isDirectory: true
        )
        return [modelFolder, hubCache, modelsRootURL].contains {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("tokenizer.json").path)
        }
    }

    /// Scans `modelsRootURL` for fully installed (CoreML weights + local tokenizer) WhisperKit models.
    func installedVariants() -> Set<String> {
        Set(WhisperModelCatalog.presets.map(\.id).filter { variant in
            modelFolderURL(for: variant).map { hasLocalTokenizer(for: variant, modelFolder: $0) } ?? false
        })
    }

    /// Files a single-model ("root layout") Core ML Whisper repo needs: the three compiled models, config and
    /// tokenizer JSON, BPE merges, and the license. Anything else a revision carries is not downloaded.
    /// (`fnmatch` without `FNM_PATHNAME`, so `*` also matches inside the `.mlmodelc` folders.)
    private static let rootLayoutDownloadGlobs = [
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
        let marker = try? String(contentsOf: folder.appendingPathComponent(revisionMarkerName), encoding: .utf8)
        let revision = marker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return revision.isEmpty ? revisionsBeforeMarker[variant] : revision
    }

    /// An interrupted download can leave an `.mlmodelc` folder without its compiled model or its weights.
    private static func isComplete(_ folder: URL) -> Bool {
        [
            "config.json", "MelSpectrogram.mlmodelc/coremldata.bin",
            "AudioEncoder.mlmodelc/coremldata.bin", "AudioEncoder.mlmodelc/weights/weight.bin",
            "TextDecoder.mlmodelc/coremldata.bin", "TextDecoder.mlmodelc/weights/weight.bin",
        ].allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    /// The complete local folder for `variant`. With `requireCurrentRevision` (the default), a pinned preset's
    /// folder counts only if it was downloaded at the current pin (the next download then fetches the new revision
    /// over it); `removeModel` passes `false` so an outdated download can still be deleted.
    func modelFolderURL(for variant: String, requireCurrentRevision: Bool = true) -> URL? {
        let preset = WhisperModelCatalog.preset(for: variant)
        let repo = HubApiWrapper(downloadBase: modelsRootURL).localRepoLocation(
            HubApiWrapper.Repo(id: preset?.repository ?? WhisperModelCatalog.modelRepository, type: .models)
        )
        let downloaded = preset?.isRootLayout == true
            ? repo
            : repo.appendingPathComponent("openai_whisper-\(variant)", isDirectory: true)
        // A folder someone put there by hand works too.
        return [downloaded, modelsRootURL.appendingPathComponent(variant, isDirectory: true)].first { folder in
            guard Self.isComplete(folder) else { return false }
            guard requireCurrentRevision, let pinned = preset?.revision else { return true }
            return Self.installedRevision(of: folder, variant: variant) == pinned
        }
    }

    // MARK: Download & remove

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
        try modelsRootURL.createBackupExcludedDirectory()

        log.info("Downloading WhisperKit model '\(variant)' into \(modelsRootURL.lastPathComponent)")
        // Reserve 95%-100% for the tokenizer so UI never shows 100% prematurely.
        let modelProgress: @Sendable (Progress) -> Void = { progressHandler(min(max($0.fractionCompleted, 0), 1) * 0.95) }
        let folder: URL
        if let existing = modelFolderURL(for: variant) {
            folder = existing
            progressHandler(0.95)
        } else if let preset = WhisperModelCatalog.preset(for: variant), preset.isRootLayout {
            folder = try await HubApiWrapper(downloadBase: modelsRootURL, useBackgroundSession: false).snapshot(
                from: HubApiWrapper.Repo(id: preset.repository, type: .models),
                revision: preset.revision ?? "main",
                matching: Self.rootLayoutDownloadGlobs,
                progressHandler: modelProgress
            )
            if let pinned = preset.revision, Self.isComplete(folder) {
                try Data(pinned.utf8).write(to: folder.appendingPathComponent(Self.revisionMarkerName), options: .atomic)
            }
        } else {
            folder = try await WhisperKit.download(
                variant: variant,
                downloadBase: modelsRootURL,
                useBackgroundSession: false,
                from: WhisperModelCatalog.preset(for: variant)?.repository ?? WhisperModelCatalog.modelRepository,
                progressCallback: modelProgress
            )
        }
        guard Self.isComplete(folder) else {
            throw TranscriptionError.failed(reason: "Downloaded Whisper model '\(variant)' is missing required CoreML artifacts.")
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
        if loadedVariant == variant { unloadPipeline() }
        guard let folder = modelFolderURL(for: variant, requireCurrentRevision: false) else { return }
        try FileManager.default.removeItem(at: folder)
        log.info("Removed downloaded WhisperKit model '\(variant)'")
    }

    func unloadCachedPipeline() {
        guard activeTranscriptionCount == 0 else { return }
        unloadPipeline()
    }

    private func unloadPipeline() {
        loadedPipeline = nil
        loadedVariant = nil
    }

    // MARK: Transcription

    /// Loads (and caches) a `WhisperKit` pipeline for `variant`, downloading it first if not yet on disk,
    /// and runs transcription strictly inside the actor so the non-`Sendable` pipeline never crosses isolation boundaries.
    /// `diarizedTurns` is unused: Whisper's times are per phrase, so speakers go on the finished segments.
    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]?,
        downloadProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Transcript {
        guard Self.supportsLocale(locale, for: variant) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        activeTranscriptionCount += 1
        defer { activeTranscriptionCount -= 1 }

        let pipe: WhisperKit
        do {
            pipe = try await loadPipeline(for: variant, downloadProgress: downloadProgress)
        } catch {
            throw TranscriptionError.wrapping(error, "Could not load Whisper model '\(variant)'")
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

        // WhisperKit invokes its decoding callback inside a detached task, so bridge Swift Task cancellation
        // explicitly through a shared flag.
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        let results: [TranscriptionResult]
        do {
            results = try await withTaskCancellationHandler {
                try await pipe.transcribe(
                    audioPath: audioURL.path,
                    // Bounded-memory chunks, so multi-hour recordings work on both Mac and iPhone. Each is one
                    // model window, and one that fails throws (`.fullFile` would leave it out of the results).
                    audioInputOptions: AudioInputOptions(audioLoadingMode: .incremental),
                    decodeOptions: decodeOptions,
                    callback: { _ in !isCancelled.withLock { $0 } }
                )
            } onCancel: {
                isCancelled.withLock { $0 = true }
            }
            try Task.checkCancellation()
        } catch {
            throw TranscriptionError.wrapping(error)
        }

        let pieces = results.flatMap(\.segments).compactMap { segment -> TimedTextPiece? in
            func ms(_ seconds: Float) -> Int { seconds.isFinite ? Int((Double(seconds) * 1_000).rounded()) : 0 }
            let text = WhisperModelCatalog.cleanSegmentText(segment.text)
            return text.isEmpty ? nil : TimedTextPiece(startMs: ms(segment.start), endMs: ms(segment.end), text: text)
        }
        let isEnglishOnly = WhisperModelCatalog.preset(for: variant)?.isMultilingual == false
        return Transcript(
            recordingId: recordingId,
            engine: WhisperModelCatalog.engineID,
            model: variant,
            localeIdentifier: [locale?.identifier, results.first?.language].compactMap { $0 }.first { !$0.isEmpty }
                ?? (isEnglishOnly ? "en_US" : "auto"),
            completedAt: Date(),
            segments: TranscriptSegmentBuilder.buildSegments(from: pieces)
        )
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

    private func loadPipeline(
        for variant: String,
        downloadProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> WhisperKit {
        if let loadedPipeline, loadedVariant == variant {
            return loadedPipeline
        }
        let folder: URL
        if let existing = modelFolderURL(for: variant), hasLocalTokenizer(for: variant, modelFolder: existing) {
            folder = existing
        } else {
            folder = try await downloadModel(variant: variant, progressHandler: downloadProgress)
        }
        try Task.checkCancellation()

        // Release previous variant before loading a new one to keep peak memory bounded on iPhone & Mac.
        unloadPipeline()
        loadingVariant = variant
        defer { loadingVariant = nil }

        log.info("Loading WhisperKit CoreML model '\(variant)'")
        let hasOwnTokenizer = FileManager.default.fileExists(atPath: folder.appendingPathComponent("tokenizer.json").path)
        let pipe = try await WhisperKit(WhisperKitConfig(
            downloadBase: modelsRootURL,
            modelFolder: folder.path,
            tokenizerFolder: hasOwnTokenizer ? folder : modelsRootURL,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        ))
        try Task.checkCancellation()

        loadedPipeline = pipe
        loadedVariant = variant
        return pipe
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
