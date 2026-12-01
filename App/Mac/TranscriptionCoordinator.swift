#if os(macOS)
import AfterwordCore
import AppKit
import Combine
import Foundation

/// Mac-only local transcription coordinator.
/// - Runs a persisted serial queue (`TranscriptionQueuePlanner`) across Apple Speech and MacWhisper (`mw`).
/// - Respects the per-Mac `Auto-transcribe on this Mac` toggle (manual retries still execute when OFF).
/// - Holds `ProcessInfo.processInfo.beginActivity(options: .userInitiated, ...)` strictly per job.
/// - Immediately cancels running child tasks/processes if a recording is trashed or purged.
/// - Releases active attempts cleanly on `applicationWillTerminate` without penalizing the crash counter.
@MainActor
final class TranscriptionCoordinator: ObservableObject {
    @Published private(set) var activeAttempt: TranscriptionAttempt?
    @Published private(set) var failures: [TranscriptionFailureRecord] = []
    @Published private(set) var pendingManualRetries: [PendingManualRetry] = []
    @Published private(set) var availableEngines: [TranscriptionEngineDescriptor] = []
    @Published private(set) var macWhisperInstalled = false
    @Published private(set) var macWhisperModels: [MacWhisperModel] = []
    @Published private(set) var isWorkerRunning = false

    private let repository: FileRecordingRepository
    private let queue: TranscriptionQueuePlanner
    private let settings: AfterwordSettings
    private let log: AppLog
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
        settings: AfterwordSettings,
        log: AppLog,
        onTranscriptSaved: @escaping @MainActor (UUID, String) async -> Void,
        onQueueChanged: @escaping @MainActor () async -> Void
    ) throws {
        self.repository = repository
        self.queue = try TranscriptionQueuePlanner(stateFileURL: stateFileURL)
        self.settings = settings
        self.log = log
        self.onTranscriptSaved = onTranscriptSaved
        self.onQueueChanged = onQueueChanged
    }

    deinit {
        activeCancel?()
    }

    func startup() async {
        do {
            if let interrupted = try await queue.recoverFromInterruptedLaunch() {
                log.warning("Recovered interrupted transcription attempt for \(interrupted.key.recordingId) (\(interrupted.key.engineId))")
            }
        } catch {
            log.error("Failed recovering transcription queue: \(error)")
        }
        await refreshEngines(discoverModels: true)
        await refreshPublishedQueueState()
        scheduleDrain()
    }

    func refreshEngines(discoverModels: Bool = true) async {
        let appleSpeech = AppleSpeechTranscriptionEngine()
        let runner = ProcessCommandRunner()
        let mwExecutable = CommandLineTranscriptionEngine.macWhisperDefaultExecutableURL
        let mwAvailable = await runner.isExecutableAvailable(at: mwExecutable)
        macWhisperInstalled = mwAvailable

        if discoverModels {
            if mwAvailable {
                let discovery = MacWhisperModelDiscovery(executableURL: mwExecutable, runner: runner)
                do {
                    macWhisperModels = try await discovery.installedModels()
                    log.info("Discovered \(macWhisperModels.count) MacWhisper local models")
                } catch {
                    log.warning("Could not list MacWhisper models: \(error.localizedDescription)")
                    macWhisperModels = []
                }
            } else {
                macWhisperModels = []
            }
        } else if !mwAvailable {
            macWhisperModels = []
        }

        let macWhisperEngine = CommandLineTranscriptionEngine.macWhisper(
            executableURL: mwExecutable,
            modelIdentifier: settings.effectiveMacWhisperModelID,
            outputFormat: .json,
            includeSpeakers: false,
            fallbackToSRTOnJSONFailure: true,
            runner: runner
        )

        var engines: [any TranscriptionEngine] = [appleSpeech]
        if mwAvailable {
            engines.append(macWhisperEngine)
        }
        let defaultID = settings.defaultEngineID
        registry = TranscriptionEngineRegistry(engines: engines, defaultEngineID: defaultID)
        availableEngines = await registry.availableDescriptors()
    }

    func requestManualTranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil
    ) async {
        await refreshEngines(discoverModels: false)
        do {
            try await queue.requestRetry(
                recordingId: recordingID,
                engineId: engineID,
                localeIdentifier: localeIdentifier
            )
            log.info("Queued manual transcription for \(recordingID) via \(engineID)")
            await refreshPublishedQueueState()
            scheduleDrain()
        } catch {
            log.error("Failed queuing manual transcription: \(error)")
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
                await refreshEngines(discoverModels: false)
                do {
                    let recordings = try await repository.listRecordings(includeTrashed: false, includeTombstones: false)
                    let defaultID = settings.defaultEngineID
                    guard let attempt = try await queue.nextAttempt(
                        from: recordings,
                        defaultEngineID: defaultID,
                        includeAutomatic: settings.autoTranscribeOnThisMac
                    ) else {
                        break
                    }

                    activeAttempt = attempt
                    await refreshPublishedQueueState()
                    await onQueueChanged()

                    // Per-job userInitiated assertion: prevents App Nap AND short AC idle sleep while active,
                    // then lets the Mac sleep normally as soon as the job ends.
                    let activity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiated],
                        reason: "Transcribing Afterword recording \(attempt.key.recordingId.uuidString)"
                    )
                    defer { ProcessInfo.processInfo.endActivity(activity) }

                    let jobTask = Task<Transcript, Error> {
                        let engine = try await self.registry.resolveEngine(requestedID: attempt.key.engineId)
                        let locale = attempt.localeIdentifier.map(Locale.init(identifier:)) ?? self.settings.effectiveLocale
                        return try await engine.transcribe(
                            recordingId: attempt.key.recordingId,
                            audioURL: attempt.audioURL,
                            locale: locale
                        )
                    }

                    activeCancel = { jobTask.cancel() }
                    activeTaskAttemptID = attempt.attemptId

                    let result = await jobTask.result
                    activeCancel = nil
                    activeTaskAttemptID = nil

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
                            log.info("Transcription attempt \(attempt.attemptId) cancelled")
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
                return (.failed, stderr.isEmpty ? "CLI exited with status \(code)." : stderr)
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
