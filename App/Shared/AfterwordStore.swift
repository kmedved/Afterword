import AfterwordCore
import Foundation
#if !os(watchOS)
import Network
#endif
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#elseif os(watchOS)
import WidgetKit
#endif

/// Central `@MainActor` application coordinator shared across Mac, iPhone, and Apple Watch targets.
///
/// Views read the store and its services directly and are redrawn only for the properties they read. Nothing forwards
/// one service's changes to the views of another.
@MainActor
@Observable
final class AfterwordStore {
    static let shared = AfterwordStore()

    #if os(watchOS)
    let device = SourceDevice.appleWatch
    #elseif os(iOS)
    let device = SourceDevice.iPhone
    #else
    let device = SourceDevice.mac
    #endif

    // MARK: - Published State

    private(set) var liveRecordings: [StoredRecording] = [] {
        didSet {
            liveSearchResult.invalidate()
            noteSearchResult.invalidate()
        }
    }
    private(set) var trashedRecordings: [StoredRecording] = [] {
        didSet { trashedSearchResult.invalidate() }
    }
    /// What the current search matched in each list, so a redraw doesn't search again. Filled in while a view draws,
    /// so never observed.
    @ObservationIgnored private var liveSearchResult = LibrarySearchResult<StoredRecording>()
    @ObservationIgnored private var trashedSearchResult = LibrarySearchResult<StoredRecording>()
    /// The recordings a search made among the notes also found.
    @ObservationIgnored private var noteSearchResult = LibrarySearchResult<StoredRecording>()
    var searchQuery: String = ""
    private(set) var downloadingAudioIDs: Set<UUID> = []
    private(set) var bannerMessage: String?

    #if !os(watchOS)
    private(set) var syncStatus: CloudSyncStatus = .idle
    private(set) var cachedAudioBytes: Int64 = 0
    /// Number of imports in progress (several can overlap, e.g. a Share Sheet batch plus a Files import).
    private(set) var activeImportCount = 0
    var isImportingAudio: Bool { activeImportCount > 0 }
    #endif

    // MARK: - Sub-Services

    let rootURL: URL
    let log: AppLog
    /// `--seed-demo` uses its own defaults suite so demo runs never change real preferences.
    let defaults: UserDefaults
    let settings: AfterwordSettings
    let capture: AudioCaptureService
    let repository: FileRecordingRepository

    #if !os(watchOS)
    let notes: NotesStore
    /// A recording something outside the library's screens wants shown.
    var recordingToShow: UUID?
    let playback: AudioPlaybackService
    private(set) var transcription: TranscriptionCoordinator?
    private(set) var cloudSync: AfterwordCloudSync?
    #if os(iOS) || os(macOS)
    /// The Private section's way to iCloud, in its own store. Only the library's store has a `cloudSync`.
    @ObservationIgnored private let privateSync: PrivateLibrarySync?
    private var librarySync: (any LibrarySync)? { (privateSync as (any LibrarySync)?) ?? cloudSync }
    /// This is the Private section's store, which is there only while the section is unlocked.
    var isPrivate: Bool { privateSync != nil }
    /// The library's Private section. The section's own store has the same one.
    @ObservationIgnored private(set) lazy var privateSection = PrivateSection(library: self)
    /// Where files go that are only needed for a moment.
    @ObservationIgnored let temporaryFolder: URL
    #endif
    #endif

    #if os(iOS) || os(watchOS)
    private(set) var watchTransfer: WatchTransferService?
    #endif

    @ObservationIgnored private let quickCapture = QuickCaptureDispatcher()
    @ObservationIgnored private var recordingBegan: ContinuousClock.Instant?
    /// A tap or toggle this soon after a start was meant to start that same recording, not to stop it.
    var recordingJustStarted: Bool {
        recordingBegan.map { .now - $0 < QuickCapturePlanner.sameStartWindow } ?? false
    }

    #if os(watchOS)
    /// Active top-level page in `WatchRootView`; intents and complication deep links jump here.
    var watchSelectedPage: WatchQuickCapturePage = .record
    @ObservationIgnored private let watchComplicationStore = WatchComplicationSnapshotStore.mainBundleAppGroup()
    #endif

    #if os(iOS)
    private let audioCache: AudioCacheManager
    /// The keyboard's warm dictation session (never part of the recordings library).
    private(set) var dictationSession: PhoneDictationSessionService?
    /// `afterword://keyboard/setup` asked for the Keyboard settings.
    var keyboardSetupRequested = false
    /// The keyboard opened Afterword to dictate, and that dictation hasn't ended yet.
    var keyboardHandoffRequested = false
    /// Goes up when a control, the Lock Screen, the Action Button or Siri starts a recording, to bring its controls on
    /// screen.
    private(set) var quickCaptureStarts = 0
    @ObservationIgnored private let recordingActivity: PhoneRecordingActivity
    #endif

    #if os(macOS)
    let loginItem = LoginItemService()
    /// System-wide push-to-talk dictation (never part of the recordings library).
    private(set) var dictation: MacDictationController?
    /// Opt-in live transcription while recording on Mac (leaves v1's `.aac` archive untouched).
    private(set) var liveRecordingTranscriber: MacLiveRecordingTranscriber?
    /// Notices calls on this Mac and records them.
    private(set) var calls: MacCallRecorder?
    #endif

    private var didStart = false
    private var didPerformLaunchRecovery = false
    /// The library refresh running now, and the one that starts when it ends (`refreshLibrary`).
    private var libraryRefresh: Task<Void, Never>?
    private var nextLibraryRefresh: Task<Void, Never>?
    private var launchRecoveryTask: Task<Void, Never>?
    private var lastLaunchSyncAt: Date?
    #if os(iOS)
    /// Keyboard models this launch already tried to download on its own (`ensureKeyboardModel`).
    private var keyboardModelAutoDownloads: Set<String> = []
    #elseif os(macOS)
    /// Default Mac models this launch already tried to download on its own (`ensureMacDefaultModels`).
    private var macModelAutoDownloads: Set<String> = []
    #endif
    #if !os(watchOS)
    /// Where Play starts a recording that isn't loaded yet: at the words searched for (`cuePlayback`).
    private var playbackCue: (recordingID: UUID, milliseconds: Int)?
    /// One download per recording; later callers await the same task instead of being dropped.
    private var downloadTasks: [UUID: Task<StoredRecording?, Never>] = [:]
    /// Recordings whose audio a request is about to use (between download and queueing), never evicted.
    private var inFlightProtectedAudioIDs: Set<UUID> = []
    /// Bumped when recording starts, so a playback request still waiting on a download never takes over
    /// the audio session afterwards.
    private var playbackRequestGeneration = 0
    /// The recording a playback request is currently waiting on (e.g. its audio download).
    private var pendingPlaybackRecordingID: UUID?
    /// Hidden from the library immediately while a permanent delete is being handed to CloudKit.
    private var locallyDeletingIDs: Set<UUID> = []
    #endif
    #if os(iOS)
    private var isIngestingSharedInbox = false
    private var needsAnotherSharedInboxPass = false
    private var isEnforcingCacheLimit = false
    private var needsAnotherCacheEnforcement = false
    private var keyboardPrefsObserver: KeyboardBridgeSignalObserver?
    #endif
    #if !os(watchOS)
    /// Summaries being made, or that failed, by recording and preset (`generateSummary`).
    private(set) var summaryJobs: [String: SummaryJob] = [:]
    @ObservationIgnored private var summaryTasks: [String: Task<Void, Never>] = [:]
    /// One-off custom prompt answers ("Ask about this recording") and their running/failed jobs, per recording.
    private(set) var customSummaryJobs: [UUID: SummaryJob] = [:]
    private(set) var customSummaryAnswers: [UUID: CustomSummaryAnswer] = [:]
    @ObservationIgnored private var customSummaryTasks: [UUID: Task<Void, Never>] = [:]
    /// On-demand or automatic title generation jobs, per recording.
    private(set) var titleJobs: [UUID: SummaryJob] = [:]
    @ObservationIgnored private var titleTasks: [UUID: Task<Void, Never>] = [:]
    /// Cross-recording recency memory of speaker names entered by the user or synced from other devices.
    private(set) var speakerNameHistory: SpeakerNameHistory
    #endif
    #if os(iOS) || os(macOS)
    /// The latest dictionary exchange with the sync ledger; each waits for the one before it.
    private var dictationExchange: Task<Bool, Never>?
    #endif
    #if os(macOS)
    /// Picks up what a second copy of the app records or imports in this library while this one runs.
    private var importChangeWatcher: ImportLibraryChangeWatcher?
    /// Picks up notes `afterword notes` or a second copy of the app wrote.
    private var notesWatcher: FolderWatcher?
    private static let lastTrashPurgeKey = "afterword.mac.lastExpiredTrashPurgeAt"
    private var isPurgingExpiredTrash = false
    private var trashPurgeTimer: Timer?
    /// Held from launch to exit by the one copy of Afterword that owns this library (`claimLibrary`).
    private var libraryLock: ExclusiveFileLock?
    /// The dictionary and per-app profiles this copy launched with, until its first exchange with the sync ledger
    /// (at launch, or once it owns the library): what changed here since is measured against them.
    private var dictationAtLaunch: (vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles)?
    #endif
    /// False only on a Mac where another copy of Afterword has this library open. That copy runs launch recovery,
    /// the transcription queue and iCloud sync; this one shows the library and saves what it records and imports.
    private var ownsLibrary = true

    init(rootURL: URL? = nil) {
        let baseRoot = rootURL ?? Self.defaultRootURL()
        self.rootURL = baseRoot
        self.log = AppLog(rootURL: baseRoot)
        let defaults = Self.isDemoMode
            ? (UserDefaults(suiteName: "com.kmedved.afterword.demo") ?? .standard)
            : .standard
        self.defaults = defaults
        self.settings = AfterwordSettings(defaults: defaults)
        self.repository = FileRecordingRepository(rootURL: baseRoot)
        self.capture = AudioCaptureService(device: device, rootURL: baseRoot, log: log, defaults: defaults)

        #if !os(watchOS)
        self.notes = NotesStore(repository: NoteRepository(rootURL: baseRoot), settings: NotesSettings(defaults: defaults), log: log)
        self.playback = AudioPlaybackService(log: log)
        self.speakerNameHistory = SpeakerNameHistory.load(
            from: baseRoot.appendingPathComponent("SpeakerNameHistory.json")
        )
        self.privateSync = nil
        self.temporaryFolder = FileManager.default.temporaryDirectory
        #endif

        #if os(iOS)
        self.audioCache = AudioCacheManager(
            indexURL: baseRoot.appendingPathComponent("AudioCacheIndex.json"),
            maxCacheBytes: settings.iPhoneAudioCacheLimitBytes
        )
        self.recordingActivity = PhoneRecordingActivity(log: log)
        #endif

        bindSubservices()
    }

    #if os(iOS) || os(macOS)
    /// The Private section's recordings and notes, over their sealed files. It shares the library's microphone, player and
    /// settings. `openedFiles` is where files are opened that can't be read from memory; it goes when the section locks.
    init(privateStores stores: PrivateStores, openedFiles: URL, beside library: AfterwordStore, section: PrivateSection) {
        rootURL = stores.recordings.layout.rootURL
        (log, defaults, settings) = (library.log, library.defaults, library.settings)
        (capture, playback) = (library.capture, library.playback)
        repository = stores.recordings
        notes = NotesStore(repository: stores.notes, settings: library.notes.settings, openedFiles: openedFiles, log: library.log)
        // The names typed in the library are suggested here too. The other way around they never are.
        speakerNameHistory = library.speakerNameHistory
        let sync = PrivateLibrarySync(cloud: library.cloudSync, stores: stores)
        privateSync = sync
        temporaryFolder = openedFiles
        #if os(iOS)
        (audioCache, recordingActivity) = (library.audioCache, library.recordingActivity)
        dictationSession = library.dictationSession
        #else
        dictation = library.dictation
        #endif
        didStart = true
        privateSection = section
        notes.askToMove = { section.ask(.outOfPrivate, notes: $0) }
        notes.onChange = { noteIDs, topicIDs in
            Task { await sync.cloud?.markPrivateChanged(noteIDs.map { .note($0) } + topicIDs.map { .topic($0) }) }
        }
        notes.download = { attachmentID, noteID in
            guard let cloud = sync.cloud else { throw StoreError.noCloudSync }
            try await cloud.downloadPrivateAsset(.attachment(attachmentID, of: noteID))
            guard let note = try stores.notes.loadNote(noteID) else { throw NoteRepositoryError.noteNotFound(noteID) }
            return note
        }
        guard let models = library.transcription else { return }
        do {
            transcription = try TranscriptionCoordinator(
                privateRecordings: repository, stateFileURL: transcriptionQueueURL, openedFiles: openedFiles, beside: models,
                onTranscriptSaved: { [weak self] recordingID, engineID, reason in
                    await sync.recordTranscriptCreated(recordingID: recordingID, engineID: engineID)
                    await self?.refreshLibrary()
                    if reason == .firstTranscription { self?.maybeAutoTitle(recordingID: recordingID, engineID: engineID) }
                }
            )
        } catch {
            log.error("Couldn't open the Private section's transcription queue: \(error)")
        }
    }

    /// The section is locking: what was typed is saved, and nothing of it goes on.
    func closePrivate() {
        notes.saveTyping()
        playbackRequestGeneration += 1
        playback.stopIfPlaying(under: rootURL)
        transcription?.stopStarting()
        summaryTasks.values.forEach { $0.cancel() }
        titleTasks.values.forEach { $0.cancel() }
        customSummaryTasks.values.forEach { $0.cancel() }
    }

    /// One of its recordings, or a sound attached to one of its notes, is playing.
    var isPlayingPrivate: Bool { playback.isPlaying && playback.isLoaded(under: rootURL) }

    /// Stops the player when what it plays from the section was deleted, by another device say.
    func stopPlayingDeleted() {
        guard playback.isLoaded(under: rootURL), let id = playback.loadedRecordingID,
              !(liveRecordings + trashedRecordings).contains(where: { $0.id == id }),
              !notes.binder.notes.values.contains(where: { $0.attachments.contains { $0.id == id } }) else { return }
        playback.stop()
    }
    #endif

    static var isDemoMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--seed-demo")
    }

    private static func defaultRootURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        return appSupport.appendingPathComponent(isDemoMode ? "Afterword-Demo" : "Afterword", isDirectory: true)
    }

    private func bindSubservices() {
        capture.onClipFinalized = { [weak self] clip in
            guard let self else { return }
            try await self.handleFinalizedCapture(clip)
        }
        #if os(iOS) || os(macOS)
        capture.onPrivateDraftFinished = { [weak self] in await self?.privateSection.takeIn() }
        #endif
        #if os(iOS)
        capture.onRecordingStarted = { [weak self] in
            guard let self else { return }
            recordingBegan = .now
            // Backstop for any capture path that doesn't go through `startRecording`.
            dictationSession?.yieldToRecording()
            recordingActivity.start(at: capture.startedAt ?? .now)
        }
        capture.onRecordingEnded = { [weak self] in self?.recordingActivity.end() }
        #elseif os(watchOS)
        capture.onRecordingStarted = { [weak self] in
            self?.recordingBegan = .now
            self?.syncWatchComplicationSnapshot()
        }
        capture.onRecordingEnded = { [weak self] in self?.syncWatchComplicationSnapshot() }
        #else
        capture.onRecordingStarted = { [weak self] in
            self?.recordingBegan = .now
            self?.calls?.recordingStarted()
        }
        capture.onRecordingEnded = { [weak self] in self?.calls?.recordingEnded() }
        #endif
        #if !os(watchOS)
        notes.onChange = { [weak self] noteIDs, topicIDs in
            guard let self else { return }
            if self.ownsLibrary {
                Task { await self.cloudSync?.markNotesChanged(noteIDs, topics: topicIDs) }
            } else {
                try? self.notes.repository.signalChange()
            }
        }
        notes.askToMove = { [weak self] in self?.privateSection.ask(.intoPrivate, notes: $0) }
        notes.download = { [weak self] attachmentID, noteID in
            guard let sync = self?.cloudSync else { throw StoreError.noCloudSync }
            return try await sync.downloadNoteAttachment(attachmentID, of: noteID)
        }
        // Never release the shared audio session out from under an active recording.
        playback.shouldDeactivateSessionOnStop = { [weak self] in
            guard let self else { return true }
            #if os(iOS)
            // Nor out from under the keyboard's warm dictation session.
            if self.dictationSession?.isWarm == true { return false }
            #endif
            return !self.capture.isRecording && !self.capture.isTransitioning
        }
        #if os(iOS)
        playback.onWillActivatePlayback = { [weak self] in
            self?.dictationSession?.yieldToPlayback()
        }
        #endif
        #endif
    }

    // MARK: - Lifecycle

    /// Synchronous early startup called from AppDelegate `didFinishLaunching` so WCSession and
    /// services are active before locked-phone background deliveries arrive.
    func startServices() {
        guard !didStart else { return }
        didStart = true
        log.info("Starting Afterword on \(device.displayName) (\(ProcessInfo.processInfo.operatingSystemVersionString))")
        #if os(macOS)
        claimLibrary()
        #endif

        #if os(watchOS)
        do {
            let service = try WatchTransferService(rootURL: rootURL, log: log)
            service.onOutboxChanged = { [weak self] in self?.syncWatchComplicationSnapshot() }
            watchTransfer = service
            // Demo runs never talk to a real paired iPhone.
            if !Self.isDemoMode {
                service.activate()
            }
        } catch {
            log.error("Failed initializing WatchTransferService: \(error)")
        }
        // Clear any stale `isRecording = true` left in the shared snapshot by a prior crash/kill.
        syncWatchComplicationSnapshot()
        #elseif os(iOS)
        recordingActivity.endLeftovers()
        do {
            let service = try WatchTransferService(
                repository: repository,
                rootURL: rootURL,
                log: log,
                persistUploadIntent: { [weak self] in await self?.cloudSync?.recordLocalUploadIntent(id: $0) },
                onIngested: { [weak self] in
                    await self?.refreshLibrary()
                    self?.syncInBackground()
                }
            )
            watchTransfer = service
            // Demo runs must never acknowledge (and so delete) real Watch recordings into demo storage.
            if !Self.isDemoMode {
                service.activate()
            }
        } catch {
            log.error("Failed initializing iPhone WatchTransferService: \(error)")
        }
        #endif

        #if os(iOS) || os(macOS)
        if ownsLibrary {
            PrivateSection.removeOpenedFiles(libraryRoot: rootURL)
            startCloudSync()
        }
        #endif
        #if os(macOS)
        notesWatcher = FolderWatcher(notes.repository.layout.notesDirectoryURL) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.notes.reload()
                await self?.cloudSync?.reconcileNotesChangedOutside()
            }
        }
        #endif

        #if !os(watchOS)
        // Multi-GB CoreML models are re-downloadable: keep the whole `Models/` tree out of iCloud/iTunes
        // device backups and Time Machine.
        let modelsRoot = rootURL.appendingPathComponent("Models", isDirectory: true)
        try? modelsRoot.createBackupExcludedDirectory()
        let parakeetModelsRoot = Self.parakeetModelsRoot(appModelsRoot: modelsRoot, log: log)
        #if os(iOS)
        settings.pinCompactParakeetDefaultIfNeeded(
            installedVariants: ParakeetModelStore(modelsRootURL: parakeetModelsRoot, log: log).installedVariantsForDictation()
        )
        #endif
        do {
            let coordinator = try TranscriptionCoordinator(
                repository: repository,
                // The copy that owns the library is still writing the queue; `takeOverLibrary` opens it.
                stateFileURL: ownsLibrary ? transcriptionQueueURL : nil,
                modelsRootURL: modelsRoot.appendingPathComponent("WhisperKit", isDirectory: true),
                parakeetModelsRootURL: parakeetModelsRoot,
                cohereModelsRootURL: modelsRoot.appendingPathComponent("Cohere", isDirectory: true),
                denoiseModelsRootURL: modelsRoot.appendingPathComponent("Denoiser", isDirectory: true),
                diarizerModelsRootURL: modelsRoot.appendingPathComponent("Diarizer", isDirectory: true),
                settings: settings,
                supportsAutomaticQueue: device == .mac,
                log: log,
                onTranscriptSaved: { [weak self] recordingID, engineID, reason in
                    await self?.cloudSync?.recordTranscriptCreated(recordingID: recordingID, engineID: engineID)
                    await self?.refreshLibrary()
                    self?.syncInBackground()
                    if reason == .firstTranscription {
                        self?.maybeAutoTitle(recordingID: recordingID, engineID: engineID)
                    }
                }
            )
            transcription = coordinator
        } catch {
            log.error("Failed initializing TranscriptionCoordinator: \(error)")
        }
        #endif

        #if os(iOS)
        if !Self.isDemoMode {
            let session = PhoneDictationSessionService(
                log: log,
                // Starting or stopping counts as recording: the session is changing hands.
                isRecordingLibraryAudio: { [weak self] in
                    guard let self else { return false }
                    return self.capture.isRecording || self.capture.isTransitioning
                },
                isPlayingLibraryAudio: { [weak self] in self?.playback.isPlaying ?? false },
                installedParakeetVariants: { [weak self] in
                    self?.transcription?.installedVariants(ParakeetModelCatalog.engineID) ?? []
                },
                transcribeWithParakeet: { [weak self] url, locale, variant in
                    guard let coordinator = self?.transcription else {
                        throw TranscriptionCoordinator.WarmDictationError.modelNotInstalled
                    }
                    return try await coordinator.transcribeWarmDictationWithParakeet(audioURL: url, locale: locale, variant: variant)
                },
                isCohereNanoInstalled: { CohereNanoModelStore.isInstalled() },
                transcribeWithCohereNano: { [weak self] url, verbatim in
                    guard let coordinator = self?.transcription else {
                        throw TranscriptionCoordinator.WarmDictationError.cohereNanoNotInstalled
                    }
                    return try await coordinator.transcribeWarmDictationWithCohereNano(audioURL: url, verbatim: verbatim)
                },
                // The warm session never opens the microphone under library playback.
                onWillStartWarmSession: { [weak self] in
                    guard let playback = self?.playback, playback.isPlaying else { return }
                    playback.stop()
                }
            )
            session.activate()
            dictationSession = session
            // Mirror existing personal vocabulary into the narrow shared-speech App Group on launch (offline-safe).
            if let bridge = session.bridge ?? KeyboardBridge.shared() {
                SharedSpeechModels.mirrorPreferences(bridge.preferences, log: log)
            }
            // Sync iPhone keyboard dictionary changes to the narrow shared-speech group (offline-safe)
            // and up to CloudKit's `Library` zone.
            keyboardPrefsObserver = KeyboardBridgeSignalObserver(.preferences) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          let bridge = self.dictationSession?.bridge ?? KeyboardBridge.shared() else { return }
                    SharedSpeechModels.mirrorPreferences(bridge.preferences, log: self.log)
                    await self.syncDictation(applyingLedger: false)
                }
            }
        }
        #endif

        #if os(macOS)
        let liveTranscriber = MacLiveRecordingTranscriber(
            cohereModelsRootURL: modelsRoot.appendingPathComponent("Cohere", isDirectory: true),
            parakeetModelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
            log: log
        )
        liveRecordingTranscriber = liveTranscriber

        let calls = MacCallRecorder(store: self)
        self.calls = calls
        // Two copies would both offer, and both record, the same call.
        if ownsLibrary { calls.start() }

        // Push-to-talk runs from launch (Login Item, library window closed), never from a window's task.
        // Demo runs never install a global hotkey or touch the real dictation history.
        if !Self.isDemoMode {
            let controller = MacDictationController(
                rootURL: rootURL,
                parakeetModelsRootURL: rootURL
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent("Parakeet", isDirectory: true),
                cohereModelsRootURL: rootURL
                    .appendingPathComponent("Models", isDirectory: true)
                    .appendingPathComponent("Cohere", isDirectory: true),
                defaults: defaults,
                log: log
            )
            controller.onSyncedPreferencesChanged = { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.syncDictation(applyingLedger: false)
                }
            }
            // Pinned-project symbols this Mac scans go to its own `Library`-zone record, so a Mac
            // with no pinned repos (Mac Studio) still gets the hub's (M5 Hub) identifiers.
            let hostLabel = MacDictationController.hostLabel
            controller.onLocalProjectSymbolsScanned = { [weak self] symbols in
                Task { @MainActor [weak self] in
                    await self?.cloudSync?.publishLocalProjectSymbols(symbols, hostLabel: hostLabel)
                }
            }
            controller.showsPrivateSection = { [weak self] in self?.privateSection.isShowing == true }
            dictation = controller
            dictationAtLaunch = (controller.preferences.vocabulary, controller.preferences.appProfiles)
            #if AFTERWORD_OWNER_BUILD
            controller.receiveHandhelds { [weak self] audio, id, recordedAt in
                guard let self else { throw CancellationError() }
                // No title of its own, so automatic titles name it like any other recording.
                _ = try await self.importAudioFileOrThrow(from: audio, titleOverride: "", recordingID: id, createdAt: recordedAt)
            }
            #endif
            controller.start()
            if let coordinator = transcription {
                // Settings' Remove unloads the model from dictation first; a download (or removal)
                // refreshes dictation's installed list and warms the selected model when it arrives.
                coordinator.willRemoveModel = { [weak controller] model in
                    await controller?.modelWillBeRemoved(model) ?? true
                }
                Task { [weak controller] in
                    let installed = Observations { coordinator.installedModels }
                    for await _ in installed.dropFirst() { controller?.refreshInstalledModels() }
                }
            }
        }

        // An always-on hub rarely relaunches or re-activates its window: check 30-day Trash expiry hourly
        // (the purge itself is throttled to once per 24 h and only runs after a fresh CloudKit fetch).
        // Nothing else wakes an idle hub for a failed transcription whose next automatic try has come due.
        trashPurgeTimer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            Task.detached(priority: .utility) { AudioDenoiseService.sweepStaleTemporaryOutputs() }
            Task { @MainActor [weak self] in
                if self?.settings.autoTranscribeOnThisMac == true { self?.transcription?.scheduleDrain() }
                await self?.purgeExpiredTrashIfDue(requireFreshSync: true)
            }
        }
        #endif
    }

    #if os(macOS)
    // MARK: - One library owner per Mac

    /// Makes this copy the library's owner, or leaves that to the copy that already is and keeps trying. Launching a
    /// second copy happens on purpose (a debug build beside the installed app) and in passing: after an update or a
    /// restart the new copy starts while the old one is still quitting.
    private func claimLibrary() {
        #if DEBUG
        // A verifier only reads its own files and exits. It never takes the library from the app.
        if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--verify-") }) {
            ownsLibrary = false
            return
        }
        #endif
        let lockURL = ExclusiveFileLock.libraryLockURL(libraryRoot: rootURL)
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        switch ExclusiveFileLock.claim(lockURL) {
        case .held(let lock):
            libraryLock = lock
        case .unavailable(let reason):
            log.warning("Couldn't lock the library (\(reason)); starting without the lock")
        case .inUse:
            ownsLibrary = false
            log.info("Another Afterword has this library open; recovery, transcription and iCloud sync wait for it to quit")
            Task { @MainActor [weak self] in
                while true {
                    try? await Task.sleep(for: .seconds(2))
                    guard let self else { return }
                    if case .held(let lock) = ExclusiveFileLock.claim(lockURL) {
                        self.takeOverLibrary(lock)
                        return
                    }
                }
            }
        }
    }

    /// The other copy quit: starts what `startServices` and launch recovery left to it.
    private func takeOverLibrary(_ lock: ExclusiveFileLock) {
        libraryLock = lock
        ownsLibrary = true
        log.info("This copy now owns the library; starting recovery, transcription and iCloud sync")
        PrivateSection.removeOpenedFiles(libraryRoot: rootURL)
        startCloudSync()
        transcription?.openQueue(at: transcriptionQueueURL)
        // What this Mac's pinned projects hold now, for the other Macs.
        dictation?.rescanPinnedProjects()
        calls?.start()
        Task { await performLaunchRecovery() }
    }
    #endif

    #if !os(watchOS)
    private var transcriptionQueueURL: URL {
        rootURL.appendingPathComponent("TranscriptionQueue.json")
    }

    /// Edits and on-demand work are refused while another copy owns the library: that copy wouldn't see them, and
    /// only it sends changes to iCloud.
    func requireLibrary() -> Bool {
        if !ownsLibrary {
            bannerMessage = "Another copy of Afterword has this library open. Quit it, then try again."
        }
        return ownsLibrary
    }
    #endif

    #if os(iOS) || os(macOS)
    private func startCloudSync() {
        guard !Self.isDemoMode else {
            syncStatus = .synced(Date())
            return
        }
        // Sync calls back from CloudKit's delegate. What it says is applied in order on the main queue. What starts
        // work is a detached task: a plain `Task` would carry CloudKit's private task-local marker into whatever
        // syncs next, which CKSyncEngine then refuses (CBT-50).
        #if os(macOS)
        // Other Macs' pinned-project symbols feed this Mac's dictation (names only).
        let projectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = { [weak self] change in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.dictation?.applySyncedProjectSymbols(change) } }
        }
        #else
        // And the iPhone's keyboard and warm session, through the App Group.
        let projectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = { [weak self] change in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.shareProjectSymbols(change) } }
        }
        #endif
        do {
            let sync = try AfterwordCloudSync(
                role: device == .iPhone ? .phone : .mac,
                repository: repository,
                notes: notes.repository,
                rootURL: rootURL.appendingPathComponent("CloudKit", isDirectory: true),
                log: log,
                onLibraryChanged: { [weak self] in
                    Task.detached { [weak self] in await self?.handleRemoteLibraryChange() }
                },
                onStatusChanged: { [weak self] status in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.syncStatus = status } }
                },
                onRecordingsRemoved: { [weak self] recordingIDs in
                    Task.detached { [weak self] in await self?.stopUsing(recordingIDs) }
                },
                onDictationLedgerChanged: { [weak self] in
                    Task.detached { [weak self] in await self?.syncDictation(applyingLedger: true) }
                },
                onProjectSymbolsChanged: projectSymbolsChanged,
                onCloudSettingsChanged: { [weak self] in
                    Task.detached { [weak self] in await self?.syncDictation(applyingLedger: true) }
                },
                onNotesChanged: { [weak self] in
                    Task.detached { [weak self] in await self?.notes.reload() }
                },
                onPrivateChanged: { [weak self] in
                    Task.detached { [weak self] in await self?.privateSection.refresh() }
                }
            )
            cloudSync = sync
            // Start CKSyncEngine eagerly so silent push/background wakes process even before UI opens.
            // Words the keyboard added while the app wasn't running are recorded first, before any
            // remote change is fetched; `startIfNeeded` queues them for upload.
            Task { [weak self] in
                await self?.exchangeDictation(applyingLedger: true, atLaunch: true)
                await sync.startIfNeeded()
            }
            #if os(macOS)
            let watcher = ImportLibraryChangeWatcher(libraryRoot: rootURL) { [weak self] in
                Task { @MainActor [weak self] in await self?.handleExternalImportChange() }
            }
            watcher.start()
            importChangeWatcher = watcher
            #endif
        } catch {
            log.error("Failed initializing AfterwordCloudSync: \(error)")
            syncStatus = .error(error.localizedDescription)
        }
    }
    #endif

    #if !os(watchOS)
    /// Where Parakeet's models live. On iPhone, in the App Group, so the keyboard can load them too;
    /// elsewhere, under the app's `Models/`.
    private static func parakeetModelsRoot(appModelsRoot: URL, log: AppLog) -> URL {
        let appRoot = appModelsRoot.appendingPathComponent("Parakeet", isDirectory: true)
        #if os(iOS)
        guard !isDemoMode, let shared = SharedSpeechModels.parakeetRoot else { return appRoot }
        try? shared.createBackupExcludedDirectory()
        // Folders downloaded before the keyboard could load them get its completion marker, then
        // complete Parakeet bundles are mirrored to the narrow shared-speech App Group.
        let allowedFolders = ParakeetModelStore.knownFolderNames
        Task.detached(priority: .utility) {
            await ParakeetModelStore(modelsRootURL: shared, log: log).markInstalledVariantsComplete()
            await SharedSpeechModels.parakeetMirror.syncAll(
                from: shared,
                allowedFolderNames: allowedFolders,
                log: log
            )
            await SharedSpeechModels.parakeetMirror.mirrorCohereNano(log: log)
            SharedSpeechModels.mirrorWordLists(log: log)
        }
        return shared
        #else
        return appRoot
        #endif
    }
    #endif

    func performLaunchRecovery() async {
        startServices()
        #if os(watchOS)
        capture.ensureRuntimeSession()
        #endif
        #if os(macOS)
        guard ownsLibrary else {
            // `takeOverLibrary` runs the recovery. Until then, drafts may be the other copy's live recording.
            await notes.reload()
            await refreshLibrary()
            await transcription?.refreshEngines()
            return
        }
        #endif
        if let launchRecoveryTask {
            await launchRecoveryTask.value
            return
        }
        guard !didPerformLaunchRecovery else { return }
        didPerformLaunchRecovery = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runLaunchRecovery()
        }
        launchRecoveryTask = task
        await task.value
    }

    private func runLaunchRecovery() async {
        // Recover any interrupted/killed drafts first
        let recovered = await capture.recoverLeftoverDrafts()
        for clip in recovered {
            do {
                try await handleFinalizedCapture(clip)
            } catch {
                log.error("Failed committing recovered clip \(clip.manifest.id): \(error)")
            }
        }

        #if os(watchOS)
        if Self.isDemoMode { await watchTransfer?.seedDemoOutboxIfEmpty() }
        await watchTransfer?.resume()
        #else
        if Self.isDemoMode {
            await DemoSeedService.seedIfEmpty(repository: repository, device: device, log: log)
            await DemoSeedService.seedNotesIfEmpty(notes: notes.repository, recordings: repository, log: log)
        }
        await notes.reload()
        await refreshLibrary()
        await transcription?.startup()
        let syncedLive = await sync()
        lastLaunchSyncAt = Date()
        if syncedLive {
            #if os(macOS)
            // Only auto-purge 30-day expired Trash AFTER a fresh CloudKit fetch AND only on the designated hub Mac.
            await purgeExpiredTrashIfNeeded()
            #endif
        }
        #if os(macOS)
        await ensureMacDefaultModels()
        #elseif os(iOS)
        await ingestSharedInboxIfNeeded()
        await enforcePhoneAudioCacheLimit()
        await refreshLibrary()
        #endif
        #endif
    }

    func handleSceneBecameActive() async {
        startServices()
        #if os(watchOS)
        capture.ensureRuntimeSession()
        #endif
        #if os(macOS)
        guard ownsLibrary else {
            await notes.reload()
            await refreshLibrary()
            return
        }
        #endif
        // On a cold launch, activation arrives while launch recovery runs: let it finish (it already syncs)
        // instead of racing it with a second drain and sync.
        if let launchRecoveryTask {
            await launchRecoveryTask.value
        }
        #if os(watchOS)
        capture.ensureRuntimeSession()
        #endif
        #if os(iOS) || os(watchOS)
        await watchTransfer?.resume()
        #endif
        #if !os(watchOS)
        await notes.reload()
        await refreshLibrary()
        transcription?.scheduleDrain()
        #if os(iOS)
        await ingestSharedInboxIfNeeded()
        // Settings changed in the keyboard while the app was suspended reach other apps now, and words
        // it added are recorded for upload before the next fetch.
        if let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() {
            SharedSpeechModels.mirrorPreferences(bridge.preferences, log: log)
        }
        await exchangeDictation(applyingLedger: true)
        #endif
        let syncedRecently = lastLaunchSyncAt.map { Date().timeIntervalSince($0) < 15 } ?? false
        if !syncedRecently {
            #if os(macOS)
            if await sync() { await purgeExpiredTrashIfDue(requireFreshSync: false) }
            #else
            await sync()
            await enforcePhoneAudioCacheLimit()
            await refreshLibrary()
            #endif
        }
        #endif
        #if os(iOS)
        await ensureKeyboardModel()
        #elseif os(macOS)
        await ensureMacDefaultModels()
        #endif
    }

    #if os(macOS)
    /// On a fresh Mac with an unmetered connection, automatically fetches:
    /// 1. Fast Local (`CleanupTaggerV3.1`, ~30 MB) when `cleanupTier == .localTagger` and missing.
    /// 2. `Cohere 2.0 (2B)` when no local speech model is installed yet, automatic engine selection
    ///    is active, and at least 10 GB of disk space is available—so day-1 Mac dictation gets
    ///    Cohere 2B instead of silently staying on Apple Speech.
    /// Runs at most once per launch per model and never in demo mode or CLI verifiers.
    func ensureMacDefaultModels() async {
        guard !Self.isDemoMode, let coordinator = transcription else { return }
        let wantsTagger = dictation?.preferences.cleanupTier == .localTagger
            && MacCleanupTaggerService.shared.status == .notInstalled
            && !macModelAutoDownloads.contains("cleanup-tagger")
        let noLocalASRInstalled = !coordinator.installedModels.contains { if case .speech = $0 { true } else { false } }
        let usesAutomaticEngine = (dictation?.preferences.engine == .automatic)
            || settings.defaultEngineID == AfterwordSettings.automaticEngineID
        let wantsCohere2B = noLocalASRInstalled
            && usesAutomaticEngine
            && !macModelAutoDownloads.contains(CohereModelCatalog.cohere2BID)
            && PinnedModelInstaller.freeBytes(at: rootURL) ?? 0 >= 10_000_000_000
        guard wantsTagger || wantsCohere2B else { return }
        guard await NetworkConditions.isUnmetered() else { return }
        if wantsTagger {
            macModelAutoDownloads.insert("cleanup-tagger")
            log.info("Downloading Fast Local cleanup model on an unmetered network")
            MacCleanupTaggerService.shared.install()
        }
        if wantsCohere2B {
            macModelAutoDownloads.insert(CohereModelCatalog.cohere2BID)
            log.info("Downloading default Cohere 2.0 (2B) model for fresh Mac on an unmetered network")
            await coordinator.download(.speech(.cohere(CohereModelCatalog.cohere2BID)))
        }
    }
    #endif

    #if os(iOS)
    /// Downloads the models keyboard dictation needs (Cohere Nano / Parakeet V2, plus the 30 MB
    /// Fast Local cleanup tagger when selected) when missing and the network is Wi-Fi or another
    /// unmetered connection, once per launch per model (Nano again when it was cut short), so the
    /// keyboard dictates with them without anyone tapping Download. Never on cellular or Low Data
    /// Mode; Settings › Keyboard still has the buttons.
    func ensureKeyboardModel() async {
        guard !Self.isDemoMode, let coordinator = transcription,
              let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() else { return }
        let preferences = bridge.preferences
        // Automatic engine (CBT-86): the keyboard uses the best engine installed now, and the best
        // one for this iPhone downloads on Wi-Fi; an engine picked in Settings is kept as is.
        resolveAutomaticKeyboardEngine(bridge: bridge, coordinator: coordinator)
        let wanted = preferences.automaticEngine
            ? KeyboardAutomaticEngine.target(nanoEligible: CohereNanoKeyboardPolicy.isEligible())
            : KeyboardAutomaticEngine.Choice(engine: preferences.warmEngine, parakeetVariant: preferences.parakeetVariant)
        var speechModel: String?
        switch wanted.engine {
        case .appleSpeech:
            break
        case .parakeet:
            let variant = wanted.parakeetVariant
            if !coordinator.installedModels.contains(.speech(.parakeet(variant))), !keyboardModelAutoDownloads.contains(variant) {
                speechModel = variant
            }
        case .cohereNano:
            let id = WarmSessionEngine.cohereNano.rawValue
            if CohereNanoKeyboardPolicy.isEligible(), !CohereNanoModelStore.isInstalled(), !keyboardModelAutoDownloads.contains(id) {
                speechModel = id
            }
        }
        let wantsTagger = (preferences.effectiveHostCleanupTier == .localTagger || preferences.effectiveHostCleanupTier == .automatic)
            && PhoneCleanupTaggerInstaller.shared.status == .notInstalled
            && !keyboardModelAutoDownloads.contains("cleanup-tagger")
        guard speechModel != nil || wantsTagger else { return }
        guard await NetworkConditions.isUnmetered() else { return }
        if wantsTagger {
            keyboardModelAutoDownloads.insert("cleanup-tagger")
            log.info("Downloading Fast Local cleanup model on an unmetered network")
            PhoneCleanupTaggerInstaller.shared.install()
        }
        if let model = speechModel {
            keyboardModelAutoDownloads.insert(model)
            log.info("Downloading the keyboard's \(model) model on an unmetered network")
            if wanted.engine == .cohereNano {
                // One cut short (Afterword left the front) goes on when it's back.
                if !(await coordinator.download(.cohereNano)) { keyboardModelAutoDownloads.remove(model) }
            } else {
                await coordinator.download(.speech(.parakeet(model)))
            }
            resolveAutomaticKeyboardEngine(bridge: bridge, coordinator: coordinator)
        }
    }

    /// Points an Automatic keyboard at the best engine installed now (`KeyboardAutomaticEngine`).
    func resolveAutomaticKeyboardEngine(bridge: KeyboardBridge, coordinator: TranscriptionCoordinator) {
        let current = bridge.preferences
        guard current.automaticEngine else { return }
        let best = KeyboardAutomaticEngine.resolve(
            nanoEligible: CohereNanoKeyboardPolicy.isEligible(),
            nanoInstalled: CohereNanoModelStore.isInstalled(),
            installedParakeet: coordinator.installedVariants(ParakeetModelCatalog.engineID),
            preferredParakeet: current.parakeetVariant
        )
        guard current.warmEngine != best.engine || current.parakeetVariant != best.parakeetVariant else { return }
        bridge.updatePreferences { preferences in
            guard preferences.automaticEngine else { return }
            preferences.warmEngine = best.engine
            preferences.parakeetVariant = best.parakeetVariant
        }
        KeyboardBridgeSignal.preferences.post()
        log.info("Keyboard engine (Automatic): \(best.engine.rawValue)\(best.engine == .parakeet ? " \(best.parakeetVariant)" : "")")
    }
    #endif

    #if os(watchOS)
    func handleWatchBackgroundDelivery() async {
        startServices()
        await watchTransfer?.waitForBackgroundDelivery()
        await watchTransfer?.resume()
    }

    func handleWatchEnteredBackground() async {
        await watchTransfer?.handOverWaitingClips()
    }

    var watchOutboxItems: [WatchOutboxItem] {
        watchTransfer?.outboxItems ?? []
    }

    func handleWatchIncomingURL(_ url: URL) async {
        guard let action = WatchQuickCaptureURL.parse(url) else {
            log.info("Ignoring unsupported Watch URL \(url.absoluteString)")
            return
        }
        await handleQuickCapture(action)
    }

    private func syncWatchComplicationSnapshot() {
        let waitingCount = watchOutboxItems.count { !$0.isConfirmed }
        let snapshot = WatchComplicationSnapshot(
            isRecording: capture.isRecording,
            recordingStartedAt: capture.isRecording ? capture.startedAt : nil,
            waitingOutboxCount: waitingCount
        )
        if watchComplicationStore.saveIfChanged(snapshot) {
            WidgetCenter.shared.reloadTimelines(ofKind: WatchComplicationConstants.kind)
        }
    }
    #endif

    // MARK: - Capture Actions

    /// What an App Intent (Action Button, Control Center, Siri, Shortcuts), a widget or a complication asked for.
    @discardableResult
    func handleQuickCapture(_ action: QuickCaptureAction) async -> QuickCaptureOutcome {
        startServices()
        #if os(watchOS)
        let selectPage: (WatchQuickCapturePage) -> Void = { self.watchSelectedPage = $0 }
        #else
        let selectPage: (WatchQuickCapturePage) -> Void = { _ in }
        #endif
        let outcome = await quickCapture.handle(
            action,
            isRecording: { self.capture.isRecording },
            isTransitioning: { self.capture.isTransitioning },
            justStarted: { self.recordingJustStarted },
            selectPage: selectPage,
            startRecording: { await self.startRecording() },
            stopRecording: { await self.stopRecording() }
        )
        #if os(iOS)
        if outcome == .started || outcome == .alreadyRecording { quickCaptureStarts += 1 }
        #endif
        log.info("Quick capture \(action.rawValue) -> \(outcome.rawValue)")
        return outcome
    }

    #if os(iOS)
    /// Whether the recording going on has its Live Activity, which it has unless they are off for Afterword.
    func showRecordingActivity() -> Bool {
        recordingActivity.isShown(since: capture.startedAt ?? .now)
    }
    #endif

    #if !os(watchOS)
    /// Resolved concrete default engine ID (`settings.defaultEngineID`, resolving `"auto"` to the
    /// highest-quality locally installed engine on this device).
    var resolvedDefaultEngineID: String {
        if let transcription {
            return transcription.resolvedDefaultEngineID
        }
        if settings.defaultEngineID == AfterwordSettings.automaticEngineID {
            return AfterwordFormatters.appleSpeechEngineID
        }
        return settings.defaultEngineID
    }
    #endif

    /// Records the microphone, or with `call` both sides of a call (`MacCallRecorder`). The Private section's store records
    /// straight into the section.
    @discardableResult
    func startRecording(continuationOf: UUID? = nil, call: CallCaptureRequest? = nil) async -> Bool {
        #if !os(watchOS)
        // Stop playback before switching iOS audio session to `.record` so playback never disrupts capture,
        // and invalidate any playback request still waiting on a download.
        playbackRequestGeneration += 1
        playback.stop()
        #endif
        #if os(iOS)
        // A real recording always wins the microphone over keyboard dictation.
        dictationSession?.yieldToRecording()
        capture.prefersHighQualityBluetoothRecording = settings.highQualityBluetoothRecording
        #endif
        #if os(macOS)
        // The Private section's store has none.
        if settings.liveTranscriptionWhileRecording, let liveTranscriber = liveRecordingTranscriber {
            capture.livePCMObserver = liveTranscriber.startIfAvailable(
                preferredEngineID: resolvedDefaultEngineID,
                cohereVariant: settings.effectiveCohereModelVariant,
                parakeetVariant: settings.effectiveParakeetModelVariant,
                locale: settings.effectiveLocale
            )
        } else {
            capture.livePCMObserver = nil
        }
        #endif
        #if os(watchOS)
        let started = await capture.startRecording(continuationOf: continuationOf, call: call)
        #else
        let started = await capture.startRecording(continuationOf: continuationOf, call: call, into: privateSync?.stores)
        #endif
        #if os(macOS)
        if !started {
            capture.livePCMObserver = nil
            liveRecordingTranscriber?.cancel()
        }
        #endif
        return started
    }

    @discardableResult
    func stopRecording() async -> Bool {
        await capture.stopRecording(reason: .userStopped)
    }

    func startFollowUpAfterInterruption() async {
        let previous = capture.lastInterruptedRecordingID
        #if os(macOS)
        // An interrupted call goes on as a call.
        if let calls, liveRecordings.first(where: { $0.id == previous })?.manifest.isCall == true {
            await calls.record(calls.available, continuationOf: previous)
            return
        }
        #endif
        await startRecording(continuationOf: previous)
    }

    /// Commits a finished recording locally and returns right away; the CloudKit upload runs in the
    /// background so Stop never waits on the network (and Record is available again immediately).
    private func handleFinalizedCapture(_ clip: CapturedClip) async throws {
        #if os(watchOS)
        guard let watchTransfer else {
            // Keep the draft in place (recovered on next launch) rather than dropping it.
            throw StoreError.watchOutboxUnavailable
        }
        try await watchTransfer.enqueue(manifest: clip.manifest, audioURL: clip.audioURL)
        capture.cleanupDraftDirectory(clip.draftDirectoryURL)
        #else
        _ = try await repository.saveRecording(manifest: clip.manifest, audioSourceURL: clip.audioURL)
        // Persist upload intent BEFORE deleting the draft directory so a crash never strands audio.
        await cloudSync?.recordLocalUploadIntent(id: clip.manifest.id)
        capture.cleanupDraftDirectory(clip.draftDirectoryURL)
        #if os(macOS)
        // A draft recovered at launch must not take the words of a recording already under way.
        if clip.manifest.endReason != .recovered {
            capture.livePCMObserver = nil
            if let transcript = await liveRecordingTranscriber?.finishAndBuildTranscript(recordingID: clip.manifest.id) {
                do {
                    // The whole recording may already have been transcribed. This is only its preview.
                    let isFirstTranscript = try await repository.saveTranscript(transcript, rejectLowerQualityModel: true)
                    await cloudSync?.recordTranscriptCreated(recordingID: clip.manifest.id, engineID: transcript.engine)
                    if isFirstTranscript { maybeAutoTitle(recordingID: clip.manifest.id, engineID: transcript.engine) }
                } catch {
                    log.warning("Could not save live recording transcript: \(error.localizedDescription)")
                }
            }
        }
        #endif
        await showNewRecording()
        #endif
    }

    #if !os(watchOS)
    /// Shows a recording just saved and queued for iCloud, and gets it uploaded and transcribed in the background.
    private func showNewRecording() async {
        await refreshLibrary()
        #if os(macOS)
        transcription?.scheduleDrain()
        guard ownsLibrary else {
            // The copy that owns the library uploads and transcribes it, found by the same scan as an import. If that
            // copy quits first, the next owner's launch scan finds it: anything iCloud never confirmed is uploaded.
            _ = try? ImportLibraryChangeSignal.post(libraryRoot: rootURL, reason: "recording")
            return
        }
        #endif
        syncInBackground()
    }

    /// Sends what is queued for iCloud without making the caller wait (iOS: with time to finish it off screen, then
    /// applies the audio cache limit, now that an upload may be confirmed).
    private func syncInBackground() {
        guard let cloudSync else { return }
        Task {
            #if os(iOS)
            _ = await UIApplication.shared.withBackgroundTask("Afterword CloudKit Upload") { await cloudSync.syncNow() }
            await enforcePhoneAudioCacheLimit()
            await refreshLibrary()
            #else
            await cloudSync.syncNow()
            #endif
        }
    }

    /// A remote change (another device) updated library metadata, audio, or transcripts.
    private func handleRemoteLibraryChange() async {
        await refreshLibrary()
        #if os(macOS)
        transcription?.scheduleDrain()
        #endif
    }

    /// These recordings were trashed or deleted on another device, or are about to move into the Private section or out
    /// of it: nothing here goes on using them.
    func stopUsing(_ recordingIDs: Set<UUID>) async {
        if let pending = pendingPlaybackRecordingID, recordingIDs.contains(pending) {
            // A playback request still waiting on this recording's download must not start afterwards.
            playbackRequestGeneration += 1
        }
        for id in recordingIDs {
            playback.stopIfPlaying(recordingID: id)
            cancelSummaries(of: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
        }
        await refreshLibrary()
    }

    #if os(iOS)
    /// Puts a Mac's pinned-project identifiers where the keyboard and the warm session read them.
    private func shareProjectSymbols(_ change: DictationProjectSymbolsChange) {
        guard let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() else { return }
        var shared = SharedProjectSymbols.load(bridge: bridge)
        let changed = switch change {
        case .updated(let snapshot):
            shared.apply(.init(symbols: snapshot.symbols, updatedAt: snapshot.updatedAt), from: snapshot.hostID)
        case .removed(let hostID): shared.apply(nil, from: hostID)
        }
        guard changed else { return }
        do {
            try shared.save(bridge: bridge)
            log.info("Shared \(shared.symbols.count) pinned-project symbols from \(shared.hosts.count) Mac(s) with the keyboard")
        } catch {
            log.warning("Couldn't share project symbols with the keyboard: \(error.localizedDescription)")
        }
    }
    #endif

    /// Exchanges dictionary and cleanup-setting changes with the sync ledger, then uploads the ones made on this device.
    private func syncDictation(applyingLedger: Bool) async {
        if await exchangeDictation(applyingLedger: applyingLedger) {
            _ = await cloudSync?.syncNow()
        }
    }

    /// Records this device's personal-dictionary & per-app profile changes in the sync ledger, then with
    /// `applyingLedger` brings the preferences up to date with it. Returns whether there is something new
    /// to upload.
    ///
    /// Exchanges run one at a time and read the preferences as they start, so an add and its removal are
    /// recorded in that order. The app's own write comes back as a preferences signal, but by then the
    /// ledger knows this device holds those words, so it finds nothing to record.
    @discardableResult
    private func exchangeDictation(applyingLedger: Bool, atLaunch: Bool = false) async -> Bool {
        let previous = dictationExchange
        let exchange = Task { @MainActor [weak self] in
            _ = await previous?.value
            return await self?.runDictationExchange(applyingLedger: applyingLedger, atLaunch: atLaunch) ?? false
        }
        dictationExchange = exchange
        return await exchange.value
    }

    private func runDictationExchange(applyingLedger: Bool, atLaunch: Bool) async -> Bool {
        guard let cloudSync else { return false }
        #if os(macOS)
        guard let dictation else { return false }
        var (ledger, hasLocalChanges) = await cloudSync.recordLocalDictation(
            vocabulary: dictation.preferences.vocabulary,
            appProfiles: dictation.preferences.appProfiles,
            atLaunch: atLaunch,
            startedFrom: dictationAtLaunch
        )
        dictationAtLaunch = nil
        let localSettings = dictation.preferences.cloudSettings
        let settings = await cloudSync.exchangeCloudSettings(localSettings)
        hasLocalChanges = hasLocalChanges || settings.hasLocalChanges
        guard applyingLedger else { return hasLocalChanges }
        if let pending = settings.pending, dictation.preferences.cloudSettings == localSettings {
            dictation.applySyncedCloudSettings(pending)
            await cloudSync.didApplyCloudSettings(pending)
        }
        dictation.applySyncedLedger(ledger)
        ledger.matchBase(vocabulary: dictation.preferences.vocabulary, appProfiles: dictation.preferences.appProfiles)
        #else
        guard let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() else { return false }
        var (ledger, hasLocalChanges) = await cloudSync.recordLocalDictation(
            vocabulary: bridge.preferences.vocabulary,
            appProfiles: nil,
            atLaunch: atLaunch
        )
        let localSettings = bridge.preferences.cloudSettings
        let settings = await cloudSync.exchangeCloudSettings(localSettings)
        hasLocalChanges = hasLocalChanges || settings.hasLocalChanges
        guard applyingLedger else { return hasLocalChanges }
        if let pending = settings.pending, bridge.applySyncedCloudSettings(pending, ifUnchangedFrom: localSettings) {
            KeyboardBridgeSignal.preferences.post()
            await cloudSync.didApplyCloudSettings(pending)
            log.info("Applied CloudKit cleanup settings (\(pending.cleanupTier.rawValue), \(pending.cloudModel.rawValue))")
        }
        let before = bridge.preferences
        var projected = before
        ledger.applyVocabulary(to: &projected)
        if projected != before {
            let updated = bridge.updatePreferences { ledger.applyVocabulary(to: &$0) }
            SharedSpeechModels.mirrorVocabulary(updated.vocabulary, log: log)
            KeyboardBridgeSignal.preferences.post()
            log.info("Synced CloudKit dictation dictionary into iPhone keyboard (\(updated.vocabulary.cleanedTerms.count) terms)")
        }
        // Read back: a write the App Group refused must not count as words this iPhone has.
        ledger.matchBase(vocabulary: bridge.preferences.vocabulary)
        #endif
        await cloudSync.setDictationBase(ledger.base)
        return hasLocalChanges
    }
    #endif

    // MARK: - Library & Search (Mac / iPhone)

    #if !os(watchOS)
    // Both read the list even when the result is kept, so a view showing it hears about the next change.
    var filteredLiveRecordings: [StoredRecording] {
        let all = liveRecordings
        return liveSearchResult.items(for: searchQuery) { filter(all, query: searchQuery) }
    }

    var filteredTrashedRecordings: [StoredRecording] {
        let all = trashedRecordings
        return trashedSearchResult.items(for: searchQuery) { filter(all, query: searchQuery) }
    }

    /// Structured search (`source:jpr tag:meetings is:testing`, see `LibrarySearch`) plus free text over titles,
    /// devices, origins, transcripts, and cached/synced summaries. Metadata only: searching never downloads audio.
    func filter(_ items: [StoredRecording], query: String) -> [StoredRecording] {
        let search = LibrarySearch.parse(query)
        let needle = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty || search.hasStructuredTerms else { return items }
        let folded = SearchText(needle)
        return items.filter { recording in
            guard search.matchesMetadata(recording.manifest) else { return false }
            guard !needle.isEmpty else { return true }
            if AfterwordFormatters.displayTitle(for: recording.manifest).localizedCaseInsensitiveContains(needle) {
                return true
            }
            if recording.manifest.sourceDevice.displayName.localizedCaseInsensitiveContains(needle)
                || LibraryOriginDescription.line(for: recording.manifest).localizedCaseInsensitiveContains(needle) {
                return true
            }
            return recording.contentContains(folded)
        }
    }

    /// Shows a recording from a note that names it.
    func showRecording(_ id: UUID) {
        if liveRecordings.contains(where: { $0.id == id }) {
            recordingToShow = id
        } else {
            notes.alert = AlertMessage(
                title: "Recording Not Found",
                message: isPrivate ? "It was deleted, or it isn’t in Private." : "It was deleted, or it isn’t on this device yet."
            )
        }
    }

    /// The live recordings a search made among the notes also finds.
    func recordings(matching query: String) -> [StoredRecording] {
        let all = liveRecordings
        return noteSearchResult.items(for: query) { filter(all, query: query) }
    }

    #if os(macOS)
    /// A second copy of the app recorded or imported something in this library: reconcile so it appears, and queue its
    /// upload without waiting for a relaunch.
    func handleExternalImportChange() async {
        log.info("Import change signalled; reconciling library and sync")
        await cloudSync?.reconcileAfterExternalImportChange()
        await refreshLibrary()
        transcription?.scheduleDrain()
    }
    #endif

    /// Sidebar counts for Sources, Tags and "Use for testing" (live recordings).
    var libraryCounts: LibraryCounts {
        LibraryCounts(manifests: liveRecordings.map(\.manifest))
    }

    /// Makes one change to each recording, then refreshes the library and uploads them all in one pass.
    private func edit(_ ids: some Collection<UUID>, orSay failure: String, _ change: (UUID) async throws -> Void) async {
        guard requireLibrary() else { return }
        var changed: [UUID] = []
        for id in ids {
            do {
                try await change(id)
                changed.append(id)
            } catch {
                bannerMessage = "\(failure): \(error.localizedDescription)"
            }
        }
        await refreshLibrary()
        await librarySync?.markManifestsUpdated(ids: changed)
    }

    /// Adds and removes tags on each recording (one last-writer-wins tag set per recording, synced via `Library`).
    func updateTags(ids: Set<UUID>, adding: [String], removing: [String] = []) async {
        let add = RecordingTags.normalized(adding)
        let remove = Set(RecordingTags.normalized(removing))
        var tags: [UUID: [String]] = [:]
        for recording in liveRecordings + trashedRecordings where ids.contains(recording.id) {
            let current = recording.manifest.tags ?? []
            let next = RecordingTags.normalized(current + add).filter { !remove.contains($0) }
            if next != current { tags[recording.id] = next }
        }
        await edit(tags.keys, orSay: "Could not update tags") {
            try await repository.updateTags(id: $0, tags: tags[$0] ?? [])
        }
    }

    /// Marks or unmarks recordings "Use for testing" (imports start unmarked).
    func setTesting(ids: Set<UUID>, marked: Bool) async {
        let changing = (liveRecordings + trashedRecordings).filter {
            ids.contains($0.id) && $0.manifest.isMarkedForTesting != marked
        }
        await edit(changing.map(\.id), orSay: "Could not update “Use for testing”") {
            try await repository.updateTesting(id: $0, marked: marked)
        }
    }

    /// Shows the library as it is on disk now. One refresh runs at a time, so an older list never replaces a newer
    /// one: a call made during a refresh waits for the next, which every other call until then shares.
    func refreshLibrary() async {
        if let nextLibraryRefresh { return await nextLibraryRefresh.value }
        let task = Task { [running = libraryRefresh] in
            await running?.value
            (libraryRefresh, nextLibraryRefresh) = (nextLibraryRefresh, nil)
            await loadLibrary()
        }
        nextLibraryRefresh = task
        await task.value
    }

    private func loadLibrary() async {
        do {
            let all = try await repository.listRecordings(includeTrashed: true, includeTombstones: false)
            let purging = (await librarySync?.pendingPurgeIDs() ?? []).union(locallyDeletingIDs)
            let live = all.filter { $0.manifest.isLive && !purging.contains($0.id) }
            let trashed = all.filter { $0.manifest.isTrashed && !purging.contains($0.id) }
            // Setting an unchanged list would still drop the search result.
            if live != liveRecordings { liveRecordings = live }
            if trashed != trashedRecordings { trashedRecordings = trashed }
            if ownsLibrary, speakerNameHistory.record(from: live) {
                persistSpeakerNameHistory()
            }
            cachedAudioBytes = all.reduce(0) { $0 + ($1.hasLocalAudio ? $1.manifest.audioByteCount : 0) }
        } catch {
            log.error("Failed loading library: \(error)")
        }
    }

    /// Explicit user action after Afterword's iCloud data was deleted elsewhere: re-create the CloudKit
    /// zones and re-upload this device's library. Sync stays paused (persisted) until this is called.
    func resumeCloudSyncAfterUserPurge() async {
        await cloudSync?.resumeAfterUserPurge()
        await refreshLibrary()
    }

    /// A Sync Now button.
    func syncNow() async {
        await sync(userInitiated: true)
    }

    /// Returns whether iCloud was reached.
    @discardableResult
    private func sync(userInitiated: Bool = false) async -> Bool {
        let succeeded = await librarySync?.syncNow(userInitiated: userInitiated) ?? false
        await refreshLibrary()
        return succeeded
    }

    func status(for recording: StoredRecording) -> RecordingStatus {
        if transcription?.activeAttempt?.key.recordingId == recording.id {
            return .transcribing
        }
        if let failure = failure(for: recording) {
            return failure.kind == .missingLanguageModel ? .missingLanguageModel : .transcriptionFailed
        }
        if downloadingAudioIDs.contains(recording.id) {
            return .downloadingAudio
        }
        if !recording.transcriptsByEngine.isEmpty {
            return .transcriptReady
        }
        return .waitingForMac
    }

    /// Why a recording has no transcript. A failure no longer matters once any engine made one.
    private func failure(for recording: StoredRecording) -> TranscriptionFailureRecord? {
        recording.transcriptsByEngine.isEmpty ? transcription?.failure(for: recording.id) : nil
    }

    /// How many recordings failed to transcribe and still have no transcript.
    var failedRecordingCount: Int {
        liveRecordings.count { failure(for: $0) != nil }
    }

    /// Whether this Mac transcribes a recording by itself (bulk imports only with the opt-in backfill).
    func isTranscribedAutomatically(_ recording: StoredRecording) -> Bool {
        settings.autoTranscribeOnThisMac && (!recording.manifest.isBulkImport || settings.importBackfillEnabled)
    }

    // MARK: - Playback & On-Demand Audio

    func playOrToggle(recording: StoredRecording, seekToMilliseconds: Int? = nil) async {
        await startPlayback(recording: recording, seekToMilliseconds: seekToMilliseconds ?? cue(for: recording.id), autoPlay: true)
    }

    /// Puts a recording's playhead at a moment without playing or loading anything: loading takes the audio session
    /// from whatever else is playing, and may download the audio first. With nil, Play starts at the beginning again.
    func cuePlayback(of recordingID: UUID, atMilliseconds ms: Int?) {
        if let ms {
            playbackCue = (recordingID, ms)
            if playback.loadedRecordingID == recordingID { playback.seek(toSeconds: TimeInterval(ms) / 1_000) }
        } else if playbackCue?.recordingID == recordingID {
            playbackCue = nil
        }
    }

    /// Where a recording's playhead is, or where Play will start it.
    func playheadSeconds(of recordingID: UUID) -> TimeInterval {
        if playback.loadedRecordingID == recordingID { return playback.currentTimeSeconds }
        return cue(for: recordingID).map { TimeInterval($0) / 1_000 } ?? 0
    }

    private func cue(for recordingID: UUID) -> Int? {
        guard playback.loadedRecordingID != recordingID, let playbackCue, playbackCue.recordingID == recordingID else { return nil }
        return playbackCue.milliseconds
    }

    /// Moves the playhead without starting playback (e.g. scrubbing a recording that isn't playing).
    func seek(recording: StoredRecording, toMilliseconds ms: Int, autoPlay: Bool = false) async {
        await startPlayback(recording: recording, seekToMilliseconds: ms, autoPlay: autoPlay)
    }

    private func startPlayback(recording: StoredRecording, seekToMilliseconds: Int?, autoPlay: Bool) async {
        guard !capture.isRecording, !capture.isTransitioning else {
            bannerMessage = "Stop recording before starting playback."
            return
        }
        playbackRequestGeneration += 1
        let generation = playbackRequestGeneration
        pendingPlaybackRecordingID = recording.id
        defer {
            if playbackRequestGeneration == generation { pendingPlaybackRecordingID = nil }
        }

        var target = recording
        if !target.hasLocalAudio {
            guard let downloaded = await ensureLocalAudioDownloaded(for: recording.id) else {
                return
            }
            target = downloaded
        }
        // The download may have taken a while: never start playback once a recording has begun, or for a
        // recording that was deleted meanwhile.
        guard generation == playbackRequestGeneration, !capture.isRecording, !capture.isTransitioning,
              let latest = try? await repository.loadRecording(id: target.id),
              !latest.manifest.isTombstoned else {
            return
        }
        target = latest

        guard let audioURL = target.audioURL else { return }
        var contents: Data?
        if isPrivate, playback.loadedRecordingID != target.id {
            do {
                contents = try await Task.detached(priority: .userInitiated) { [repository, target] in try repository.audioData(of: target) }.value
            } catch {
                bannerMessage = "Couldn’t open the audio: \(error.localizedDescription)"
                return
            }
        }
        #if os(iOS)
        await markAudioAccessed(target.id)
        #endif
        // Last check right before the playback audio session is activated: nothing may have started recording
        // (or superseded this request) during the awaits above.
        guard generation == playbackRequestGeneration, !capture.isRecording, !capture.isTransitioning else {
            return
        }

        #if os(iOS)
        // Playback takes the audio session as `.playback`: the keyboard's warm session gives
        // the microphone back first (a dictation under way is still transcribed).
        // Every start does, switching recordings included; only pausing the recording that's
        // playing leaves the session alone.
        let pausesPlayback = seekToMilliseconds == nil && playback.isPlaying && playback.loadedRecordingID == target.id
        if !pausesPlayback { dictationSession?.yieldToPlayback() }
        #endif
        if let ms = seekToMilliseconds {
            playback.seek(
                toMilliseconds: ms,
                recordingID: target.id,
                audioURL: audioURL,
                contents: contents,
                knownDurationMs: target.manifest.durationMs,
                autoPlay: autoPlay
            )
        } else {
            playback.togglePlayPause(
                recordingID: target.id,
                audioURL: audioURL,
                contents: contents,
                knownDurationMs: target.manifest.durationMs
            )
        }
    }

    /// Why audio or video attached to a note can't play now. A dictation session that is only standing by gives the
    /// microphone back instead, as it does for a recording.
    var noteAudioRefusal: String? {
        if capture.isRecording || capture.isTransitioning { return "Stop recording before starting playback." }
        #if os(iOS)
        if let state = dictationSession?.state, state == .starting || state == .recording {
            return "Finish dictating before starting playback."
        }
        #else
        if dictation?.phase == .listening { return "Finish dictating before starting playback." }
        #endif
        return nil
    }

    /// Plays or pauses an audio file attached to a note. Returns why it couldn't.
    func toggleNoteAudio(_ id: UUID, file: URL, duration: TimeInterval) -> String? {
        playNoteAudio(startsPlaying: !(playback.isPlaying && playback.loadedRecordingID == id)) {
            playback.togglePlayPause(recordingID: id, audioURL: file, knownDurationMs: Int(duration * 1_000))
        }
    }

    /// Moves the playhead of an audio file attached to a note, playing or not. Returns why it couldn't.
    func seekNoteAudio(_ id: UUID, file: URL, duration: TimeInterval, to seconds: TimeInterval) -> String? {
        playNoteAudio(startsPlaying: true) {
            playback.seek(
                toMilliseconds: Int(seconds * 1_000), recordingID: id, audioURL: file, knownDurationMs: Int(duration * 1_000),
                autoPlay: playback.isPlaying && playback.loadedRecordingID == id
            )
        }
    }

    private func playNoteAudio(startsPlaying: Bool, _ action: () -> Void) -> String? {
        if startsPlaying, let noteAudioRefusal { return noteAudioRefusal }
        // A recording still downloading to be played doesn't take over afterwards.
        playbackRequestGeneration += 1
        #if os(iOS)
        if startsPlaying { dictationSession?.yieldToPlayback() }
        #endif
        action()
        return playback.lastError
    }

    /// Returns the recording with local audio, downloading it once if needed. Concurrent callers for the same
    /// recording share one download instead of the later ones being silently dropped.
    @discardableResult
    func ensureLocalAudioDownloaded(for recordingID: UUID) async -> StoredRecording? {
        if let existing = try? await repository.loadRecording(id: recordingID), existing.hasLocalAudio {
            #if os(iOS)
            await markAudioAccessed(recordingID)
            #endif
            return existing
        }
        if let inFlight = downloadTasks[recordingID] {
            return await inFlight.value
        }
        let task = Task { @MainActor [weak self] () -> StoredRecording? in
            guard let self else { return nil }
            return await self.downloadAudio(for: recordingID)
        }
        downloadTasks[recordingID] = task
        let result = await task.value
        downloadTasks.removeValue(forKey: recordingID)
        return result
    }

    private func downloadAudio(for recordingID: UUID) async -> StoredRecording? {
        guard requireLibrary() else { return nil }
        downloadingAudioIDs.insert(recordingID)
        defer { downloadingAudioIDs.remove(recordingID) }

        do {
            guard let librarySync else {
                bannerMessage = "Audio is stored in iCloud. Sign in to download it."
                return nil
            }
            let downloaded = try await librarySync.downloadAudioOnDemand(recordingID: recordingID)
            #if os(iOS)
            await markAudioAccessed(recordingID)
            await enforcePhoneAudioCacheLimit(additionalProtectedIDs: [recordingID])
            #endif
            await refreshLibrary()
            return downloaded
        } catch {
            bannerMessage = "Could not download audio: \(error.localizedDescription)"
            log.error("On-demand audio download failed for \(recordingID): \(error)")
            return nil
        }
    }

    /// A recording's audio on this device as a file others can read: a private one is opened for it, until the section locks.
    func readableAudio(of recording: StoredRecording) async throws -> URL {
        try await Task.detached(priority: .userInitiated) { [repository, temporaryFolder] in
            try repository.openAudio(of: recording, in: temporaryFolder)
        }.value
    }

    #if os(iOS)
    /// The cache only ever removes the library's own audio.
    private func markAudioAccessed(_ id: UUID) async {
        if !isPrivate { await audioCache.markAccessed(recordingID: id) }
    }

    func setAudioCacheLimit(megabytes: Int) async {
        settings.iPhoneAudioCacheLimitMB = megabytes
        await audioCache.updateMaxCacheBytes(settings.iPhoneAudioCacheLimitBytes)
        await enforcePhoneAudioCacheLimit()
        await refreshLibrary()
    }

    func clearEvictableAudioCache() async {
        await enforcePhoneAudioCacheLimit(targetBytes: 0)
        await refreshLibrary()
    }

    /// Audio that must never be evicted right now: playback, the active transcription job, active speaker
    /// identification, every queued manual retry (which waits for local audio to exist), and audio a
    /// request is about to hand to the queue.
    private func protectedAudioIDs() -> Set<UUID> {
        var ids: Set<UUID> = inFlightProtectedAudioIDs
        ids.formUnion(downloadTasks.keys)
        if let playing = playback.loadedRecordingID { ids.insert(playing) }
        if let active = transcription?.activeAttempt?.key.recordingId { ids.insert(active) }
        if let diarizing = transcription?.activeDiarizationRecordingID { ids.insert(diarizing) }
        for retry in transcription?.pendingManualRetries ?? [] {
            ids.insert(retry.key.recordingId)
        }
        return ids
    }

    /// Applies the iPhone audio cache limit. Serialized: overlapping triggers (uploads finishing, downloads,
    /// a limit change) run one pass at a time, with one follow-up pass if more were requested meanwhile.
    private func enforcePhoneAudioCacheLimit(additionalProtectedIDs: Set<UUID> = [], targetBytes: Int64? = nil) async {
        if isEnforcingCacheLimit {
            if targetBytes == nil {
                needsAnotherCacheEnforcement = true
                return
            }
            // An explicit "clear now" waits for the running pass instead of being dropped.
            while isEnforcingCacheLimit {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        isEnforcingCacheLimit = true
        defer { isEnforcingCacheLimit = false }
        repeat {
            needsAnotherCacheEnforcement = false
            await runCacheEnforcementPass(additionalProtectedIDs: additionalProtectedIDs, targetBytes: targetBytes)
        } while needsAnotherCacheEnforcement
    }

    private func runCacheEnforcementPass(additionalProtectedIDs: Set<UUID>, targetBytes: Int64?) async {
        guard let cloudSync else { return }
        let (confirmed, generation) = await cloudSync.confirmedAudioSnapshot()
        let everything = (try? await repository.listRecordings(includeTrashed: true, includeTombstones: true)) ?? []
        await audioCache.pruneTracking(keeping: Set(everything.map(\.id)))
        let all = everything.filter { !$0.manifest.isTombstoned }
        let victims = await audioCache.evictionCandidates(
            from: all,
            confirmedCloudAudioIDs: confirmed,
            protectedIDs: protectedAudioIDs().union(additionalProtectedIDs),
            targetBytes: targetBytes
        )
        for id in victims {
            // Re-check after the awaits above: a job, retry, or playback may have claimed this audio meanwhile,
            // and a purge, sign-out, or account switch may have revoked the iCloud confirmation.
            if protectedAudioIDs().contains(id) { continue }
            guard await cloudSync.isAudioConfirmedInCloud(recordingID: id, generation: generation) else { continue }
            if protectedAudioIDs().contains(id) { continue }
            try? await repository.removeLocalAudio(id: id)
            await audioCache.removeTracking(recordingID: id)
            log.info("Evicted cached audio for \(id)")
        }
    }
    #endif

    // MARK: - Edit, Trash, Restore, Purge

    func renameRecording(id: UUID, title: String) async {
        cancelTitleGeneration(recordingID: id)
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        await edit([id], orSay: "Could not rename recording") {
            try await repository.updateTitle(id: $0, title: cleaned.isEmpty ? nil : cleaned)
        }
    }

    func trashRecordings(ids: Set<UUID>) async {
        await edit(ids, orSay: "Could not move recording to Trash") { id in
            playback.stopIfPlaying(recordingID: id)
            // Persist Trash state BEFORE cancelling the transcription queue so the drain loop can never pick it up again.
            try await repository.trashRecording(id: id)
            cancelSummaries(of: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
        }
    }

    func restoreRecordings(ids: Set<UUID>) async {
        await edit(ids, orSay: "Could not restore recording") { id in
            try await repository.restoreRecording(id: id)
            #if os(macOS)
            transcription?.scheduleDrain()
            #endif
        }
    }

    func deletePermanently(ids: Set<UUID>) async {
        guard requireLibrary() else { return }
        for id in ids {
            playback.stopIfPlaying(recordingID: id)
            // Trashed first, so it is gone from the library whatever happens to the rest.
            _ = try? await repository.trashRecording(id: id)
            cancelSummaries(of: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
        }
        guard let librarySync else {
            for id in ids { _ = try? await repository.purgeToTombstone(id: id) }
            return await refreshLibrary()
        }
        // Hidden right away instead of waiting for the CloudKit round trip.
        locallyDeletingIDs.formUnion(ids)
        await refreshLibrary()

        // Without an iCloud account, or while sync is paused, the server step can't happen now. Persist the cloud
        // deletion intent FIRST, then purge locally (the local tombstone keeps the UUID fenced); the server tombstone
        // and child deletes follow whenever sync resumes.
        let isOffline = [.noAccount, .accountChanged, .pausedAfterUserPurge].contains(syncStatus)
        for id in ids {
            let isRecorded = await librarySync.requestPermanentPurge(recordingID: id, isAutoExpiry: false, syncImmediately: false)
            guard isOffline else { continue }
            if isRecorded {
                _ = try? await repository.purgeToTombstone(id: id)
            } else {
                // Without a durable cloud deletion intent, a local-only purge could leave the server copy live
                // forever; keep the ordered (server-first) purge instead.
                bannerMessage = "Couldn't record the deletion for iCloud yet; it will finish when sync resumes."
            }
        }
        // Ordered purge: confirms `deletedAt` on server BEFORE deleting AudioFile/Transcripts and local files.
        Task {
            await librarySync.syncNow(userInitiated: false)
            locallyDeletingIDs.subtract(ids)
            await refreshLibrary()
        }
    }

    func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        // Clipboard histories leave it out, and so does dictation, whose cleanup can read what was just copied.
        if isPrivate { NSPasteboard.general.setString("", forType: PasteboardMarker.concealed) }
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    /// Imports an external audio file (`.aac`, `.m4a`, `.caf`, `.wav`, `.mp3`, etc.) into Afterword
    /// and queues it for sync and (if auto-transcribe is enabled on Mac) transcription.
    @discardableResult
    func importAudioFile(from sourceURL: URL, titleOverride: String? = nil) async -> UUID? {
        do {
            return try await importAudioFileOrThrow(from: sourceURL, titleOverride: titleOverride)
        } catch {
            bannerMessage = "Import failed: \(error.localizedDescription)"
            log.error("Audio import failed for \(sourceURL.lastPathComponent): \(error)")
            return nil
        }
    }

    /// Imports and commits locally, then returns; the CloudKit upload continues in the background.
    /// `recordingID` makes a retried import (Share Sheet item after a crash) reuse the same identity.
    private func importAudioFileOrThrow(
        from sourceURL: URL,
        titleOverride: String?,
        recordingID: UUID? = nil,
        createdAt: Date? = nil
    ) async throws -> UUID {
        activeImportCount += 1
        defer { activeImportCount -= 1 }
        if let recordingID, (try? await repository.loadRecording(id: recordingID)) != nil {
            // Already imported by an earlier attempt that didn't get to remove the staged copy.
            if !isPrivate { log.info("Skipped duplicate import of \(recordingID); already in the library") }
            return recordingID
        }
        let prepared = try await AudioImportService.prepareImport(
            from: sourceURL,
            device: device,
            titleOverride: titleOverride,
            recordingID: recordingID,
            createdAt: createdAt,
            in: temporaryFolder
        )
        defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }

        _ = try await repository.saveRecording(manifest: prepared.manifest, audioSourceURL: prepared.audioURL)
        if isPrivate {
            await addedToPrivate([prepared.manifest.id])
            return prepared.manifest.id
        }
        await cloudSync?.recordLocalUploadIntent(id: prepared.manifest.id)
        await showNewRecording()
        log.info("Imported audio file '\(sourceURL.lastPathComponent)' as \(prepared.manifest.id)")
        return prepared.manifest.id
    }

    /// These recordings are new in the Private section: they go to iCloud, and are transcribed here.
    func addedToPrivate(_ ids: [UUID]) async {
        await privateSync?.cloud?.markPrivateChanged(ids.flatMap { [.recording($0), .audio($0)] })
        await refreshLibrary()
        transcription?.scheduleDrain()
    }

    #if os(iOS)
    /// Makes the recording or note that was shared from another app (`ShareInbox`). Doing it again adds nothing twice.
    /// `open` finds its files.
    func takeIn(_ item: SharedItem, opening open: @escaping @Sendable (SharedItem.File) throws -> URL) async throws {
        switch item.kind {
        case .note:
            try await notes.takeIn(item, opening: open)
        case .recording:
            guard let file = item.files.first else { return }
            let url = try await Task.detached(priority: .userInitiated) { try open(file) }.value
            _ = try await importAudioFileOrThrow(from: url, titleOverride: item.title, recordingID: item.id, createdAt: item.stagedAt)
        }
    }
    #endif

    /// Runs local on-device transcription on Mac or iPhone (automatically downloading audio from iCloud first if needed).
    func requestRetranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil,
        denoiseOverride: Bool? = nil,
        diarizeOverride: Bool? = nil
    ) async {
        guard requireLibrary() else { return }
        inFlightProtectedAudioIDs.insert(recordingID)
        defer { inFlightProtectedAudioIDs.remove(recordingID) }
        if let local = try? await repository.loadRecording(id: recordingID), !local.hasLocalAudio {
            guard await ensureLocalAudioDownloaded(for: recordingID) != nil else {
                return
            }
        }
        await transcription?.requestManualTranscription(
            recordingID: recordingID,
            engineID: engineID,
            localeIdentifier: localeIdentifier,
            denoiseOverride: denoiseOverride,
            diarizeOverride: diarizeOverride
        )
    }

    /// Runs on-device speaker identification on an existing transcript (downloading audio on demand first).
    func identifySpeakers(recordingID: UUID, engineID: String) async {
        guard let transcription, requireLibrary() else { return }
        inFlightProtectedAudioIDs.insert(recordingID)
        defer { inFlightProtectedAudioIDs.remove(recordingID) }
        guard await ensureLocalAudioDownloaded(for: recordingID) != nil else {
            if bannerMessage == nil {
                bannerMessage = "Audio for this recording isn't available on this device yet."
            }
            return
        }
        do {
            guard let latest = try await repository.loadRecording(id: recordingID),
                  !latest.manifest.isTombstoned,
                  let audioURL = latest.audioURL,
                  let transcript = latest.transcriptsByEngine[engineID] else {
                bannerMessage = "Could not find that transcript to identify speakers."
                return
            }
            _ = try await transcription.identifySpeakers(
                recordingID: recordingID,
                engineID: engineID,
                audioURL: audioURL,
                existingTranscript: transcript
            )
            await refreshLibrary()
        } catch is CancellationError {
            log.info("Speaker identification cancelled for \(recordingID)")
        } catch {
            bannerMessage = "Speaker identification failed: \(error.localizedDescription)"
            log.error("Speaker identification failed for \(recordingID): \(error)")
            await refreshLibrary()
        }
    }

    /// Cross-recording autocomplete suggestions for speaker renaming/reassignment, in recency order.
    func speakerNameSuggestions(
        matching query: String = "",
        excluding: Set<String> = [],
        includeMe: Bool = true,
        limit: Int = 12
    ) -> [String] {
        speakerNameHistory.suggestions(matching: query, excluding: excluding, includeMe: includeMe, limit: limit)
    }

    private var speakerNameHistoryURL: URL {
        rootURL.appendingPathComponent("SpeakerNameHistory.json")
    }

    private func rememberSpeakerName(_ rawName: String?) {
        guard let rawName, speakerNameHistory.record(rawName) else { return }
        persistSpeakerNameHistory()
    }

    private func persistSpeakerNameHistory() {
        guard !isPrivate else { return }
        do {
            try speakerNameHistory.save(to: speakerNameHistoryURL)
        } catch {
            log.warning("Could not save speaker name history: \(error.localizedDescription)")
        }
    }

    /// Renames (or resets with `nil`) a diarized speaker label on one transcript and syncs it.
    func renameSpeaker(recordingID: UUID, engineID: String, rawSpeaker: String, newName: String?) async {
        let saved = await editSpeakers(recordingID: recordingID, engineID: engineID, action: "rename the speaker") {
            $0.renamingSpeaker(rawSpeaker, to: newName)
        }
        if saved {
            rememberSpeakerName(newName)
        }
    }

    /// Moves one segment to another speaker (`Transcript.meSpeakerLabel` for the person recording, an existing
    /// speaker label, or a real name), or back to its diarized speaker with nil.
    func reassignSegment(
        recordingID: UUID,
        engineID: String,
        segmentIndex: Int,
        to speaker: String?,
        expectedStartMs: Int? = nil,
        expectedText: String? = nil
    ) async {
        var resolvedDisplayName: String?
        let saved = await editSpeakers(recordingID: recordingID, engineID: engineID, action: "change the speaker") { transcript in
            if let expectedStartMs, let expectedText {
                guard let seg = transcript.segments.first(where: { $0.index == segmentIndex }),
                      seg.startMs == expectedStartMs, seg.text == expectedText else {
                    bannerMessage = "The transcript updated — select the line again to change its speaker."
                    return transcript
                }
            }
            let target: String? = speaker.flatMap { raw in
                let speakers = transcript.orderedSpeakers
                if speakers.contains(raw) {
                    resolvedDisplayName = transcript.displaySpeakerName(for: raw)
                    return raw
                }
                let cleaned = SpeakerNameMemory.normalized(raw)
                guard !cleaned.isEmpty else { return nil }
                // Match an existing speaker's custom display name so reassigning to "Alex" reuses that speaker pill.
                if let existingRaw = speakers.first(where: {
                    transcript.displaySpeakerName(for: $0).caseInsensitiveCompare(cleaned) == .orderedSame
                }) {
                    resolvedDisplayName = transcript.displaySpeakerName(for: existingRaw)
                    return existingRaw
                }
                resolvedDisplayName = cleaned
                return cleaned
            }
            return transcript.reassigningSegment(segmentIndex, to: target)
        }
        if saved {
            rememberSpeakerName(resolvedDisplayName ?? speaker)
        }
    }

    /// Merges every segment of `speaker` into `target` across the transcript.
    func mergeSpeaker(recordingID: UUID, engineID: String, speaker: String, into target: String) async {
        _ = await editSpeakers(recordingID: recordingID, engineID: engineID, action: "merge the speakers") {
            $0.mergingSpeaker(speaker, into: target)
        }
    }

    /// Brings back the speakers merged into `target`.
    func unmergeSpeakers(recordingID: UUID, engineID: String, into target: String) async {
        _ = await editSpeakers(recordingID: recordingID, engineID: engineID, action: "separate the speakers") {
            $0.unmergingSpeakers(into: target)
        }
    }

    /// A speaker edit on one transcript, saved and synced. Each edit bumps `completedAt` monotonically so CloudKit's
    /// newest-wins merge keeps it; the diarized labels themselves are never rewritten. Summaries of the transcript go
    /// stale on their own (their source hash no longer matches).
    @discardableResult
    private func editSpeakers(
        recordingID: UUID, engineID: String, action: String, _ change: (Transcript) -> Transcript
    ) async -> Bool {
        guard requireLibrary() else { return false }
        do {
            guard let recording = try await repository.loadRecording(id: recordingID),
                  !recording.manifest.isTombstoned,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                bannerMessage = "Could not find that transcript to \(action)."
                return false
            }
            if transcript.isLivePreview == true {
                bannerMessage = "Wait for full transcription before changing speakers."
                return false
            }
            let updated = change(transcript)
            guard updated != transcript else { return false }
            try await repository.saveTranscript(updated, allowTrashed: recording.manifest.isTrashed)
            await librarySync?.recordTranscriptCreated(recordingID: recordingID, engineID: updated.engine)
            await refreshLibrary()
            syncInBackground()
            return true
        } catch {
            bannerMessage = "Could not \(action): \(error.localizedDescription)"
            log.error("Speaker edit (\(action)) failed for \(recordingID): \(error)")
            return false
        }
    }

    // MARK: - Summaries

    /// The model that summarizes, titles and answers here. Private recordings never leave the device for it.
    var summaryProvider: SummaryProvider { isPrivate ? .appleIntelligence : settings.summaryProvider }

    /// The summary being made (or that last failed) for one recording and preset.
    func summaryJob(for recordingID: UUID, preset: SummaryPreset) -> SummaryJob? {
        summaryJobs[Self.summaryJobKey(recordingID, preset)]
    }

    /// Makes (or remakes) one summary of `engineID`'s transcript with this device's chosen model. Only ever called
    /// from a button: nothing summarizes recordings on its own, so there are no bulk calls. A failure is shown on the
    /// card as it is; another model is never tried instead.
    func generateSummary(recordingID: UUID, preset: SummaryPreset, engineID: String) {
        let key = Self.summaryJobKey(recordingID, preset)
        guard summaryTasks[key] == nil, requireLibrary() else { return }
        let provider = summaryProvider
        summaryJobs[key] = SummaryJob(providerName: provider.displayName, isRunning: true)
        summaryTasks[key] = Task { [weak self] in
            await self?.runSummary(recordingID: recordingID, preset: preset, engineID: engineID, provider: provider)
            self?.summaryTasks[key] = nil
        }
    }

    func cancelSummary(recordingID: UUID, preset: SummaryPreset) {
        summaryTasks[Self.summaryJobKey(recordingID, preset)]?.cancel()
    }

    /// A recording left the library (Trash, deleted here or elsewhere): no more of its text goes to a model.
    private func cancelSummaries(of recordingID: UUID) {
        for preset in SummaryPreset.allCases { cancelSummary(recordingID: recordingID, preset: preset) }
        customSummaryTasks[recordingID]?.cancel()
        customSummaryJobs[recordingID] = nil
        customSummaryAnswers[recordingID] = nil
        titleTasks[recordingID]?.cancel()
        titleJobs[recordingID] = nil
    }

    func dismissSummaryError(recordingID: UUID, preset: SummaryPreset) {
        let key = Self.summaryJobKey(recordingID, preset)
        if summaryJobs[key]?.isRunning == false { summaryJobs[key] = nil }
    }

    // MARK: - Custom Summary Prompt ("Ask about this recording")

    func customSummaryJob(for recordingID: UUID) -> SummaryJob? {
        customSummaryJobs[recordingID]
    }

    func customSummaryAnswer(for recordingID: UUID) -> CustomSummaryAnswer? {
        customSummaryAnswers[recordingID]
    }

    func askAboutRecording(recordingID: UUID, engineID: String, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, customSummaryTasks[recordingID] == nil, requireLibrary() else { return }
        let provider = summaryProvider
        customSummaryJobs[recordingID] = SummaryJob(providerName: provider.displayName, isRunning: true)
        customSummaryTasks[recordingID] = Task { [weak self] in
            await self?.runCustomSummary(recordingID: recordingID, engineID: engineID, prompt: trimmed, provider: provider)
            self?.customSummaryTasks[recordingID] = nil
        }
    }

    func cancelCustomSummary(recordingID: UUID) {
        customSummaryTasks[recordingID]?.cancel()
    }

    func dismissCustomSummaryError(recordingID: UUID) {
        if customSummaryJobs[recordingID]?.isRunning == false {
            customSummaryJobs[recordingID] = nil
        }
    }

    func clearCustomSummary(recordingID: UUID) {
        customSummaryTasks[recordingID]?.cancel()
        customSummaryJobs[recordingID] = nil
        customSummaryAnswers[recordingID] = nil
    }

    private func runCustomSummary(
        recordingID: UUID,
        engineID: String,
        prompt: String,
        provider: SummaryProvider
    ) async {
        do {
            guard let recording = try await repository.loadRecording(id: recordingID), recording.manifest.isLive,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                throw RecordingRepositoryError.recordingNotFound(recordingID)
            }
            let generator = SummaryGenerator(provider: provider, generate: try summaryModel(for: provider, transcript: transcript))
            let text = try await generator.ask(transcript, prompt: prompt) { [weak self] done, planned in
                Task { @MainActor in
                    if self?.customSummaryJobs[recordingID]?.isRunning == true {
                        self?.customSummaryJobs[recordingID]?.progress = Double(done) / Double(max(1, planned))
                    }
                }
            }
            // Re-check liveness before showing the answer so a trashed/deleted recording never shows stale results.
            guard try await repository.manifestState(id: recordingID)?.isLive == true else {
                customSummaryJobs[recordingID] = nil
                return
            }
            try Task.checkCancellation()
            customSummaryAnswers[recordingID] = CustomSummaryAnswer(
                prompt: prompt,
                text: text,
                generatedAt: Date(),
                provider: provider.id,
                providerName: provider.displayName,
                sourceEngine: transcript.engine,
                sourceHash: SummaryInput.hash(of: transcript)
            )
            customSummaryJobs[recordingID] = nil
            log.info("Answered custom prompt for \(recordingID) with \(provider.id)")
        } catch {
            if error is CancellationError || Task.isCancelled {
                customSummaryJobs[recordingID] = nil
                return
            }
            log.error("Custom prompt (\(provider.id)) failed for \(recordingID): \(CloudTextError.label(for: error))")
            customSummaryJobs[recordingID] = SummaryJob(
                providerName: provider.displayName,
                isRunning: false,
                error: summaryErrorMessage(error, provider: provider, verb: "answer")
            )
        }
    }

    // MARK: - Title Generation (On-Demand & Auto-Title)

    func titleJob(for recordingID: UUID) -> SummaryJob? {
        titleJobs[recordingID]
    }

    /// On-demand "Generate Title" action from recording detail views (uses the selected summary provider).
    func generateTitle(recordingID: UUID, engineID: String) {
        guard titleTasks[recordingID] == nil, requireLibrary() else { return }
        let provider = summaryProvider
        titleJobs[recordingID] = SummaryJob(providerName: provider.displayName, isRunning: true)
        titleTasks[recordingID] = Task { [weak self] in
            await self?.runTitleGeneration(recordingID: recordingID, engineID: engineID, provider: provider)
            self?.titleTasks[recordingID] = nil
        }
    }

    func cancelTitleGeneration(recordingID: UUID) {
        titleTasks[recordingID]?.cancel()
    }

    func dismissTitleError(recordingID: UUID) {
        if titleJobs[recordingID]?.isRunning == false {
            titleJobs[recordingID] = nil
        }
    }

    /// Event-driven auto-title for newly finished recordings once transcribed. Never runs on launch, never
    /// bulk-titles historical or imported recordings, and never overwrites a user-entered title.
    private func maybeAutoTitle(recordingID: UUID, engineID: String) {
        guard !Self.isDemoMode, ownsLibrary, settings.autoTitleNewRecordings,
              titleTasks[recordingID] == nil else { return }
        let provider = summaryProvider
        let enabledSince = settings.autoTitleEnabledSince
        titleTasks[recordingID] = Task { [weak self] in
            await self?.runTitleGeneration(
                recordingID: recordingID, engineID: engineID, provider: provider, automaticSince: enabledSince
            )
            self?.titleTasks[recordingID] = nil
        }
    }

    private func runTitleGeneration(
        recordingID: UUID,
        engineID: String,
        provider: SummaryProvider,
        automaticSince: Date? = nil
    ) async {
        do {
            guard let recording = try await repository.loadRecording(id: recordingID), recording.manifest.isLive,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                throw RecordingRepositoryError.recordingNotFound(recordingID)
            }
            try Task.checkCancellation()
            if let automaticSince {
                guard AutoTitlePolicy.shouldAutoTitle(
                    manifest: recording.manifest,
                    transcript: transcript,
                    enabled: settings.autoTitleNewRecordings,
                    enabledSince: automaticSince
                ) else { return }
                titleJobs[recordingID] = SummaryJob(providerName: provider.displayName, isRunning: true)
            }
            let generator = SummaryGenerator(provider: provider, generate: try summaryModel(
                for: provider, transcript: transcript, asksPaused: automaticSince == nil
            ))
            let title = try await generator.generateTitle(transcript)
            try Task.checkCancellation()
            if let automaticSince {
                titleJobs[recordingID] = nil
                guard settings.autoTitleNewRecordings, settings.autoTitleEnabledSince == automaticSince else { return }
                let updated = try await repository.setAutoTitleIfUnset(id: recordingID, title: title)
                guard updated != nil else { return }
                log.info("Auto-titled \(recordingID) with \(provider.id)")
            } else {
                try await repository.updateTitle(id: recordingID, title: title, requireLive: true)
                titleJobs[recordingID] = nil
                log.info("Generated title for \(recordingID) with \(provider.id)")
            }
            await refreshLibrary()
            await librarySync?.markManifestsUpdated(ids: [recordingID])
        } catch {
            if error is CancellationError || Task.isCancelled {
                titleJobs[recordingID] = nil
                return
            }
            let label = CloudTextError.label(for: error)
            // A new recording's own title fails quietly, unless its provider takes no key: that lasts until it's fixed.
            if automaticSince != nil, cloudFailure(error, provider: provider)?.isAccountProblem != true {
                titleJobs[recordingID] = nil
                log.info("Skipped auto-title for \(recordingID) (\(provider.id)): \(label)")
            } else {
                log.error("Generate title (\(provider.id)) failed for \(recordingID): \(label)")
                titleJobs[recordingID] = SummaryJob(
                    providerName: provider.displayName,
                    isRunning: false,
                    error: summaryErrorMessage(error, provider: provider, verb: "generate a title")
                )
            }
        }
    }

    private static func summaryJobKey(_ recordingID: UUID, _ preset: SummaryPreset) -> String {
        "\(recordingID.uuidString)|\(preset.rawValue)"
    }

    private func runSummary(recordingID: UUID, preset: SummaryPreset, engineID: String, provider: SummaryProvider) async {
        let key = Self.summaryJobKey(recordingID, preset)
        do {
            guard let recording = try await repository.loadRecording(id: recordingID), recording.manifest.isLive,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                throw RecordingRepositoryError.recordingNotFound(recordingID)
            }
            let generator = SummaryGenerator(provider: provider, generate: try summaryModel(for: provider, transcript: transcript))
            let text = try await generator.summarize(transcript, preset: preset) { [weak self] done, planned in
                Task { @MainActor in
                    if self?.summaryJobs[key]?.isRunning == true {
                        self?.summaryJobs[key]?.progress = Double(done) / Double(max(1, planned))
                    }
                }
            }
            try Task.checkCancellation()
            let summary = RecordingSummary(
                recordingId: recordingID, preset: preset, text: text, generatedAt: Date(),
                provider: provider.id, providerName: provider.displayName,
                sourceEngine: transcript.engine, sourceHash: SummaryInput.hash(of: transcript)
            )
            // Refused for a recording moved to Trash or deleted meanwhile.
            if let librarySync {
                try await librarySync.saveSummary(summary)
            } else {
                try await repository.saveSummary(summary)
            }
            summaryJobs[key] = nil
            log.info("Summarized \(recordingID) (\(preset.rawValue)) with \(provider.id)")
            await refreshLibrary()
            syncInBackground()
        } catch {
            // Cancelled from the card (a request in flight may report it as its own error).
            if error is CancellationError || Task.isCancelled {
                summaryJobs[key] = nil
                return
            }
            // The label only: never the transcript or the model's reply.
            log.error("Summary (\(preset.rawValue), \(provider.id)) failed for \(recordingID): \(CloudTextError.label(for: error))")
            summaryJobs[key] = SummaryJob(providerName: provider.displayName, isRunning: false, error: summaryErrorMessage(error, provider: provider))
        }
    }

    /// The chosen model, ready to call, or why it can't be used now (with what to do about it). `asksPaused`: also with a
    /// key its provider refused, for what the owner asked for and waits on; never for an automatic title.
    private func summaryModel(
        for provider: SummaryProvider, transcript: Transcript, asksPaused: Bool = true
    ) throws -> SummaryGenerator.Generate {
        switch provider {
        case .appleIntelligence:
            // Engines that detect the language themselves record "auto": nothing to check then.
            let language = transcript.localeIdentifier.trimmingCharacters(in: .whitespaces)
            let locale = ["", "auto", "und"].contains(language.lowercased()) ? nil : Locale(identifier: language)
            if let why = AppleFoundationModels.unavailable(for: locale) { throw why }
            return { system, user, _ in try await AppleFoundationModels.reply(system: system, user: user, temperature: 0.2) }
        case .cloud(let model):
            #if os(macOS)
            MacKeychainKeyCache.shared.refresh(model.provider)
            #endif
            let (keys, failures) = cloudKeys(for: model.provider)
            guard !keys.isEmpty else { throw CloudTextError.missingAPIKey }
            let client = CloudTextClient()
            return { system, user, maxTokens in
                try await failures.rotate(through: keys, asksPaused: asksPaused) { key in
                    try await client.generate(
                        system: system, user: user, model: model, apiKey: key.value, maxTokens: maxTokens, timeout: 180
                    )
                }
            }
        case .localLLM:
            #if os(macOS)
            let config = dictation?.preferences.cloudCleanup ?? MacDictationPreferences.load(from: defaults).cloudCleanup
            return { system, user, maxTokens in
                try await LocalLLMText.reply(system: system, user: user, maxTokens: maxTokens, config: config, timeout: 180)
            }
            #else
            throw LocalLLMText.Failure.invalidEndpoint
            #endif
        }
    }

    /// What a cloud summary model's provider answered, with every key it refused.
    private func cloudFailure(_ error: any Error, provider: SummaryProvider) -> CloudFailure? {
        guard case .cloud(let model) = provider else { return nil }
        let (keys, failures) = cloudKeys(for: model.provider)
        return CloudFailure(
            error, provider: model.provider, refusals: CloudCleanupFailure.refusals(of: keys, in: failures.active())
        )
    }

    /// `provider`'s keys and where their refusals are kept.
    private func cloudKeys(for provider: DictationCloudProvider) -> ([CloudAPIKey], CloudCleanupFailureStore) {
        #if os(macOS)
        (MacKeychainKeyCache.shared.keys(for: provider), CloudCleanupFailureStore(defaults: defaults))
        #else
        (ProviderKeyStore.keys(for: provider),
         CloudCleanupFailureStore(defaults: KeyboardBridge.appGroupIdentifier().flatMap { UserDefaults(suiteName: $0) }))
        #endif
    }

    private func summaryErrorMessage(_ error: Error, provider: SummaryProvider, verb: String = "summarize") -> String {
        #if os(macOS)
        let keyPlace = "Settings → Dictation (Cloud Model)"
        let device = "Mac"
        #else
        let keyPlace = "Settings → Keyboard"
        let device = "iPhone"
        #endif
        let name = provider.displayName
        let detail: String
        switch error {
        case CloudTextError.truncated:
            detail = "The reply hit the model's length limit. Try the Concise preset or another model."
        case CloudTextError.refused(let reason):
            detail = "The model declined to \(verb) this transcript (\(reason))."
        case AppleFoundationModels.Unavailable.appleIntelligenceOff:
            detail = "Apple Intelligence is turned off. Turn it on in Settings → Apple Intelligence & Siri, or choose another model."
        case AppleFoundationModels.Unavailable.deviceNotEligible:
            detail = "This \(device) can't run Apple Intelligence. Choose another model."
        case AppleFoundationModels.Unavailable.modelNotReady:
            detail = "Apple Intelligence is still getting its model ready. Try again later."
        case AppleFoundationModels.Unavailable.unsupportedLocale:
            detail = "Apple Intelligence doesn't support this transcript's language. Choose another model."
        case AppleFoundationModels.Unavailable.requiresNewerSystem:
            detail = "Apple Intelligence needs iOS or macOS 26 or later. Choose another model."
        case LocalLLMText.Failure.invalidEndpoint:
            detail = "Set a loopback endpoint (127.0.0.1 or localhost) for the local LLM in Settings → Dictation."
        case let urlError as URLError where provider == .localLLM
            && [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost].contains(urlError.code):
            detail = "Couldn't reach the local LLM server. Start it (e.g. Ollama or LM Studio), or choose another model."
        case let urlError as URLError where [.notConnectedToInternet, .dataNotAllowed, .networkConnectionLost].contains(urlError.code):
            detail = "This \(device) is offline."
        case let urlError as URLError where urlError.code == .timedOut:
            detail = "The model took too long to answer. Try again, or choose a faster model."
        case RecordingRepositoryError.recordingNotFound, RecordingRepositoryError.recordingNotLive:
            detail = "This recording or transcript is no longer available (moved to Trash or deleted)."
        default:
            detail = cloudFailure(error, provider: provider)?.summaryMessage(keyPlace: keyPlace) ?? error.localizedDescription
        }
        return "\(name) couldn't \(verb): \(detail)"
    }

    #if os(iOS)
    /// Takes in what the share sheet left for the library in the App Group's inbox. A staged item is removed only
    /// after a successful import, or when the file itself is unreadable (it would fail forever).
    /// Transient failures (disk full, I/O) keep the item for the next launch/activation.
    func ingestSharedInboxIfNeeded() async {
        // The shared inbox lives in the production App Group; demo runs must never import (and remove) it.
        guard !Self.isDemoMode, let inbox = ShareInbox.shared else { return }
        guard !isIngestingSharedInbox else {
            // Items shared while a pass runs are picked up by one more pass instead of waiting for next launch.
            needsAnotherSharedInboxPass = true
            return
        }
        isIngestingSharedInbox = true
        defer { isIngestingSharedInbox = false }

        var imported = 0
        repeat {
            needsAnotherSharedInboxPass = false
            let pending = await Task.detached(priority: .userInitiated) { inbox.pending() }.value
            guard !pending.isEmpty else { break }
            log.info("Importing \(pending.count) item(s) from the shared inbox")
            for item in pending {
                do {
                    // The staged item's UUID becomes the recording's or note's, so taking it in again after a crash can't
                    // create a duplicate. The staged copy is removed as soon as the local commit is durable.
                    try await takeIn(item) { inbox.url(of: $0, in: item) }
                    inbox.remove(item.id)
                    imported += 1
                } catch let error as AudioImportService.ImportError {
                    // Permanently unreadable: drop it once, with a single message, instead of failing every launch.
                    inbox.remove(item.id)
                    bannerMessage = "Couldn't import shared file \"\(item.files.first?.name ?? "")\": \(error.localizedDescription)"
                    log.error("Discarded unreadable shared inbox item \(item.id): \(error)")
                } catch {
                    bannerMessage = "Import failed: \(error.localizedDescription)"
                    log.error("Keeping shared inbox item \(item.id) for retry after error: \(error)")
                }
            }
        } while needsAnotherSharedInboxPass
        if imported > 0 {
            log.info("Imported \(imported) shared inbox item(s)")
        }
    }

    func handleIncomingURL(_ url: URL) async {
        guard url.scheme?.lowercased() == "afterword" else { return }
        if url.host?.lowercased() == "import-shared" {
            startServices()
            await ingestSharedInboxIfNeeded()
        } else if let action = PhoneQuickCaptureURL.parse(url) {
            await handleQuickCapture(action)
        } else if let request = KeyboardLaunchRequest(url: url) {
            startServices()
            switch request {
            case .setup:
                keyboardSetupRequested = true
            case .home:
                break
            case .startRecording:
                keyboardHandoffRequested = true
                dictationSession?.handle(request)
            }
        } else {
            log.info("Ignoring unsupported Afterword URL \(url.absoluteString)")
        }
    }
    #endif

    #if os(macOS)
    func setAutoTranscribeOnThisMac(_ enabled: Bool) {
        settings.autoTranscribeOnThisMac = enabled
        if enabled {
            transcription?.scheduleDrain()
        }
    }

    private func purgeExpiredTrashIfNeeded() async {
        guard settings.autoTranscribeOnThisMac, !isPurgingExpiredTrash else { return }
        isPurgingExpiredTrash = true
        defer { isPurgingExpiredTrash = false }
        defaults.set(Date(), forKey: Self.lastTrashPurgeKey)
        guard let cloudSync else { return }
        await cloudSync.expireTrashedNotes()
        guard let expired = try? await repository.expiredTrashedRecordings() else { return }
        for item in expired {
            log.info("Auto-purging 30-day expired recording \(item.id)")
            // Re-checks that it is still an expired Trash item (it may have been restored on another device); only
            // cancel playback and queue work once the purge is actually accepted.
            guard await cloudSync.requestPermanentPurge(recordingID: item.id, isAutoExpiry: true) else { continue }
            playback.stopIfPlaying(recordingID: item.id)
            await transcription?.handleRecordingRemoved(recordingID: item.id)
        }
        await refreshLibrary()
    }

    /// Hub-only, at most once per 24 h, and only right after a live CloudKit fetch so a restore made on
    /// another device is seen before auto-expiry runs.
    private func purgeExpiredTrashIfDue(requireFreshSync: Bool) async {
        guard settings.autoTranscribeOnThisMac, !isPurgingExpiredTrash else { return }
        if let last = defaults.object(forKey: Self.lastTrashPurgeKey) as? Date,
           Date().timeIntervalSince(last) < 24 * 3_600 {
            return
        }
        if requireFreshSync {
            guard await sync() else { return }
        }
        await purgeExpiredTrashIfNeeded()
    }
    #endif
    #endif

    func dismissBanner() {
        bannerMessage = nil
    }

    private enum StoreError: LocalizedError {
        case watchOutboxUnavailable
        case noCloudSync

        var errorDescription: String? {
            switch self {
            case .watchOutboxUnavailable:
                return "The Watch outbox isn't available, so the recording was kept on the Watch for the next launch."
            case .noCloudSync:
                return "It is stored in iCloud, which Afterword isn’t connected to right now."
            }
        }
    }
}

#if !os(watchOS)
/// One summary being made on demand, or the failure it ended with (shown on the summary card until dismissed).
struct SummaryJob: Equatable {
    var providerName: String
    var isRunning: Bool
    /// Share of the model requests done (a long transcript takes several).
    var progress: Double?
    var error: String?
}

/// One-off custom prompt answer ("Ask about this recording"), held in memory per recording.
struct CustomSummaryAnswer: Equatable, Sendable {
    let prompt: String
    let text: String
    let generatedAt: Date
    let provider: String
    let providerName: String
    let sourceEngine: String
    let sourceHash: String

    func isStale(in recording: StoredRecording) -> Bool {
        guard let transcript = recording.transcriptsByEngine[sourceEngine] else { return true }
        return SummaryInput.hash(of: transcript) != sourceHash
    }
}
#endif

#if !os(watchOS)
/// Whether the current network is one to download large models on.
private enum NetworkConditions {
    /// Satisfied, not expensive (cellular or a personal hotspot), and not constrained (Low Data Mode).
    static func isUnmetered() async -> Bool {
        for await path in NWPathMonitor() {
            return path.status == .satisfied && !path.isExpensive && !path.isConstrained
        }
        return false
    }
}
#endif
