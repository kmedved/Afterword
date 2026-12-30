#if !os(watchOS)
import AfterwordCore
import AVFoundation
import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

/// A model Settings downloads and removes.
enum LocalModel: Hashable {
    case speech(ASRModelRef)
    case noiseCleaner(DenoiseQuality)
    case speakers

    /// For the iPhone's keyboard (in the keyboard and the warm session), in the App Group.
    static let cohereNano = speech(.cohere(CohereModelCatalog.cohereNanoID))

    /// Models of one engine, or of one helper: they share an error message, and replace each other in memory.
    enum Family: Hashable {
        case engine(String), noiseCleaner, speakers
    }

    static let families: [Family] = [
        .engine(WhisperModelCatalog.engineID), .engine(ParakeetModelCatalog.engineID), .engine(CohereModelCatalog.engineID),
        .noiseCleaner, .speakers,
    ]

    var family: Family {
        switch self {
        case .speech(let ref): .engine(ref.engine)
        case .noiseCleaner: .noiseCleaner
        case .speakers: .speakers
        }
    }

    /// For the log.
    var name: String {
        switch self {
        case .speech(let ref): ref.key
        case .noiseCleaner(let quality): "noise cleaner \(quality.rawValue)"
        case .speakers: "speaker identification"
        }
    }
}

/// Local on-device transcription coordinator shared across macOS and iOS.
/// - Runs a persisted serial queue (`TranscriptionQueuePlanner`) across **Apple Speech**, **Built-in Parakeet (FluidAudio)**,
///   and **Built-in Whisper (WhisperKit)**.
/// - Optional per-job pipeline stages: **background noise cleaning** (LocalVQE, on a temporary copy — the archived
///   audio is never modified) before ASR, and **speaker identification** (offline diarization) after ASR.
/// - A recorded call goes through once per channel, in one attempt with one engine, so the transcript says who spoke
///   (`CallTranscript`).
/// - On macOS: supports automatic background hub transcription (`Auto-transcribe on this Mac`), per-job
///   `ProcessInfo.beginActivity(options: .userInitiated)`, and graceful quit via `applicationShouldTerminate`.
/// - On iOS: runs user-initiated **Transcribe Now** / **Re-transcribe** requests locally on-device wrapped in a
///   `UIBackgroundTask`, keeps at most one ML model resident at a time, and unloads models on memory warnings.
@MainActor
@Observable
final class TranscriptionCoordinator {
    enum SpeakerIdentificationError: LocalizedError {
        case alreadyRunning
        case transcriptionInProgress
        case emptyTranscript
        case noSpeakersDetected
        case transcriptChanged
        case modelDownloadInProgress
        case callPreviewPending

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
            case .modelDownloadInProgress:
                return "Wait for the model download in Settings to finish before identifying speakers."
            case .callPreviewPending:
                return "Wait for per-channel call transcription to finish before identifying speakers."
            }
        }
    }

    /// Pass as `localeIdentifier` to request engine auto-detection explicitly, instead of `nil`, which means
    /// "use the Default language from Settings".
    nonisolated static let automaticLocaleIdentifier = "auto"

    enum TranscriptSaveReason: Sendable {
        case firstTranscription
        case update
    }

    /// Shown when an optional enhancement (noise cleaning) couldn't run and the original audio was used.
    struct EnhancementFallbackNotice: Equatable, Sendable {
        let recordingID: UUID
        let engineID: String
        let message: String
        let date: Date
    }

    private(set) var activeAttempt: TranscriptionAttempt?
    private(set) var failures: [TranscriptionFailureRecord] = []
    private(set) var pendingManualRetries: [PendingManualRetry] = []
    /// Every model on this device. Written one family at a time (`refreshInstalledModels`).
    private(set) var installedModels: Set<LocalModel> = []
    /// The model Settings is downloading, one at a time, and the share of it that is here.
    private(set) var downloadingModel: LocalModel?
    private(set) var downloadProgress: Double = 0
    /// Why the last download or removal in a family failed.
    private(set) var modelErrors: [LocalModel.Family: String] = [:]
    #if os(iOS)
    /// Cohere Nano is downloaded and checked: unpacking and compiling.
    private(set) var isPreparingCohereNano = false
    /// Cohere Nano's runtime for warm-session dictations: loaded at the first one and kept until
    /// another model loads (`prepareMemory`) or a memory warning.
    private var cohereNanoRuntime: CohereNanoRunner?
    #endif
    private(set) var isWorkerRunning = false

    // Pipeline stage reporting (noise cleaning → transcription → speaker identification).
    private(set) var activeStageDescription: String?
    private(set) var activeStageProgress: Double?

    /// The recording whose speakers are being identified on their own, after its transcription.
    private(set) var activeDiarizationRecordingID: UUID?
    private(set) var lastEnhancementFallback: EnhancementFallbackNotice?

    /// Per-job choices captured when a manual request is queued, so later Settings changes (or the per-recording
    /// "Clean noise" checkbox on another recording) never alter an already-queued job.
    private struct ManualOverride {
        var denoise: Bool?
        var diarize: Bool?
        /// True only when the caller explicitly demanded noise cleaning: a cleaning failure then fails the job.
        var requireDenoise: Bool = false
    }

    /// Keeps the app running while a job uses a model: on a Mac no App Nap, and no idle sleep until the job ends; on
    /// iPhone background time, and `onExpiration` when that runs out.
    @MainActor
    private final class RunningJob {
        #if os(macOS)
        private let activity: any NSObjectProtocol

        init(_ reason: String, onExpiration: @escaping @MainActor () -> Void) {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: reason)
        }

        func end() { ProcessInfo.processInfo.endActivity(activity) }
        #else
        private var id = UIBackgroundTaskIdentifier.invalid

        init(_ reason: String, onExpiration: @escaping @MainActor () -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: reason) {
                // Runs on the main thread; cancel and end the task synchronously or iOS terminates the app.
                MainActor.assumeIsolated {
                    onExpiration()
                    self.end()
                }
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        #endif
    }

    private let repository: FileRecordingRepository
    private var queue: TranscriptionQueuePlanner
    private let settings: AfterwordSettings
    private let modelStore: WhisperKitModelStore
    private let parakeetStore: ParakeetModelStore
    #if os(macOS)
    private let cohereStore: CohereModelStore
    #endif
    private let denoiseService: AudioDenoiseService
    private let diarizerService: SpeakerDiarizationService
    let ownerVoice: OwnerVoice
    private let log: AppLog
    private let supportsAutomaticQueue: Bool
    /// Where the Private section's recordings are opened while they are worked on. Nil in the library's own coordinator.
    private let openedFiles: URL?
    private var isPrivate: Bool { openedFiles != nil }
    private let onTranscriptSaved: @MainActor (UUID, String, TranscriptSaveReason) async -> Void

    private var registry = TranscriptionEngineRegistry()
    @ObservationIgnored nonisolated(unsafe) private var activeCancel: (() -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var activeDiarizationCancel: (() -> Void)?
    private var activeTaskAttemptID: UUID?
    private var workerLoopRunning = false
    private var needsAnotherDrain = false
    private var isTerminating = false
    /// Drains are held until `startup()` has recovered an interrupted attempt from the previous launch;
    /// otherwise a job that crashed the last launch could run again without its crash being counted.
    private var hasStartedUp = false
    /// The recovery couldn't be saved (disk full). The next request for work tries it again.
    private var startupNeedsRetry = false
    /// Set by the iOS background-task expiration handler for the current job. Optional speaker identification
    /// may swallow the cancellation and still return a transcript; the queue must stop regardless.
    private var didExpireBackgroundTime = false
    /// Transient per-job denoise/diarize overrides for manual requests (never persisted).
    private var manualOverrides: [TranscriptionJobKey: ManualOverride] = [:]
    /// Monotonic token so late progress callbacks from a finished stage never overwrite a newer stage.
    private var stageToken: UInt64 = 0
    private var stageBaseDescription: String?
    private var stageProcessingStarted = false
    /// Token of the current "Transcribing…" stage, which mirrors Whisper/Parakeet first-use model downloads.
    private var transcribeStageToken: UInt64?
    /// Recent failed automatic noise-cleaner downloads (e.g. offline), so each job doesn't wait on the network again.
    private var denoiseAutoDownloadFailedAt: [DenoiseQuality: Date] = [:]
    private static let denoiseDownloadRetryInterval: TimeInterval = 10 * 60
    private var cancellables: Set<AnyCancellable> = []
    /// The library's coordinator and the Private section's share the models. They take turns, one job each: an iPhone keeps
    /// one model resident at a time, and on a Mac neither should wait for all of the other's work.
    @ObservationIgnored private weak var neighbour: TranscriptionCoordinator?
    /// The queue is working through its jobs.
    private var hasTurn = false
    /// The other one stood aside and goes on when this one is done with its model.
    private var neighbourWaits = false

    /// Without a `stateFileURL` the queue lives in memory and nothing is drained, until `openQueue` and `startup()`.
    init(
        repository: FileRecordingRepository,
        stateFileURL: URL?,
        modelsRootURL: URL,
        parakeetModelsRootURL: URL,
        cohereModelsRootURL: URL? = nil,
        denoiseModelsRootURL: URL,
        diarizerModelsRootURL: URL,
        settings: AfterwordSettings,
        supportsAutomaticQueue: Bool,
        log: AppLog,
        onTranscriptSaved: @escaping @MainActor (UUID, String, TranscriptSaveReason) async -> Void
    ) throws {
        self.repository = repository
        self.queue = try TranscriptionQueuePlanner(stateFileURL: stateFileURL)
        self.modelStore = WhisperKitModelStore(modelsRootURL: modelsRootURL, log: log)
        #if os(iOS)
        let shouldMirrorSharedSpeech = SharedSpeechModels.parakeetRoot?.standardizedFileURL == parakeetModelsRootURL.standardizedFileURL
        self.parakeetStore = ParakeetModelStore(
            modelsRootURL: parakeetModelsRootURL,
            log: log,
            mirrorToSharedSpeech: shouldMirrorSharedSpeech
        )
        #else
        self.parakeetStore = ParakeetModelStore(modelsRootURL: parakeetModelsRootURL, log: log)
        #endif
        #if os(macOS)
        let resolvedCohereRoot = cohereModelsRootURL
            ?? modelsRootURL.deletingLastPathComponent().appendingPathComponent("Cohere", isDirectory: true)
        self.cohereStore = CohereModelStore(modelsRootURL: resolvedCohereRoot, quantizedUpgrade: CohereModelStore.appDefaultPolicy, log: log)
        #endif
        self.denoiseService = AudioDenoiseService(modelsRootURL: denoiseModelsRootURL, log: log)
        self.diarizerService = SpeakerDiarizationService(modelsRootURL: diarizerModelsRootURL, log: log)
        self.ownerVoice = OwnerVoice(library: repository, diarizer: diarizerService, settings: settings, log: log)
        self.settings = settings
        self.supportsAutomaticQueue = supportsAutomaticQueue
        self.openedFiles = nil
        self.log = log
        self.onTranscriptSaved = onTranscriptSaved
        // Seed installed Parakeet variants synchronously from disk so cold-launch keyboard warm
        // session handoffs never falsely reject an installed model before async startup completes.
        self.installedModels = Set(parakeetStore.installedVariantsForDictation().map { .speech(.parakeet($0)) })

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

    /// The Private section's, for as long as it is unlocked: a queue of its own over the library's models and settings. On
    /// every device it transcribes by itself what has no transcript yet.
    init(
        privateRecordings: FileRecordingRepository,
        stateFileURL: URL,
        openedFiles: URL,
        beside library: TranscriptionCoordinator,
        onTranscriptSaved: @escaping @MainActor (UUID, String, TranscriptSaveReason) async -> Void
    ) throws {
        repository = privateRecordings
        queue = try TranscriptionQueuePlanner(stateFileURL: stateFileURL)
        modelStore = library.modelStore
        parakeetStore = library.parakeetStore
        #if os(macOS)
        cohereStore = library.cohereStore
        #endif
        denoiseService = library.denoiseService
        diarizerService = library.diarizerService
        ownerVoice = library.ownerVoice
        settings = library.settings
        supportsAutomaticQueue = true
        self.openedFiles = openedFiles
        log = library.log
        self.onTranscriptSaved = onTranscriptSaved
        installedModels = library.installedModels
        neighbour = library
        library.neighbour = self
    }

    deinit {
        activeCancel?()
        activeDiarizationCancel?()
    }

    /// This one is using a model, or is about to: the other waits.
    private var isBusyWithModel: Bool {
        #if os(iOS)
        if isWarmDictationRunning || isUsingDiarizer || isDownloadingAnyModel { return true }
        #endif
        return hasTurn
    }

    private func wakeNeighbour() {
        guard neighbourWaits, !isBusyWithModel else { return }
        neighbourWaits = false
        neighbour?.scheduleDrain()
    }

    #if os(iOS)
    enum WarmDictationError: LocalizedError, Equatable {
        /// A library transcription, speaker identification, or model download is running; the
        /// keyboard's dictation never waits behind it (or loads a second model beside it).
        case libraryBusy
        case modelNotInstalled
        case cohereNanoNotInstalled
        /// Too little memory left to load Cohere Nano now.
        case cohereNanoShortOfMemory

        var errorDescription: String? {
            switch self {
            case .libraryBusy: "Afterword is busy transcribing; try again shortly"
            case .modelNotInstalled: WarmDictationPolicy.parakeetMissingMessage
            case .cohereNanoNotInstalled: WarmDictationPolicy.cohereNanoMissingMessage
            case .cohereNanoShortOfMemory: "Not enough memory for Cohere Nano; close other apps and try again"
            }
        }
    }

    /// A keyboard warm-session dictation is being transcribed. Meanwhile nothing else loads a model beside it (the
    /// library queue, speaker identification, and Settings' downloads, which load what they download).
    private(set) var isWarmDictationRunning = false
    /// The queue stood aside for a warm dictation and drains again when it's done.
    private var drainDeferredForWarmDictation = false

    /// A transcription, speaker identification or keyboard dictation is using a model. iPhone keeps one resident at a
    /// time, so nothing else may load or download one now.
    private var isModelInUse: Bool {
        activeAttempt != nil || isWorkerRunning || isUsingDiarizer || isWarmDictationRunning
            || neighbour?.isBusyWithModel == true
    }

    /// Runs a warm-session dictation, admitted like any other model use on iPhone: it fails fast (never queues) while
    /// another model is in use or being downloaded, and the library queue waits while it runs.
    private func runWarmDictation<Result: Sendable>(_ transcribe: () async throws -> Result) async throws -> Result {
        guard !isModelInUse, !isDownloadingAnyModel else { throw WarmDictationError.libraryBusy }
        isWarmDictationRunning = true
        defer {
            isWarmDictationRunning = false
            if drainDeferredForWarmDictation {
                drainDeferredForWarmDictation = false
                scheduleDrain()
            }
            wakeNeighbour()
        }
        return try await transcribe()
    }

    /// Transcribes a keyboard warm-session dictation with Parakeet, after unloading WhisperKit, the noise cleaner, and
    /// the diarizer, so only one model is ever resident.
    func transcribeWarmDictationWithParakeet(audioURL: URL, locale: Locale, variant: String) async throws -> Transcript {
        try await runWarmDictation {
            // Re-check disk completeness so a damaged/removed bundle fails fast instead of triggering a download.
            await refreshInstalledModels(.engine(ParakeetModelCatalog.engineID))
            guard installedModels.contains(.speech(.parakeet(variant))) else { throw WarmDictationError.modelNotInstalled }
            await prepareMemory(for: .engine(ParakeetModelCatalog.engineID))
            return try await parakeetStore.transcribe(recordingId: UUID(), audioURL: audioURL, locale: locale, variant: variant)
        }
    }

    /// Transcribes a keyboard warm-session dictation with Cohere Nano (English), never substituting another engine.
    /// The runtime loads from the App Group at the first dictation (when there is room) and stays for the next ones.
    /// Returns the raw text.
    func transcribeWarmDictationWithCohereNano(audioURL: URL, verbatim: Bool) async throws -> String {
        try await runWarmDictation {
            guard let installed = CohereNanoModelStore.installed() else {
                await refreshInstalledModels(.engine(CohereModelCatalog.engineID))
                throw WarmDictationError.cohereNanoNotInstalled
            }
            await prepareMemory(for: .engine(CohereModelCatalog.engineID))
            let runtime: CohereNanoRunner
            if let cached = cohereNanoRuntime {
                runtime = cached
            } else {
                guard CohereNanoKeyboardPolicy.hasRoomToLoadInApp(available: CohereNanoModelStore.availableMemory) else {
                    log.warning("Cohere Nano not loaded for dictation: \(CohereNanoModelStore.availableMemory >> 20) MB available")
                    throw WarmDictationError.cohereNanoShortOfMemory
                }
                let started = Date()
                runtime = try await Task.detached(priority: .userInitiated) {
                    try CohereNanoRunner(installed: installed)
                }.value
                cohereNanoRuntime = runtime
                log.info(String(format: "Cohere Nano loaded for dictation in %.1f s", Date().timeIntervalSince(started)))
            }
            return try await Task.detached(priority: .userInitiated) {
                try runtime.transcribe(audioURL: audioURL, verbatim: verbatim)
            }.value
        }
    }
    #endif

    var isAppleSpeechSupportedOnDevice: Bool {
        if #available(macOS 26.0, iOS 26.0, *) {
            return true
        }
        return false
    }

    /// Reads the saved queue once this copy owns the library. Read earlier, it could name a job the copy that owned it
    /// was still running, and `startup()` would count that as a crash.
    func openQueue(at stateFileURL: URL) {
        do {
            queue = try TranscriptionQueuePlanner(stateFileURL: stateFileURL)
        } catch {
            log.error("Failed opening the transcription queue: \(error)")
        }
    }

    func startup() async {
        guard !hasStartedUp else {
            scheduleDrain()
            return
        }
        do {
            if let interrupted = try await queue.recoverFromInterruptedLaunch() {
                log.warning("Recovered interrupted transcription attempt for \(interrupted.key.recordingId) (\(interrupted.key.engineId))")
            }
            hasStartedUp = true
        } catch {
            log.error("Failed recovering transcription queue; nothing is transcribed until it can be saved: \(error)")
        }
        await refreshEngines()
        await refreshPublishedQueueState()
        if hasStartedUp { scheduleDrain() } else { startupNeedsRetry = true }
    }

    func clearEnhancementFallbackNotice() {
        lastEnhancementFallback = nil
    }

    func refreshEngines() async {
        await refreshInstalledModels()
        #if os(iOS)
        cohereNanoRuntime = nil
        #endif

        func engine<Store: LocalModelStore>(_ store: Store, _ name: String) -> LocalModelEngine<Store> {
            let variant = modelInUse(Store.catalog.engineID).variant ?? ""
            return LocalModelEngine(modelVariant: variant, modelStore: store) { [weak self] _, fraction in
                // A job's first-use download is shown in the job's own stage, never in the Settings indicators,
                // so a late callback can't leave Settings stuck showing a download.
                Task { @MainActor [weak self] in
                    self?.reportTranscribeStageDownload(label: "\(name) model", fraction: fraction)
                }
            }
        }
        var engines: [any TranscriptionEngine] = []
        if #available(macOS 26.0, iOS 26.0, *) {
            engines.append(AppleSpeechTranscriptionEngine())
        }
        engines.append(engine(parakeetStore, "Parakeet"))
        #if os(macOS)
        engines.append(engine(cohereStore, "Cohere"))
        #endif
        engines.append(engine(modelStore, "Whisper"))
        registry = TranscriptionEngineRegistry(engines: engines, defaultEngineID: resolvedDefaultEngineID)
    }

    /// The engines that transcribe recordings with downloaded models, the most accurate first.
    #if os(macOS)
    static let downloadedEngineIDs = [CohereModelCatalog.engineID, ParakeetModelCatalog.engineID, WhisperModelCatalog.engineID]
    #else
    static let downloadedEngineIDs = [ParakeetModelCatalog.engineID, WhisperModelCatalog.engineID]
    #endif

    /// Concrete engine ID to use when transcribing with the user's configured default.
    /// Explicit choices stay strict (Invariant #5); `"auto"` picks the highest-quality local engine
    /// already installed on this device so zero manual switching is needed after a download.
    var resolvedDefaultEngineID: String {
        let configured = settings.defaultEngineID
        guard configured == AfterwordSettings.automaticEngineID else {
            return configured
        }
        if let best = Self.downloadedEngineIDs.first(where: { !installedVariants($0).isEmpty }) {
            return best
        }
        if isAppleSpeechSupportedOnDevice {
            return AfterwordFormatters.appleSpeechEngineID
        }
        return ParakeetModelCatalog.engineID
    }

    /// The model `engineID` runs. In Automatic, a selected one that isn't installed gives way to the best installed one
    /// (catalog order), so an engine Automatic picked because some variant is installed never downloads a different one.
    /// Explicit engine choices keep the selected model.
    func modelInUse(_ engineID: String) -> ASRModelRef {
        let selected = settings.selectedModel(engineID)
        guard settings.defaultEngineID == AfterwordSettings.automaticEngineID, !installedModels.contains(.speech(selected)) else {
            return selected
        }
        return ASRModelRef.allShipped.first { $0.engine == engineID && installedModels.contains(.speech($0)) } ?? selected
    }

    // MARK: - Models on this device

    var isDownloadingAnyModel: Bool { downloadingModel != nil }

    func installedVariants(_ engineID: String) -> Set<String> {
        Set(installedModels.compactMap { model in
            if case .speech(let ref) = model, ref.engine == engineID { ref.variant } else { nil }
        })
    }

    private func refreshInstalledModels() async {
        for family in LocalModel.families { await refreshInstalledModels(family) }
    }

    private func refreshInstalledModels(_ family: LocalModel.Family) async {
        let installed: Set<LocalModel>
        switch family {
        case .engine(WhisperModelCatalog.engineID):
            installed = Set(await modelStore.installedVariants().map { .speech(.whisper($0)) })
        case .engine(ParakeetModelCatalog.engineID):
            installed = Set(await parakeetStore.installedVariants().map { .speech(.parakeet($0)) })
        case .engine:
            #if os(macOS)
            installed = Set(await cohereStore.installedVariants().map { .speech(.cohere($0)) })
            #else
            installed = CohereNanoModelStore.isInstalled() ? [.cohereNano] : []
            if installed.isEmpty { cohereNanoRuntime = nil }
            #endif
        case .noiseCleaner:
            installed = Set(await denoiseService.installedQualities().map { .noiseCleaner($0) })
        case .speakers:
            installed = await diarizerService.isModelInstalled() ? [.speakers] : []
        }
        installedModels = installedModels.filter { $0.family != family }.union(installed)
    }

    /// Downloads a model for Settings, one at a time. Returns false when it's worth trying again later: something else
    /// was running, or the download was cut short (it goes on from there).
    @discardableResult
    func download(_ model: LocalModel) async -> Bool {
        guard !isDownloadingAnyModel else { return false }
        #if os(iOS)
        // What is downloaded is also loaded or compiled, so never beside a model in use.
        guard !isModelInUse else {
            modelErrors[model.family] = "Wait for the current transcription, speaker identification, or dictation to finish."
            return false
        }
        #endif
        // Reserve the busy state before the first suspension so a second tap can't start a parallel download.
        modelErrors[model.family] = nil
        downloadingModel = model
        downloadProgress = 0
        defer {
            downloadingModel = nil
            downloadProgress = 0
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            wakeNeighbour()
            scheduleDrain()
        }
        await prepareMemory(for: model.family)
        var isSettled = true
        do {
            try await install(model) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingModel == model else { return }
                    self.downloadProgress = max(self.downloadProgress, fraction)
                }
            }
        } catch {
            isSettled = !PinnedModelInstaller.isDownloadFailure(error) && !(error is CancellationError)
            modelErrors[model.family] = "Download failed: \(error.localizedDescription)"
            #if os(iOS)
            if model == .cohereNano {
                modelErrors[model.family] = PinnedModelInstaller.isDownloadFailure(error)
                    ? "Cohere Nano didn't download. Check your connection and try again."
                    : error.localizedDescription
            }
            #endif
            log.error("Model download failed for \(model.name): \(error)")
        }
        await refreshInstalledModels(model.family)
        return isSettled
    }

    private func install(_ model: LocalModel, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch model {
        case .speech(let ref):
            let variant = ref.variant ?? ""
            switch ref.engine {
            case WhisperModelCatalog.engineID:
                _ = try await modelStore.downloadModel(variant: variant, progressHandler: progress)
            case ParakeetModelCatalog.engineID:
                _ = try await parakeetStore.downloadModel(variant: variant, progressHandler: progress)
                #if os(iOS)
                // The keyboard may try a load or transcription it set aside, with this copy.
                SharedSpeechModels.parakeetLoadGuard(variant: variant)?.forget()
                SharedSpeechModels.parakeetTranscriptionGuard(variant: variant)?.forget()
                #endif
            default:
                #if os(macOS)
                _ = try await cohereStore.downloadModel(variant: variant, progressHandler: progress)
                #else
                try await installCohereNano(progress: progress)
                #endif
            }
        case .noiseCleaner(let quality):
            try await denoiseService.downloadModel(quality: quality, progressHandler: progress)
            #if os(iOS)
            // `downloadModel` leaves the model loaded; don't keep it resident on iPhone until a job needs it.
            await denoiseService.unloadCachedManager()
            #endif
        case .speakers:
            try await diarizerService.downloadModels(progressHandler: progress)
            #if os(iOS)
            await diarizerService.unloadCachedModels()
            #endif
        }
    }

    #if os(iOS)
    /// Downloads Cohere Nano into the App Group (verified, unpacked, compiled for the Neural Engine, then marked
    /// complete), for the keyboard and the warm session.
    private func installCohereNano(progress: @escaping @Sendable (Double) -> Void) async throws {
        defer { isPreparingCohereNano = false }
        // The copy loaded now, if any, is the one being replaced.
        cohereNanoRuntime = nil
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                if self?.downloadingModel == .cohereNano { self?.isPreparingCohereNano = true }
            }
        }
        _ = try await Task.detached(priority: .utility) {
            try await CohereNanoInstaller.install(progress: progress, preparing: onPreparing)
        }.value
        // The keyboard may try a load (or a transcription) it set aside, with this copy.
        CohereNanoModelStore.keyboardLoadGuard()?.forget()
        CohereNanoModelStore.keyboardTranscriptionGuard()?.forget()
        log.info("Cohere Nano installed in the App Group")
        let log = self.log
        Task.detached(priority: .utility) {
            await SharedSpeechModels.parakeetMirror.mirrorCohereNano(log: log)
        }
    }
    #endif

    #if os(macOS)
    /// Called before a speech model is removed, so Mac dictation releases its own copy first. Returning false refuses
    /// the removal (a dictation is using it).
    var willRemoveModel: (@MainActor (ASRModelRef) async -> Bool)?
    #endif

    func remove(_ model: LocalModel) async {
        modelErrors[model.family] = nil
        #if os(macOS)
        if case .speech(let ref) = model, let willRemoveModel, await willRemoveModel(ref) == false {
            modelErrors[model.family] = "Dictation is using this model right now. Try again when it finishes."
            return
        }
        #endif
        do {
            switch model {
            case .speech(let ref):
                let variant = ref.variant ?? ""
                switch ref.engine {
                case WhisperModelCatalog.engineID: try await modelStore.removeModel(variant: variant)
                case ParakeetModelCatalog.engineID: try await parakeetStore.removeModel(variant: variant)
                default:
                    #if os(macOS)
                    try await cohereStore.removeModel(variant: variant)
                    #endif
                }
            case .noiseCleaner(let quality): try await denoiseService.removeModel(quality: quality)
            case .speakers: try await diarizerService.removeModels()
            }
        } catch {
            modelErrors[model.family] = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing \(model.name): \(error)")
        }
        await refreshInstalledModels(model.family)
    }

    /// Releases every idle cached model (WhisperKit, Parakeet, noise cleaner, diarizer).
    /// Each store refuses to unload a model that an in-flight job is still using.
    func unloadAllCachedModels() async {
        await modelStore.unloadCachedPipeline()
        await parakeetStore.unloadCachedManager()
        #if os(macOS)
        await cohereStore.unloadCachedRunner()
        #endif
        #if os(iOS)
        // A dictation transcribing now keeps its own reference until it finishes.
        cohereNanoRuntime = nil
        #endif
        await denoiseService.unloadCachedManager()
        await diarizerService.unloadCachedModels()
    }

    /// iOS: keep at most one ML model resident by unloading every other idle model before a stage loads its own.
    /// macOS: no-op (models stay warm for the hub queue).
    private func prepareMemory(for family: LocalModel.Family) async {
        #if os(iOS)
        if family != .engine(WhisperModelCatalog.engineID) { await modelStore.unloadCachedPipeline() }
        if family != .engine(ParakeetModelCatalog.engineID) { await parakeetStore.unloadCachedManager() }
        if family != .engine(CohereModelCatalog.engineID) { cohereNanoRuntime = nil }
        if family != .noiseCleaner { await denoiseService.unloadCachedManager() }
        if family != .speakers { await diarizerService.unloadCachedModels() }
        #endif
    }

    // MARK: - Stage reporting

    @discardableResult
    private func beginStage(_ description: String, progress: Double?) -> UInt64 {
        stageToken &+= 1
        stageBaseDescription = description
        stageProcessingStarted = false
        transcribeStageToken = nil
        activeStageDescription = description
        activeStageProgress = progress
        return stageToken
    }

    private func clearStage(ifToken token: UInt64? = nil) {
        if let token, token != stageToken { return }
        stageToken &+= 1
        stageBaseDescription = nil
        stageProcessingStarted = false
        transcribeStageToken = nil
        activeStageDescription = nil
        activeStageProgress = nil
    }

    private func stageProgressHandler(_ token: UInt64) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.stageToken == token else { return }
                self.stageProcessingStarted = true
                if let base = self.stageBaseDescription {
                    self.activeStageDescription = base
                }
                self.activeStageProgress = min(max(fraction.isFinite ? fraction : 0, 0), 1)
            }
        }
    }

    /// Shows a job-triggered first-use model download (noise cleaner, diarizer) as real progress in that
    /// stage, then hands back to the stage's own processing progress.
    private func stageDownloadHandler(_ token: UInt64, label: String) -> @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.stageToken == token, !self.stageProcessingStarted else { return }
                self.applyStageDownloadProgress(label: label, fraction: fraction)
            }
        }
    }

    private func reportTranscribeStageDownload(label: String, fraction: Double) {
        guard let token = transcribeStageToken, token == stageToken else { return }
        applyStageDownloadProgress(label: label, fraction: fraction, completedProgress: nil)
    }

    private func applyStageDownloadProgress(label: String, fraction: Double, completedProgress: Double? = 0) {
        let clamped = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        if clamped < 1.0 {
            activeStageDescription = "Downloading \(label)…"
            activeStageProgress = clamped
        } else {
            activeStageDescription = stageBaseDescription
            activeStageProgress = completedProgress
        }
    }

    /// A model that a job auto-downloaded successfully makes an earlier Settings download error stale.
    private func clearDownloadErrors(forModelsInstalledSince before: Set<LocalModel>) {
        for model in installedModels.subtracting(before) { modelErrors[model.family] = nil }
    }

    private static var isAppInForeground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? TranscriptionError) == .cancelled
    }

    // MARK: - Automatic noise cleaning

    /// Background Noise Cleaner, automatic (CBT-86): cleans only a noisy recording headed for an
    /// engine the cleaner helps (`NoiseCleaningPolicy`). The noise is estimated from the first
    /// five minutes, off the main actor.
    private func automaticDenoise(engineID: String, audioURL: URL) async -> Bool {
        guard NoiseCleaningPolicy.helps(engineID: engineID) else { return false }
        let snr = await Task.detached(priority: .utility) { Self.estimateSNR(audioURL: audioURL) }.value
        let clean = NoiseCleaningPolicy.shouldClean(engineID: engineID, snrDB: snr)
        log.info("Noise cleaning (automatic): \(clean ? "on" : "off") for \(engineID), speech \(snr.map { String(format: "%.1f", $0) } ?? "?") dB over the noise")
        return clean
    }

    private nonisolated static func estimateSNR(audioURL: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: audioURL) else { return nil }
        let format = file.processingFormat
        let frames = min(file.length, AVAudioFramePosition(format.sampleRate * NoiseCleaningPolicy.estimateSeconds))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        do { try file.read(into: buffer, frameCount: AVAudioFrameCount(frames)) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        return NoiseCleaningPolicy.estimateSNR(samples: samples, sampleRate: format.sampleRate)
    }

    // MARK: - Queue API

    func requestManualTranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil,
        denoiseOverride: Bool? = nil,
        diarizeOverride: Bool? = nil
    ) async {
        // Saved before anything waits on a model store (busy with a job, perhaps), so quitting can't lose the
        // request. The queue looks the installed engines up again before it starts it.
        let key = TranscriptionJobKey(recordingId: recordingID, engineId: engineID)
        // Snapshot the enhancement choices now; a fresh request always replaces an earlier one's.
        manualOverrides[key] = ManualOverride(
            denoise: denoiseOverride,
            diarize: diarizeOverride ?? settings.diarizeDuringTranscription,
            requireDenoise: denoiseOverride == true
        )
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
        // `startup()` drains once crash recovery is done; nothing may start an attempt before that.
        guard hasStartedUp else {
            if startupNeedsRetry {
                startupNeedsRetry = false
                Task { await startup() }
            }
            return
        }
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

    /// Starts nothing more, at once. `prepareForGracefulTermination` ends what is under way.
    func stopStarting() { isTerminating = true }

    func prepareForGracefulTermination() async {
        isTerminating = true
        activeCancel?()
        activeCancel = nil
        activeTaskAttemptID = nil
        activeDiarizationCancel?()
        try? await queue.releaseActiveAttemptForGracefulShutdown()
        activeAttempt = nil
    }

    func failure(for recordingID: UUID) -> TranscriptionFailureRecord? {
        failures.first { $0.key.recordingId == recordingID }
    }

    // MARK: - The owner's voice

    /// The diarizer is in use outside the queue: for a recording's speakers, or to learn the owner's voice.
    private var isUsingDiarizer: Bool { activeDiarizationRecordingID != nil || isLearningOwnerVoice }
    private var isLearningOwnerVoice = false

    /// Turns "Tag My Voice as Me" on and learns the voice, or off, which deletes the voiceprint. Without the models, or
    /// while an iPhone uses another one, the voice is learned the next time speakers are identified.
    func setTagsMyVoiceAsMe(_ isOn: Bool) {
        settings.tagMyVoiceAsMe = isOn
        guard isOn else { return ownerVoice.forget() }
        guard installedModels.contains(.speakers), !isLearningOwnerVoice else { return }
        #if os(iOS)
        guard !isModelInUse, !isDownloadingAnyModel else { return }
        #endif
        isLearningOwnerVoice = true
        Task {
            await prepareMemory(for: .speakers)
            await ownerVoice.learn()
            #if os(iOS)
            await diarizerService.unloadCachedModels()
            #endif
            isLearningOwnerVoice = false
            // An iPhone's queue stood aside.
            wakeNeighbour()
            scheduleDrain()
        }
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
        if existingTranscript.audioLayout != .stereoMeOthers,
           let stored = try? await repository.loadRecording(id: recordingID),
           stored.manifest.isCall {
            throw SpeakerIdentificationError.callPreviewPending
        }

        guard activeDiarizationRecordingID == nil else {
            throw SpeakerIdentificationError.alreadyRunning
        }
        #if os(iOS)
        // iPhone keeps one model resident at a time; never load the diarizer next to an active ASR model or a
        // model being downloaded (and loaded) from Settings.
        guard activeAttempt == nil, !isWarmDictationRunning, neighbour?.isBusyWithModel != true else {
            throw SpeakerIdentificationError.transcriptionInProgress
        }
        guard !isDownloadingAnyModel else {
            throw SpeakerIdentificationError.modelDownloadInProgress
        }
        #endif
        guard !existingTranscript.segments.isEmpty else {
            throw SpeakerIdentificationError.emptyTranscript
        }

        activeDiarizationRecordingID = recordingID
        let modelsBefore = installedModels
        let stage = beginStage("Identifying speakers…", progress: 0)
        // In a call only the others are told apart: which words are Me's is already known.
        let isPerChannel = existingTranscript.audioLayout == .stereoMeOthers
        let diarizeTask = Task<FoundSpeakers, any Error> {
            let audioURL = try await openedAudio(of: recordingID, at: audioURL)
            defer { close(audioURL) }
            guard isPerChannel else {
                return try await diarize(audioURL, stage: stage, findsMe: existingTranscript.speakerFixups == nil)
            }
            let channels = try await splitCall(audioURL)
            defer { channels.delete() }
            return try await diarize(channels.others.url, stage: stage, findsMe: false)
        }
        activeDiarizationCancel = { diarizeTask.cancel() }
        let job = RunningJob("Identifying speakers in Afterword recording \(recordingID.uuidString)") { diarizeTask.cancel() }
        defer {
            job.end()
            activeDiarizationRecordingID = nil
            activeDiarizationCancel = nil
            clearStage(ifToken: stage)
            // iPhone holds the queue while the diarizer is resident; resume it now.
            wakeNeighbour()
            scheduleDrain()
        }

        let (turns, me) = try await withTaskCancellationHandler {
            try await diarizeTask.value
        } onCancel: {
            diarizeTask.cancel()
        }
        await refreshInstalledModels(.speakers)
        clearDownloadErrors(forModelsInstalledSince: modelsBefore)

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

        let aligned = isPerChannel
            ? CallTranscript.identifyingOthers(in: base.segments, turns: turns)
            : SpeakerAlignment.assignSpeakers(to: base.segments, turns: turns)
        try Task.checkCancellation()
        // Check segment fix-ups before `withSegments` clears them, and re-check the setting in case it was turned off.
        let allowAutoMe = base.speakerFixups == nil && settings.tagMyVoiceAsMe
        let updated = Self.pruningStaleSpeakerNames(base.withSegments(aligned)).taggingMe(allowAutoMe ? me : nil)
        try await repository.saveTranscript(updated, allowTrashed: latest.manifest.isTrashed)
        log.info("Identified \(updated.orderedSpeakers.count) speaker(s) for \(recordingID) (\(engineID))")
        await onTranscriptSaved(recordingID, updated.engine, .update)
        return updated
    }

    private static func sameTimeline(_ lhs: [TranscriptSegment], _ rhs: [TranscriptSegment]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.startMs == $1.startMs && $0.endMs == $1.endMs && $0.text == $1.text }
    }

    /// Drops custom names whose raw label no longer appears after (re-)diarization so a stale
    /// "Speaker 2 = Alex" mapping never silently relabels a different voice.
    private static func pruningStaleSpeakerNames(_ transcript: Transcript) -> Transcript {
        transcript.keepingSpeakerNames(for: Set(transcript.orderedSpeakers))
    }

    // MARK: - Worker

    private func drainLoop() async {
        var stoppedForBackgroundExpiry = false
        defer {
            workerLoopRunning = false
            isWorkerRunning = false
            activeAttempt = nil
            if activeDiarizationRecordingID == nil {
                clearStage()
            }
            hasTurn = false
            wakeNeighbour()
            // A request that arrived while this loop finished its last awaits would otherwise be lost. After a
            // background-expiry stop, only restart if the app is already back in the foreground.
            if needsAnotherDrain && !isTerminating && (!stoppedForBackgroundExpiry || Self.isAppInForeground) {
                scheduleDrain()
            }
        }

        drain: while needsAnotherDrain && !Task.isCancelled && !isTerminating {
            needsAnotherDrain = false
            while !Task.isCancelled && !isTerminating {
                if let neighbour, !hasTurn, neighbour.isBusyWithModel {
                    neighbour.neighbourWaits = true
                    break drain
                }
                if hasTurn, neighbourWaits {
                    // One job was done: the other goes first now, and then this queue goes on.
                    needsAnotherDrain = true
                    break drain
                }
                hasTurn = true
                #if os(iOS)
                // iPhone keeps one ML model resident: never start a job while speaker identification or a Settings
                // model download runs. Both reschedule the queue when they finish.
                if isUsingDiarizer || isDownloadingAnyModel { break drain }
                if isWarmDictationRunning {
                    drainDeferredForWarmDictation = true
                    break drain
                }
                #endif
                await refreshEngines()
                do {
                    // Nothing runs here yet: an attempt still in flight is one whose end couldn't be written (disk full).
                    try await queue.releaseActiveAttemptForGracefulShutdown()
                    let recordings = try await repository.listRecordings(includeTrashed: false, includeTombstones: false)
                    // Recordings trashed or deleted elsewhere (e.g. via CloudKit) drop their queued retries,
                    // failures, and crash counts here, so they can't linger as "queued" or "failed".
                    try await queue.reconcileRemovedRecordings(liveIDs: Set(recordings.map(\.id)))
                    let defaultID = resolvedDefaultEngineID
                    // The Private section has no other device to wait for, but downloads no model unasked.
                    let allowAuto = isPrivate
                        ? defaultID == AfterwordFormatters.appleSpeechEngineID || !installedVariants(defaultID).isEmpty
                        : supportsAutomaticQueue && settings.autoTranscribeOnThisMac
                    // Bulk imports only ever run in the opt-in backfill lane, after every new recording.
                    let backfill = ImportBackfillPolicy(
                        enabled: allowAuto && settings.importBackfillEnabled,
                        paused: settings.importBackfillPaused
                            || ImportBackfillPolicy.isPausedByFlag(libraryRoot: repository.layout.rootURL)
                    )
                    guard let attempt = try await queue.nextAttempt(
                        from: recordings,
                        defaultEngineID: defaultID,
                        includeAutomatic: allowAuto,
                        // The hub upgrades transcripts from weaker models.
                        preferredModel: allowAuto && !isPrivate ? modelInUse(defaultID).variant : nil,
                        onlyUntranscribed: isPrivate,
                        importBackfill: backfill
                    ) else {
                        break
                    }

                    activeAttempt = attempt
                    await refreshPublishedQueueState()

                    // Re-check after the awaits above: the recording may have been trashed or purged (cancelling
                    // this attempt) before there was a job to cancel.
                    guard await queue.activeAttempt()?.attemptId == attempt.attemptId else {
                        log.info("Skipped transcription attempt for \(attempt.key.recordingId): cancelled before it started")
                        await refreshPublishedQueueState()
                        continue
                    }
                    guard !isTerminating else {
                        // Stopped since: nothing is started for it to end.
                        _ = try? await queue.releaseActiveAttempt(attemptId: attempt.attemptId, preserveManualRetry: true)
                        break drain
                    }
                    #if os(iOS)
                    if isUsingDiarizer {
                        // Speaker identification started meanwhile: hand the attempt back and resume afterwards.
                        _ = try? await queue.releaseActiveAttempt(attemptId: attempt.attemptId, preserveManualRetry: true)
                        await refreshPublishedQueueState()
                        break drain
                    }
                    #endif

                    let manifest = recordings.first { $0.id == attempt.key.recordingId }?.manifest

                    // Consume transient overrides when the attempt starts (restored below if the attempt is
                    // released for resume, e.g. iOS background expiry).
                    let jobOverride = manualOverrides.removeValue(forKey: attempt.key)
                    let modelsBefore = installedModels

                    var suspendedForBackgroundExpiry = false

                    let jobTask = Task<Transcript, Error> { @MainActor in
                        try await self.runPipeline(
                            attempt: attempt, manifest: manifest, choices: jobOverride ?? ManualOverride()
                        )
                    }

                    activeCancel = { jobTask.cancel() }
                    activeTaskAttemptID = attempt.attemptId
                    didExpireBackgroundTime = false
                    let job = RunningJob("Transcribing Afterword recording \(attempt.key.recordingId.uuidString)") { [weak self] in
                        // Recorded for the whole job (including while saving the transcript or notifying sync), so no
                        // new job starts with zero background time left.
                        self?.didExpireBackgroundTime = true
                        if self?.activeTaskAttemptID == attempt.attemptId { self?.activeCancel?() }
                    }
                    defer { job.end() }

                    let result = await jobTask.result
                    activeCancel = nil
                    activeTaskAttemptID = nil
                    clearStage()

                    await refreshInstalledModels()
                    clearDownloadErrors(forModelsInstalledSince: modelsBefore)

                    // Attempt fencing: discard result if recording was trashed/purged or replaced.
                    guard await queue.activeAttempt()?.attemptId == attempt.attemptId else {
                        log.info("Discarded stale transcription completion for \(attempt.key.recordingId)")
                        await refreshPublishedQueueState()
                        continue
                    }

                    switch result {
                    case .success(let transcript):
                        do {
                            // Automatic work never replaces a transcript from a stronger model (e.g. one that synced
                            // in from the hub Mac while this ran); a manual request does what the user asked.
                            let isFirstTranscript = try await repository.saveTranscript(
                                transcript,
                                rejectLowerQualityModel: !attempt.isManualRetry
                            )
                            _ = try await queue.markCompleted(attemptId: attempt.attemptId)
                            log.info("Completed transcription for \(transcript.recordingId) via \(transcript.engine) (\(transcript.segments.count) segments)")
                            await refreshPublishedQueueState()
                            await onTranscriptSaved(transcript.recordingId, transcript.engine, isFirstTranscript ? .firstTranscription : .update)
                        } catch RecordingRepositoryError.lowerQualityTranscript {
                            _ = try? await queue.markCompleted(attemptId: attempt.attemptId)
                            log.info("Kept the existing higher-quality transcript for \(attempt.key.recordingId); discarded the automatic result")
                            await refreshPublishedQueueState()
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
                    }
                    if suspendedForBackgroundExpiry || didExpireBackgroundTime {
                        // Stop draining entirely (not just this pass): there's no background time left, and a new
                        // job would only be cancelled again. Foreground activation schedules the queue again.
                        didExpireBackgroundTime = false
                        stoppedForBackgroundExpiry = true
                        break drain
                    }
                } catch {
                    log.error("Transcription queue loop error: \(error)")
                    break
                }
            }
        }
        await refreshPublishedQueueState()
    }

    /// Transcribes one attempt's recording: a call channel by channel, anything else as it is.
    private func runPipeline(
        attempt: TranscriptionAttempt,
        manifest: RecordingManifest?,
        choices: ManualOverride
    ) async throws -> Transcript {
        // Read before anything is waited on: Settings changed during a job are for the next one.
        let denoiseQuality = settings.effectiveDenoiseQuality
        let shouldDiarize = choices.diarize ?? settings.diarizeDuringTranscription
        let engine = try registry.resolveEngine(requestedID: attempt.key.engineId)
        // Only a manual request carries an explicit language choice. Automatic attempts carry the recorder's
        // device locale, which must not override the Default language setting or engine auto-detection.
        let requestedLocaleID = attempt.isManualRetry ? attempt.localeIdentifier ?? "" : ""
        var locale: Locale?
        if requestedLocaleID != Self.automaticLocaleIdentifier {
            locale = requestedLocaleID.isEmpty ? settings.effectiveLocale : Locale(identifier: requestedLocaleID)
        }
        if locale == nil, !engine.descriptor.supportsAutomaticLanguageDetection {
            locale = manifest?.localeIdentifier.flatMap { $0.isEmpty ? nil : Locale(identifier: $0) }
        }

        // Fail fast on a language the selected model can't handle, before spending time on noise cleaning.
        guard engine.supportsLocale(locale) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }

        func transcript(of audioURL: URL, diarize: Bool, findsMe: Bool = false) async throws -> Transcript {
            try await runStages(
                attempt: attempt, audioURL: audioURL, engine: engine, locale: locale, denoiseQuality: denoiseQuality,
                shouldDiarize: diarize, findsMe: findsMe, choices: choices
            )
        }
        let audio = try await openedAudio(of: attempt.key.recordingId, at: attempt.audioURL)
        defer { close(audio) }
        guard manifest?.isCall == true else {
            // Where the user has sorted out the speakers of the transcript this replaces, only they say who is Me.
            let replaced = try await repository.loadRecording(id: attempt.key.recordingId)?.transcriptsByEngine[engine.descriptor.id]
            return try await transcript(of: audio, diarize: shouldDiarize, findsMe: replaced?.hasEditedSpeakers != true)
        }
        let channels = try await splitCall(audio)
        defer { channels.delete() }
        var me: Transcript?
        var others: Transcript?
        // Left is one person, the owner: only the right can hold several.
        if !channels.me.isSilent { me = try await transcript(of: channels.me.url, diarize: false) }
        try Task.checkCancellation()
        if !channels.others.isSilent { others = try await transcript(of: channels.others.url, diarize: shouldDiarize) }
        return CallTranscript.combining(
            me: me, others: others, recordingId: attempt.key.recordingId, engine: engine.descriptor.id
        )
    }

    /// Where files that are only needed during a job go.
    private var temporaryFolder: URL { openedFiles ?? FileManager.default.temporaryDirectory }

    /// A recording's audio as it can be read: the file itself, or, from the Private section, an opened copy to `close`.
    private func openedAudio(of recordingID: UUID, at audioURL: URL) async throws -> URL {
        guard let openedFiles else { return audioURL }
        guard let recording = try await repository.loadRecording(id: recordingID) else {
            throw RecordingRepositoryError.recordingNotFound(recordingID)
        }
        let repository = repository
        return try await Task.detached(priority: .userInitiated) { try repository.openAudio(of: recording, in: openedFiles) }.value
    }

    private func close(_ audio: URL) {
        if isPrivate { try? FileManager.default.removeItem(at: audio) }
    }

    /// A call's two sides as temporary files, for the caller to delete.
    private func splitCall(_ recording: URL) async throws -> CallChannels {
        // With the noise cleaner's prefix, what a crash leaves behind is swept at a later launch.
        let folder = temporaryFolder
            .appendingPathComponent("\(AudioDenoiseService.temporaryDirectoryPrefix)call-\(UUID().uuidString)", isDirectory: true)
        let split = Task.detached(priority: .userInitiated) { try CallChannels.split(recording, into: folder) }
        return try await withTaskCancellationHandler { try await split.value } onCancel: { split.cancel() }
    }

    /// Noise cleaning (optional) → ASR → speaker identification (optional) for one voice track.
    /// Never mutates the archived audio: cleaning writes a temporary WAV that is deleted when this returns.
    private func runStages(
        attempt: TranscriptionAttempt,
        audioURL: URL,
        engine: any TranscriptionEngine,
        locale: Locale?,
        denoiseQuality: DenoiseQuality,
        shouldDiarize: Bool,
        findsMe: Bool,
        choices: ManualOverride
    ) async throws -> Transcript {
        let requireDenoise = choices.requireDenoise
        var workingAudioURL = audioURL
        var denoiseTempDirectory: URL?
        defer {
            if let denoiseTempDirectory {
                try? FileManager.default.removeItem(at: denoiseTempDirectory)
            }
        }

        // Stage 1: background noise cleaning on a temporary copy, decided from the engine and the audio unless the request
        // said (`NoiseCleaningPolicy`, CBT-86).
        let shouldDenoise: Bool
        if let choice = choices.denoise {
            shouldDenoise = choice
        } else {
            shouldDenoise = await automaticDenoise(engineID: engine.descriptor.id, audioURL: audioURL)
        }
        let modelMissing = !installedModels.contains(.noiseCleaner(denoiseQuality))
        let recentDownloadFailure = denoiseAutoDownloadFailedAt[denoiseQuality].map {
            Date().timeIntervalSince($0) < Self.denoiseDownloadRetryInterval
        } ?? false
        if shouldDenoise && modelMissing && recentDownloadFailure {
            // The model couldn't be downloaded moments ago (likely offline): don't wait on the network again.
            if requireDenoise {
                throw TranscriptionError.failed(reason: "Background noise cleaning is unavailable: its model couldn't be downloaded.")
            }
            reportEnhancementFallback(
                attempt: attempt,
                message: "Noise cleaning was skipped because its model couldn't be downloaded. The original audio was transcribed."
            )
        } else if shouldDenoise {
            let token = beginStage("Cleaning background noise…", progress: 0)
            await prepareMemory(for: .noiseCleaner)
            do {
                let cleaned = try await denoiseService.denoiseToTemporaryWAV(
                    from: audioURL,
                    quality: denoiseQuality,
                    in: temporaryFolder,
                    downloadProgressHandler: stageDownloadHandler(token, label: "noise cleaner"),
                    processingProgressHandler: stageProgressHandler(token)
                )
                denoiseTempDirectory = cleaned.tempDirectoryURL
                workingAudioURL = cleaned.audioURL
                denoiseAutoDownloadFailedAt.removeValue(forKey: denoiseQuality)
                if cleaned.usedFallbackOriginalPCM {
                    reportEnhancementFallback(
                        attempt: attempt,
                        message: "Noise cleaning would have removed speech from this recording, so the original audio was transcribed."
                    )
                }
            } catch let error where Self.isCancellation(error) || Task.isCancelled {
                throw TranscriptionError.cancelled
            } catch {
                if !(await denoiseService.isModelInstalled(quality: denoiseQuality)) {
                    denoiseAutoDownloadFailedAt[denoiseQuality] = Date()
                }
                if requireDenoise {
                    throw TranscriptionError.failed(
                        reason: "Background noise cleaning failed: \(error.localizedDescription)"
                    )
                }
                // Never stall transcription if optional noise cleaning fails, but say so.
                log.warning("Background noise cleaning failed for \(attempt.key.recordingId); transcribing original audio: \(error.localizedDescription)")
                reportEnhancementFallback(
                    attempt: attempt,
                    message: "Noise cleaning failed (\(error.localizedDescription)). The original audio was transcribed."
                )
            }
        }
        try Task.checkCancellation()

        // Speakers first for an engine that gives every word its speaker (Parakeet, Cohere), so segments split cleanly
        // on every speaker turn; after the transcript for the others.
        var wordSpeakers: FoundSpeakers?
        if shouldDiarize, engine.supportsWordSpeakers {
            wordSpeakers = try await optionalSpeakers(attempt: attempt, audioURL: workingAudioURL, findsMe: findsMe)
        }
        try Task.checkCancellation()

        transcribeStageToken = beginStage("Transcribing…", progress: nil)
        await prepareMemory(for: .engine(attempt.key.engineId))
        let transcript = try await engine.transcribe(
            recordingId: attempt.key.recordingId,
            audioURL: workingAudioURL,
            locale: locale,
            diarizedTurns: wordSpeakers?.turns
        )
        guard shouldDiarize, !engine.supportsWordSpeakers, !transcript.segments.isEmpty, !Task.isCancelled else {
            return transcript.taggingMe(settings.tagMyVoiceAsMe ? wordSpeakers?.me : nil)
        }
        // A finished transcript is NEVER discarded because this stage was cancelled (removal is still fenced by the
        // caller via `attemptId`).
        guard let (turns, me) = try? await optionalSpeakers(attempt: attempt, audioURL: workingAudioURL, findsMe: findsMe),
              !turns.isEmpty else {
            return transcript
        }
        return transcript.withSegments(SpeakerAlignment.assignSpeakers(to: transcript.segments, turns: turns))
            .taggingMe(settings.tagMyVoiceAsMe ? me : nil)
    }

    /// Who spoke when, and which of them is the owner, if that was asked for and is certain.
    private typealias FoundSpeakers = (turns: [DiarizedTurn], me: String?)

    /// Who spoke when, for a transcription that goes on without speakers when that can't be told. Throws only when
    /// cancelled.
    private func optionalSpeakers(attempt: TranscriptionAttempt, audioURL: URL, findsMe: Bool) async throws -> FoundSpeakers {
        do {
            let found = try await diarize(audioURL, stage: beginStage("Identifying speakers…", progress: 0), findsMe: findsMe)
            if found.turns.isEmpty {
                log.info("Speaker identification found no speakers for \(attempt.key.recordingId)")
            }
            return found
        } catch let error where Self.isCancellation(error) || Task.isCancelled {
            throw TranscriptionError.cancelled
        } catch {
            log.warning("Speaker identification failed for \(attempt.key.recordingId); its transcript has no speakers: \(error.localizedDescription)")
            return ([], nil)
        }
    }

    private func diarize(_ audioURL: URL, stage: UInt64, findsMe: Bool) async throws -> FoundSpeakers {
        await prepareMemory(for: .speakers)
        let found = try await diarizerService.diarize(
            audioURL: audioURL,
            downloadProgressHandler: stageDownloadHandler(stage, label: "speaker identification models"),
            processingProgressHandler: stageProgressHandler(stage)
        )
        let me = findsMe ? try await ownerVoice.owner(among: found.voices, isPrivate: isPrivate) : nil
        return (found.turns, me)
    }

    private func reportEnhancementFallback(attempt: TranscriptionAttempt, message: String) {
        lastEnhancementFallback = EnhancementFallbackNotice(
            recordingID: attempt.key.recordingId,
            engineID: attempt.key.engineId,
            message: message,
            date: Date()
        )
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
