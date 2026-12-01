#if !os(watchOS)
import AfterwordCore
import FluidAudio
import Foundation

/// Aggregates FluidAudio's per-component `0...1` download progress callbacks into a smooth monotonic
/// overall fraction (`0.0 ... 0.99`) until `AsrModels.download` finishes all components + vocabulary.
private final class ParakeetProgressAggregator: @unchecked Sendable {
    private let lock = NSLock()
    private let totalComponents: Double
    private var completedComponents = 0
    private var lastComponentFraction = 0.0
    private var highestOverall = 0.0

    init(totalComponents: Int = 4) {
        self.totalComponents = Double(max(1, totalComponents))
    }

    func update(componentFraction raw: Double) -> Double {
        let clamped = min(max(raw.isFinite ? raw : 0, 0), 1)
        lock.lock()
        defer { lock.unlock() }
        if clamped + 0.05 < lastComponentFraction && lastComponentFraction >= 0.85 {
            completedComponents = min(Int(totalComponents) - 1, completedComponents + 1)
        }
        lastComponentFraction = clamped
        let overall = (Double(completedComponents) + clamped) / totalComponents
        // Keep below 0.99 until the awaited `AsrModels.download` actually returns with vocabulary verified.
        highestOverall = max(highestOverall, min(overall, 0.99))
        return highestOverall
    }
}

/// Manages locally stored CoreML NVIDIA Parakeet TDT models (`FluidAudio`) and caches the loaded
/// `AsrManager` across macOS and iOS so Parakeet runs completely offline on the Apple Neural Engine.
actor ParakeetModelStore {
    let modelsRootURL: URL
    private let log: AppLog
    private var loadedVariant: String?
    private var loadedManager: AsrManager?
    private var loadedDecoderLayers: Int = 2
    private var busyVariants: Set<String> = []
    /// Variant whose CoreML models are being loaded right now (`loadedVariant` is still nil meanwhile).
    private var loadingVariant: String?
    private var activeTranscriptionCount: Int = 0

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)
    }

    static func modelVersion(for variant: String) throws -> AsrModelVersion {
        switch variant {
        case "parakeet-tdt-v2": return .v2
        case "parakeet-ultra": return .ultra
        case "parakeet-redux": return .redux
        case "parakeet-tdt-v3": return .v3
        default:
            throw TranscriptionError.engineUnavailable(reason: "Unknown Parakeet model variant '\(variant)'.")
        }
    }

    /// Resolves the canonical on-disk directory inside `modelsRootURL` for a given Parakeet variant.
    func modelDirectory(for variant: String) throws -> URL {
        let version = try Self.modelVersion(for: variant)
        let folderName = AsrModels.defaultCacheDirectory(for: version).lastPathComponent
        return modelsRootURL.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Scans `modelsRootURL` for complete, load-ready Parakeet model bundles.
    func installedVariants() -> Set<String> {
        var found: Set<String> = []
        for preset in ParakeetModelCatalog.presets {
            guard let version = try? Self.modelVersion(for: preset.id),
                  let dir = try? modelDirectory(for: preset.id) else {
                continue
            }
            if AsrModels.modelsExist(at: dir, version: version) {
                found.insert(preset.id)
            }
        }
        return found
    }

    /// Downloads (and compile-warms) a Parakeet CoreML model into `modelsRootURL` with monotonic progress updates.
    func downloadModel(
        variant: String,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        // Another caller (Settings, or a job's auto-download) is already fetching this variant: wait for it.
        // `AsrModels.download(force: false)` then returns quickly because the files are already present.
        while busyVariants.contains(variant) {
            try await Task.sleep(for: .milliseconds(250))
        }
        let version = try Self.modelVersion(for: variant)
        let targetDir = try modelDirectory(for: variant)
        busyVariants.insert(variant)
        defer { busyVariants.remove(variant) }

        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)

        let aggregator = ParakeetProgressAggregator(totalComponents: version.hasFusedEncoder ? 3 : 4)
        log.info("Downloading Parakeet model '\(variant)' into \(targetDir.lastPathComponent)")
        let downloaded = try await AsrModels.download(
            to: targetDir,
            force: false,
            version: version,
            progressHandler: { progress in
                let overall = aggregator.update(componentFraction: progress.fractionCompleted)
                progressHandler(overall)
            }
        )
        progressHandler(1.0)
        log.info("Downloaded Parakeet model '\(variant)' at \(downloaded.lastPathComponent)")
        return downloaded
    }

    func removeModel(variant: String) async throws {
        guard !busyVariants.contains(variant),
              loadingVariant != variant,
              !(activeTranscriptionCount > 0 && loadedVariant == variant) else {
            throw TranscriptionError.failed(reason: "Parakeet model '\(variant)' is currently in use.")
        }
        // Mark the variant busy before any suspension, so a load can't claim the directory while it is being
        // cleaned up and removed.
        busyVariants.insert(variant)
        defer { busyVariants.remove(variant) }
        if loadedVariant == variant {
            // Detach before awaiting cleanup so a transcription starting meanwhile can't pick up a manager
            // that is being torn down.
            let manager = loadedManager
            loadedManager = nil
            loadedVariant = nil
            await manager?.cleanup()
        }
        let dir = try modelDirectory(for: variant)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
            log.info("Removed downloaded Parakeet model '\(variant)'")
        }
    }

    func unloadCachedManager() async {
        guard activeTranscriptionCount == 0 else { return }
        let manager = loadedManager
        loadedManager = nil
        loadedVariant = nil
        await manager?.cleanup()
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]? = nil,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Transcript {
        guard ParakeetModelCatalog.supportsLocale(locale, for: variant) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }

        activeTranscriptionCount += 1
        defer { activeTranscriptionCount = max(0, activeTranscriptionCount - 1) }

        let manager: AsrManager
        let decoderLayers: Int
        do {
            (manager, decoderLayers) = try await loadManager(for: variant, progressHandler: progressHandler)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch let txError as TranscriptionError {
            throw txError
        } catch {
            if Task.isCancelled {
                throw TranscriptionError.cancelled
            }
            throw TranscriptionError.failed(reason: "Could not load Parakeet model '\(variant)': \(error.localizedDescription)")
        }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        let languageHint = Self.parakeetLanguage(for: locale)
        let result: ASRResult
        do {
            var decoderState = try TdtDecoderState(decoderLayers: decoderLayers)
            result = try await manager.transcribe(audioURL, decoderState: &decoderState, language: languageHint)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            if Task.isCancelled {
                throw TranscriptionError.cancelled
            }
            throw TranscriptionError.failed(reason: error.localizedDescription)
        }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        var segments: [TranscriptSegment] = []
        if let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
            let wordTimings = buildWordTimings(from: tokenTimings)
            let pieces = wordTimings.compactMap { word -> TimedTextPiece? in
                let trimmed = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, word.startTime.isFinite, word.endTime.isFinite else { return nil }
                let startMs = max(0, Int((word.startTime * 1_000.0).rounded()))
                let endMs = max(startMs, Int((word.endTime * 1_000.0).rounded()))
                return TimedTextPiece(startMs: startMs, endMs: endMs, text: trimmed)
            }
            let alignedPieces: [TimedTextPiece]
            if let diarizedTurns, !diarizedTurns.isEmpty {
                alignedPieces = SpeakerAlignment.assignSpeakers(to: pieces, turns: diarizedTurns)
            } else {
                alignedPieces = pieces
            }
            segments = TranscriptSegmentBuilder.buildSegments(from: alignedPieces)
        }

        // Preserve non-empty engine text even if token/word timings were absent or unusable.
        if segments.isEmpty {
            let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                let endMs = result.duration.isFinite ? max(0, Int((result.duration * 1_000.0).rounded())) : 0
                segments = [TranscriptSegment(index: 0, startMs: 0, endMs: endMs, text: cleaned)]
            }
        }

        let resolvedLocale: String
        if let id = locale?.identifier, !id.isEmpty {
            resolvedLocale = id
        } else if variant == "parakeet-tdt-v2" {
            resolvedLocale = "en_US"
        } else {
            resolvedLocale = "auto"
        }

        return Transcript(
            recordingId: recordingId,
            engine: ParakeetModelCatalog.engineID,
            model: variant,
            localeIdentifier: resolvedLocale,
            completedAt: Date(),
            segments: segments
        )
    }

    private func loadManager(
        for variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (AsrManager, Int) {
        if let loadedManager, loadedVariant == variant {
            return (loadedManager, loadedDecoderLayers)
        }

        let version = try Self.modelVersion(for: variant)
        let targetDir = try modelDirectory(for: variant)

        // Wait out a download or removal of this variant before touching its directory.
        while busyVariants.contains(variant) {
            try await Task.sleep(for: .milliseconds(250))
        }
        if !AsrModels.modelsExist(at: targetDir, version: version) {
            _ = try await downloadModel(variant: variant) { fraction in
                progressHandler?(fraction)
            }
        }

        try Task.checkCancellation()

        // Release any previous model before loading a new one to bound peak memory on iPhone & Mac.
        let existing = loadedManager
        loadedManager = nil
        loadedVariant = nil
        loadingVariant = variant
        defer { loadingVariant = nil }
        await existing?.cleanup()

        log.info("Loading Parakeet CoreML model '\(variant)'")
        let models = try await AsrModels.load(from: targetDir, version: version)
        try Task.checkCancellation()

        let manager = AsrManager(config: .default, models: models)
        loadedManager = manager
        loadedVariant = variant
        loadedDecoderLayers = version.decoderLayers
        return (manager, version.decoderLayers)
    }

    private static func parakeetLanguage(for locale: Locale?) -> Language? {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return nil
        }
        return Language(rawValue: code)
    }
}

/// Built-in on-device NVIDIA Parakeet TDT engine running natively on the Apple Neural Engine via FluidAudio.
/// Runs completely in-process on both macOS and iOS — zero external app dependency.
struct ParakeetTranscriptionEngine: TranscriptionEngine, Sendable {
    let modelVariant: String
    private let modelStore: ParakeetModelStore
    private let downloadProgressHandler: (@Sendable (String, Double) -> Void)?

    init(
        modelVariant: String,
        modelStore: ParakeetModelStore,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) {
        self.modelVariant = modelVariant
        self.modelStore = modelStore
        self.downloadProgressHandler = downloadProgressHandler
    }

    var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: ParakeetModelCatalog.engineID,
            displayName: "Parakeet (Built-in)",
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
        try await transcribe(
            recordingId: recordingId,
            audioURL: audioURL,
            locale: locale,
            diarizedTurns: nil
        )
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        diarizedTurns: [DiarizedTurn]?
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
            variant: variant,
            diarizedTurns: diarizedTurns
        ) { fraction in
            progressCallback?(variant, fraction)
        }
    }
}
#endif
