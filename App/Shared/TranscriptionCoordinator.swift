#if !os(watchOS)
import AfterwordCore
import AVFoundation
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
        case modelDownloadInProgress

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
            }
        }
    }

    /// Pass as `localeIdentifier` to request engine auto-detection explicitly, instead of `nil`, which means
    /// "use the Default language from Settings".
    nonisolated static let automaticLocaleIdentifier = "auto"

    /// Shown when an optional enhancement (noise cleaning) couldn't run and the original audio was used.
    struct EnhancementFallbackNotice: Equatable, Sendable {
        let recordingID: UUID
        let engineID: String
        let message: String
        let date: Date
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
    #if os(macOS)
    @Published private(set) var installedCohereVariants: Set<String> = []
    @Published private(set) var cohereInstalledBackends: [String: CohereRuntimeBackend] = [:]
    @Published private(set) var downloadingCohereVariant: String?
    @Published private(set) var cohereDownloadProgress: Double = 0
    @Published private(set) var cohereDownloadError: String?
    #endif
    #if os(iOS)
    /// Cohere Transcribe 2.0 Nano for keyboard dictation (the keyboard and the warm session),
    /// downloaded into the App Group from Settings › Keyboard.
    @Published private(set) var isCohereNanoInstalled = false
    @Published private(set) var isDownloadingCohereNano = false
    /// The share downloaded, while `isDownloadingCohereNano`.
    @Published private(set) var cohereNanoDownloadProgress: Double = 0
    /// Downloaded and checked: unpacking and compiling.
    @Published private(set) var isPreparingCohereNano = false
    @Published private(set) var cohereNanoDownloadError: String?
    /// Cohere Nano's runtime for warm-session dictations: loaded at the first one and kept until
    /// another model loads (`prepareMemory`) or a memory warning.
    private var cohereNanoRuntime: CohereNanoRunner?
    #endif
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
    @Published private(set) var lastEnhancementFallback: EnhancementFallbackNotice?

    /// Per-job choices captured when a manual request is queued, so later Settings changes (or the per-recording
    /// "Clean noise" checkbox on another recording) never alter an already-queued job.
    private struct ManualOverride {
        var denoise: Bool?
        var diarize: Bool?
        /// True only when the caller explicitly demanded noise cleaning: a cleaning failure then fails the job.
        var requireDenoise: Bool = false
    }

    /// Holds a `UIBackgroundTaskIdentifier` so the expiration handler can end it synchronously.
    @MainActor
    private final class BackgroundTaskHandle {
        #if os(iOS)
        var id: UIBackgroundTaskIdentifier = .invalid

        func end(_ app: UIApplication) {
            guard id != .invalid else { return }
            app.endBackgroundTask(id)
            id = .invalid
        }
        #endif
    }

    /// Which ML model a pipeline stage needs resident (iOS keeps at most one loaded at a time).
    private enum ModelSlot {
        case denoiser
        case whisper
        case parakeet
        case cohere
        /// Cohere Nano for keyboard warm-session dictation (iPhone).
        case cohereNano
        case appleSpeech
        case diarizer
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
    /// Drains are held until `startup()` has recovered an interrupted attempt from the previous launch;
    /// otherwise crash recovery would mistake a job started earlier in this launch for a crashed one.
    private var hasStartedUp = false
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
        onTranscriptSaved: @escaping @MainActor (UUID, String) async -> Void,
        onQueueChanged: @escaping @MainActor () async -> Void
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
        self.settings = settings
        self.supportsAutomaticQueue = supportsAutomaticQueue
        self.log = log
        self.onTranscriptSaved = onTranscriptSaved
        self.onQueueChanged = onQueueChanged
        // Seed installed Parakeet variants synchronously from disk so cold-launch keyboard warm
        // session handoffs never falsely reject an installed model before async startup completes.
        self.installedParakeetVariants = self.parakeetStore.installedVariantsForDictation()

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

    /// Keyboard warm-session dictations being transcribed with Parakeet right now. While any
    /// runs, nothing else loads a model beside it (the library queue, speaker identification,
    /// and Settings' noise cleaner and diarizer downloads, which load what they download).
    private(set) var activeWarmDictations = 0
    var isWarmDictationRunning: Bool { activeWarmDictations > 0 }
    /// The queue stood aside for a warm dictation and drains again when it's done.
    private var drainDeferredForWarmDictation = false

    /// Transcribes a keyboard warm-session dictation with Parakeet, admitted like any other model
    /// use on iPhone: it fails fast (never queues) while library transcription, speaker
    /// identification, or a model download runs, and unloads WhisperKit, the noise cleaner, and
    /// the diarizer before Parakeet loads, so only one model is ever resident. The library queue
    /// waits while it runs.
    func transcribeWarmDictationWithParakeet(audioURL: URL, locale: Locale, variant: String) async throws -> Transcript {
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil,
              !isDownloadingAnyModel, !isWarmDictationRunning else {
            throw WarmDictationError.libraryBusy
        }
        // Re-check disk completeness so a damaged/removed bundle fails fast instead of triggering a download.
        let installed = await parakeetStore.installedVariants()
        installedParakeetVariants = installed
        guard installed.contains(variant) else { throw WarmDictationError.modelNotInstalled }
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil,
              !isDownloadingAnyModel, !isWarmDictationRunning else {
            throw WarmDictationError.libraryBusy
        }
        activeWarmDictations += 1
        defer {
            activeWarmDictations -= 1
            if activeWarmDictations == 0, drainDeferredForWarmDictation {
                drainDeferredForWarmDictation = false
                scheduleDrain()
            }
        }
        await prepareMemory(for: .parakeet)
        return try await parakeetStore.transcribe(recordingId: UUID(), audioURL: audioURL, locale: locale, variant: variant)
    }

    /// Transcribes a keyboard warm-session dictation with Cohere Nano (English), admitted exactly
    /// like Parakeet's: it fails fast while anything else uses a model, unloads every other model
    /// first, and never substitutes another engine. The runtime loads from the App Group at the
    /// first dictation (when there is room) and stays for the next ones. Returns the raw text.
    func transcribeWarmDictationWithCohereNano(audioURL: URL, verbatim: Bool) async throws -> String {
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil,
              !isDownloadingAnyModel, !isWarmDictationRunning else {
            throw WarmDictationError.libraryBusy
        }
        guard let installed = CohereNanoModelStore.installed() else {
            isCohereNanoInstalled = false
            cohereNanoRuntime = nil
            throw WarmDictationError.cohereNanoNotInstalled
        }
        activeWarmDictations += 1
        defer {
            activeWarmDictations -= 1
            if activeWarmDictations == 0, drainDeferredForWarmDictation {
                drainDeferredForWarmDictation = false
                scheduleDrain()
            }
        }
        await prepareMemory(for: .cohereNano)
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

    /// Downloads Cohere Nano into the App Group (verified, unpacked, compiled for the Neural
    /// Engine, then marked complete), for the keyboard and the warm session. Like the other model
    /// downloads on iPhone, never beside a transcription, speaker identification, or dictation.
    /// Returns false when it's worth trying again later: something else was running, or the
    /// download was cut short (it goes on from there).
    @discardableResult
    func downloadCohereNanoModel() async -> Bool {
        guard !isDownloadingAnyModel else { return false }
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil, !isWarmDictationRunning else {
            cohereNanoDownloadError = "Wait for the current transcription, speaker identification, or dictation to finish."
            return false
        }
        cohereNanoDownloadError = nil
        isDownloadingCohereNano = true
        cohereNanoDownloadProgress = 0
        isPreparingCohereNano = false
        defer {
            isDownloadingCohereNano = false
            cohereNanoDownloadProgress = 0
            isPreparingCohereNano = false
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            scheduleDrain()
        }
        // Compiling the encoder takes memory: nothing else stays loaded beside it.
        await prepareMemory(for: .cohereNano)
        var isSettled = true
        let onProgress: @Sendable (Double) -> Void = { [weak self] share in
            Task { @MainActor [weak self] in
                guard let self, self.isDownloadingCohereNano, !self.isPreparingCohereNano else { return }
                self.cohereNanoDownloadProgress = max(self.cohereNanoDownloadProgress, share)
            }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isDownloadingCohereNano else { return }
                self.isPreparingCohereNano = true
            }
        }
        do {
            _ = try await Task.detached(priority: .utility) {
                try await CohereNanoInstaller.install(progress: onProgress, preparing: onPreparing)
            }.value
            // The keyboard may try a load (or a transcription) it set aside, with this copy.
            CohereNanoModelStore.keyboardLoadGuard()?.forget()
            CohereNanoModelStore.keyboardTranscriptionGuard()?.forget()
            log.info("Cohere Nano installed in the App Group")
            let log = self.log
            Task.detached(priority: .utility) {
                await SharedSpeechModels.parakeetMirror.mirrorCohereNano(log: log)
            }
        } catch {
            let isNetwork = error is URLError || {
                if case CohereNanoInstaller.InstallError.badStatus = error { return true }
                return false
            }()
            isSettled = !isNetwork && !(error is CancellationError)
            cohereNanoDownloadError = isNetwork
                ? "Cohere Nano didn't download. Check your connection and try again."
                : error.localizedDescription
            log.error("Cohere Nano download failed: \(error)")
        }
        isCohereNanoInstalled = CohereNanoModelStore.isInstalled()
        cohereNanoRuntime = nil
        return isSettled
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
        } catch {
            log.error("Failed recovering transcription queue: \(error)")
        }
        hasStartedUp = true
        await refreshEngines()
        await refreshPublishedQueueState()
        scheduleDrain()
    }

    func clearEnhancementFallbackNotice() {
        lastEnhancementFallback = nil
    }

    func refreshEngines() async {
        installedWhisperVariants = await modelStore.installedVariants()
        installedParakeetVariants = await parakeetStore.installedVariants()
        #if os(macOS)
        installedCohereVariants = await cohereStore.installedVariants()
        cohereInstalledBackends = await cohereStore.installedBackends()
        #endif
        #if os(iOS)
        isCohereNanoInstalled = CohereNanoModelStore.isInstalled()
        cohereNanoRuntime = nil
        #endif
        await refreshEnhancementModelState()

        let selectedVariant = whisperVariantInUse
        let whisperEngine = WhisperKitTranscriptionEngine(
            modelVariant: selectedVariant,
            modelStore: modelStore,
            downloadProgressHandler: { [weak self] _, fraction in
                // A job's first-use download is shown in the job's own stage, never in the Settings indicators,
                // so a late callback can't leave Settings stuck showing a download.
                Task { @MainActor [weak self] in
                    self?.reportTranscribeStageDownload(label: "Whisper model", fraction: fraction)
                }
            }
        )

        let selectedParakeetVariant = parakeetVariantInUse
        let parakeetEngine = ParakeetTranscriptionEngine(
            modelVariant: selectedParakeetVariant,
            modelStore: parakeetStore,
            downloadProgressHandler: { [weak self] _, fraction in
                Task { @MainActor [weak self] in
                    self?.reportTranscribeStageDownload(label: "Parakeet model", fraction: fraction)
                }
            }
        )

        var engines: [any TranscriptionEngine] = []
        if #available(macOS 26.0, iOS 26.0, *) {
            engines.append(AppleSpeechTranscriptionEngine())
        }
        engines.append(parakeetEngine)
        #if os(macOS)
        let selectedCohereVariant = cohereVariantInUse
        let cohereEngine = CohereTranscriptionEngine(
            modelVariant: selectedCohereVariant,
            modelStore: cohereStore,
            downloadProgressHandler: { [weak self] _, fraction in
                Task { @MainActor [weak self] in
                    self?.reportTranscribeStageDownload(label: "Cohere model", fraction: fraction)
                }
            }
        )
        engines.append(cohereEngine)
        #endif
        engines.append(whisperEngine)

        registry = TranscriptionEngineRegistry(engines: engines, defaultEngineID: resolvedDefaultEngineID)
        availableEngines = await registry.availableDescriptors()
    }

    /// Concrete engine ID to use when transcribing with the user's configured default.
    /// Explicit choices stay strict (Invariant #5); `"auto"` picks the highest-quality local engine
    /// already installed on this device so zero manual switching is needed after a download.
    var resolvedDefaultEngineID: String {
        let configured = settings.defaultEngineID
        guard configured == AfterwordSettings.automaticEngineID else {
            return configured
        }
        #if os(macOS)
        if installedCohereVariants.contains(settings.effectiveCohereModelVariant) || !installedCohereVariants.isEmpty {
            return CohereModelCatalog.engineID
        }
        #endif
        if installedParakeetVariants.contains(settings.effectiveParakeetModelVariant) || !installedParakeetVariants.isEmpty {
            return ParakeetModelCatalog.engineID
        }
        if installedWhisperVariants.contains(settings.effectiveWhisperModelVariant) || !installedWhisperVariants.isEmpty {
            return WhisperModelCatalog.engineID
        }
        if isAppleSpeechSupportedOnDevice {
            return AfterwordFormatters.appleSpeechEngineID
        }
        return ParakeetModelCatalog.engineID
    }

    /// The model variant each engine runs. In Automatic, a selected variant that isn't installed gives way
    /// to the best installed one (catalog order), so an engine Automatic picked because some variant is
    /// installed never downloads a different one. Explicit engine choices keep the selected variant.
    private var whisperVariantInUse: String {
        variantInUse(
            selected: settings.effectiveWhisperModelVariant,
            installed: installedWhisperVariants,
            catalogOrder: WhisperModelCatalog.presets.map(\.id)
        )
    }

    private var parakeetVariantInUse: String {
        variantInUse(
            selected: settings.effectiveParakeetModelVariant,
            installed: installedParakeetVariants,
            catalogOrder: ParakeetModelCatalog.presets.map(\.id)
        )
    }

    #if os(macOS)
    private var cohereVariantInUse: String {
        variantInUse(
            selected: settings.effectiveCohereModelVariant,
            installed: installedCohereVariants,
            catalogOrder: CohereModelCatalog.presets.map(\.id)
        )
    }
    #endif

    private func variantInUse(selected: String, installed: Set<String>, catalogOrder: [String]) -> String {
        guard settings.defaultEngineID == AfterwordSettings.automaticEngineID, !installed.contains(selected) else {
            return selected
        }
        return catalogOrder.first(where: installed.contains) ?? selected
    }

    private func refreshEnhancementModelState() async {
        installedDenoiseQualities = await denoiseService.installedQualities()
        isDiarizerInstalled = await diarizerService.isModelInstalled()
    }

    var isDownloadingAnyModel: Bool {
        #if os(macOS)
        if downloadingCohereVariant != nil { return true }
        #endif
        #if os(iOS)
        if isDownloadingCohereNano { return true }
        #endif
        return downloadingWhisperVariant != nil
            || downloadingParakeetVariant != nil
            || downloadingDenoiseQuality != nil
            || isDownloadingDiarizer
    }

    // MARK: - WhisperKit / Parakeet model management

    func downloadWhisperModel(variant: String) async {
        guard !isDownloadingAnyModel else { return }
        #if os(iOS)
        // iPhone keeps one ML model resident at a time; never download/prewarm beside an active job or warm dictation.
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil, !isWarmDictationRunning else {
            whisperDownloadError = "Wait for the current transcription, speaker identification, or dictation to finish."
            return
        }
        #endif
        whisperDownloadError = nil
        downloadingWhisperVariant = variant
        whisperDownloadProgress = 0
        defer {
            downloadingWhisperVariant = nil
            whisperDownloadProgress = 0
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            scheduleDrain()
        }
        await prepareMemory(for: .whisper)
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
        #if os(iOS)
        // iPhone keeps one ML model resident at a time; never download or compile another Parakeet
        // model while library transcription, speaker identification, or warm dictation is running.
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil, !isWarmDictationRunning else {
            parakeetDownloadError = "Wait for the current transcription, speaker identification, or dictation to finish."
            return
        }
        #endif
        parakeetDownloadError = nil
        downloadingParakeetVariant = variant
        parakeetDownloadProgress = 0
        defer {
            downloadingParakeetVariant = nil
            parakeetDownloadProgress = 0
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            scheduleDrain()
        }
        await prepareMemory(for: .parakeet)
        do {
            _ = try await parakeetStore.downloadModel(variant: variant) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingParakeetVariant == variant else { return }
                    self.parakeetDownloadProgress = fraction
                }
            }
            installedParakeetVariants = await parakeetStore.installedVariants()
            #if os(iOS)
            // The keyboard may try a load or transcription it set aside, with this copy.
            SharedSpeechModels.parakeetLoadGuard(variant: variant)?.forget()
            SharedSpeechModels.parakeetTranscriptionGuard(variant: variant)?.forget()
            #endif
        } catch {
            parakeetDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("Parakeet model download failed for '\(variant)': \(error)")
        }
    }

    /// Called before a Parakeet model is removed, so other holders (Mac dictation's dedicated
    /// engine) release it first. Returning false refuses the removal (a dictation is using it).
    var willRemoveParakeetModel: (@MainActor (String) async -> Bool)?

    func removeParakeetModel(variant: String) async {
        parakeetDownloadError = nil
        if let willRemove = willRemoveParakeetModel, await willRemove(variant) == false {
            parakeetDownloadError = "Dictation is using this model right now. Try again when it finishes."
            return
        }
        do {
            try await parakeetStore.removeModel(variant: variant)
            installedParakeetVariants = await parakeetStore.installedVariants()
        } catch {
            parakeetDownloadError = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing Parakeet model '\(variant)': \(error)")
        }
    }

    #if os(macOS)
    /// Called before a Cohere model is removed, so Mac dictation releases its dedicated copy first.
    var willRemoveCohereModel: (@MainActor (String) async -> Bool)?

    func downloadCohereModel(variant: String, forceMetal4: Bool = false) async {
        guard !isDownloadingAnyModel else { return }
        cohereDownloadError = nil
        downloadingCohereVariant = variant
        cohereDownloadProgress = 0
        defer {
            downloadingCohereVariant = nil
            cohereDownloadProgress = 0
            scheduleDrain()
        }
        do {
            _ = try await cohereStore.downloadModel(variant: variant, forceMetal4: forceMetal4) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.downloadingCohereVariant == variant else { return }
                    self.cohereDownloadProgress = fraction
                }
            }
            installedCohereVariants = await cohereStore.installedVariants()
            cohereInstalledBackends = await cohereStore.installedBackends()
        } catch {
            cohereDownloadError = "Download failed: \(error.localizedDescription)"
            log.error("Cohere model download failed for '\(variant)': \(error)")
        }
    }

    func removeCohereModel(variant: String) async {
        cohereDownloadError = nil
        if let willRemove = willRemoveCohereModel, await willRemove(variant) == false {
            cohereDownloadError = "Dictation is using this model right now. Try again when it finishes."
            return
        }
        do {
            try await cohereStore.removeModel(variant: variant)
            installedCohereVariants = await cohereStore.installedVariants()
            cohereInstalledBackends = await cohereStore.installedBackends()
        } catch {
            cohereDownloadError = "Could not remove model: \(error.localizedDescription)"
            log.error("Failed removing Cohere model '\(variant)': \(error)")
        }
    }
    #endif

    // MARK: - Noise cleaner / diarizer model management

    func downloadDenoiseModel(quality: DenoiseQuality) async {
        guard !isDownloadingAnyModel else { return }
        #if os(iOS)
        // `downloadModel` loads the model; iPhone keeps one model resident, so never alongside a running job.
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil, !isWarmDictationRunning else {
            denoiseDownloadError = "Wait for the current transcription, speaker identification, or dictation to finish."
            return
        }
        #endif
        // Reserve the busy state before the first suspension so a second tap can't start a parallel download.
        denoiseDownloadError = nil
        downloadingDenoiseQuality = quality
        denoiseDownloadProgress = 0
        defer {
            downloadingDenoiseQuality = nil
            denoiseDownloadProgress = 0
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            scheduleDrain()
        }
        await prepareMemory(for: .denoiser)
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
        #if os(iOS)
        guard activeAttempt == nil, !isWorkerRunning, activeDiarizationRecordingID == nil, !isWarmDictationRunning else {
            diarizerDownloadError = "Wait for the current transcription, speaker identification, or dictation to finish."
            return
        }
        #endif
        diarizerDownloadError = nil
        isDownloadingDiarizer = true
        diarizerDownloadProgress = 0
        defer {
            isDownloadingDiarizer = false
            diarizerDownloadProgress = 0
            // Jobs wait while a Settings download runs (iPhone); resume the queue now.
            scheduleDrain()
        }
        await prepareMemory(for: .diarizer)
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
    private func prepareMemory(for slot: ModelSlot) async {
        #if os(iOS)
        if slot != .whisper { await modelStore.unloadCachedPipeline() }
        if slot != .parakeet { await parakeetStore.unloadCachedManager() }
        if slot != .cohereNano { cohereNanoRuntime = nil }
        if slot != .denoiser { await denoiseService.unloadCachedManager() }
        if slot != .diarizer { await diarizerService.unloadCachedModels() }
        #endif
    }

    /// The model automatic work would use for `engineID` now; a hub upgrades transcripts from weaker models.
    private func preferredModel(forEngineID engineID: String) -> String? {
        switch engineID {
        case WhisperModelCatalog.engineID: return whisperVariantInUse
        case ParakeetModelCatalog.engineID: return parakeetVariantInUse
        #if os(macOS)
        case CohereModelCatalog.engineID: return cohereVariantInUse
        #else
        case CohereModelCatalog.engineID: return settings.effectiveCohereModelVariant
        #endif
        default: return nil
        }
    }

    private static func modelSlot(forEngineID engineID: String) -> ModelSlot {
        switch engineID {
        case WhisperModelCatalog.engineID: return .whisper
        case ParakeetModelCatalog.engineID: return .parakeet
        case CohereModelCatalog.engineID: return .cohere
        default: return .appleSpeech
        }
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

    private var installedModelSnapshot: (whisper: Set<String>, parakeet: Set<String>, denoise: Set<DenoiseQuality>, diarizer: Bool) {
        (installedWhisperVariants, installedParakeetVariants, installedDenoiseQualities, isDiarizerInstalled)
    }

    /// A model that a job auto-downloaded successfully makes an earlier Settings download error stale.
    private func clearDownloadErrorsForNewlyInstalledModels(
        since before: (whisper: Set<String>, parakeet: Set<String>, denoise: Set<DenoiseQuality>, diarizer: Bool)
    ) {
        if !installedWhisperVariants.subtracting(before.whisper).isEmpty { whisperDownloadError = nil }
        if !installedParakeetVariants.subtracting(before.parakeet).isEmpty { parakeetDownloadError = nil }
        if !installedDenoiseQualities.subtracting(before.denoise).isEmpty { denoiseDownloadError = nil }
        if isDiarizerInstalled && !before.diarizer { diarizerDownloadError = nil }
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
        await refreshEngines()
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
        guard hasStartedUp else { return }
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
        // iPhone keeps one model resident at a time; never load the diarizer next to an active ASR model or a
        // model being downloaded (and loaded) from Settings.
        guard activeAttempt == nil, !isWarmDictationRunning else {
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
        let token = beginStage("Identifying speakers…", progress: 0)
        let modelsBefore = installedModelSnapshot
        defer {
            activeDiarizationRecordingID = nil
            activeDiarizationCancel = nil
            clearStage(ifToken: token)
            // iPhone holds the queue while the diarizer is resident; resume it now.
            scheduleDrain()
        }

        await prepareMemory(for: .diarizer)

        let diarizer = diarizerService
        let downloadHandler = stageDownloadHandler(token, label: "speaker identification models")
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
        let bgTask = BackgroundTaskHandle()
        bgTask.id = app.beginBackgroundTask(withName: "Afterword Speaker Identification") {
            // Runs on the main thread; end the task synchronously or iOS terminates the app.
            MainActor.assumeIsolated {
                diarizeTask.cancel()
                bgTask.end(app)
            }
        }
        defer { bgTask.end(app) }
        #endif

        let turns = try await withTaskCancellationHandler {
            try await diarizeTask.value
        } onCancel: {
            diarizeTask.cancel()
        }
        isDiarizerInstalled = await diarizerService.isModelInstalled()
        clearDownloadErrorsForNewlyInstalledModels(since: modelsBefore)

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
            // A request that arrived while this loop finished its last awaits would otherwise be lost. After a
            // background-expiry stop, only restart if the app is already back in the foreground.
            if needsAnotherDrain && !isTerminating && (!stoppedForBackgroundExpiry || Self.isAppInForeground) {
                scheduleDrain()
            }
        }

        drain: while needsAnotherDrain && !Task.isCancelled && !isTerminating {
            needsAnotherDrain = false
            while !Task.isCancelled && !isTerminating {
                #if os(iOS)
                // iPhone keeps one ML model resident: never start a job while speaker identification or a Settings
                // model download runs. Both reschedule the queue when they finish.
                if activeDiarizationRecordingID != nil || isDownloadingAnyModel { break drain }
                if isWarmDictationRunning {
                    drainDeferredForWarmDictation = true
                    break drain
                }
                #endif
                await refreshEngines()
                do {
                    let recordings = try await repository.listRecordings(includeTrashed: false, includeTombstones: false)
                    // Recordings trashed or deleted elsewhere (e.g. via CloudKit) drop their queued retries,
                    // failures, and crash counts here, so they can't linger as "queued" or "failed".
                    try await queue.reconcileRemovedRecordings(liveIDs: Set(recordings.map(\.id)))
                    let defaultID = resolvedDefaultEngineID
                    let allowAuto = supportsAutomaticQueue && settings.autoTranscribeOnThisMac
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
                        preferredModel: allowAuto ? preferredModel(forEngineID: defaultID) : nil,
                        importBackfill: backfill
                    ) else {
                        break
                    }

                    activeAttempt = attempt
                    await refreshPublishedQueueState()
                    await onQueueChanged()

                    // Re-check after the awaits above: the recording may have been trashed or purged (cancelling
                    // this attempt) before there was a job to cancel.
                    guard await queue.activeAttempt()?.attemptId == attempt.attemptId else {
                        log.info("Skipped transcription attempt for \(attempt.key.recordingId): cancelled before it started")
                        await refreshPublishedQueueState()
                        continue
                    }
                    #if os(iOS)
                    if activeDiarizationRecordingID != nil {
                        // Speaker identification started meanwhile: hand the attempt back and resume afterwards.
                        _ = try? await queue.releaseActiveAttempt(attemptId: attempt.attemptId, preserveManualRetry: true)
                        await refreshPublishedQueueState()
                        break drain
                    }
                    #endif

                    let manifestLocaleID = recordings
                        .first { $0.id == attempt.key.recordingId }?
                        .manifest.localeIdentifier

                    // Consume transient overrides when the attempt starts (restored below if the attempt is
                    // released for resume, e.g. iOS background expiry).
                    let jobOverride = manualOverrides.removeValue(forKey: attempt.key)
                    // Nil: automatic, decided from the engine and the audio (`NoiseCleaningPolicy`, CBT-86).
                    let shouldDenoise = jobOverride?.denoise
                    let shouldDiarize = jobOverride?.diarize ?? settings.diarizeDuringTranscription
                    let denoiseQuality = settings.effectiveDenoiseQuality
                    let modelsBefore = installedModelSnapshot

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
                    let bgTask = BackgroundTaskHandle()
                    didExpireBackgroundTime = false
                    bgTask.id = app.beginBackgroundTask(withName: "Afterword Local Transcription") { [weak self] in
                        // Runs on the main thread; cancel and end the task synchronously or iOS terminates the app.
                        MainActor.assumeIsolated {
                            // Recorded for the whole task lifetime (including while saving the transcript or
                            // notifying sync), so no new job starts with zero background time left.
                            self?.didExpireBackgroundTime = true
                            if let self, self.activeTaskAttemptID == currentAttemptID {
                                self.activeCancel?()
                            }
                            bgTask.end(app)
                        }
                    }
                    defer { bgTask.end(app) }
                    #endif

                    let jobTask = Task<Transcript, Error> { @MainActor in
                        try await self.runPipeline(
                            attempt: attempt,
                            manifestLocaleID: manifestLocaleID,
                            shouldDenoise: shouldDenoise,
                            requireDenoise: jobOverride?.requireDenoise == true,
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

                    installedWhisperVariants = await modelStore.installedVariants()
                    installedParakeetVariants = await parakeetStore.installedVariants()
                    #if os(macOS)
                    installedCohereVariants = await cohereStore.installedVariants()
                    cohereInstalledBackends = await cohereStore.installedBackends()
                    #endif
                    await refreshEnhancementModelState()
                    clearDownloadErrorsForNewlyInstalledModels(since: modelsBefore)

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
                            try await repository.saveTranscript(
                                transcript,
                                rejectLowerQualityModel: !attempt.isManualRetry
                            )
                            _ = try await queue.markCompleted(attemptId: attempt.attemptId)
                            log.info("Completed transcription for \(transcript.recordingId) via \(transcript.engine) (\(transcript.segments.count) segments)")
                            await refreshPublishedQueueState()
                            await onTranscriptSaved(transcript.recordingId, transcript.engine)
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
                        await onQueueChanged()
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
        await onQueueChanged()
    }

    /// Noise cleaning (optional) → ASR → speaker identification (optional) for one attempt.
    /// Never mutates the archived audio: cleaning writes a temporary WAV that is deleted when this returns.
    private func runPipeline(
        attempt: TranscriptionAttempt,
        manifestLocaleID: String?,
        shouldDenoise denoiseChoice: Bool?,
        requireDenoise: Bool,
        denoiseQuality: DenoiseQuality,
        shouldDiarize: Bool
    ) async throws -> Transcript {
        let engine = try await registry.resolveEngine(requestedID: attempt.key.engineId)
        let shouldDenoise: Bool
        if let denoiseChoice {
            shouldDenoise = denoiseChoice
        } else {
            shouldDenoise = await automaticDenoise(engineID: engine.descriptor.id, audioURL: attempt.audioURL)
        }
        // Only a manual request carries an explicit language choice. Automatic attempts carry the recorder's
        // device locale, which must not override the Default language setting or engine auto-detection.
        let requestedLocaleID = attempt.isManualRetry ? attempt.localeIdentifier : nil
        let explicitLocale: Locale?
        if requestedLocaleID == Self.automaticLocaleIdentifier {
            explicitLocale = nil
        } else if let requestedLocaleID, !requestedLocaleID.isEmpty {
            explicitLocale = Locale(identifier: requestedLocaleID)
        } else {
            explicitLocale = settings.effectiveLocale
        }
        let resolvedLocale: Locale?
        if let explicitLocale {
            resolvedLocale = explicitLocale
        } else if engine.descriptor.supportsAutomaticLanguageDetection {
            resolvedLocale = nil
        } else {
            resolvedLocale = manifestLocaleID.flatMap { $0.isEmpty ? nil : Locale(identifier: $0) }
        }

        // Fail fast on a language the selected model can't handle, before spending time on noise cleaning.
        if let whisper = engine as? WhisperKitTranscriptionEngine,
           !WhisperModelCatalog.supportsLocale(resolvedLocale, for: whisper.modelVariant) {
            throw TranscriptionError.unsupportedLocale(resolvedLocale?.identifier ?? "unknown")
        }
        if let parakeet = engine as? ParakeetTranscriptionEngine,
           !ParakeetModelCatalog.supportsLocale(resolvedLocale, for: parakeet.modelVariant) {
            throw TranscriptionError.unsupportedLocale(resolvedLocale?.identifier ?? "unknown")
        }
        #if os(macOS)
        if engine is CohereTranscriptionEngine,
           !CohereModelCatalog.supportsLocale(resolvedLocale) {
            throw TranscriptionError.unsupportedLocale(resolvedLocale?.identifier ?? "unknown")
        }
        #endif

        var workingAudioURL = attempt.audioURL
        var denoiseTempDirectory: URL?
        defer {
            if let denoiseTempDirectory {
                try? FileManager.default.removeItem(at: denoiseTempDirectory)
            }
        }

        // Stage 1: background noise cleaning on a temporary copy.
        let modelMissing = !installedDenoiseQualities.contains(denoiseQuality)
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
            await prepareMemory(for: .denoiser)
            do {
                let cleaned = try await denoiseService.denoiseToTemporaryWAV(
                    from: attempt.audioURL,
                    quality: denoiseQuality,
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

        // Stage 2 & 3: For Parakeet or Cohere + diarization, run diarization first so we can align
        // speakers at word-level BEFORE grouping segments (splitting cleanly on every speaker turn).
        #if os(macOS)
        let supportsWordDiarization = (engine is ParakeetTranscriptionEngine) || (engine is CohereTranscriptionEngine)
        #else
        let supportsWordDiarization = (engine is ParakeetTranscriptionEngine)
        #endif
        if shouldDiarize, supportsWordDiarization {
            var turns: [DiarizedTurn] = []
            if !Task.isCancelled {
                let token = beginStage("Identifying speakers…", progress: 0)
                await prepareMemory(for: .diarizer)
                do {
                    turns = try await diarizerService.diarize(
                        audioURL: workingAudioURL,
                        downloadProgressHandler: stageDownloadHandler(token, label: "speaker identification models"),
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
            }
            try Task.checkCancellation()

            transcribeStageToken = beginStage("Transcribing…", progress: nil)
            if let parakeetEngine = engine as? ParakeetTranscriptionEngine {
                await prepareMemory(for: .parakeet)
                return try await parakeetEngine.transcribe(
                    recordingId: attempt.key.recordingId,
                    audioURL: workingAudioURL,
                    locale: resolvedLocale,
                    diarizedTurns: turns.isEmpty ? nil : turns
                )
            }
            #if os(macOS)
            if let cohereEngine = engine as? CohereTranscriptionEngine {
                await prepareMemory(for: .cohere)
                return try await cohereEngine.transcribe(
                    recordingId: attempt.key.recordingId,
                    audioURL: workingAudioURL,
                    locale: resolvedLocale,
                    diarizedTurns: turns.isEmpty ? nil : turns
                )
            }
            #endif
        }

        // Stage 2: speech recognition (the denoiser is unloaded first on iPhone).
        transcribeStageToken = beginStage("Transcribing…", progress: nil)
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
                    downloadProgressHandler: stageDownloadHandler(token, label: "speaker identification models"),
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
        }
        return transcript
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
