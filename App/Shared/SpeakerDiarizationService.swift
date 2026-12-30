#if !os(watchOS)
import AfterwordCore
@preconcurrency import CoreML
import FluidAudio
import Foundation

extension URL {
    /// Whether FluidAudio's downloader left an unfinished file in this folder.
    var containsPartialDownload: Bool {
        let files = FileManager.default.enumerator(at: self, includingPropertiesForKeys: nil)
        return files?.contains { file in
            guard let name = (file as? URL)?.lastPathComponent else { return false }
            return name.hasSuffix(".partial") || name.hasSuffix(".partial.etag")
        } ?? false
    }
}

/// On-device speaker diarization powered by FluidAudio's disk-backed `OfflineDiarizerManager`
/// (Pyannote segmentation + WeSpeaker embeddings + VBx clustering).
///
/// Supports unlimited speakers with bounded memory on both Mac and iPhone, storing CoreML models
/// under `Application Support/Afterword/Models/Diarizer` (excluded from iCloud device backups).
actor SpeakerDiarizationService {
    enum DiarizerError: LocalizedError {
        case busy
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .busy:
                return "Speaker identification models are already being updated."
            case .unavailable(let detail):
                return "Speaker identification failed: \(detail)"
            }
        }
    }

    static let approximateModelSizeLabel = "~60 MB"

    private let modelsRootURL: URL
    private let log: AppLog
    private var loadedModels: OfflineDiarizerModels?
    private var isUpdatingModels = false
    /// In-flight `diarize` calls; guards unload/remove against actor reentrancy.
    private var activeDiarizeCount = 0
    /// FIFO gate serializing model downloads/loads and diarization runs so two callers never load
    /// duplicate CoreML model sets (peak-memory doubling) or write the same model folder concurrently.
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? modelsRootURL.createBackupExcludedDirectory()
    }

    private func repoDirectory() -> URL {
        modelsRootURL.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
    }

    func isModelInstalled() -> Bool {
        let required = [
            ModelNames.OfflineDiarizer.segmentationFile,
            ModelNames.OfflineDiarizer.fbankFile,
            ModelNames.OfflineDiarizer.embeddingFile,
            ModelNames.OfflineDiarizer.pldaRhoFile,
        ].map { "\($0)/coremldata.bin" } + [ModelNames.OfflineDiarizer.pldaParameters]
        let folder = repoDirectory()
        return required.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            && !folder.containsPartialDownload
    }

    private func acquireGate() async {
        guard gateHeld else {
            gateHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            gateWaiters.append(continuation)
        }
    }

    private func releaseGate() {
        if gateWaiters.isEmpty {
            gateHeld = false
        } else {
            // Hand the gate directly to the next waiter (no gap for a newly arriving caller).
            gateWaiters.removeFirst().resume()
        }
    }

    func downloadModels(progressHandler: @escaping @Sendable (Double) -> Void) async throws {
        guard !isUpdatingModels else { throw DiarizerError.busy }
        isUpdatingModels = true
        defer { isUpdatingModels = false }
        await acquireGate()
        defer { releaseGate() }
        try Task.checkCancellation()

        log.info("Downloading offline speaker diarizer CoreML models into \(modelsRootURL.lastPathComponent)")
        let models = try await loadModels(progressHandler: progressHandler)
        progressHandler(1.0)
        log.info("Offline speaker diarizer models ready (compile \(String(format: "%.2f", models.compilationDuration))s)")
    }

    func removeModels() throws {
        guard !isUpdatingModels, !gateHeld, activeDiarizeCount == 0 else { throw DiarizerError.busy }
        loadedModels = nil
        let repoDir = repoDirectory()
        if FileManager.default.fileExists(atPath: repoDir.path) {
            try FileManager.default.removeItem(at: repoDir)
            log.info("Removed offline speaker diarizer models")
        }
    }

    func unloadCachedModels() {
        guard activeDiarizeCount == 0, !gateHeld else { return }
        loadedModels = nil
    }

    /// Who spoke when, and how each of them sounds.
    struct Result: Sendable {
        var turns: [DiarizedTurn] = []
        var voices: [SpeakerVoice] = []
    }

    /// Identifies speaker turns across `audioURL` using disk-backed streaming audio and returns
    /// deterministically labeled turns (`"Speaker 1"`, `"Speaker 2"`, …) ordered by first appearance.
    func diarize(
        audioURL: URL,
        downloadProgressHandler: (@Sendable (Double) -> Void)? = nil,
        processingProgressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Result {
        try Task.checkCancellation()
        activeDiarizeCount += 1
        defer { activeDiarizeCount = max(0, activeDiarizeCount - 1) }
        await acquireGate()
        defer { releaseGate() }
        try Task.checkCancellation()
        let startWall = Date()
        let models = try await ensureLoadedModels(downloadProgressHandler: downloadProgressHandler)
        try Task.checkCancellation()

        let result: DiarizationResult
        do {
            result = try await Self.runOfflineDiarizer(
                models: models,
                audioURL: audioURL,
                progressHandler: processingProgressHandler
            )
        } catch OfflineDiarizationError.noSpeechDetected {
            log.info("Speaker diarization detected no speech segments in \(audioURL.lastPathComponent)")
            return Result()
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw DiarizerError.unavailable(error.localizedDescription)
        }

        try Task.checkCancellation()
        let turns = result.segments.compactMap { seg -> DiarizedTurn? in
            guard seg.startTimeSeconds.isFinite, seg.endTimeSeconds.isFinite else { return nil }
            let startMs = max(0, Int((Double(seg.startTimeSeconds) * 1_000.0).rounded()))
            let endMs = max(startMs, Int((Double(seg.endTimeSeconds) * 1_000.0).rounded()))
            guard endMs > startMs else { return nil }
            return DiarizedTurn(speakerId: seg.speakerId, startMs: startMs, endMs: endMs)
        }

        let normalized = SpeakerAlignment.normalizeTurns(turns)
        let uniqueSpeakers = Set(normalized.map(\.speakerId)).count
        let elapsed = Date().timeIntervalSince(startWall)
        log.info("Diarized \(audioURL.lastPathComponent) in \(String(format: "%.2f", elapsed))s (\(uniqueSpeakers) speaker(s), \(normalized.count) turns)")
        return Result(turns: normalized, voices: SpeakerAlignment.voices(of: turns, embeddings: result.speakerDatabase ?? [:]))
    }

    /// How the speaker of each clip sounds, for the owner's voiceprint. Leaves out what can't be read. Never downloads the
    /// models: without them it is empty.
    func embeddings(of clips: [OwnerVoiceClip]) async throws -> [[Float]] {
        guard !clips.isEmpty, isModelInstalled() else { return [] }
        activeDiarizeCount += 1
        defer { activeDiarizeCount = max(0, activeDiarizeCount - 1) }
        await acquireGate()
        defer { releaseGate() }
        let manager = OfflineDiarizerManager(config: .default)
        manager.initialize(models: try await ensureLoadedModels(downloadProgressHandler: nil))
        var embeddings: [[Float]] = []
        for clip in clips {
            try Task.checkCancellation()
            guard let samples = try? clip.samples(), !samples.isEmpty else { continue }
            let seconds = Double(samples.count) / Double(Audio16kReader.sampleRate)
            embeddings += try await manager.embedSpans(audioSource: ArrayAudioSampleSource(samples: samples), spans: [0..<seconds])
        }
        return embeddings
    }

    private func ensureLoadedModels(
        downloadProgressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> OfflineDiarizerModels {
        if let loadedModels { return loadedModels }
        guard !isModelInstalled() else { return try await loadModels(progressHandler: nil) }
        let models = try await loadModels(progressHandler: downloadProgressHandler ?? { _ in })
        downloadProgressHandler?(1.0)
        return models
    }

    /// Loads the models, downloading what isn't on disk.
    private func loadModels(progressHandler: (@Sendable (Double) -> Void)?) async throws -> OfflineDiarizerModels {
        try? modelsRootURL.createBackupExcludedDirectory()
        var reportProgress: ProgressHandler?
        if let progressHandler {
            let overall = ModelDownloadProgress(componentCount: 4)
            reportProgress = { progressHandler(overall.update(componentFraction: $0.fractionCompleted)) }
        }
        let models = try await OfflineDiarizerModels.load(
            from: modelsRootURL,
            configuration: Self.preferredModelConfiguration(),
            progressHandler: reportProgress
        )
        loadedModels = models
        return models
    }

    private static func preferredModelConfiguration() -> MLModelConfiguration {
        let config = MLModelConfiguration()
        #if os(iOS)
        config.computeUnits = .cpuAndNeuralEngine
        #else
        config.computeUnits = .all
        #endif
        return config
    }

    private nonisolated static func runOfflineDiarizer(
        models: OfflineDiarizerModels,
        audioURL: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> DiarizationResult {
        let manager = OfflineDiarizerManager(config: .default)
        manager.initialize(models: models)
        return try await manager.process(audioURL) { done, total in
            guard total > 0 else { return }
            let fraction = min(max(Double(done) / Double(total), 0), 1)
            progressHandler?(fraction)
        }
    }
}
#endif
