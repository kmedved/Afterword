#if !os(watchOS)
import AfterwordCore
import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// Local on-device transcription coordinator shared across macOS and iOS.
/// - Runs a persisted serial queue (`TranscriptionQueuePlanner`) across **Apple Speech**, **Built-in Parakeet (FluidAudio)**,
///   and **Built-in Whisper (WhisperKit)**.
/// - Optional per-job pipeline stages: **background noise cleaning** (LocalVQE, on a temporary copy — the archived
///   audio is never modified) before ASR, and **speaker identification** (offline diarization) after ASR.
/// - On macOS: supports automatic background hub transcription (`Auto-transcribe on this Mac`), per-job
///   `ProcessInfo.beginActivity(options: .userInitiated)`, and graceful quit via `applicationShouldTerminate`.
/// - On iOS: runs user-initiated **Transcribe Now** / **Re-transcribe** requests locally on-device wrapped in a
///   `UIBackgroundTask`, keeps at most one ML model resident at a time, and unloads models on memory warnings.
@MainActor
final class TranscriptionCoordinator: ObservableObject {
    enum SpeakerIdentificationError: LocalizedError {
        case alreadyRunning
        case transcriptionInProgress
        case emptyTranscript
        case noSpeakersDetected
        case transcriptChanged

        var errorDescription: String? {
            switch self {
            case .alreadyRunning:
                return "Speaker identification is already running."
            case .transcriptionInProgress:
                return "Wait for the current transcription to finish before identifying speakers."
            case .emptyTranscript:
                return "This transcript has no speech to assign speakers to."
            case .noSpeakersDetected:
                return "No distinct speakers were detected in this recording."
            case .transcriptChanged:
                return "The transcript changed while speakers were being identified. Please try again."
            }
        }
    }

    @Published private(set) var activeAttempt: TranscriptionAttempt?
    @Published private(set) var failures: [TranscriptionFailureRecord] = []
    @Published private(set) var pendingManualRetries: [PendingManualRetry] = []
    @Published private(set) var availableEngines: [TranscriptionEngineDescriptor] = []
    @Published private(set) var installedWhisperVariants: Set<String> = []
    @Published private(set) var downloadingWhisperVariant: String?
    @Published private(set) var whisperDownloadProgress: Double = 0
    @Published private(set) var whisperDownloadError: String?
    @Published private(set) var installedParakeetVariants: Set<String> = []
    @Published private(set) var downloadingParakeetVariant: String?
    @Published private(set) var parakeetDownloadProgress: Double = 0
    @Published private(set) var parakeetDownloadError: String?
    @Published private(set) var isWorkerRunning = false

    // Pipeline stage reporting (noise cleaning → transcription → speaker identification).
    @Published private(set) var activeStageDescription: String?
    @Published private(set) var activeStageProgress: Double?

    // Background noise cleaner (LocalVQE) model management.
    @Published private(set) var installedDenoiseQualities: Set<DenoiseQuality> = []
    @Published private(set) var downloadingDenoiseQuality: DenoiseQuality?
    @Published private(set) var denoiseDownloadProgress: Double = 0
    @Published private(set) var denoiseDownloadError: String?

    // Speaker identification (offline diarizer) model management.
    @Published private(set) var isDiarizerInstalled: Bool = false
    @Published private(set) var isDownloadingDiarizer: Bool = false
    @Published private(set) var diarizerDownloadProgress: Double = 0
    @Published private(set) var diarizerDownloadError: String?
    @Published private(set) var activeDiarizationRecordingID: UUID?

    private struct ManualOverride {
        var denoise: Bool?
        var diarize: Bool?
    }

    /// Which ML model a pipeline stage needs resident (iOS keeps at most one loaded at a time).
    private enum ModelSlot {
        case denoiser
        case whisper
        case parakeet
        case appleSpeech
        case diarizer
    }

    private let repository: FileRecordingRepository
    private let queue: TranscriptionQueuePlanner
    private let settings: AfterwordSettings
    private let modelStore: WhisperKitModelStore
    private let parakeetStore: ParakeetModelStore
    private let denoiseService: AudioDenoiseService
    private let diarizerService: SpeakerDiarizationService
    private let log: AppLog
    private let supportsAutomaticQueue: Bool
    private let onTranscriptSaved: @MainActor (UUID, String) async -> Void
    private let onQueueChanged: @MainActor () async -> Void

    private var registry = TranscriptionEngineRegistry()
    nonisolated(unsafe) private var activeCancel: (() -> Void)?
    nonisolated(unsafe) private var activeDiarizationCancel: (() -> Void)?
    private var activeTaskAttemptID: UUID?
    private var workerLoopRunning = false
    private var needsAnotherDrain = false
    private var isTerminating = false
    /// Transient per-job denoise/diarize overrides for manual requests (never persisted).
    private var manualOverrides: [TranscriptionJobKey: ManualOverride] = [:]
    /// Monotonic token so late progress callbacks from a finished stage never overwrite a newer stage.
    private var stageToken: UInt64 = 0
    private var cancellables: Set<AnyCancellable> = []

    init(
        repository: FileRecordingRepository,
        stateFileURL: URL,
        modelsRootURL: URL,
        parakeetModelsRootURL: URL,
        denoiseModelsRootURL: URL,
        diarizerModelsRootURL: URL,
        settings: AfterwordSettings,
        supportsAutomaticQueue: Bool,
        log: AppLog,
        onTranscriptSaved: @escaping @MainActor (UUID, String) async -> Void,
        onQueueChanged: @escaping @MainActor () async -> Void
    ) throws {
        self.repository = repository
        self.queue = try TranscriptionQueuePlanner(stateFileURL: stateFileURL)
        self.modelStore = WhisperKitModelStore(modelsRootURL: modelsRootURL, log: log)
        self.parakeetStore = ParakeetModelStore(modelsRootURL: parakeetModelsRootURL, log: log)
        self.denoiseService = AudioDenoiseService(modelsRootURL: denoiseModelsRootURL, log: log)
        self.diarizerService = SpeakerDiarizationService(modelsRootURL: diarizerModelsRootURL, log: log)
        self.settings = settings
        self.supportsAutomaticQueue = supportsAutomaticQueue
        self.log = log
        self.onTranscriptSaved = onTranscriptSaved
        self.onQueueChanged = onQueueChanged

        #if os(iOS)
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.log.warning("Memory warning: unloading idle transcription, noise cleaner, and diarizer models")
                    await self.unloadAllCachedModels()
                }
            }
            .store(in: &cancellables)
        #endif
    }

    deinit {
        activeCancel?()
        activeDiarizationCancel?()
    }

    var isAppleSpeechSupportedOnDevice: Bool {
        if #available(macOS 26.0, iOS 26.0, *) {
            return true
        }
        return false
    }

    func startup() async {
        do {
            if let interrupted = try await queue.recoverFromInterruptedLaunch() {
                log.warning("Recovered interrupted transcription attempt for \(interrupted.key.recordingId) (\(interrupted.key.engineId))")
            }
        } catch {
            log.error("Failed recovering transcription queue: \(error)")
        }
        await refreshEngines()
        await refreshPublishedQueueState()
        scheduleDrain()
    }

    func refreshEngines() async {
        installedWhisperVariants = await modelStore.installedVariants()
        installedParakeetVariants = await parakeetStore.installedVariants()
        await refreshEnhancementModelState()

        let selectedVariant = settings.effectiveWhisperModelVariant
        let whisperEngine = WhisperKitTranscriptionEngine(
            modelVariant: selectedVariant,
            modelStore: modelStore,
            downloadProgressHandler: { [weak self] variant, fraction in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Only report in-flight progress here; completion/error cleanup happens in `defer` around the awaited call.
                    if fraction < 1.0 {
                        self.downloadingWhisperVariant = variant
                        self.whisperDownloadProgress = fraction
                    } else if self.downloadingWhisperVariant == variant {
                        self.whisperDownloadProgress = 1.0
                    }
                }
            }
        )

        let selectedParakeetVariant = settings.effectiveParakeetModelVariant
        let parakeetEngine = ParakeetTranscriptionEngine(
            modelVariant: selectedParakeetVariant,
            modelStore: parakeetStore,
            downloadProgressHandler: { [weak self] variant, fraction in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if fraction < 1.0 {
                        self.downloadingParakeetVariant = variant
                        self.parakeetDownloadProgress = fraction
                    } else if self.downloadingParakeetVariant == variant {
                        self.parakeetDownloadProgress = 1.0
                    }
                }
            }
        )

        var engines: [any TranscriptionEngine] = []
        if #available(macOS 26.0, iOS 26.0, *) {
            engines.append(AppleSpeechTranscriptionEngine())
        }
        engines.append(parakeetEngine)
        engines.append(whisperEngine)

        registry = TranscriptionEngineRegistry(engines: engines, defaultEngineID: settings.defaultEngineID)
        availableEngines = await registry.availableDescriptors()
    }

    private func refreshEnhancementModelState() async {
        installedDenoiseQualities = await denoiseService.installedQualities()
        isDiarizerInstalled = await diarizerService.isModelInstalled()
    }

    var isDownloadingAnyModel: Bool {
        downloadingWhisperVariant != nil
            || downloadingParakeetVariant != nil
            || downloadingDenoiseQuality != nil
            || isDownloadingDiarizer
    }

    // MARK: - WhisperKit / Parakeet model management

    func downloadWhisperModel(variant: String) async {
        guard !isDownloadingAnyModel else { return }
        whisperDownloadError = nil
        downloadingWhisperVariant = variant
        whisperDownloadProgress = 0
        defer {
            downloadingWhisperVariant = nil
            whisperDownloadProgress = 0
        }
        do {
            _ = try await modelStore.downloadModel(variant: variant) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingWhisperVariant == variant else { return }
                    self.whisperDownloadProgress = fraction
                }
            }
            installedWhisperVariants = await modelStore.installedVariants()
        } catch {
            whisperDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("WhisperKit model download failed for '\(variant)': \(error)")
        }
    }

    func removeWhisperModel(variant: String) async {
        whisperDownloadError = nil
        do {
            try await modelStore.removeModel(variant: variant)
            installedWhisperVariants = await modelStore.installedVariants()
        } catch {
            whisperDownloadError = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing WhisperKit model '\(variant)': \(error)")
        }
    }

    func downloadParakeetModel(variant: String) async {
        guard !isDownloadingAnyModel else { return }
        parakeetDownloadError = nil
        downloadingParakeetVariant = variant
        parakeetDownloadProgress = 0
        defer {
            downloadingParakeetVariant = nil
            parakeetDownloadProgress = 0
        }
        do {
            _ = try await parakeetStore.downloadModel(variant: variant) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingParakeetVariant == variant else { return }
                    self.parakeetDownloadProgress = fraction
                }
            }
            installedParakeetVariants = await parakeetStore.installedVariants()
        } catch {
            parakeetDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("Parakeet model download failed for '\(variant)': \(error)")
        }
    }

    func removeParakeetModel(variant: String) async {
        parakeetDownloadError = nil
        do {
            try await parakeetStore.removeModel(variant: variant)
            installedParakeetVariants = await parakeetStore.installedVariants()
        } catch {
            parakeetDownloadError = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing Parakeet model '\(variant)': \(error)")
        }
    }

    // MARK: - Noise cleaner / diarizer model management

    func downloadDenoiseModel(quality: DenoiseQuality) async {
        guard !isDownloadingAnyModel else { return }
        denoiseDownloadError = nil
        downloadingDenoiseQuality = quality
        denoiseDownloadProgress = 0
        defer {
            downloadingDenoiseQuality = nil
            denoiseDownloadProgress = 0
        }
        do {
            try await denoiseService.downloadModel(quality: quality) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingDenoiseQuality == quality else { return }
                    self.denoiseDownloadProgress = fraction
                }
            }
            #if os(iOS)
            // `downloadModel` leaves the model loaded; don't keep it resident on iPhone until a job needs it.
            await denoiseService.unloadCachedManager()
            #endif
        } catch {
            denoiseDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("Noise cleaner model download failed for '\(quality.rawValue)': \(error)")
        }
        installedDenoiseQualities = await denoiseService.installedQualities()
    }

    func removeDenoiseModel(quality: DenoiseQuality) async {
        denoiseDownloadError = nil
        do {
            try await denoiseService.removeModel(quality: quality)
        } catch {
            denoiseDownloadError = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing noise cleaner model '\(quality.rawValue)': \(error)")
        }
        installedDenoiseQualities = await denoiseService.installedQualities()
    }

    func downloadDiarizerModels() async {
        guard !isDownloadingAnyModel else { return }
        diarizerDownloadError = nil
        isDownloadingDiarizer = true
        diarizerDownloadProgress = 0
        defer {
            isDownloadingDiarizer = false
            diarizerDownloadProgress = 0
        }
        do {
            try await diarizerService.downloadModels { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.isDownloadingDiarizer else { return }
                    self.diarizerDownloadProgress = fraction
                }
            }
            #if os(iOS)
            await diarizerService.unloadCachedModels()
            #endif
        } catch {
            diarizerDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("Speaker diarizer model download failed: \(error)")
        }
        isDiarizerInstalled = await diarizerService.isModelInstalled()
    }

    func removeDiarizerModels() async {
        diarizerDownloadError = nil
        do {
            try await diarizerService.removeModels()
        } catch {
            diarizerDownloadError = "Could not remove models: \(error.localizedDescription)"
            log.error("Failed removing speaker diarizer models: \(error)")
        }
        isDiarizerInstalled = await diarizerService.isModelInstalled()
    }

    /// Releases every idle cached model (WhisperKit, Parakeet, noise cleaner, diarizer).
    /// Each store refuses to unload a model that an in-flight job is still using.
    func unloadAllCachedModels() async {
        await modelStore.unloadCachedPipeline()
        await parakeetStore.unloadCachedManager()
        await denoiseService.unloadCachedManager()
        await diarizerService.unloadCachedModels()
    }

    /// iOS: keep at most one ML model resident by unloading every other idle model before a stage loads its own.
    /// macOS: no-op (models stay warm for the hub queue).
    private func prepareMemory(for slot: ModelSlot) async {
        #if os(iOS)
        if slot != .whisper { await modelStore.unloadCachedPipeline() }
        if slot != .parakeet { await parakeetStore.unloadCachedManager() }
        if slot != .denoiser { await denoiseService.unloadCachedManager() }
        if slot != .diarizer { await diarizerService.unloadCachedModels() }
        #endif
    }

    private static func modelSlot(forEngineID engineID: String) -> ModelSlot {
        switch engineID {
        case WhisperModelCatalog.engineID: return .whisper
        case ParakeetModelCatalog.engineID: return .parakeet
        default: return .appleSpeech
        }
    }

    // MARK: - Stage reporting

    @discardableResult
    private func beginStage(_ description: String, progress: Double?) -> UInt64 {
        stageToken &+= 1
        activeStageDescription = description
        activeStageProgress = progress
        return stageToken
    }

    private func clearStage(ifToken token: UInt64? = nil) {
        if let token, token != stageToken { return }
        stageToken &+= 1
        activeStageDescription = nil
        activeStageProgress = nil
    }

    private func stageProgressHandler(_ token: UInt64) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.stageToken == token else { return }
                self.activeStageProgress = min(max(fraction.isFinite ? fraction : 0, 0), 1)
            }
        }
    }

    /// Mirrors a job-triggered (automatic) noise cleaner download into the Settings progress indicators.
    private func denoiseAutoDownloadHandler(_ quality: DenoiseQuality, token: UInt64) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.stageToken == token else { return }
                if fraction < 1.0 {
                    self.downloadingDenoiseQuality = quality
                    self.denoiseDownloadProgress = fraction
                } else if self.downloadingDenoiseQuality == quality {
                    self.denoiseDownloadProgress = 1.0
                }
            }
        }
    }

    /// Mirrors a job-triggered (automatic) diarizer download into the Settings progress indicators.
    private func diarizerAutoDownloadHandler(token: UInt64) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.stageToken == token else { return }
                if fraction < 1.0 {
                    self.isDownloadingDiarizer = true
                    self.diarizerDownloadProgress = fraction
                } else if self.isDownloadingDiarizer {
                    self.diarizerDownloadProgress = 1.0
                }
            }
        }
    }

    private func clearAutoDownloadIndicators() {
        if downloadingWhisperVariant != nil {
            downloadingWhisperVariant = nil
            whisperDownloadProgress = 0
        }
        if downloadingParakeetVariant != nil {
            downloadingParakeetVariant = nil
            parakeetDownloadProgress = 0
        }
        if downloadingDenoiseQuality != nil {
            downloadingDenoiseQuality = nil
            denoiseDownloadProgress = 0
        }
        if isDownloadingDiarizer {
            isDownloadingDiarizer = false
            diarizerDownloadProgress = 0
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? TranscriptionError) == .cancelled
    }

    // MARK: - Queue API

    func requestManualTranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil,
        denoiseOverride: Bool? = nil,
        diarizeOverride: Bool? = nil
    ) async {
        await refreshEngines()
        let key = TranscriptionJobKey(recordingId: recordingID, engineId: engineID)
        if denoiseOverride != nil || diarizeOverride != nil {
            manualOverrides[key] = ManualOverride(denoise: denoiseOverride, diarize: diarizeOverride)
        } else {
            // A fresh request without overrides must not inherit a stale one from an earlier request.
            manualOverrides.removeValue(forKey: key)
        }
        do {
            try await queue.requestRetry(
                recordingId: recordingID,
                engineId: engineID,
                localeIdentifier: localeIdentifier
            )
            log.info("Queued local transcription for \(recordingID) via \(engineID)")
            await refreshPublishedQueueState()
            scheduleDrain()
        } catch {
            manualOverrides.removeValue(forKey: key)
            log.error("Failed queuing local transcription: \(error)")
        }
    }

    func handleRecordingRemoved(recordingID: UUID) async {
        manualOverrides = manualOverrides.filter { $0.key.recordingId != recordingID }
        if activeDiarizationRecordingID == recordingID {
            activeDiarizationCancel?()
            log.info("Cancelled speaker identification for removed recording \(recordingID)")
        }
        do {
            if let cancelledID = try await queue.handleRecordingRemoved(recordingId: recordingID) {
                if activeTaskAttemptID == cancelledID {
                    activeCancel?()
                    activeCancel = nil
                    activeTaskAttemptID = nil
                    log.info("Cancelled in-flight transcription task for removed recording \(recordingID)")
                }
            }
            await refreshPublishedQueueState()
        } catch {
            log.error("Failed clearing queue state for removed recording \(recordingID): \(error)")
        }
    }

    func scheduleDrain() {
        guard !isTerminating else { return }
        needsAnotherDrain = true
        guard !workerLoopRunning else { return }
        workerLoopRunning = true
        isWorkerRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainLoop()
        }
    }

    var hasActiveWorkForTermination: Bool {
        activeAttempt != nil || activeCancel != nil || activeDiarizationRecordingID != nil
    }

    func prepareForGracefulTermination() async {
        isTerminating = true
        activeCancel?()
        activeCancel = nil
        activeTaskAttemptID = nil
        activeDiarizationCancel?()
        try? await queue.releaseActiveAttemptForGracefulShutdown()
        activeAttempt = nil
    }

    func failure(for recordingID: UUID, engineID: String? = nil) -> TranscriptionFailureRecord? {
        if let engineID {
            return failures.first { $0.key.recordingId == recordingID && $0.key.engineId == engineID }
        }
        return failures.first { $0.key.recordingId == recordingID }
    }

    // MARK: - Standalone speaker identification

    /// Runs offline diarization on `audioURL` and assigns speakers to an existing transcript's segments,
    /// then saves it (bumping `completedAt` so CloudKit LWW propagates it) and notifies sync.
    func identifySpeakers(
        recordingID: UUID,
        engineID: String,
        audioURL: URL,
        existingTranscript: Transcript
    ) async throws -> Transcript {
        guard activeDiarizationRecordingID == nil else {
            throw SpeakerIdentificationError.alreadyRunning
        }
        #if os(iOS)
        // iPhone keeps one model resident at a time; never load the diarizer next to an active ASR model.
        guard activeAttempt == nil else {
            throw SpeakerIdentificationError.transcriptionInProgress
        }
        #endif
        guard !existingTranscript.segments.isEmpty else {
            throw SpeakerIdentificationError.emptyTranscript
        }

        activeDiarizationRecordingID = recordingID
        let token = beginStage("Identifying speakers…", progress: 0)
        defer {
            activeDiarizationRecordingID = nil
            activeDiarizationCancel = nil
            clearStage(ifToken: token)
            if isDownloadingDiarizer {
                isDownloadingDiarizer = false
                diarizerDownloadProgress = 0
            }
        }

        await prepareMemory(for: .diarizer)

        let diarizer = diarizerService
        let downloadHandler = diarizerAutoDownloadHandler(token: token)
        let progressHandler = stageProgressHandler(token)
        let diarizeTask = Task<[DiarizedTurn], Error> {
            try await diarizer.diarize(
                audioURL: audioURL,
                downloadProgressHandler: downloadHandler,
                processingProgressHandler: progressHandler
            )
        }
        activeDiarizationCancel = { diarizeTask.cancel() }

        #if os(macOS)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "Identifying speakers in Afterword recording \(recordingID.uuidString)"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        #elseif os(iOS)
        let app = UIApplication.shared
        var bgTask = UIBackgroundTaskIdentifier.invalid
        bgTask = app.beginBackgroundTask(withName: "Afterword Speaker Identification") {
            diarizeTask.cancel()
            Task { @MainActor in
                if bgTask != .invalid {
                    app.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
        }
        defer {
            if bgTask != .invalid {
                app.endBackgroundTask(bgTask)
            }
        }
        #endif

        let turns = try await withTaskCancellationHandler {
            try await diarizeTask.value
        } onCancel: {
            diarizeTask.cancel()
        }
        isDiarizerInstalled = await diarizerService.isModelInstalled()

        guard !turns.isEmpty else {
            throw SpeakerIdentificationError.noSpeakersDetected
        }

        // Re-validate against the latest stored transcript so a re-transcription or rename that finished
        // meanwhile is never overwritten with stale segments.
        guard let latest = try await repository.loadRecording(id: recordingID),
              let current = latest.transcriptsByEngine[existingTranscript.engine] else {
            throw RecordingRepositoryError.recordingNotFound(recordingID)
        }
        let base: Transcript
        if current.completedAt == existingTranscript.completedAt {
            base = existingTranscript
        } else if Self.sameTimeline(current.segments, existingTranscript.segments) {
            // Only speaker names changed meanwhile (e.g., a rename synced in) — keep them.
            base = current
        } else {
            throw SpeakerIdentificationError.transcriptChanged
        }

        let aligned = SpeakerAlignment.assignSpeakers(to: base.segments, turns: turns)
        let updated = Self.pruningStaleSpeakerNames(base.withSegments(aligned))
        try await repository.saveTranscript(updated, allowTrashed: latest.manifest.isTrashed)
        log.info("Identified \(updated.orderedSpeakers.count) speaker(s) for \(recordingID) (\(engineID))")
        await onTranscriptSaved(recordingID, updated.engine)
        return updated
    }

    private static func sameTimeline(_ lhs: [TranscriptSegment], _ rhs: [TranscriptSegment]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.startMs == $1.startMs && $0.endMs == $1.endMs && $0.text == $1.text }
    }

    /// Drops custom names whose raw label no longer appears after (re-)diarization so a stale
    /// "Speaker 2 = Alex" mapping never silently relabels a different voice.
    private static func pruningStaleSpeakerNames(_ transcript: Transcript) -> Transcript {
        guard let names = transcript.speakerNames, !names.isEmpty else { return transcript }
        let present = Set(transcript.orderedSpeakers)
        let kept = names.filter { present.contains($0.key) }
        guard kept.count != names.count else { return transcript }
        return Transcript(
            schemaVersion: transcript.schemaVersion,
            recordingId: transcript.recordingId,
            engine: transcript.engine,
            model: transcript.model,
            localeIdentifier: transcript.localeIdentifier,
            completedAt: transcript.completedAt,
            segments: transcript.segments,
            speakerNames: kept.isEmpty ? nil : kept
        )
    }

    // MARK: - Worker

    private func drainLoop() async {
        defer {
            workerLoopRunning = false
            isWorkerRunning = false
            activeAttempt = nil
            if activeDiarizationRecordingID == nil {
                clearStage()
            }
        }

        while needsAnotherDrain && !Task.isCancelled && !isTerminating {
            needsAnotherDrain = false
            while !Task.isCancelled && !isTerminating {
                await refreshEngines()
                do {
                    let recordings = try await repository.listRecordings(includeTrashed: false, includeTombstones: false)
                    let defaultID = settings.defaultEngineID
                    let allowAuto = supportsAutomaticQueue && settings.autoTranscribeOnThisMac
                    guard let attempt = try await queue.nextAttempt(
                        from: recordings,
                        defaultEngineID: defaultID,
                        includeAutomatic: allowAuto
                    ) else {
                        break
                    }

                    activeAttempt = attempt
                    await refreshPublishedQueueState()
                    await onQueueChanged()

                    let manifestLocaleID = recordings
                        .first { $0.id == attempt.key.recordingId }?
                        .manifest.localeIdentifier

                    // Consume transient overrides when the attempt starts (restored below if the attempt is
                    // released for resume, e.g. iOS background expiry).
                    let jobOverride = manualOverrides.removeValue(forKey: attempt.key)
                    let shouldDenoise = jobOverride?.denoise ?? settings.denoiseBeforeTranscription
                    let shouldDiarize = jobOverride?.diarize ?? settings.diarizeDuringTranscription
                    let denoiseQuality = settings.effectiveDenoiseQuality

                    var suspendedForBackgroundExpiry = false

                    #if os(macOS)
                    // Per-job userInitiated assertion: prevents App Nap AND short AC idle sleep while active,
                    // then lets the Mac sleep normally as soon as the job ends.
                    let activity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiated],
                        reason: "Transcribing Afterword recording \(attempt.key.recordingId.uuidString)"
                    )
                    defer { ProcessInfo.processInfo.endActivity(activity) }
                    #elseif os(iOS)
                    let app = UIApplication.shared
                    let currentAttemptID = attempt.attemptId
                    var bgTask = UIBackgroundTaskIdentifier.invalid
                    bgTask = app.beginBackgroundTask(withName: "Afterword Local Transcription") { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if self.activeTaskAttemptID == currentAttemptID {
                                self.activeCancel?()
                            }
                            if bgTask != .invalid {
                                app.endBackgroundTask(bgTask)
                                bgTask = .invalid
                            }
                        }
                    }
                    defer {
                        if bgTask != .invalid {
                            app.endBackgroundTask(bgTask)
                        }
                    }
                    #endif

                    let jobTask = Task<Transcript, Error> { @MainActor in
                        try await self.runPipeline(
                            attempt: attempt,
                            manifestLocaleID: manifestLocaleID,
                            shouldDenoise: shouldDenoise,
                            requireDenoise: jobOverride?.denoise == true,
                            denoiseQuality: denoiseQuality,
                            shouldDiarize: shouldDiarize
                        )
                    }

                    activeCancel = { jobTask.cancel() }
                    activeTaskAttemptID = attempt.attemptId

                    let result = await jobTask.result
                    activeCancel = nil
                    activeTaskAttemptID = nil
                    clearStage()

                    // Always clear any auto-download indicator once the job exits (success, cancel, or error).
                    clearAutoDownloadIndicators()
                    installedWhisperVariants = await modelStore.installedVariants()
                    installedParakeetVariants = await parakeetStore.installedVariants()
                    await refreshEnhancementModelState()

                    // Attempt fencing: discard result if recording was trashed/purged or replaced.
                    guard await queue.activeAttempt()?.attemptId == attempt.attemptId else {
                        log.info("Discarded stale transcription completion for \(attempt.key.recordingId)")
                        await refreshPublishedQueueState()
                        continue
                    }

                    switch result {
                    case .success(let transcript):
                        do {
                            try await repository.saveTranscript(transcript)
                            _ = try await queue.markCompleted(attemptId: attempt.attemptId)
                            log.info("Completed transcription for \(transcript.recordingId) via \(transcript.engine) (\(transcript.segments.count) segments)")
                            await refreshPublishedQueueState()
                            await onTranscriptSaved(transcript.recordingId, transcript.engine)
                        } catch {
                            _ = try? await queue.markFailed(
                                attemptId: attempt.attemptId,
                                kind: .failed,
                                message: error.localizedDescription
                            )
                            log.error("Failed saving transcript for \(attempt.key.recordingId): \(error)")
                        }

                    case .failure(let error):
                        if Self.isCancellation(error) {
                            // Attempt is still owned by this worker (e.g., iOS background time expired):
                            // release cleanly and preserve any manual retry so foreground resumes automatically.
                            _ = try? await queue.releaseActiveAttempt(
                                attemptId: attempt.attemptId,
                                preserveManualRetry: true
                            )
                            if attempt.isManualRetry, let jobOverride, manualOverrides[attempt.key] == nil {
                                manualOverrides[attempt.key] = jobOverride
                            }
                            suspendedForBackgroundExpiry = true
                            log.info("Transcription attempt \(attempt.attemptId) paused/cancelled cleanly; queued for resume")
                        } else {
                            let (kind, message) = Self.classifyFailure(error)
                            _ = try? await queue.markFailed(
                                attemptId: attempt.attemptId,
                                kind: kind,
                                message: message
                            )
                            log.warning("Transcription failed for \(attempt.key.recordingId) (\(kind.rawValue)): \(message)")
                        }
                        await refreshPublishedQueueState()
                        await onQueueChanged()
                    }
                    if suspendedForBackgroundExpiry {
                        break
                    }
                } catch {
                    log.error("Transcription queue loop error: \(error)")
                    break
                }
            }
        }
        await refreshPublishedQueueState()
        await onQueueChanged()
    }

    /// Noise cleaning (optional) → ASR → speaker identification (optional) for one attempt.
    /// Never mutates the archived audio: cleaning writes a temporary WAV that is deleted when this returns.
    private func runPipeline(
        attempt: TranscriptionAttempt,
        manifestLocaleID: String?,
        shouldDenoise: Bool,
        requireDenoise: Bool,
        denoiseQuality: DenoiseQuality,
        shouldDiarize: Bool
    ) async throws -> Transcript {
        let engine = try await registry.resolveEngine(requestedID: attempt.key.engineId)
        let explicitLocale = attempt.localeIdentifier.map(Locale.init(identifier:)) ?? settings.effectiveLocale
        let resolvedLocale: Locale?
        if let explicitLocale {
            resolvedLocale = explicitLocale
        } else if engine.descriptor.supportsAutomaticLanguageDetection {
            resolvedLocale = nil
        } else {
            resolvedLocale = manifestLocaleID.map(Locale.init(identifier:))
        }

        var workingAudioURL = attempt.audioURL
        var denoiseTempDirectory: URL?
        defer {
            if let denoiseTempDirectory {
                try? FileManager.default.removeItem(at: denoiseTempDirectory)
            }
        }

        // Stage 1: background noise cleaning on a temporary copy.
        if shouldDenoise {
            let token = beginStage("Cleaning background noise…", progress: 0)
            await prepareMemory(for: .denoiser)
            do {
                let cleaned = try await denoiseService.denoiseToTemporaryWAV(
                    from: attempt.audioURL,
                    quality: denoiseQuality,
                    downloadProgressHandler: denoiseAutoDownloadHandler(denoiseQuality, token: token),
                    processingProgressHandler: stageProgressHandler(token)
                )
                denoiseTempDirectory = cleaned.tempDirectoryURL
                workingAudioURL = cleaned.audioURL
            } catch let error where Self.isCancellation(error) || Task.isCancelled {
                throw TranscriptionError.cancelled
            } catch {
                if requireDenoise {
                    throw TranscriptionError.failed(
                        reason: "Background noise cleaning failed: \(error.localizedDescription)"
                    )
                }
                // Automatic global enhancement: never stall unattended transcription if noise cleaning fails.
                log.warning("Background noise cleaning failed for \(attempt.key.recordingId); transcribing original audio: \(error.localizedDescription)")
            }
            if downloadingDenoiseQuality != nil {
                downloadingDenoiseQuality = nil
                denoiseDownloadProgress = 0
            }
        }
        try Task.checkCancellation()

        // Stage 2 & 3: For Parakeet + diarization, run diarization first so we can align speakers at
        // word-level BEFORE grouping segments (splitting cleanly on every speaker turn boundary).
        if shouldDiarize, let parakeetEngine = engine as? ParakeetTranscriptionEngine {
            var turns: [DiarizedTurn] = []
            if !Task.isCancelled {
                let token = beginStage("Identifying speakers…", progress: 0)
                await prepareMemory(for: .diarizer)
                do {
                    turns = try await diarizerService.diarize(
                        audioURL: workingAudioURL,
                        downloadProgressHandler: diarizerAutoDownloadHandler(token: token),
                        processingProgressHandler: stageProgressHandler(token)
                    )
                    if turns.isEmpty {
                        log.info("Speaker identification found no speakers for \(attempt.key.recordingId)")
                    }
                } catch let error where Self.isCancellation(error) || Task.isCancelled {
                    throw TranscriptionError.cancelled
                } catch {
                    log.warning("Speaker identification failed for \(attempt.key.recordingId); continuing transcription without speakers: \(error.localizedDescription)")
                }
                if isDownloadingDiarizer {
                    isDownloadingDiarizer = false
                    diarizerDownloadProgress = 0
                }
            }
            try Task.checkCancellation()

            beginStage("Transcribing…", progress: nil)
            await prepareMemory(for: .parakeet)
            return try await parakeetEngine.transcribe(
                recordingId: attempt.key.recordingId,
                audioURL: workingAudioURL,
                locale: resolvedLocale,
                diarizedTurns: turns.isEmpty ? nil : turns
            )
        }

        // Stage 2: speech recognition (the denoiser is unloaded first on iPhone).
        beginStage("Transcribing…", progress: nil)
        await prepareMemory(for: Self.modelSlot(forEngineID: attempt.key.engineId))
        var transcript = try await engine.transcribe(
            recordingId: attempt.key.recordingId,
            audioURL: workingAudioURL,
            locale: resolvedLocale
        )

        // Stage 3: speaker identification. A finished transcript is NEVER discarded because this stage
        // failed or was cancelled (removal is still fenced by the caller via `attemptId`).
        if shouldDiarize && !transcript.segments.isEmpty && !Task.isCancelled {
            let token = beginStage("Identifying speakers…", progress: 0)
            await prepareMemory(for: .diarizer)
            do {
                let turns = try await diarizerService.diarize(
                    audioURL: workingAudioURL,
                    downloadProgressHandler: diarizerAutoDownloadHandler(token: token),
                    processingProgressHandler: stageProgressHandler(token)
                )
                if !turns.isEmpty {
                    let aligned = SpeakerAlignment.assignSpeakers(to: transcript.segments, turns: turns)
                    transcript = transcript.withSegments(aligned)
                } else {
                    log.info("Speaker identification found no speakers for \(attempt.key.recordingId)")
                }
            } catch let error where Self.isCancellation(error) || Task.isCancelled {
                log.info("Speaker identification cancelled for \(attempt.key.recordingId); keeping transcript without speakers")
            } catch {
                log.warning("Speaker identification failed for \(attempt.key.recordingId); keeping transcript without speakers: \(error.localizedDescription)")
            }
            if isDownloadingDiarizer {
                isDownloadingDiarizer = false
                diarizerDownloadProgress = 0
            }
        }
        return transcript
    }

    private func refreshPublishedQueueState() async {
        activeAttempt = await queue.activeAttempt()
        failures = await queue.allFailures()
        pendingManualRetries = await queue.pendingManualRetries()
    }

    private static func classifyFailure(_ error: Error) -> (TranscriptionFailureRecord.Kind, String) {
        if let txError = error as? TranscriptionError {
            switch txError {
            case .modelNotInstalled(let locale):
                return (.missingLanguageModel, "Speech model not installed for \(locale).")
            case .unsupportedLocale(let locale):
                return (.missingLanguageModel, "Locale '\(locale)' is not supported by this engine.")
            case .unreadableAudio(let reason):
                return (.unreadableAudio, reason)
            case .engineUnavailable(let reason):
                return (.engineUnavailable, reason)
            case .externalProcessFailed(let code, let stderr):
                return (.failed, stderr.isEmpty ? "Process exited with status \(code)." : stderr)
            case .externalOutputInvalid(let reason):
                return (.failed, reason)
            case .cancelled:
                return (.failed, "Cancelled.")
            case .failed(let reason):
                return (.failed, reason)
            }
        }
        return (.failed, error.localizedDescription)
    }
}
#endif
