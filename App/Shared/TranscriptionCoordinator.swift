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
/// - On macOS: supports automatic background hub transcription (`Auto-transcribe on this Mac`), per-job
///   `ProcessInfo.beginActivity(options: .userInitiated)`, and graceful quit via `applicationShouldTerminate`.
/// - On iOS: runs user-initiated **Transcribe Now** / **Re-transcribe** requests locally on-device with
///   built-in Apple Speech (iOS 26+), Parakeet CoreML, or WhisperKit CoreML, wrapped in a `UIBackgroundTask`.
@MainActor
final class TranscriptionCoordinator: ObservableObject {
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

    private let repository: FileRecordingRepository
    private let queue: TranscriptionQueuePlanner
    private let settings: AfterwordSettings
    private let modelStore: WhisperKitModelStore
    private let parakeetStore: ParakeetModelStore
    private let log: AppLog
    private let supportsAutomaticQueue: Bool
    private let onTranscriptSaved: @MainActor (UUID, String) async -> Void
    private let onQueueChanged: @MainActor () async -> Void

    private var registry = TranscriptionEngineRegistry()
    nonisolated(unsafe) private var activeCancel: (() -> Void)?
    private var activeTaskAttemptID: UUID?
    private var workerLoopRunning = false
    private var needsAnotherDrain = false
    private var isTerminating = false

    init(
        repository: FileRecordingRepository,
        stateFileURL: URL,
        modelsRootURL: URL,
        parakeetModelsRootURL: URL,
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
        self.settings = settings
        self.supportsAutomaticQueue = supportsAutomaticQueue
        self.log = log
        self.onTranscriptSaved = onTranscriptSaved
        self.onQueueChanged = onQueueChanged
    }

    deinit {
        activeCancel?()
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

    var isDownloadingAnyModel: Bool {
        downloadingWhisperVariant != nil || downloadingParakeetVariant != nil
    }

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
                    self?.whisperDownloadProgress = fraction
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
                    self?.parakeetDownloadProgress = fraction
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

    func requestManualTranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil
    ) async {
        await refreshEngines()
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
            log.error("Failed queuing local transcription: \(error)")
        }
    }

    func handleRecordingRemoved(recordingID: UUID) async {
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
        activeAttempt != nil || activeCancel != nil
    }

    func prepareForGracefulTermination() async {
        isTerminating = true
        activeCancel?()
        activeCancel = nil
        activeTaskAttemptID = nil
        try? await queue.releaseActiveAttemptForGracefulShutdown()
        activeAttempt = nil
    }

    func failure(for recordingID: UUID, engineID: String? = nil) -> TranscriptionFailureRecord? {
        if let engineID {
            return failures.first { $0.key.recordingId == recordingID && $0.key.engineId == engineID }
        }
        return failures.first { $0.key.recordingId == recordingID }
    }

    private func drainLoop() async {
        defer {
            workerLoopRunning = false
            isWorkerRunning = false
            activeAttempt = nil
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

                    let jobTask = Task<Transcript, Error> {
                        let engine = try await self.registry.resolveEngine(requestedID: attempt.key.engineId)
                        let explicitLocale = attempt.localeIdentifier.map(Locale.init(identifier:)) ?? self.settings.effectiveLocale
                        let resolvedLocale: Locale?
                        if let explicitLocale {
                            resolvedLocale = explicitLocale
                        } else if engine.descriptor.supportsAutomaticLanguageDetection {
                            resolvedLocale = nil
                        } else {
                            resolvedLocale = manifestLocaleID.map(Locale.init(identifier:))
                        }
                        return try await engine.transcribe(
                            recordingId: attempt.key.recordingId,
                            audioURL: attempt.audioURL,
                            locale: resolvedLocale
                        )
                    }

                    activeCancel = { jobTask.cancel() }
                    activeTaskAttemptID = attempt.attemptId

                    let result = await jobTask.result
                    activeCancel = nil
                    activeTaskAttemptID = nil

                    // Always clear any auto-download indicator once the job exits (success, cancel, or error).
                    if downloadingWhisperVariant != nil {
                        downloadingWhisperVariant = nil
                        whisperDownloadProgress = 0
                    }
                    if downloadingParakeetVariant != nil {
                        downloadingParakeetVariant = nil
                        parakeetDownloadProgress = 0
                    }
                    installedWhisperVariants = await modelStore.installedVariants()
                    installedParakeetVariants = await parakeetStore.installedVariants()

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
                        if error is CancellationError || (error as? TranscriptionError) == .cancelled {
                            // Attempt is still owned by this worker (e.g., iOS background time expired):
                            // release cleanly and preserve any manual retry so foreground resumes automatically.
                            _ = try? await queue.releaseActiveAttempt(
                                attemptId: attempt.attemptId,
                                preserveManualRetry: true
                            )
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
