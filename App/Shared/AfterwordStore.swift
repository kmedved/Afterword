import AfterwordCore
import Combine
import Foundation
#if !os(watchOS)
import Network
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Central `@MainActor` application coordinator shared across Mac, iPhone, and Apple Watch targets.
@MainActor
final class AfterwordStore: ObservableObject {
    static let shared = AfterwordStore()

    #if os(watchOS)
    let device = SourceDevice.appleWatch
    #elseif os(iOS)
    let device = SourceDevice.iPhone
    #else
    let device = SourceDevice.mac
    #endif

    // MARK: - Published State

    @Published private(set) var liveRecordings: [StoredRecording] = [] {
        didSet { liveSearchResult.invalidate() }
    }
    @Published private(set) var trashedRecordings: [StoredRecording] = [] {
        didSet { trashedSearchResult.invalidate() }
    }
    /// What the current search matched in each list, so a redraw doesn't scan every transcript again.
    private var liveSearchResult = LibrarySearchResult<StoredRecording>()
    private var trashedSearchResult = LibrarySearchResult<StoredRecording>()
    @Published var searchQuery: String = ""
    @Published private(set) var downloadingAudioIDs: Set<UUID> = []
    @Published private(set) var bannerMessage: String?

    #if !os(watchOS)
    @Published private(set) var syncStatus: CloudSyncStatus = .idle
    @Published private(set) var cachedAudioBytes: Int64 = 0
    /// Number of imports in progress (several can overlap, e.g. a Share Sheet batch plus a Files import).
    @Published private(set) var activeImportCount = 0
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
    let playback: AudioPlaybackService
    private(set) var transcription: TranscriptionCoordinator?
    private var cloudSync: AfterwordCloudSync?
    #endif

    #if os(iOS) || os(watchOS)
    private(set) var watchTransfer: WatchTransferService?
    #endif

    #if os(iOS)
    private let audioCache: AudioCacheManager
    /// The keyboard's warm dictation session (never part of the recordings library).
    private(set) var dictationSession: PhoneDictationSessionService?
    /// `afterword://keyboard/setup` asked for the Keyboard settings.
    @Published var keyboardSetupRequested = false
    #endif

    #if os(macOS)
    let loginItem = LoginItemService()
    /// System-wide push-to-talk dictation (never part of the recordings library).
    private(set) var dictation: MacDictationController?
    /// Opt-in live transcription while recording on Mac (leaves v1's `.aac` archive untouched).
    private(set) var liveRecordingTranscriber: MacLiveRecordingTranscriber?
    #endif

    private var didStart = false
    private var didPerformLaunchRecovery = false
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
    #if os(iOS) || os(macOS)
    /// The latest dictionary exchange with the sync ledger; each waits for the one before it.
    private var dictationExchange: Task<Bool, Never>?
    #endif
    #if os(macOS)
    /// Picks up `afterword-import` commits and upload approvals made while the app runs (docs/IMPORT.md).
    private var importChangeWatcher: ImportLibraryChangeWatcher?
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
    private var cancellables: Set<AnyCancellable> = []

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
        self.capture = AudioCaptureService(device: Self.currentDevice(), rootURL: baseRoot, log: log, defaults: defaults)

        #if !os(watchOS)
        self.playback = AudioPlaybackService(log: log)
        #endif

        #if os(iOS)
        self.audioCache = AudioCacheManager(
            indexURL: baseRoot.appendingPathComponent("AudioCacheIndex.json"),
            maxCacheBytes: settings.iPhoneAudioCacheLimitBytes
        )
        #endif

        bindSubservices()
    }

    private static var isDemoMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--seed-demo")
    }

    private static func currentDevice() -> SourceDevice {
        #if os(watchOS)
        return .appleWatch
        #elseif os(iOS)
        return .iPhone
        #else
        return .mac
        #endif
    }

    private static func defaultRootURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let folderName = ProcessInfo.processInfo.arguments.contains("--seed-demo")
            ? "Afterword-Demo"
            : "Afterword"
        return appSupport.appendingPathComponent(folderName, isDirectory: true)
    }

    private func bindSubservices() {
        capture.onClipFinalized = { [weak self] clip in
            guard let self else { return }
            try await self.handleFinalizedCapture(clip)
        }
        #if os(iOS)
        capture.prefersHighQualityBluetoothRecording = settings.highQualityBluetoothRecording
        settings.$highQualityBluetoothRecording
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.capture.prefersHighQualityBluetoothRecording = enabled
            }
            .store(in: &cancellables)
        #endif
        capture.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        #if !os(watchOS)
        playback.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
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
        settings.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        #if os(iOS)
        settings.$iPhoneAudioCacheLimitMB
            .dropFirst()
            .sink { [weak self] newLimitMB in
                guard let self else { return }
                let bytes = Int64(max(50, newLimitMB)) * 1024 * 1024
                Task { @MainActor in
                    await self.audioCache.updateMaxCacheBytes(bytes)
                    await self.enforcePhoneAudioCacheLimit()
                    await self.refreshLibrary()
                }
            }
            .store(in: &cancellables)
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
            service.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            watchTransfer = service
            // Demo runs never talk to a real paired iPhone.
            if !Self.isDemoMode {
                service.activate()
            }
        } catch {
            log.error("Failed initializing WatchTransferService: \(error)")
        }
        #elseif os(iOS)
        do {
            let service = try WatchTransferService(
                repository: repository,
                rootURL: rootURL,
                log: log,
                persistUploadIntent: { [weak self] recordingID in
                    guard let self, !DemoSeedService.shouldSeedOnLaunch else { return }
                    await self.cloudSync?.recordLocalUploadIntent(id: recordingID)
                },
                onIngestedRecording: { [weak self] recordingIDs in
                    guard let self else { return }
                    await self.refreshLibrary()
                    for id in recordingIDs {
                        self.syncNewRecordingInBackground(id)
                    }
                }
            )
            service.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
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
        if ownsLibrary { startCloudSync() }
        #endif

        #if !os(watchOS)
        // Multi-GB CoreML models are re-downloadable: keep the whole `Models/` tree out of iCloud/iTunes
        // device backups and Time Machine.
        let modelsRoot = rootURL.appendingPathComponent("Models", isDirectory: true)
        Self.excludeFromBackup(modelsRoot)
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
                onTranscriptSaved: { [weak self] recordingID, engineID in
                    guard let self else { return }
                    await self.refreshLibrary()
                    if !DemoSeedService.shouldSeedOnLaunch {
                        await self.cloudSync?.markTranscriptCreated(recordingID: recordingID, engineID: engineID)
                    }
                },
                onQueueChanged: { [weak self] in
                    self?.objectWillChange.send()
                }
            )
            coordinator.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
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
                installedParakeetVariants: { [weak self] in self?.transcription?.installedParakeetVariants ?? [] },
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
            session.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            session.activate()
            dictationSession = session
            // Backstop for any capture path that doesn't go through `startRecording`.
            capture.$isRecording
                .filter { $0 }
                .sink { [weak self] _ in self?.dictationSession?.yieldToRecording() }
                .store(in: &cancellables)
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
        liveTranscriber.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        liveRecordingTranscriber = liveTranscriber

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
            dictation = controller
            dictationAtLaunch = (controller.preferences.vocabulary, controller.preferences.appProfiles)
            controller.start()
            if let coordinator = transcription {
                // Settings' Remove unloads the model from dictation first; a download (or removal)
                // refreshes dictation's installed list and warms the selected model when it arrives.
                coordinator.willRemoveParakeetModel = { [weak controller] variant in
                    await controller?.modelWillBeRemoved(variant: variant) ?? true
                }
                coordinator.willRemoveCohereModel = { [weak controller] variant in
                    await controller?.cohereModelWillBeRemoved(variant: variant) ?? true
                }
                coordinator.$installedParakeetVariants
                    .removeDuplicates()
                    .dropFirst()
                    .sink { [weak controller] _ in controller?.refreshInstalledModels() }
                    .store(in: &cancellables)
                coordinator.$installedCohereVariants
                    .removeDuplicates()
                    .dropFirst()
                    .sink { [weak controller] _ in controller?.refreshInstalledModels() }
                    .store(in: &cancellables)
                coordinator.$cohereInstalledBackends
                    .removeDuplicates()
                    .dropFirst()
                    .sink { [weak controller] _ in controller?.refreshInstalledModels() }
                    .store(in: &cancellables)
            }
        }

        // An always-on hub rarely relaunches or re-activates its window: check 30-day Trash expiry hourly
        // (the purge itself is throttled to once per 24 h and only runs after a fresh CloudKit fetch).
        // Nothing else wakes an idle hub for a failed transcription whose next automatic try has come due.
        trashPurgeTimer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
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
        startCloudSync()
        transcription?.openQueue(at: transcriptionQueueURL)
        // What this Mac's pinned projects hold now, for the other Macs.
        dictation?.rescanPinnedProjects()
        Task { await performLaunchRecovery() }
    }
    #endif

    #if !os(watchOS)
    private var transcriptionQueueURL: URL {
        rootURL.appendingPathComponent("TranscriptionQueue.json")
    }

    /// Edits and on-demand work are refused while another copy owns the library: that copy wouldn't see them, and
    /// only it sends changes to iCloud.
    private func requireLibrary() -> Bool {
        if !ownsLibrary {
            bannerMessage = "Another copy of Afterword has this library open. Quit it, then try again."
        }
        return ownsLibrary
    }
    #endif

    #if os(iOS) || os(macOS)
    private func startCloudSync() {
        if !DemoSeedService.shouldSeedOnLaunch {
            // Mac: other Macs' pinned-project symbols feed this Mac's dictation (names only).
            #if os(macOS)
            let projectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = { [weak self] change in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.dictation?.applySyncedProjectSymbols(change)
                    }
                }
            }
            #else
            let projectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = nil
            #endif
            do {
                let sync = try AfterwordCloudSync(
                    role: device == .iPhone ? .phone : .mac,
                    repository: repository,
                    rootURL: rootURL.appendingPathComponent("CloudKit", isDirectory: true),
                    log: log,
                    onLibraryChanged: { [weak self] in
                        DispatchQueue.main.async {
                            Task { @MainActor [weak self] in
                                await self?.handleRemoteLibraryChange()
                            }
                        }
                    },
                    onStatusChanged: { [weak self] status in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.syncStatus = status
                            }
                        }
                    },
                    onRecordingsRemoved: { [weak self] recordingIDs in
                        DispatchQueue.main.async {
                            Task { @MainActor [weak self] in
                                await self?.handleRemoteRemoval(of: recordingIDs)
                            }
                        }
                    },
                    onDictationLedgerChanged: { [weak self] in
                        DispatchQueue.main.async {
                            Task { @MainActor [weak self] in
                                await self?.syncDictation(applyingLedger: true)
                            }
                        }
                    },
                    onProjectSymbolsChanged: projectSymbolsChanged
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
        } else {
            syncStatus = .synced(Date())
        }
    }
    #endif

    #if !os(watchOS)
    /// Where Parakeet's models live. On iPhone, in the App Group, so the keyboard can load them too
    /// (models downloaded into the app's own folder before move there once); elsewhere, under the
    /// app's `Models/`.
    private static func parakeetModelsRoot(appModelsRoot: URL, log: AppLog) -> URL {
        let appRoot = appModelsRoot.appendingPathComponent("Parakeet", isDirectory: true)
        #if os(iOS)
        guard !isDemoMode, let shared = SharedSpeechModels.parakeetRoot else { return appRoot }
        excludeFromBackup(shared)
        SharedSpeechModels.moveLegacyParakeetModels(from: appRoot, to: shared, log: log)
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

    private static func excludeFromBackup(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    func performLaunchRecovery() async {
        startServices()
        #if os(macOS)
        guard ownsLibrary else {
            // `takeOverLibrary` runs the recovery. Until then, drafts may be the other copy's live recording.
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
        if ProcessInfo.processInfo.arguments.contains("--seed-demo") {
            await watchTransfer?.seedDemoOutboxIfEmpty()
        } else {
            await watchTransfer?.loadOutboxSnapshot()
        }
        await watchTransfer?.resume()
        #else
        if DemoSeedService.shouldSeedOnLaunch {
            await DemoSeedService.seedIfEmpty(repository: repository, device: device, log: log)
        }
        await refreshLibrary()
        await transcription?.startup()
        if !DemoSeedService.shouldSeedOnLaunch {
            let syncedLive = await syncNow()
            lastLaunchSyncAt = Date()
            #if os(macOS)
            // Only auto-purge 30-day expired Trash AFTER a fresh CloudKit fetch AND only on the designated hub Mac.
            if syncedLive && settings.autoTranscribeOnThisMac {
                await purgeExpiredTrashIfNeeded()
            }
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
        #if os(macOS)
        guard ownsLibrary else {
            await refreshLibrary()
            return
        }
        #endif
        // On a cold launch, activation arrives while launch recovery runs: let it finish (it already syncs)
        // instead of racing it with a second drain and sync.
        if let launchRecoveryTask {
            await launchRecoveryTask.value
        }
        #if os(iOS) || os(watchOS)
        await watchTransfer?.resume()
        #endif
        #if !os(watchOS)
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
        if !DemoSeedService.shouldSeedOnLaunch && !syncedRecently {
            let syncedLive = await syncNow()
            #if os(macOS)
            if syncedLive {
                await purgeExpiredTrashIfDue(requireFreshSync: false)
            }
            #else
            _ = syncedLive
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
        let noLocalASRInstalled = coordinator.installedCohereVariants.isEmpty
            && coordinator.installedParakeetVariants.isEmpty
            && coordinator.installedWhisperVariants.isEmpty
        let usesAutomaticEngine = (dictation?.preferences.engine == .automatic)
            || settings.defaultEngineID == AfterwordSettings.automaticEngineID
        let wantsCohere2B = noLocalASRInstalled
            && usesAutomaticEngine
            && !macModelAutoDownloads.contains(CohereModelCatalog.cohere2BID)
            && Self.hasFreeDiskSpace(atLeastBytes: 10_000_000_000, at: rootURL)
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
            await coordinator.downloadCohereModel(variant: CohereModelCatalog.cohere2BID)
        }
    }

    private static func hasFreeDiskSpace(atLeastBytes minimum: Int64, at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return false
        }
        return available >= minimum
    }
    #endif

    #if os(iOS)
    /// Downloads the models keyboard dictation needs (Cohere Nano / Parakeet V2, plus the 30 MB
    /// Fast Local cleanup tagger when selected) when missing and the network is Wi-Fi or another
    /// unmetered connection, once per launch per model (Nano again when it was cut short), so the keyboard dictates with them without
    /// anyone tapping Download. Never on cellular or Low Data Mode; Settings › Keyboard still has
    /// the buttons.
    func ensureKeyboardModel() async {
        guard !Self.isDemoMode, let coordinator = transcription,
              let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() else { return }
        let preferences = bridge.preferences
        // Automatic engine (CBT-86): the keyboard uses the best engine installed now, and the best
        // one for this iPhone downloads on Wi-Fi; an engine picked in Settings is kept as is.
        resolveAutomaticKeyboardEngine(bridge: bridge, coordinator: coordinator)
        // Use in-keyboard capture when available and keep a fallback warm session for 15 minutes.
        if preferences.captureMode != .automatic || preferences.warmDuration != .fifteenMinutes {
            bridge.updatePreferences { $0.captureMode = .automatic; $0.warmDuration = .fifteenMinutes }
            KeyboardBridgeSignal.preferences.post()
            log.info("Keyboard capture set to Automatic, warm session kept 15 minutes")
        }
        let wanted = preferences.automaticEngine
            ? KeyboardAutomaticEngine.target(nanoEligible: CohereNanoKeyboardPolicy.isEligible())
            : KeyboardAutomaticEngine.Choice(engine: preferences.warmEngine, parakeetVariant: preferences.parakeetVariant)
        var speechModel: String?
        switch wanted.engine {
        case .appleSpeech:
            break
        case .parakeet:
            let variant = wanted.parakeetVariant
            if !coordinator.installedParakeetVariants.contains(variant), !keyboardModelAutoDownloads.contains(variant) {
                speechModel = variant
            }
        case .cohereNano:
            let id = WarmSessionEngine.cohereNano.rawValue
            if CohereNanoKeyboardPolicy.isEligible(), !CohereNanoModelStore.isInstalled(), !keyboardModelAutoDownloads.contains(id) {
                speechModel = id
            }
        }
        let wantsTagger = (preferences.hostCleanupTier == .localTagger || preferences.hostCleanupTier == .automatic)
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
                if !(await coordinator.downloadCohereNanoModel()) { keyboardModelAutoDownloads.remove(model) }
            } else {
                await coordinator.downloadParakeetModel(variant: model)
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
            installedParakeet: coordinator.installedParakeetVariants,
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
    }

    var watchOutboxItems: [WatchOutboxItem] {
        watchTransfer?.outboxItems ?? []
    }
    #endif

    // MARK: - Capture Actions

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

    func startRecording(continuationOf: UUID? = nil) async {
        #if !os(watchOS)
        // Stop playback before switching iOS audio session to `.record` so playback never disrupts capture,
        // and invalidate any playback request still waiting on a download.
        playbackRequestGeneration += 1
        playback.stop()
        #endif
        #if os(iOS)
        // A real recording always wins the microphone over keyboard dictation.
        dictationSession?.yieldToRecording()
        #endif
        #if os(macOS)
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
        let started = await capture.startRecording(continuationOf: continuationOf)
        #if os(macOS)
        if !started {
            capture.livePCMObserver = nil
            liveRecordingTranscriber?.cancel()
        }
        #endif
    }

    func stopRecording() async {
        _ = await capture.stopRecording(reason: .userStopped)
    }

    func startFollowUpAfterInterruption() async {
        let previous = capture.lastInterruptedRecordingID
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
        if !DemoSeedService.shouldSeedOnLaunch {
            // Persist upload intent BEFORE deleting the draft directory so a crash never strands audio.
            await cloudSync?.recordLocalUploadIntent(id: clip.manifest.id)
        }
        capture.cleanupDraftDirectory(clip.draftDirectoryURL)
        #if os(macOS)
        capture.livePCMObserver = nil
        if let liveTranscriber = liveRecordingTranscriber, liveTranscriber.isActive,
           let liveTranscript = await liveTranscriber.finishAndBuildTranscript(recordingID: clip.manifest.id) {
            do {
                try await repository.saveTranscript(liveTranscript, rejectLowerQualityModel: false)
                if !DemoSeedService.shouldSeedOnLaunch {
                    await cloudSync?.markTranscriptCreated(recordingID: clip.manifest.id, engineID: liveTranscript.engine)
                }
            } catch {
                log.warning("Could not save live recording transcript: \(error.localizedDescription)")
            }
        }
        #endif
        await refreshLibrary()
        #if os(macOS)
        transcription?.scheduleDrain()
        #endif
        syncNewRecordingInBackground(clip.manifest.id)
        #endif
    }

    #if !os(watchOS)
    /// Uploads a newly committed recording without making the caller wait (iOS: under a background-task lease,
    /// then applies the audio cache limit now that the upload may be confirmed).
    private func syncNewRecordingInBackground(_ id: UUID) {
        guard !DemoSeedService.shouldSeedOnLaunch else { return }
        #if os(macOS)
        guard ownsLibrary else {
            // The copy that owns the library uploads and transcribes it, found by the same scan as an import. If that
            // copy quits first, the next owner's launch scan finds it: anything iCloud never confirmed is uploaded.
            _ = try? ImportLibraryChangeSignal.post(libraryRoot: rootURL, reason: "recording")
            return
        }
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            #if os(iOS)
            await self.syncWithiOSBackgroundLease {
                await self.cloudSync?.markLocalRecordingCreated(id: id)
            }
            await self.enforcePhoneAudioCacheLimit()
            await self.refreshLibrary()
            #else
            await self.cloudSync?.markLocalRecordingCreated(id: id)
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

    /// A remote change (another device) trashed, deleted, or tombstoned these recordings.
    private func handleRemoteRemoval(of recordingIDs: Set<UUID>) async {
        if let pending = pendingPlaybackRecordingID, recordingIDs.contains(pending) {
            // A playback request still waiting on this recording's download must not start afterwards.
            playbackRequestGeneration += 1
        }
        for id in recordingIDs {
            playback.stopIfPlaying(recordingID: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
        }
        await refreshLibrary()
    }

    /// Exchanges dictionary changes with the sync ledger, then uploads the ones made on this device.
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
        guard applyingLedger else { return hasLocalChanges }
        dictation.applySyncedLedger(ledger)
        ledger.matchBase(vocabulary: dictation.preferences.vocabulary, appProfiles: dictation.preferences.appProfiles)
        #else
        guard let bridge = dictationSession?.bridge ?? KeyboardBridge.shared() else { return false }
        var (ledger, hasLocalChanges) = await cloudSync.recordLocalDictation(
            vocabulary: bridge.preferences.vocabulary,
            appProfiles: nil,
            atLaunch: atLaunch
        )
        guard applyingLedger else { return hasLocalChanges }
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
    var filteredLiveRecordings: [StoredRecording] {
        liveSearchResult.items(for: searchQuery) { filter(liveRecordings, query: searchQuery) }
    }

    var filteredTrashedRecordings: [StoredRecording] {
        trashedSearchResult.items(for: searchQuery) { filter(trashedRecordings, query: searchQuery) }
    }

    /// Structured search (`source:jpr tag:meetings is:testing`, see `LibrarySearch`) plus free text over titles,
    /// devices, origins and transcripts. Metadata only: searching never downloads audio.
    func filter(_ items: [StoredRecording], query: String) -> [StoredRecording] {
        let search = LibrarySearch.parse(query)
        let needle = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty || search.hasStructuredTerms else { return items }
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
            return recording.transcriptsByEngine.values.contains { $0.matches(searchQuery: needle) }
        }
    }

    #if os(macOS)
    /// `afterword-import` committed recordings or approved a batch for upload while the app was running: reconcile so
    /// they appear, and queue (gated, paced) uploads without waiting for a relaunch.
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

    /// Adds and removes tags on each recording (one last-writer-wins tag set per recording, synced via `Library`).
    func updateTags(ids: Set<UUID>, adding: [String], removing: [String] = []) async {
        let add = RecordingTags.normalized(adding)
        let remove = Set(RecordingTags.normalized(removing))
        guard !add.isEmpty || !remove.isEmpty, requireLibrary() else { return }
        var changed: [UUID] = []
        for id in ids {
            guard let current = (liveRecordings + trashedRecordings).first(where: { $0.id == id })?.manifest else { continue }
            let next = RecordingTags.normalized((current.tags ?? []) + add).filter { !remove.contains($0) }
            guard next != (current.tags ?? []) else { continue }
            do {
                _ = try await repository.updateTags(id: id, tags: next, modifiedAt: Date())
                changed.append(id)
            } catch {
                bannerMessage = "Could not update tags: \(error.localizedDescription)"
            }
        }
        await refreshLibrary()
        if !DemoSeedService.shouldSeedOnLaunch {
            for id in changed { await cloudSync?.markManifestUpdated(id: id) }
        }
    }

    /// Marks or unmarks recordings "Use for testing" (imports start unmarked).
    func setTesting(ids: Set<UUID>, marked: Bool) async {
        guard requireLibrary() else { return }
        var changed: [UUID] = []
        for id in ids {
            guard let current = (liveRecordings + trashedRecordings).first(where: { $0.id == id })?.manifest,
                  current.isMarkedForTesting != marked else { continue }
            do {
                _ = try await repository.updateTesting(id: id, marked: marked, modifiedAt: Date())
                changed.append(id)
            } catch {
                bannerMessage = "Could not update “Use for testing”: \(error.localizedDescription)"
            }
        }
        await refreshLibrary()
        if !DemoSeedService.shouldSeedOnLaunch {
            for id in changed { await cloudSync?.markManifestUpdated(id: id) }
        }
    }

    func refreshLibrary() async {
        do {
            let all = try await repository.listRecordings(includeTrashed: true, includeTombstones: false)
            let purging = (await cloudSync?.pendingPurgeIDs() ?? []).union(locallyDeletingIDs)
            let visible = all.filter { !purging.contains($0.id) }
            liveRecordings = visible.filter { $0.manifest.isLive }
            trashedRecordings = visible.filter { $0.manifest.isTrashed }
            #if os(iOS)
            cachedAudioBytes = await audioCache.cachedAudioBytes(in: all)
            #else
            cachedAudioBytes = all.reduce(Int64(0)) { $0 + ($1.hasLocalAudio ? $1.manifest.audioByteCount : 0) }
            #endif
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

    @discardableResult
    func syncNow() async -> Bool {
        let succeeded = await cloudSync?.syncNow() ?? false
        await refreshLibrary()
        return succeeded
    }

    func status(for recording: StoredRecording) -> RecordingStatus {
        if transcription?.activeAttempt?.key.recordingId == recording.id {
            return .transcribing
        }
        if let failure = transcription?.failure(for: recording.id), recording.transcriptsByEngine.isEmpty {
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

    // MARK: - Playback & On-Demand Audio

    func playOrToggle(recording: StoredRecording, seekToMilliseconds: Int? = nil) async {
        await startPlayback(recording: recording, seekToMilliseconds: seekToMilliseconds, autoPlay: true)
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
        #if os(iOS)
        await audioCache.markAccessed(recordingID: target.id)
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
                knownDurationMs: target.manifest.durationMs,
                autoPlay: autoPlay
            )
        } else {
            playback.togglePlayPause(
                recordingID: target.id,
                audioURL: audioURL,
                knownDurationMs: target.manifest.durationMs
            )
        }
    }

    /// Returns the recording with local audio, downloading it once if needed. Concurrent callers for the same
    /// recording share one download instead of the later ones being silently dropped.
    @discardableResult
    func ensureLocalAudioDownloaded(for recordingID: UUID) async -> StoredRecording? {
        if let existing = try? await repository.loadRecording(id: recordingID), existing.hasLocalAudio {
            #if os(iOS)
            await audioCache.markAccessed(recordingID: recordingID)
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
            guard let cloudSync else {
                bannerMessage = "Audio is stored in iCloud. Sign in to download it."
                return nil
            }
            let downloaded = try await cloudSync.downloadAudioOnDemand(recordingID: recordingID)
            #if os(iOS)
            await audioCache.markAccessed(recordingID: recordingID)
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

    #if os(iOS)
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

    private func syncWithiOSBackgroundLease(_ work: @escaping @MainActor () async -> Void) async {
        let app = UIApplication.shared
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = app.beginBackgroundTask(withName: "Afterword CloudKit Upload") {
            if taskID != .invalid {
                app.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        defer {
            if taskID != .invalid {
                app.endBackgroundTask(taskID)
            }
        }
        await work()
    }
    #endif

    // MARK: - Edit, Trash, Restore, Purge

    func renameRecording(id: UUID, title: String) async {
        guard requireLibrary() else { return }
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await repository.updateTitle(id: id, title: cleaned.isEmpty ? nil : cleaned, modifiedAt: Date())
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not rename recording: \(error.localizedDescription)"
        }
    }

    func trashRecording(id: UUID) async {
        guard requireLibrary() else { return }
        playback.stopIfPlaying(recordingID: id)
        do {
            // Persist Trash state BEFORE cancelling the transcription queue so the drain loop can never pick it up again.
            _ = try await repository.trashRecording(id: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not move recording to Trash: \(error.localizedDescription)"
        }
    }

    func restoreRecording(id: UUID) async {
        guard requireLibrary() else { return }
        do {
            _ = try await repository.restoreRecording(id: id)
            await refreshLibrary()
            #if os(macOS)
            transcription?.scheduleDrain()
            #endif
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not restore recording: \(error.localizedDescription)"
        }
    }

    func deletePermanently(id: UUID, isAutoExpiry: Bool = false) async {
        guard requireLibrary() else { return }
        guard let cloudSync, !DemoSeedService.shouldSeedOnLaunch else {
            playback.stopIfPlaying(recordingID: id)
            _ = try? await repository.purgeToTombstone(id: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
            await refreshLibrary()
            return
        }

        if isAutoExpiry {
            // Auto-expiry re-checks that the recording is still an expired Trash item (it may have been restored
            // on another device); only cancel playback and queue work once the purge is actually accepted.
            guard await cloudSync.requestPermanentPurge(recordingID: id, isAutoExpiry: true) else {
                await refreshLibrary()
                return
            }
            playback.stopIfPlaying(recordingID: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
            await refreshLibrary()
            return
        }

        playback.stopIfPlaying(recordingID: id)
        // Explicit Delete Now: ensure locally trashed first, then hide it right away instead of waiting for
        // the CloudKit round trip.
        _ = try? await repository.trashRecording(id: id)
        await transcription?.handleRecordingRemoved(recordingID: id)
        locallyDeletingIDs.insert(id)
        await refreshLibrary()

        if syncStatus == .noAccount {
            // Without an iCloud account the server step can't happen now. Persist the cloud deletion intent
            // FIRST, then purge locally (the local tombstone keeps the UUID fenced); the server tombstone and
            // child deletes follow whenever sync resumes.
            if await cloudSync.requestPermanentPurge(recordingID: id, isAutoExpiry: false, syncImmediately: false) {
                _ = try? await repository.purgeToTombstone(id: id)
            } else {
                // Without a durable cloud deletion intent, a local-only purge could leave the server copy live
                // forever; keep the ordered (server-first) purge instead.
                bannerMessage = "Couldn't record the deletion for iCloud yet; it will finish when sync resumes."
            }
        }
        // Ordered purge: confirms `deletedAt` on server BEFORE deleting AudioFile/Transcripts and local files.
        Task { @MainActor [weak self] in
            await cloudSync.requestPermanentPurge(recordingID: id, isAutoExpiry: false)
            self?.locallyDeletingIDs.remove(id)
            await self?.refreshLibrary()
        }
    }

    func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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
        recordingID: UUID? = nil
    ) async throws -> UUID {
        activeImportCount += 1
        defer { activeImportCount -= 1 }
        if let recordingID, (try? await repository.loadRecording(id: recordingID)) != nil {
            // Already imported by an earlier attempt that didn't get to remove the staged copy.
            log.info("Skipped duplicate import of \(recordingID); already in the library")
            return recordingID
        }
        let prepared = try await AudioImportService.prepareImport(
            from: sourceURL,
            device: device,
            titleOverride: titleOverride,
            recordingID: recordingID
        )
        defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }

        _ = try await repository.saveRecording(manifest: prepared.manifest, audioSourceURL: prepared.audioURL)
        if !DemoSeedService.shouldSeedOnLaunch {
            await cloudSync?.recordLocalUploadIntent(id: prepared.manifest.id)
        }
        await refreshLibrary()
        #if os(macOS)
        transcription?.scheduleDrain()
        #endif
        syncNewRecordingInBackground(prepared.manifest.id)
        log.info("Imported audio file '\(sourceURL.lastPathComponent)' as \(prepared.manifest.id)")
        return prepared.manifest.id
    }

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

    /// Renames (or resets with `nil`) a diarized speaker label on one transcript and syncs it.
    func renameSpeaker(recordingID: UUID, engineID: String, rawSpeaker: String, newName: String?) async {
        guard requireLibrary() else { return }
        do {
            guard let recording = try await repository.loadRecording(id: recordingID),
                  !recording.manifest.isTombstoned,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                bannerMessage = "Could not find that transcript to rename the speaker."
                return
            }
            // `renamingSpeaker` bumps `completedAt` monotonically so CloudKit's newest-wins merge keeps the rename.
            let updated = transcript.renamingSpeaker(rawSpeaker, to: newName)
            try await repository.saveTranscript(updated, allowTrashed: recording.manifest.isTrashed)
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markTranscriptCreated(recordingID: recordingID, engineID: updated.engine)
            }
        } catch {
            bannerMessage = "Could not rename speaker: \(error.localizedDescription)"
            log.error("Speaker rename failed for \(recordingID): \(error)")
        }
    }

    #if os(iOS)
    /// Imports files staged by the Share Extension in the App Group inbox. A staged item is removed only
    /// after a successful import, or when the file itself is unreadable (it would fail forever).
    /// Transient failures (disk full, I/O) keep the item for the next launch/activation.
    func ingestSharedInboxIfNeeded() async {
        // The shared inbox lives in the production App Group; demo runs must never import (and remove) it.
        guard !DemoSeedService.shouldSeedOnLaunch else { return }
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
            let pending = SharedInboxService.pendingImports()
            guard !pending.isEmpty else { break }
            log.info("Importing \(pending.count) item(s) from the shared inbox")
            for item in pending {
                do {
                    // The staged item's UUID becomes the recording ID, so a re-import after a crash can't
                    // create a duplicate. The staged copy is removed as soon as the local commit is durable.
                    _ = try await importAudioFileOrThrow(
                        from: item.fileURL,
                        titleOverride: item.item.suggestedTitle,
                        recordingID: item.item.id
                    )
                    SharedInboxService.removeStagedItem(item)
                    imported += 1
                } catch let error as AudioImportService.ImportError {
                    // Permanently unreadable: drop it once, with a single message, instead of failing every launch.
                    SharedInboxService.removeStagedItem(item)
                    bannerMessage = "Couldn't import shared file \"\(item.item.filename)\": \(error.localizedDescription)"
                    log.error("Discarded unreadable shared inbox item \(item.item.id): \(error)")
                } catch {
                    bannerMessage = "Import failed: \(error.localizedDescription)"
                    log.error("Keeping shared inbox item \(item.item.id) for retry after error: \(error)")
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
        } else if let request = KeyboardLaunchRequest(url: url) {
            startServices()
            switch request {
            case .setup:
                keyboardSetupRequested = true
            case .home:
                break
            case .startSession, .startRecording:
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
        guard let expired = try? await repository.expiredTrashedRecordings() else { return }
        for item in expired {
            log.info("Auto-purging 30-day expired recording \(item.id)")
            await deletePermanently(id: item.id, isAutoExpiry: true)
        }
    }

    /// Hub-only, at most once per 24 h, and only right after a live CloudKit fetch so a restore made on
    /// another device is seen before auto-expiry runs.
    private func purgeExpiredTrashIfDue(requireFreshSync: Bool) async {
        guard settings.autoTranscribeOnThisMac, !DemoSeedService.shouldSeedOnLaunch, !isPurgingExpiredTrash else { return }
        if let last = defaults.object(forKey: Self.lastTrashPurgeKey) as? Date,
           Date().timeIntervalSince(last) < 24 * 3_600 {
            return
        }
        if requireFreshSync {
            guard await syncNow() else { return }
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

        var errorDescription: String? {
            switch self {
            case .watchOutboxUnavailable:
                return "The Watch outbox isn't available, so the recording was kept on the Watch for the next launch."
            }
        }
    }
}

#if !os(watchOS)
/// Whether the current network is one to download large models on.
private enum NetworkConditions {
    /// Satisfied, not expensive (cellular or a personal hotspot), and not constrained (Low Data
    /// Mode). Answers within two seconds; an unknown path counts as metered.
    static func isUnmetered() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "afterword.network-conditions")
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied && !path.isExpensive && !path.isConstrained)
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) {
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: false)
            }
        }
    }

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.withLock {
                defer { claimed = true }
                return !claimed
            }
        }
    }
}
#endif
