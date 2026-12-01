#if !os(watchOS)
import AfterwordCore
import Foundation
@preconcurrency import WhisperKit

/// Manages locally stored CoreML WhisperKit models and caches the loaded `WhisperKit` pipeline
/// across macOS and iOS so transcription runs completely in-process with zero external app dependencies.
actor WhisperKitModelStore {
    let modelsRootURL: URL
    private let log: AppLog
    private var loadedVariant: String?
    private var loadedPipeline: WhisperKit?

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
    }

    /// Scans `modelsRootURL` for already-downloaded WhisperKit model folders and returns matching variant IDs.
    func installedVariants() -> Set<String> {
        var found: Set<String> = []
        for preset in WhisperModelCatalog.presets {
            if modelFolderURL(for: preset.id) != nil {
                found.insert(preset.id)
            }
        }
        return found
    }

    func modelFolderURL(for variant: String) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelsRootURL.path),
              let enumerator = fm.enumerator(
                at: modelsRootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
              ) else {
            return nil
        }

        let targetSuffix = "openai_whisper-\(variant)"
        let requiredArtifacts = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc", "config.json"]
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if name == targetSuffix || name == variant {
                // Verify all required CoreML + config artifacts exist so partial/interrupted downloads aren't treated as installed.
                let contents = Set((try? fm.contentsOfDirectory(atPath: url.path)) ?? [])
                if requiredArtifacts.allSatisfy({ contents.contains($0) }) {
                    return url
                }
            }
        }
        return nil
    }

    /// Downloads a WhisperKit CoreML model into `modelsRootURL` with live progress updates (`0.0 ... 1.0`).
    func downloadModel(
        variant: String,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        log.info("Downloading WhisperKit model '\(variant)' into \(modelsRootURL.lastPathComponent)")
        let folder = try await WhisperKit.download(
            variant: variant,
            downloadBase: modelsRootURL,
            useBackgroundSession: false,
            from: WhisperModelCatalog.modelRepository,
            progressCallback: { progress in
                progressHandler(min(max(progress.fractionCompleted, 0), 1))
            }
        )
        progressHandler(1.0)
        log.info("Downloaded WhisperKit model '\(variant)' at \(folder.lastPathComponent)")
        return folder
    }

    func removeModel(variant: String) throws {
        if loadedVariant == variant {
            loadedPipeline = nil
            loadedVariant = nil
        }
        guard let folder = modelFolderURL(for: variant) else { return }
        try FileManager.default.removeItem(at: folder)
        log.info("Removed downloaded WhisperKit model '\(variant)'")
    }

    func unloadCachedPipeline() {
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
        let pipe: WhisperKit
        do {
            pipe = try await loadPipeline(for: variant, progressHandler: progressHandler)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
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
            chunkingStrategy: .vad
        )

        // Stream audio in bounded-memory chunks so multi-hour recordings work smoothly on both Mac and iPhone.
        let audioOptions = AudioInputOptions(audioLoadingMode: .incremental)

        let results: [TranscriptionResult]
        do {
            results = try await pipe.transcribe(
                audioPath: audioURL.path,
                audioInputOptions: audioOptions,
                decodeOptions: decodeOptions,
                callback: { _ in
                    // Returning `false` stops decoding early if the Swift Task was cancelled.
                    return !Task.isCancelled
                }
            )
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.failed(reason: error.localizedDescription)
        }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        var pieces: [TimedTextPiece] = []
        for result in results {
            for segment in result.segments {
                let cleaned = WhisperModelCatalog.cleanSegmentText(segment.text)
                guard !cleaned.isEmpty else { continue }
                let startMs = max(0, Int((Double(segment.start) * 1_000.0).rounded()))
                let endMs = max(startMs, Int((Double(segment.end) * 1_000.0).rounded()))
                pieces.append(TimedTextPiece(startMs: startMs, endMs: endMs, text: cleaned))
            }
        }

        let segments = TranscriptSegmentBuilder.buildSegments(from: pieces)
        let detectedLocale = locale?.identifier
            ?? results.first?.language
            ?? "auto"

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
        if let existing = modelFolderURL(for: variant) {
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

        log.info("Loading WhisperKit CoreML model '\(variant)'")
        let config = WhisperKitConfig(
            downloadBase: modelsRootURL,
            modelFolder: folderURL.path,
            tokenizerFolder: modelsRootURL,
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
