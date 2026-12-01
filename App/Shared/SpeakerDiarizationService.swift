#if !os(watchOS)
import AfterwordCore
@preconcurrency import CoreML
import FluidAudio
import Foundation

/// Aggregates FluidAudio's multi-bundle offline diarizer download callbacks into a smooth monotonic fraction.
private final class DiarizerProgressAggregator: @unchecked Sendable {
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
        highestOverall = max(highestOverall, min(overall, 0.99))
        return highestOverall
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

    let modelsRootURL: URL
    private let log: AppLog
    private var loadedModels: OfflineDiarizerModels?
    private var isUpdatingModels = false
    /// In-flight `diarize` calls; guards unload/remove against actor reentrancy.
    private var activeDiarizeCount = 0
    /// FIFO gate serializing model downloads/loads and diarization runs so two callers never load
    /// duplicate CoreML model sets (peak-memory doubling) or write the same model folder concurrently.
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    var isBusy: Bool { gateHeld || isUpdatingModels || activeDiarizeCount > 0 }

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        Self.ensureBackupExcludedDirectory(modelsRootURL)
    }

    private static func ensureBackupExcludedDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    private func repoDirectory() -> URL {
        modelsRootURL.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
    }

    func isModelInstalled() -> Bool {
        let fm = FileManager.default
        let repoDir = repoDirectory()
        let requiredBundles = [
            ModelNames.OfflineDiarizer.segmentationFile,
            ModelNames.OfflineDiarizer.fbankFile,
            ModelNames.OfflineDiarizer.embeddingFile,
            ModelNames.OfflineDiarizer.pldaRhoFile,
        ]
        for bundle in requiredBundles {
            let coremlData = repoDir
                .appendingPathComponent(bundle, isDirectory: true)
                .appendingPathComponent("coremldata.bin")
            guard fm.fileExists(atPath: coremlData.path) else {
                return false
            }
        }
        let pldaParams = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.pldaParameters)
        guard fm.fileExists(atPath: pldaParams.path) else {
            return false
        }
        // Reject partial downloads still containing `.partial` staging files.
        if let enumerator = fm.enumerator(at: repoDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension == "partial" || fileURL.lastPathComponent.hasSuffix(".partial.etag") {
                    return false
                }
            }
        }
        return true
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

        Self.ensureBackupExcludedDirectory(modelsRootURL)
        let aggregator = DiarizerProgressAggregator(totalComponents: 4)
        log.info("Downloading offline speaker diarizer CoreML models into \(modelsRootURL.lastPathComponent)")
        let models = try await OfflineDiarizerModels.load(
            from: modelsRootURL,
            configuration: Self.preferredModelConfiguration(),
            progressHandler: { progress in
                let overall = aggregator.update(componentFraction: progress.fractionCompleted)
                progressHandler(overall)
            }
        )
        loadedModels = models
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

    /// Identifies speaker turns across `audioURL` using disk-backed streaming audio and returns
    /// deterministically labeled turns (`"Speaker 1"`, `"Speaker 2"`, …) ordered by first appearance.
    func diarize(
        audioURL: URL,
        downloadProgressHandler: (@Sendable (Double) -> Void)? = nil,
        processingProgressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [DiarizedTurn] {
        try Task.checkCancellation()
        activeDiarizeCount += 1
        defer { activeDiarizeCount = max(0, activeDiarizeCount - 1) }
        await acquireGate()
        defer { releaseGate() }
        try Task.checkCancellation()
        let startWall = Date()
        let models = try await ensureLoadedModels(downloadProgressHandler: downloadProgressHandler)
        try Task.checkCancellation()

        let rawSegments: [TimedSpeakerSegment]
        do {
            let result = try await Self.runOfflineDiarizer(
                models: models,
                audioURL: audioURL,
                progressHandler: processingProgressHandler
            )
            rawSegments = result.segments
        } catch is CancellationError {
            throw CancellationError()
        } catch OfflineDiarizationError.noSpeechDetected {
            log.info("Speaker diarization detected no speech segments in \(audioURL.lastPathComponent)")
            return []
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw DiarizerError.unavailable(error.localizedDescription)
        }

        try Task.checkCancellation()
        let turns = rawSegments.compactMap { seg -> DiarizedTurn? in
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
        return normalized
    }

    private func ensureLoadedModels(
        downloadProgressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> OfflineDiarizerModels {
        if let loadedModels {
            return loadedModels
        }
        let alreadyInstalled = isModelInstalled()
        if !alreadyInstalled {
            Self.ensureBackupExcludedDirectory(modelsRootURL)
        }
        let loadProgressHandler: ProgressHandler?
        if alreadyInstalled {
            loadProgressHandler = nil
        } else {
            let aggregator = DiarizerProgressAggregator(totalComponents: 4)
            loadProgressHandler = { progress in
                let overall = aggregator.update(componentFraction: progress.fractionCompleted)
                downloadProgressHandler?(overall)
            }
        }
        let models = try await OfflineDiarizerModels.load(
            from: modelsRootURL,
            configuration: Self.preferredModelConfiguration(),
            progressHandler: loadProgressHandler
        )
        if !alreadyInstalled {
            downloadProgressHandler?(1.0)
        }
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
