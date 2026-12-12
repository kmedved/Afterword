#if !os(watchOS)
import AfterwordCore
@preconcurrency import CoreML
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
    private let asrConfig: ASRConfig
    private let mirrorToSharedSpeech: Bool
    private var loadedVariant: String?
    private var loadedManager: AsrManager?
    private var loadedDecoderLayers: Int = 2
    private var busyVariants: Set<String> = []
    /// Variant whose CoreML models are being loaded right now (`loadedVariant` is still nil meanwhile).
    private var loadingVariant: String?
    private var activeTranscriptionCount: Int = 0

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
        try? FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)
    }

    private static let fluidSpeechProRepoID = "FluidVoice-Labs/fluid-speech-pro-coreml"
    private static let fluidSpeechProFolderName = "fluid-speech-pro-coreml"
    private static let fluidSpeechProRequiredEntries: [String] = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
        "parakeet_vocab.json"
    ]
    /// Every compiled CoreML component in Fluid Speech Pro must contain all four files, non-empty.
    /// Checking `coremldata.bin` alone would miss a missing `weights/weight.bin` and crash CoreML.
    private static let fluidSpeechProComponentFiles: [String] = [
        "coremldata.bin",
        "model.mil",
        "metadata.json",
        "weights/weight.bin"
    ]
    private static let fluidSpeechProManifestName = ".afterword-manifest.json"
    private static let fluidSpeechProDownloadPrefixes: [String] = [
        "Preprocessor.mlmodelc/",
        "Encoder.mlmodelc/",
        "Decoder.mlmodelc/",
        "JointDecision.mlmodelc/"
    ]
    private static let fluidSpeechProRootFiles: Set<String> = [
        "parakeet_vocab.json",
        "config.json",
        "LICENSE",
        "NOTICE"
    ]

    /// Written in a variant's folder once every file is on disk (a finished download, or a
    /// complete folder found by `markInstalledVariantsComplete`). The keyboard, which can't tell a
    /// download in progress from a finished one, loads only a marked folder.
    static let completeMarkerName = ".afterword-complete"

    /// Whether `variant`'s folder carries the completion marker (nonisolated: the keyboard asks
    /// while nothing else runs on this store).
    nonisolated func isMarkedComplete(variant: String) -> Bool {
        guard let directory = try? Self.directory(for: variant, in: modelsRootURL) else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.completeMarkerName).path)
    }

    /// Marks every complete installed variant (models downloaded before the marker existed).
    func markInstalledVariantsComplete() {
        for preset in ParakeetModelCatalog.presets where isVariantInstalled(preset.id) {
            markComplete(variant: preset.id)
        }
    }

    private func markComplete(variant: String) {
        guard let directory = try? modelDirectory(for: variant),
              FileManager.default.fileExists(atPath: directory.path) else { return }
        let marker = directory.appendingPathComponent(Self.completeMarkerName)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        FileManager.default.createFile(atPath: marker.path, contents: Data())
    }

    private func clearComplete(variant: String) {
        guard let directory = try? modelDirectory(for: variant) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.completeMarkerName))
    }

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

    /// Resolves the canonical on-disk directory inside `modelsRootURL` for a given Parakeet variant.
    func modelDirectory(for variant: String) throws -> URL {
        try Self.directory(for: variant, in: modelsRootURL)
    }

    static func directory(for variant: String, in modelsRootURL: URL) throws -> URL {
        if isFluidSpeechPro(variant) {
            return modelsRootURL.appendingPathComponent(fluidSpeechProFolderName, isDirectory: true)
        }
        let version = try modelVersion(for: variant)
        let folderName = AsrModels.defaultCacheDirectory(for: version).lastPathComponent
        return modelsRootURL.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Allowlisted on-disk folder names for every Parakeet preset in `ParakeetModelCatalog`.
    static var knownFolderNames: Set<String> {
        let placeholderRoot = URL(fileURLWithPath: "/", isDirectory: true)
        return Set(ParakeetModelCatalog.presets.compactMap { preset in
            (try? directory(for: preset.id, in: placeholderRoot))?.lastPathComponent
        })
    }

    private func isVariantInstalled(_ variant: String) -> Bool {
        guard let dir = try? modelDirectory(for: variant) else { return false }
        if Self.isFluidSpeechPro(variant) {
            return Self.fluidSpeechProBundleIsComplete(at: dir)
        }
        guard let version = try? Self.modelVersion(for: variant) else { return false }
        return AsrModels.modelsExist(at: dir, version: version)
    }

    /// Scans `modelsRootURL` for complete, load-ready Parakeet model bundles.
    func installedVariants() -> Set<String> {
        var found: Set<String> = []
        for preset in ParakeetModelCatalog.presets {
            if isVariantInstalled(preset.id) {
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

        if Self.isFluidSpeechPro(variant) {
            if Self.fluidSpeechProBundleIsComplete(at: targetDir) {
                markComplete(variant: variant)
                progressHandler(1.0)
                return targetDir
            }
            clearComplete(variant: variant)
            log.info("Downloading Fluid Speech Pro CoreML model into \(targetDir.lastPathComponent)")
            try await Self.downloadFluidSpeechPro(to: targetDir, progressHandler: progressHandler)
            markComplete(variant: variant)
            #if os(iOS)
            if mirrorToSharedSpeech {
                await SharedSpeechModels.parakeetMirror.mirrorVariant(
                    folderName: targetDir.lastPathComponent,
                    from: modelsRootURL,
                    forceRefresh: true,
                    log: log
                )
            }
            #endif
            progressHandler(1.0)
            log.info("Downloaded Fluid Speech Pro CoreML model at \(targetDir.lastPathComponent)")
            return targetDir
        }

        let aggregator = ParakeetProgressAggregator(totalComponents: version.hasFusedEncoder ? 3 : 4)
        if !isVariantInstalled(variant) { clearComplete(variant: variant) }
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
        if isVariantInstalled(variant) {
            markComplete(variant: variant)
            #if os(iOS)
            if mirrorToSharedSpeech {
                await SharedSpeechModels.parakeetMirror.mirrorVariant(
                    folderName: downloaded.lastPathComponent,
                    from: modelsRootURL,
                    forceRefresh: true,
                    log: log
                )
            }
            #endif
        }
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
        // The keyboard stops treating the folder as loadable before any file goes.
        clearComplete(variant: variant)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
            log.info("Removed downloaded Parakeet model '\(variant)'")
        }
        #if os(iOS)
        if mirrorToSharedSpeech {
            await SharedSpeechModels.parakeetMirror.removeVariant(folderName: dir.lastPathComponent, log: log)
        }
        #endif
    }

    func unloadCachedManager() async {
        guard activeTranscriptionCount == 0, loadingVariant == nil else { return }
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

        let manager: AsrManager
        let decoderLayers: Int
        do {
            (manager, decoderLayers) = try await acquireManager(for: variant, progressHandler: progressHandler)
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
        defer { activeTranscriptionCount = max(0, activeTranscriptionCount - 1) }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        // Fluid Speech Pro's JointDecision emits (token_id, token_prob, duration) without top_k_ids,
        // and detects all 25 European languages automatically, so pass `language: nil`.
        let languageHint: Language? = Self.isFluidSpeechPro(variant) ? nil : Self.parakeetLanguage(for: locale)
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

    /// Acquires `AsrManager` for `variant` and increments `activeTranscriptionCount` atomically.
    /// Never tears down or overlaps with an active transcription of another variant.
    private func acquireManager(
        for variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (AsrManager, Int) {
        while true {
            try Task.checkCancellation()
            if let loadedManager, loadedVariant == variant, loadingVariant == nil {
                activeTranscriptionCount += 1
                return (loadedManager, loadedDecoderLayers)
            }
            if loadingVariant != nil || activeTranscriptionCount > 0 {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }

            let version = try Self.modelVersion(for: variant)
            let targetDir = try modelDirectory(for: variant)

            // Reserve loading before any suspension so another variant can't race in.
            loadingVariant = variant
            defer {
                if loadingVariant == variant {
                    loadingVariant = nil
                }
            }

            // Wait out a download or removal of this variant before touching its directory.
            while busyVariants.contains(variant) {
                try await Task.sleep(for: .milliseconds(250))
            }
            if !isVariantInstalled(variant) {
                _ = try await downloadModel(variant: variant) { fraction in
                    progressHandler?(fraction)
                }
            }

            try Task.checkCancellation()

            // Release any previous model before loading a new one to bound peak memory on iPhone & Mac.
            let existing = loadedManager
            loadedManager = nil
            loadedVariant = nil
            await existing?.cleanup()

            log.info("Loading Parakeet CoreML model '\(variant)'")
            let models: AsrModels
            if Self.isFluidSpeechPro(variant) {
                models = try Self.loadFluidSpeechProModels(from: targetDir)
            } else {
                models = try await AsrModels.load(from: targetDir, version: version)
            }
            try Task.checkCancellation()

            let manager = AsrManager(config: asrConfig, models: models)
            loadedManager = manager
            loadedVariant = variant
            loadedDecoderLayers = version.decoderLayers
            loadingVariant = nil
            activeTranscriptionCount += 1
            return (manager, version.decoderLayers)
        }
    }

    // MARK: - Fluid Speech Pro (CC BY 4.0)

    private struct HuggingFaceTreeEntry: Decodable {
        let type: String
        let path: String
        let size: Int64?
    }

    private struct FluidSpeechProManifest: Codable {
        let files: [String: Int64]
    }

    private static func regularNonEmptyFileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size > 0 else {
            return nil
        }
        return Int64(size)
    }

    static func fluidSpeechProBundleIsComplete(at directory: URL) -> Bool {
        let fm = FileManager.default
        for entry in fluidSpeechProRequiredEntries {
            let url = directory.appendingPathComponent(entry)
            if entry.hasSuffix(".mlmodelc") {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                    return false
                }
                for relativeFile in fluidSpeechProComponentFiles {
                    let fileURL = url.appendingPathComponent(relativeFile, isDirectory: false)
                    guard regularNonEmptyFileSize(at: fileURL) != nil else {
                        return false
                    }
                }
            } else {
                guard regularNonEmptyFileSize(at: url) != nil else {
                    return false
                }
            }
        }
        let manifestURL = directory.appendingPathComponent(fluidSpeechProManifestName, isDirectory: false)
        if fm.fileExists(atPath: manifestURL.path) {
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(FluidSpeechProManifest.self, from: data),
                  !manifest.files.isEmpty else {
                return false
            }
            for (relativePath, expectedSize) in manifest.files {
                let fileURL = directory.appendingPathComponent(relativePath, isDirectory: false)
                guard expectedSize > 0,
                      let actualSize = regularNonEmptyFileSize(at: fileURL),
                      actualSize == expectedSize else {
                    return false
                }
            }
        }
        return true
    }

    private static func downloadFluidSpeechPro(
        to targetDir: URL,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        let treeURL = URL(string: "https://huggingface.co/api/models/\(fluidSpeechProRepoID)/tree/main?recursive=true")!
        let (treeData, treeResponse) = try await URLSession.shared.data(from: treeURL)
        guard let http = treeResponse as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw TranscriptionError.failed(reason: "Could not list Fluid Speech Pro model files on Hugging Face.")
        }
        let allEntries = try JSONDecoder().decode([HuggingFaceTreeEntry].self, from: treeData)
        let files = allEntries.filter { entry in
            guard entry.type == "file" else { return false }
            if fluidSpeechProRootFiles.contains(entry.path) { return true }
            return fluidSpeechProDownloadPrefixes.contains { entry.path.hasPrefix($0) }
        }
        guard !files.isEmpty else {
            throw TranscriptionError.failed(reason: "No CoreML files were listed for Fluid Speech Pro.")
        }

        let fm = FileManager.default
        let stagingDir = targetDir.deletingLastPathComponent()
            .appendingPathComponent("\(fluidSpeechProFolderName).staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let totalBytes = max(1, files.reduce(Int64(0)) { $0 + max(1, $1.size ?? 1) })
        var downloadedBytes: Int64 = 0
        var manifestFiles: [String: Int64] = [:]

        for file in files {
            try Task.checkCancellation()
            // Guard against path traversal in remote tree listings.
            let components = file.path.split(separator: "/")
            guard !components.isEmpty,
                  !components.contains(".."),
                  !components.contains("."),
                  !file.path.hasPrefix("/") else {
                continue
            }
            guard let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let fileURL = URL(string: "https://huggingface.co/\(fluidSpeechProRepoID)/resolve/main/\(encodedPath)") else {
                continue
            }
            let (tempFileURL, fileResponse) = try await URLSession.shared.download(from: fileURL)
            defer { try? fm.removeItem(at: tempFileURL) }
            guard let fileHTTP = fileResponse as? HTTPURLResponse, (200..<300).contains(fileHTTP.statusCode) else {
                throw TranscriptionError.failed(reason: "Failed downloading Fluid Speech Pro file '\(file.path)'.")
            }
            let destination = stagingDir.appendingPathComponent(file.path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempFileURL, to: destination)

            guard let actualSize = regularNonEmptyFileSize(at: destination) else {
                throw TranscriptionError.failed(reason: "Downloaded Fluid Speech Pro file '\(file.path)' was empty.")
            }
            if let expectedSize = file.size, expectedSize > 0, actualSize != expectedSize {
                throw TranscriptionError.failed(reason: "Downloaded Fluid Speech Pro file '\(file.path)' was truncated.")
            }
            manifestFiles[file.path] = actualSize

            downloadedBytes += max(1, file.size ?? 1)
            progressHandler(min(0.99, Double(downloadedBytes) / Double(totalBytes)))
        }

        let manifestData = try JSONEncoder().encode(FluidSpeechProManifest(files: manifestFiles))
        try manifestData.write(to: stagingDir.appendingPathComponent(fluidSpeechProManifestName, isDirectory: false), options: [.atomic])

        guard fluidSpeechProBundleIsComplete(at: stagingDir) else {
            throw TranscriptionError.failed(reason: "Downloaded Fluid Speech Pro bundle was incomplete.")
        }
        _ = try parseFluidSpeechProVocabulary(at: stagingDir.appendingPathComponent("parakeet_vocab.json"))

        var excluded = stagingDir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        if fm.fileExists(atPath: targetDir.path) {
            _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: targetDir)
        }
    }

    private static func loadFluidSpeechProModels(from directory: URL) throws -> AsrModels {
        // Validate every compiled bundle (including weights/weight.bin) before handing to CoreML,
        // because CoreML can segfault in MIL compilation if a weights blob is missing.
        guard fluidSpeechProBundleIsComplete(at: directory) else {
            throw TranscriptionError.failed(reason: "Fluid Speech Pro model files are incomplete. Re-download the model in Settings.")
        }
        func loadComponent(_ name: String, computeUnits: MLComputeUnits) throws -> MLModel {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw TranscriptionError.failed(reason: "Missing Fluid Speech Pro component '\(name)'.")
            }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = computeUnits
            cfg.allowLowPrecisionAccumulationOnGPU = true
            return try MLModel(contentsOf: url, configuration: cfg)
        }

        let vocabulary = try parseFluidSpeechProVocabulary(at: directory.appendingPathComponent("parakeet_vocab.json"))
        let baseConfig = MLModelConfiguration()
        baseConfig.computeUnits = .cpuAndNeuralEngine
        baseConfig.allowLowPrecisionAccumulationOnGPU = true

        return AsrModels(
            encoder: try loadComponent("Encoder.mlmodelc", computeUnits: .cpuAndNeuralEngine),
            preprocessor: try loadComponent("Preprocessor.mlmodelc", computeUnits: .cpuOnly),
            decoder: try loadComponent("Decoder.mlmodelc", computeUnits: .cpuAndNeuralEngine),
            joint: try loadComponent("JointDecision.mlmodelc", computeUnits: .cpuAndNeuralEngine),
            configuration: baseConfig,
            vocabulary: vocabulary,
            version: .v3
        )
    }

    private static func parseFluidSpeechProVocabulary(at url: URL) throws -> [Int: String] {
        let data = try Data(contentsOf: url)
        let raw = try JSONDecoder().decode([String: String].self, from: data)
        var vocabulary: [Int: String] = [:]
        vocabulary.reserveCapacity(raw.count)
        for (key, token) in raw {
            if let id = Int(key) {
                vocabulary[id] = token
            }
        }
        let blankId = AsrModelVersion.v3.blankId
        guard (0..<blankId).allSatisfy({ vocabulary[$0] != nil }) else {
            throw TranscriptionError.failed(reason: "Fluid Speech Pro vocabulary is incomplete.")
        }
        return vocabulary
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

// MARK: - Dictation (read-only)

/// A dictation asked for a Parakeet model that isn't on disk. Dictation never downloads one.
enum ParakeetDictationModelError: Error, Equatable {
    case notInstalled(variant: String)
}

/// Where Mac dictation runs each Parakeet component.
enum ParakeetDictationCompute: String, Sendable, CaseIterable {
    /// The library's placement: encoder, decoder, and joint on the Neural Engine.
    case neuralEngine = "ane"
    /// Encoder on the Neural Engine; the small per-token decoder and joint on the CPU.
    case cpuDecoder = "ane-cpu"
    /// Encoder on the GPU (FluidAudio: WER-neutral); decoder and joint on the Neural Engine.
    case gpuEncoder = "gpu"
    /// Encoder on the GPU, decoder and joint on the CPU: nothing waits behind library work on
    /// the Neural Engine.
    case gpuEncoderCPUDecoder = "gpu-cpu"

    var encoderUnits: MLComputeUnits {
        switch self {
        case .neuralEngine, .cpuDecoder: .cpuAndNeuralEngine
        case .gpuEncoder, .gpuEncoderCPUDecoder: .cpuAndGPU
        }
    }

    var decoderUnits: MLComputeUnits {
        switch self {
        case .neuralEngine, .gpuEncoder: .cpuAndNeuralEngine
        case .cpuDecoder, .gpuEncoderCPUDecoder: .cpuOnly
        }
    }
}

/// The read-only surface Mac dictation uses on its own, dedicated `ParakeetModelStore`: it only
/// loads a model that is already installed, straight from its folder, and never downloads,
/// purges, removes, or switches to another one (Invariant 5). It decodes in-memory 16 kHz samples; nothing touches disk. A dedicated
/// dictation store keys its loaded model by variant and compute placement.
extension ParakeetModelStore {
    /// Model input rate.
    static let dictationSampleRate = ASRConstants.sampleRate
    /// Samples one encoder pass covers (15 s). FluidAudio zero-pads shorter input to this length,
    /// so any clip up to it costs one pass; longer clips are decoded as several windows.
    static let dictationWindowSamples = ASRConstants.maxModelSamples
    /// The shortest clip FluidAudio accepts (0.3 s); shorter input throws `invalidAudioData`.
    static let dictationMinimumSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)

    /// Whether `variant`'s complete bundle is on disk (no download, no load). Nonisolated, so it
    /// answers at once even while this store is busy loading a model.
    nonisolated func isInstalledForDictation(variant: String) -> Bool {
        if Self.isFluidSpeechPro(variant) {
            return Self.fluidSpeechProBundleIsComplete(
                at: modelsRootURL.appendingPathComponent(Self.fluidSpeechProFolderName, isDirectory: true)
            )
        }
        guard let version = try? Self.modelVersion(for: variant) else { return false }
        let folderName = AsrModels.defaultCacheDirectory(for: version).lastPathComponent
        return AsrModels.modelsExist(at: modelsRootURL.appendingPathComponent(folderName, isDirectory: true), version: version)
    }

    /// Every installed variant (nonisolated; see `isInstalledForDictation`).
    nonisolated func installedVariantsForDictation() -> Set<String> {
        Set(ParakeetModelCatalog.presets.map(\.id).filter { isInstalledForDictation(variant: $0) })
    }

    /// Loads an installed `variant` and runs one silent warm-up decode so the first dictation
    /// doesn't pay CoreML's first-prediction cost. Throws `ParakeetDictationModelError.notInstalled`
    /// when it isn't installed; never downloads.
    func loadInstalledForDictation(variant: String, compute: ParakeetDictationCompute) async throws {
        let key = Self.dictationKey(variant, compute)
        let wasLoaded = loadingVariant == nil && loadedVariant == key
        let (manager, decoderLayers) = try await acquireInstalledManagerForDictation(variant: variant, compute: compute)
        defer { activeTranscriptionCount = max(0, activeTranscriptionCount - 1) }
        guard !wasLoaded else { return }
        let silence = [Float](repeating: 0, count: Self.dictationSampleRate)
        var decoderState = try TdtDecoderState(decoderLayers: decoderLayers)
        _ = try? await manager.transcribe(silence, decoderState: &decoderState, language: nil)
    }

    /// Decodes one in-memory 16 kHz mono clip with an installed `variant` and returns its text.
    /// Clips shorter than `dictationMinimumSamples` are the caller's to pad.
    func transcribeDictationSamples(
        _ samples: [Float],
        locale: Locale?,
        variant: String,
        compute: ParakeetDictationCompute
    ) async throws -> String {
        let output = try await transcribeDictationSamplesWithTimings(
            samples,
            locale: locale,
            variant: variant,
            compute: compute
        )
        return output.text
    }

    /// Decodes one in-memory 16 kHz mono clip and returns both the trimmed text and raw token
    /// timings (used by optional CTC `VocabularyBoostingSession` rescoring).
    func transcribeDictationSamplesWithTimings(
        _ samples: [Float],
        locale: Locale?,
        variant: String,
        compute: ParakeetDictationCompute
    ) async throws -> (text: String, tokenTimings: [TokenTiming]) {
        guard ParakeetModelCatalog.supportsLocale(locale, for: variant) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        let (manager, decoderLayers) = try await acquireInstalledManagerForDictation(variant: variant, compute: compute)
        defer { activeTranscriptionCount = max(0, activeTranscriptionCount - 1) }
        // Same language handling as `transcribe`: Fluid Speech Pro detects the language itself.
        let languageHint: Language? = Self.isFluidSpeechPro(variant) ? nil : Self.parakeetLanguage(for: locale)
        var decoderState = try TdtDecoderState(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: languageHint)
        return (
            result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            result.tokenTimings ?? []
        )
    }

    /// Frees the loaded model once in-flight dictation decodes and loads finish (waits up to
    /// `timeout`). Returns true only when nothing is loaded afterwards; false when in-flight work
    /// outlasted the timeout (or the caller was cancelled), with the model left as it was.
    @discardableResult
    func unloadDictationModel(timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while activeTranscriptionCount > 0 || loadingVariant != nil {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                log.warning("Dictation model unload timed out waiting for an in-flight decode")
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        // Detach before awaiting cleanup so a decode starting meanwhile can't pick up a manager
        // that is being torn down.
        let manager = loadedManager
        loadedManager = nil
        loadedVariant = nil
        await manager?.cleanup()
        return true
    }

    /// Settings is about to delete `variant`'s files: frees it if this store has it loaded (or is
    /// loading it), waiting up to `timeout` for in-flight work on it. A different loaded variant
    /// is left alone. Returns false when that work outlasted the timeout (nothing released).
    /// The caller must already keep new loads of `variant` away (dictation's removal fence).
    func releaseDictationModel(variant: String, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            let loadingIt = loadingVariant.map { Self.dictationKey($0, belongsTo: variant) } ?? false
            let loadedIt = loadedVariant.map { Self.dictationKey($0, belongsTo: variant) } ?? false
            guard loadingIt || loadedIt else { return true }
            if !loadingIt, activeTranscriptionCount == 0 {
                let manager = loadedManager
                loadedManager = nil
                loadedVariant = nil
                await manager?.cleanup()
                log.info("Dictation released Parakeet '\(variant)' for removal")
                return true
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                log.warning("Dictation could not release Parakeet '\(variant)': in-flight work outlasted the timeout")
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func dictationKey(_ variant: String, _ compute: ParakeetDictationCompute) -> String {
        "\(variant)@\(compute.rawValue)"
    }

    private static func dictationKey(_ key: String, belongsTo variant: String) -> Bool {
        key.hasPrefix(variant + "@")
    }

    /// `acquireManager` without its download path (a missing model throws instead), loading with
    /// `compute`'s placement.
    private func acquireInstalledManagerForDictation(
        variant: String,
        compute: ParakeetDictationCompute
    ) async throws -> (AsrManager, Int) {
        let key = Self.dictationKey(variant, compute)
        while true {
            try Task.checkCancellation()
            if let loadedManager, loadedVariant == key, loadingVariant == nil {
                activeTranscriptionCount += 1
                return (loadedManager, loadedDecoderLayers)
            }
            if loadingVariant != nil || activeTranscriptionCount > 0 || busyVariants.contains(variant) {
                try await Task.sleep(for: .milliseconds(20))
                continue
            }
            let version = try Self.modelVersion(for: variant)
            let targetDir = try modelDirectory(for: variant)
            guard isVariantInstalled(variant) else {
                throw ParakeetDictationModelError.notInstalled(variant: variant)
            }
            try Task.checkCancellation()

            loadingVariant = key
            defer {
                if loadingVariant == key {
                    loadingVariant = nil
                }
            }

            let existing = loadedManager
            loadedManager = nil
            loadedVariant = nil
            await existing?.cleanup()

            log.info("Loading Parakeet CoreML model '\(variant)' for dictation (\(compute.rawValue))")
            let models: AsrModels
            do {
                if Self.isFluidSpeechPro(variant) {
                    models = try Self.loadFluidSpeechProModelsForDictation(from: targetDir, compute: compute)
                } else {
                    models = try Self.loadInstalledModelsForDictation(from: targetDir, version: version, compute: compute)
                }
            } catch let error as TranscriptionError {
                // Already user-facing (e.g. "files are incomplete. Re-download…").
                log.error("Dictation could not load Parakeet '\(variant)' (\(compute.rawValue)): \(error)")
                throw error
            } catch {
                log.error("Dictation could not load Parakeet '\(variant)' (\(compute.rawValue)): \(error.localizedDescription)")
                throw TranscriptionError.failed(
                    reason: "Couldn't load \(ParakeetModelCatalog.displayName(for: variant)): \(error.localizedDescription)"
                )
            }
            try Task.checkCancellation()

            let manager = AsrManager(config: asrConfig, models: models)
            loadedManager = manager
            loadedVariant = key
            loadedDecoderLayers = version.decoderLayers
            loadingVariant = nil
            activeTranscriptionCount += 1
            return (manager, version.decoderLayers)
        }
    }

    /// Loads a standard Parakeet bundle from exactly `directory` with `compute`'s placement, the
    /// same components and units `AsrModels.load` uses, but strictly local: `AsrModels.load` goes
    /// through `ModelHub.loadModels`, which re-downloads on a revision mismatch and, when CoreML
    /// fails to load a bundle, purges it and downloads it again. Dictation never deletes or
    /// downloads; a failure here is reported, and Settings → Transcription re-downloads.
    private static func loadInstalledModelsForDictation(
        from directory: URL,
        version: AsrModelVersion,
        compute: ParakeetDictationCompute
    ) throws -> AsrModels {
        if compute == .neuralEngine {
            return try AsrModels.loadLocal(from: directory, version: version)
        }
        return try AsrModels.loadLocal(
            from: directory,
            version: version,
            configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: compute.decoderUnits),
            encoderComputeUnits: compute.encoderUnits
        )
    }

    /// `loadFluidSpeechProModels` with `compute`'s placement (the preprocessor stays on the CPU).
    private static func loadFluidSpeechProModelsForDictation(
        from directory: URL,
        compute: ParakeetDictationCompute
    ) throws -> AsrModels {
        guard compute != .neuralEngine else { return try loadFluidSpeechProModels(from: directory) }
        guard fluidSpeechProBundleIsComplete(at: directory) else {
            throw TranscriptionError.failed(reason: "Fluid Speech Pro model files are incomplete. Re-download the model in Settings.")
        }
        func loadComponent(_ name: String, computeUnits: MLComputeUnits) throws -> MLModel {
            let config = MLModelConfigurationUtils.defaultConfiguration(computeUnits: computeUnits)
            return try MLModel(contentsOf: directory.appendingPathComponent(name), configuration: config)
        }
        return AsrModels(
            encoder: try loadComponent("Encoder.mlmodelc", computeUnits: compute.encoderUnits),
            preprocessor: try loadComponent("Preprocessor.mlmodelc", computeUnits: .cpuOnly),
            decoder: try loadComponent("Decoder.mlmodelc", computeUnits: compute.decoderUnits),
            joint: try loadComponent("JointDecision.mlmodelc", computeUnits: compute.decoderUnits),
            configuration: MLModelConfigurationUtils.defaultConfiguration(computeUnits: compute.decoderUnits),
            vocabulary: try parseFluidSpeechProVocabulary(at: directory.appendingPathComponent("parakeet_vocab.json")),
            version: .v3
        )
    }
}
#endif
