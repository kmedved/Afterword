#if os(macOS)
import Accelerate
import AfterwordCore
import AppKit
#if DEBUG
import ApplicationServices
#endif
import AVFoundation
import Combine
import Foundation
import Metal
import os
import SystemConfiguration

/// Mac push-to-talk dictation: hotkey → microphone → dedicated warm engine → formatter →
/// insertion, with HUD, local text-only history, and Paste Last. Dictation audio is never written
/// to disk, never enters the recordings library, and never syncs.
///
/// One dictation's life (all times on `ProcessInfo.systemUptime`, kept in `DictationStageTimings`):
/// 1. Hotkey press → `PushToTalkMachine` says `startCapture` → the microphone starts streaming
///    into a forwarding sink right away while the recognition session and the key-down target
///    (app, focused element, nearby text) are fetched concurrently; the sink buffers until the
///    session attaches, so the first word is never lost.
/// 2. Release (or the toggle's stopping press) → `finishCapture` → adaptive tail, the session's
///    `finish()` (Parakeet decodes only the open phrase), `DictationPipeline`, a focus re-check,
///    and insertion. Text whose focus moved, or bound for a secure field, is never inserted.
/// 3. History (text only) and the rolling latency stats record the result.
///
/// Only one Afterword per Mac owns the hotkey (`flock` on `Dictation/hotkey.lock`): a debug build
/// running beside `/Applications/Afterword.app` would otherwise paste every dictation twice.
@MainActor
final class MacDictationController: ObservableObject {
    enum Phase: Equatable {
        /// Turned off in Settings.
        case off
        /// Can't run: missing permission, another Afterword owns the hotkey, no model.
        case unavailable(String)
        case idle
        case listening
        case transcribing
        case inserted(MacInsertionOutcome)
        /// Select-to-Rewrite Edit Mode replaced the selection (HUD hints ⌘Z to undo).
        case edited(MacInsertionOutcome)
        /// Transcribed but not inserted (focus changed, secure field); kept for Paste Last.
        case notInserted(String)
        case failed(String)
    }

    struct PermissionState: Equatable {
        var accessibility = false
        var microphone: AVAuthorizationStatus = .notDetermined
        var secureInputActive = false
        /// macOS created the hotkey tap but withheld key presses from it (only modifiers arrive):
        /// Space-to-mute, Escape, and chord detection need Input Monitoring too.
        var needsInputMonitoring = false
    }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var isMuted = false
    /// A tap latched dictation on (toggle); release no longer stops it.
    @Published private(set) var isLatched = false
    #if AFTERWORD_OWNER_BUILD
    /// A genuine hotkey hold in a focused T3 Tabs thread composer is armed to auto-send on release.
    @Published private(set) var isT3HoldArmed = false
    #endif
    /// 0...1 microphone level while listening.
    @Published private(set) var level: Float = 0
    /// Live partial text (Parakeet phrase decoding), when available.
    @Published private(set) var partialText: String?
    @Published private(set) var listeningSince: Date?
    /// The app the dictation is going to.
    @Published private(set) var targetAppName: String?
    /// The style the current/last target resolved to.
    @Published private(set) var activeStyle: DictationStyle = .clean
    @Published private(set) var engineStatus = "Not loaded"
    @Published private(set) var permissions = PermissionState()
    /// "Dictation is owned by another Afterword" when another copy holds the hotkey lock.
    @Published private(set) var ownershipProblem: String?
    @Published private(set) var history = DictationHistory()
    @Published private(set) var latency = DictationLatencyStats()
    @Published private(set) var installedParakeetVariants: Set<String> = []
    @Published private(set) var installedCohereVariants: Set<String> = []
    /// The last dictation's stage timings, for Settings → Performance.
    @Published private(set) var lastTimingSummary = ""
    /// The newest dictation (saved or not): what Paste Last pastes. Kept even with history off.
    @Published private(set) var lastDictation: DictationHistoryEntry?
    /// Paste Last's instead, when the newest dictation was a private one: in memory only, and only until the Private
    /// section locks (`forgetPrivateDictation`).
    @Published private(set) var lastPrivateDictation: DictationHistoryEntry?
    /// Private dictations between their release and their result.
    private var finishingPrivate: [Dictation] = []
    /// Whether the library's window shows the Private section.
    var showsPrivateSection: () -> Bool = { false }
    /// One is being spoken or worked on.
    var hasPrivateDictation: Bool { capturing?.isPrivate == true || !finishingPrivate.isEmpty }
    /// Why the last dictation has no cloud cleanup, what it got instead and what to do, while its provider takes no key
    /// (this Mac's, or the hub's).
    @Published private(set) var cleanupProblem: String?
    /// `cleanupProblem`, when the overlay is due to say it.
    @Published private(set) var cleanupNotice: String?
    /// Whether the event tap is live.
    @Published private(set) var isHotkeyActive = false
    @Published private(set) var isPasteLastShortcutRegistered = false
    /// Multi-part identifiers the formatter and recognizer use (separate from `vocabulary.maxHints`):
    /// this Mac's pinned-project scan first, then other Macs' synced scans, newest first,
    /// de-duplicated, at most `maxCombinedProjectSymbols`.
    @Published private(set) var projectSymbols: [String] = []
    /// What this Mac scanned from its own pinned project folders (what it publishes to CloudKit).
    @Published private(set) var localProjectSymbols: [String] = []
    /// Other Macs' pinned-project symbols synced through CloudKit's `Library` zone, by host ID.
    @Published private(set) var syncedProjectSymbols: [String: DictationProjectSymbols] = [:]
    @Published private(set) var projectScannedFilesCount: Int = 0
    @Published private(set) var isScanningProjects = false
    /// Optional Parakeet CTC 110M vocabulary boosting model state.
    @Published private(set) var isVocabularyBoostInstalled = false
    @Published private(set) var isDownloadingVocabularyBoost = false
    @Published private(set) var vocabularyBoostDownloadProgress: Double = 0
    @Published private(set) var vocabularyBoostError: String?
    /// Whether the dictation being cleaned up now goes to BYOK Cloud AI; nil between dictations.
    @Published private var cleansUpInCloud: Bool?
    /// True when Select-to-Rewrite Edit Mode is armed or rewriting a non-empty selection.
    @Published private(set) var isEditModeActive = false
    /// Every provider with an API key, and its keys in the order they're asked.
    @Published private(set) var cloudKeys: [DictationCloudProvider: [CloudAPIKey]] = [:]
    /// The keys backed off after an auth or billing failure (HTTP 401, 402 or 403), until one works again or is replaced.
    @Published private(set) var cloudKeyFailures: [CloudAPIKey.ID: CloudCleanupFailure] = [:]
    /// Most recent Edit Mode rewrite kept in memory for 1-step recovery of the exact pre-edit text.
    @Published private(set) var lastEditUndo: DictationEditUndoRecord?
    private var editUndoHistory = DictationEditUndoHistory()
    @Published private(set) var foundationModelsStatus: String = "Checking…"
    @Published private(set) var diagnosticSummary = MacDictationDiagnosticCapture.Summary.empty
    /// Active microphone reported by `MacDictationAudioCapture` (e.g. "AirPods Pro", "MacBook Pro Microphone").
    @Published private(set) var activeMicrophoneName: String?
    /// True when the active dictation microphone uses a Bluetooth transport.
    @Published private(set) var activeMicrophoneIsBluetooth = false
    /// Automatic keep-warm (CBT-86): the last few cold starts, press to first audio, in ms.
    @Published private(set) var recentColdStartsMs: [Int] = []
    /// The microphone runs between dictations now (automatic, or forced by a bench).
    @Published private(set) var isMicrophoneKeptWarm = false
    /// A capture started cold and hasn't delivered audio yet: when it began.
    private var coldStartBegan: ContinuousClock.Instant?

    var configuredCloudProviders: Set<DictationCloudProvider> { Set(cloudKeys.keys) }

    var hasSelectedCloudAPIKey: Bool {
        configuredCloudProviders.contains(preferences.cloudCleanup.model.provider)
    }

    /// Whether `tier` has a cloud model to ask: the selected one or, in Automatic, any provider with a key.
    private func hasCloudKey(for tier: DictationCleanupTier) -> Bool {
        tier == .automatic ? !configuredCloudProviders.isEmpty : hasSelectedCloudAPIKey
    }

    /// The last few minutes' dictations into this Mac, background for the next one's cleanup. In memory only.
    let recentDictations = RecentDictationContextStore()

    /// Where cloud cleanup's auth and billing failures are kept (`.standard` outside demo runs).
    private var cloudCleanupFailures: CloudCleanupFailureStore { CloudCleanupFailureStore(defaults: defaults) }

    /// Fired when the user modifies `vocabulary`, `appProfiles` or the shared cleanup settings locally so CloudKit
    /// syncs them.
    var onSyncedPreferencesChanged: (() -> Void)?
    /// Fired after this Mac scans its pinned project folders (empty when none are pinned) so
    /// CloudKit can share the symbols with the user's other Macs.
    var onLocalProjectSymbolsScanned: (([String]) -> Void)?

    /// Cap on the local + synced project symbols handed to the formatter and recognizer.
    nonisolated static let maxCombinedProjectSymbols = 250

    /// Changing any preference applies it live and saves it.
    @Published var preferences = MacDictationPreferences() {
        didSet { preferencesDidChange(from: oldValue) }
    }

    let log: AppLog

    private let defaults: UserDefaults
    private let directoryURL: URL
    private let historyURL: URL
    private let latencyURL: URL
    private let syncedProjectSymbolsURL: URL
    private let sharedSpeechVocabularyURL: URL
    private let sharedSpeechSocketURL: URL
    private let lockURL: URL
    private let sharedSessionLock = SharedSpeechSessionLock()
    private var sharedSpeechBridge: MacSharedSpeechIPCBridge?
    #if AFTERWORD_OWNER_BUILD
    private var hubTranscribeServer: HubTranscribeSocketServer?
    private var handheldReceiver: MacHandheldReceiver?
    private var djiButton: MacDJIMicButton?
    static let t3HoldToSendKey = "afterword.mac.dictation.t3HoldToSend"
    private var t3HoldToSendEnabled: Bool {
        defaults.object(forKey: Self.t3HoldToSendKey) as? Bool ?? true
    }
    /// When another app last came to the front (`systemUptime`): a handheld's late dictation isn't typed after one.
    private var lastAppSwitch: TimeInterval = 0
    private let launchedAt = ProcessInfo.processInfo.systemUptime
    #endif
    private let diagnostics: MacDictationDiagnosticCapture
    private let audio: MacDictationAudioCapture
    private let vocabularyBooster: MacVocabularyBooster
    private let transcriber: MacDictationTranscriber
    private let inserter: MacTextInserter
    private let monitor: MacHotkeyMonitor
    private var pasteLastShortcut: MacGlobalShortcut?
    private var hud: MacDictationHUD?
    private var machine: PushToTalkMachine
    private let signposter = OSSignposter(subsystem: "com.kmedved.afterword", category: "Dictation")

    private var isStarted = false
    private var lockDescriptor: Int32 = -1
    private var didPromptForAccessibility = false
    private var didLogHubSocketFailure = false
    private var pollTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private var phaseResetTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// The dictation being captured (at most one); finishing ones live on in their own tasks.
    private var capturing: Dictation?
    /// Bumped for every dictation; stale async work checks it before touching shared state.
    private var generation: UInt64 = 0
    /// Dictations still transcribing or inserting.
    private var finishingCount = 0
    /// Insertions commit in release order: each finishing dictation waits for the previous one.
    private var commitChain: Task<Void, Never>?
    /// Bumped whenever this copy stops being the active owner (dictation turned off, ownership
    /// released): a dictation started under an older epoch may never insert or save.
    private var ownershipEpoch: UInt64 = 0
    /// How the current physical Space press was dispatched (swallowed or not), so its repeats and
    /// its release always go the same way as its first key-down.
    private var spacePressSwallowed: Bool?
    /// Whether the file was written.
    private var historySaveTask: Task<Bool, Never>?
    private var latencySaveTask: Task<Bool, Never>?
    private var syncedSymbolsSaveTask: Task<Bool, Never>?
    private var projectScanTask: Task<Void, Never>?
    private var isApplyingSyncedLedger = false
    private var lastHistoryPrune = Date()

    init(
        rootURL: URL,
        parakeetModelsRootURL: URL,
        cohereModelsRootURL: URL? = nil,
        defaults: UserDefaults,
        log: AppLog
    ) {
        self.log = log
        self.defaults = defaults
        let directory = rootURL.appendingPathComponent("Dictation", isDirectory: true)
        self.directoryURL = directory
        self.historyURL = directory.appendingPathComponent("History.json")
        self.latencyURL = directory.appendingPathComponent("Latency.json")
        self.syncedProjectSymbolsURL = directory.appendingPathComponent("synced-project-symbols.json")
        self.sharedSpeechVocabularyURL = SharedSpeechExport.macVocabularyFileURL(appSupportRoot: rootURL)
        self.sharedSpeechSocketURL = SharedSpeechExport.macEngineSocketURL(appSupportRoot: rootURL)
        self.lockURL = directory.appendingPathComponent("hotkey.lock")
        self.diagnostics = MacDictationDiagnosticCapture(
            rootDirectory: rootURL.appendingPathComponent("Diagnostics", isDirectory: true),
            defaults: defaults
        )
        var preferences = MacDictationPreferences.load(from: defaults)
        let boosterRoot = rootURL
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("VocabularyBoost", isDirectory: true)
        let booster = MacVocabularyBooster(modelsRootURL: boosterRoot, log: log)
        // Acoustic Vocabulary Boosting decides itself (CBT-86): on whenever its model is installed.
        // It only ever runs with Parakeet and only when the dictionary or pinned projects give it words.
        preferences.vocabularyBoostingEnabled = booster.isInstalled()
        self.preferences = preferences
        self.machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
        self.audio = MacDictationAudioCapture(log: log)
        self.vocabularyBooster = booster
        self.isVocabularyBoostInstalled = booster.isInstalled()
        self.transcriber = MacDictationTranscriber(
            parakeetModelsRootURL: parakeetModelsRootURL,
            cohereModelsRootURL: cohereModelsRootURL,
            vocabularyBooster: booster,
            log: log
        )
        self.inserter = MacTextInserter(log: log)
        self.monitor = MacHotkeyMonitor(hotkey: preferences.hotkey, log: log)
        self.activeStyle = preferences.style

        Self.createPrivateDirectory(directory)
        var history = DictationHistory.load(from: historyURL)
        history.prune(now: Date(), retention: preferences.historyRetention)
        self.history = history
        self.lastDictation = history.last
        self.latency = Self.loadLatency(from: latencyURL)
        let synced = Self.loadSyncedProjectSymbols(from: syncedProjectSymbolsURL)
        self.syncedProjectSymbols = synced
        self.projectSymbols = Self.combinedProjectSymbols(local: [], synced: synced)
        // Keys load on the Keychain's own queue (CBT-92); a prompt there never holds up launch.
        self.cloudKeys = MacKeychainKeyCache.shared.allKeys
        self.cloudKeyFailures = CloudCleanupFailureStore(defaults: defaults).active()
        self.foundationModelsStatus = FoundationModelsCleanupStage.availabilityDescription().label
        // Opt-in diagnostics past their 7 days are deleted at launch, whether or not they're still on.
        diagnostics.enforceExpiry()
        self.diagnosticSummary = diagnostics.summary()
        mirrorSharedSpeechVocabulary()
        // The Keychain queue finished a read, save, delete or sync change (CBT-92). The cloud model is
        // never moved to another provider here: without its key, cleanup stays local (Option B).
        MacKeychainKeyCache.shared.setOnChange { [weak self] keys in
            self?.cloudKeys = keys
        }
        MacKeychainKeyCache.shared.refresh()
    }

    private func mirrorSharedSpeechVocabulary() {
        do {
            _ = try SharedSpeechExport.writeVocabulary(
                preferences.vocabulary,
                to: sharedSpeechVocabularyURL,
                restrictPermissions: true
            )
        } catch {
            log.warning("Couldn't mirror Mac dictation vocabulary for shared-speech: \(error.localizedDescription)")
        }
    }

    // MARK: - Opt-In Local Diagnostics

    func refreshDiagnosticsSummary() {
        diagnosticSummary = diagnostics.summary()
    }

    func setDiagnosticsEnabled(_ enabled: Bool) {
        diagnostics.setEnabled(enabled)
        diagnosticSummary = diagnostics.summary()
    }

    func setDiagnosticsSaveAudio(_ save: Bool) {
        diagnostics.setSaveAudio(save)
        diagnosticSummary = diagnostics.summary()
    }

    func revealDiagnosticsInFinder() {
        diagnostics.ensureDirectoryIfNeeded()
        NSWorkspace.shared.activateFileViewerSelecting([diagnostics.rootDirectory])
    }

    func purgeDiagnostics() {
        diagnostics.purgeAll()
        diagnosticSummary = diagnostics.summary()
    }

    /// True when the active cleanup tier will send text to BYOK Cloud AI (always surfaced in HUD).
    var isCloudCleanupActive: Bool {
        if let cleansUpInCloud { return cleansUpInCloud }
        let tier = preferences.effectiveCleanupTier
        return tier.usesCloud
            || (tier == .automatic && preferences.cloudCleanup.useCloudInAutomatic && hasCloudKey(for: tier))
    }

    /// True when the user selected a cloud-capable cleanup tier (`Cloud AI` or `Automatic` with
    /// BYOK cloud enabled) but has no Keychain API key for the chosen model's provider.
    var missingCloudKeyWarning: String? {
        let wantsCloud = preferences.effectiveCleanupTier.usesCloud
            || (preferences.effectiveCleanupTier == .automatic && preferences.cloudCleanup.useCloudInAutomatic)
        guard wantsCloud, !hasSelectedCloudAPIKey else { return nil }
        let provider = preferences.cloudCleanup.model.provider
        if preferences.effectiveCleanupTier == .automatic {
            return "No \(provider.displayName) key saved. Automatic uses \(automaticFallbackLabel)."
        }
        return "No \(provider.displayName) key saved. Dictation uses Rules Only until you save a key."
    }

    /// The selected provider rejected every key saved for it (HTTP 401, 402 or 403), each backed off for 7 days.
    var cloudCleanupFailureWarning: String? {
        let tier = preferences.effectiveCleanupTier
        let wantsCloud = tier.usesCloud || (tier == .automatic && preferences.cloudCleanup.useCloudInAutomatic)
        let refusals = CloudCleanupFailure.refusals(
            of: cloudKeys[preferences.cloudCleanup.model.provider] ?? [], in: cloudKeyFailures
        )
        guard wantsCloud, let failure = CloudFailure(label: nil, refusals: refusals) else { return nil }
        return failure.settingsWarning(
            fallback: tier == .automatic ? automaticFallbackLabel : "Rules Only", isAutomatic: tier == .automatic
        )
    }

    /// What Automatic cleans up with while the selected model can't be used.
    private var automaticFallbackLabel: String {
        CloudCleanupFailover.activeFallbackLabel(
            primary: preferences.cloudCleanup.model,
            isAutomatic: true,
            failures: cloudCleanupFailures,
            apiKeys: { cloudKeys[$0] ?? [] },
            localFallback: "on-device cleanup"
        )
    }

    /// Re-reads which keys are backed off (the dictation that heard it may have finished off the main actor).
    func refreshCloudKeyFailures() {
        let active = cloudCleanupFailures.active()
        if cloudKeyFailures != active { cloudKeyFailures = active }
    }

    /// Ends the 7-day backoff of `keys`, so the next dictation tries them again.
    func retryCloudAPIKeys(_ keys: [CloudAPIKey]) {
        cloudCleanupFailures.clear(keys)
        refreshCloudKeyFailures()
    }

    /// The model a dictation started now would use.
    var dictationModel: MacDictationModel {
        let resolved = resolvedEngineChoice
        return MacDictationModel(resolved.engine, parakeetVariant: resolved.parakeetVariant)
    }

    /// Effective engine and Parakeet variant after resolving `.automatic` against installed models.
    var resolvedEngineChoice: (engine: MacDictationEngineChoice, parakeetVariant: String) {
        preferences.engine.resolved(
            installedCohereVariants: installedCohereVariants,
            installedParakeetVariants: installedParakeetVariants,
            preferredParakeetVariant: preferences.parakeetVariant,
            supportsAppleSpeech: true,
            chip: .current
        )
    }

    /// Short engine name for the HUD ("Cohere 2.0 (2B)", "Fluid Speech Pro", "Apple Speech").
    var engineDisplayName: String { dictationModel.name }

    var pasteLastShortcutDisplay: String { MacGlobalShortcut.Shortcut.pasteLastDictation.displayString }

    /// Why text bound for a secure context isn't typed: a password field, or secure keyboard entry
    /// left on by another app (Terminal's Secure Keyboard Entry, some password managers).
    private static var secureMessage: String {
        MacDictationPermissions.isSecureInputActive
            ? "Secure keyboard entry is on in another app; not inserted"
            : "Not inserted into a password field"
    }

    /// What the key-down read may capture for Select-to-Rewrite: nothing unless Edit Mode is on
    /// (off by default), and never in a terminal (including built-in terminals with custom profiles)
    /// where a highlighted selection is scrollback, never text to hand to a rewrite.
    nonisolated static func selectionReadPolicy(
        for preferences: MacDictationPreferences
    ) -> (@Sendable (String?) -> Bool)? {
        guard preferences.editModeEnabled else { return nil }
        return { bundleID in preferences.editModeApplies(forBundleID: bundleID, isSecureTarget: false) }
    }

    /// Whether a dictation into `bundleID` may rewrite the selection (Select-to-Rewrite).
    nonisolated static func allowsEditMode(
        _ preferences: MacDictationPreferences,
        bundleID: String?,
        isSecure: Bool
    ) -> Bool {
        preferences.editModeApplies(forBundleID: bundleID, isSecureTarget: isSecure)
    }

    /// Mid-sentence, the dictation's first word is lowercased when the English dictionary knows it
    /// ("Let's ship it, because tests passed."). English or automatic language only: other
    /// languages keep the engine's case. Dictionary terms, project symbols, acronyms, and
    /// code-shaped tokens stay protected by the formatter either way.
    nonisolated static func continuationWordChecker(
        for preferences: MacDictationPreferences
    ) -> (@Sendable (String) -> Bool)? {
        if let code = preferences.locale?.language.languageCode?.identifier, code != "en" { return nil }
        return { MacEnglishWordChecker.shared.isWord($0) }
    }

    // MARK: - Lifecycle

    /// Called once from `AfterwordStore.startServices` (works with the library window closed).
    func start() {
        guard !isStarted else { return }
        isStarted = true
        wireCallbacks()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWake() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        })
        // A quit inside the clipboard-restore delay must still give the user's clipboard back.
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inserter.settlePendingRestore()
                self?.stopSharedSpeechIPC()
                #if AFTERWORD_OWNER_BUILD
                self?.handheldReceiver?.stop()
                #endif
            }
        })
        startSharedSpeechIPC()
        #if AFTERWORD_OWNER_BUILD
        MacClipboardContext.shared.start()
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastAppSwitch = ProcessInfo.processInfo.systemUptime }
        })
        #endif
        applyEnabledState()
        MacCleanupTaggerService.shared.sync(with: preferences)
        // Even when push-to-talk is disabled on this Mac (e.g. an always-on transcription hub),
        // scan pinned project folders on launch so synced multi-part symbols reach other Macs.
        if !preferences.isEnabled, !preferences.pinnedProjectPaths.isEmpty {
            rescanPinnedProjects()
        }
        #if DEBUG
        installDebugTriggerIfRequested()
        #endif
    }

    /// Starts the private shared-speech Unix-domain socket (`engine.sock`) unconditionally on launch
    /// (including silent `open -g -j` launches and Macs where global hotkey is off or Accessibility
    /// isn't granted), skipped only for headless CLI verifier/snapshot/nightly runs. Another copy of
    /// Afterword can hold it, so the poll tries again until it is ours.
    private func startSharedSpeechIPC() {
        #if AFTERWORD_OWNER_BUILD
        guard isStarted, sharedSpeechBridge?.isRunning != true || hubTranscribeServer == nil else { return }
        #else
        guard isStarted, sharedSpeechBridge?.isRunning != true else { return }
        #endif
        let args = ProcessInfo.processInfo.arguments
        let isHeadlessToolRun = args.contains { arg in
            if arg.hasPrefix("--verify-") || arg == "--snapshot-dir" || arg == "--seed-demo" {
                return true
            }
            #if AFTERWORD_OWNER_BUILD
            if arg == "--training-nightly" {
                return true
            }
            #endif
            return false
        }
        guard !isHeadlessToolRun else { return }
        if sharedSpeechBridge == nil {
            sharedSpeechBridge = MacSharedSpeechIPCBridge(
                controller: self,
                sessionLock: sharedSessionLock,
                transcriber: transcriber,
                socketURL: sharedSpeechSocketURL,
                log: log
            )
        }
        sharedSpeechBridge?.start()
        #if AFTERWORD_OWNER_BUILD
        if hubTranscribeServer == nil, sharedSpeechBridge?.isRunning == true {
            let hubSocketURL = sharedSpeechSocketURL
                .deletingLastPathComponent()
                .appendingPathComponent(HubTranscribeSocketServer.defaultSocketFileName)
            let transcriber = self.transcriber
            let log = self.log
            let cleanup = HubCleanupPipeline(
                projectSymbols: { [weak self] in await self?.projectSymbols ?? [] },
                recentDictations: recentDictations,
                failures: cloudCleanupFailures,
                // From memory, so a Keychain prompt can never hold up another device's dictation.
                apiKeys: { MacKeychainKeyCache.shared.keys(for: $0) },
                isCommonEnglishWord: { MacEnglishWordChecker.shared.isWord($0) },
                warn: { log.warning("Hub: \($0)") }
            )
            let server = HubTranscribeSocketServer(
                socketURL: hubSocketURL,
                onWarm: { [weak self] in
                    // Before each dictation, so a key just replaced on another device is the one this asks with.
                    MacKeychainKeyCache.shared.refreshSynced()
                    if let model = await self?.preferences.cloudCleanup.model { cleanup.prewarm(primary: model, isAutomatic: true) }
                    await transcriber.warmCohere2BForHub()
                },
                onBiasedTranscribe: { [weak self] samples, locale, terms, relayLearned in
                    // With `cleanup`, `terms` already combines the caller's dictionary and filtered hub terms.
                    // Without `cleanup`, combine this hub's synced dictionary with the relay's learned terms (or cached
                    // hub snapshot), still honoring the ignored-term blocklist.
                    let biasTerms: [String]
                    if let terms {
                        biasTerms = terms
                    } else {
                        let mine = await self?.preferences.vocabulary.recognitionHints ?? []
                        let ignored = Set(AutoDomainTermBlocklist.shared.terms.map { $0.lowercased() })
                        let learned = (relayLearned ?? HubContextClient.shared.snapshot()?.autoDomainTerms ?? [])
                            .filter { !ignored.contains($0.lowercased()) }
                        biasTerms = mine + learned
                    }
                    return await transcriber.transcribeForHub(samples: samples, locale: locale, biasTerms: biasTerms)
                },
                onCleanup: { text, request in await cleanup.run(text, for: request) },
                log: { message in log.info(message) }
            )
            do {
                try server.start()
                hubTranscribeServer = server
            } catch {
                if !didLogHubSocketFailure {
                    log.warning("Could not start hub transcribe socket: \(error.localizedDescription)")
                }
                didLogHubSocketFailure = true
            }
        }
        #endif
    }

    private func stopSharedSpeechIPC() {
        sharedSpeechBridge?.stop()
        sharedSpeechBridge = nil
        #if AFTERWORD_OWNER_BUILD
        hubTranscribeServer?.stop()
        hubTranscribeServer = nil
        #endif
    }

    private func wireCallbacks() {
        monitor.handler = { [weak self] event, time in
            guard let self else { return false }
            return self.handleKeyEvent(event, at: time)
        }
        monitor.onFailure = { [weak self] reason in
            guard let self else { return }
            self.log.warning("Dictation hotkey stopped: \(reason)")
            self.isHotkeyActive = false
            // The release may never arrive now: keep what was said rather than recording on.
            self.finishEarly("hotkey stopped")
            self.poll()
        }
        audio.onLevel = { [weak self] level in
            guard let self else { return }
            self.level = level
            if let began = self.coldStartBegan {
                self.coldStartBegan = nil
                self.recordColdStart(Int((ContinuousClock.now - began) / .milliseconds(1)))
            }
        }
        audio.onInterruption = { [weak self] reason in
            self?.finishEarly(reason)
        }
        audio.onLimitReached = { [weak self] in
            self?.finishEarly("maximum length")
        }
        audio.onDeviceChange = { [weak self] name, isBluetooth in
            guard let self else { return }
            let changed = self.activeMicrophoneName != name || self.activeMicrophoneIsBluetooth != isBluetooth
            self.activeMicrophoneName = name
            self.activeMicrophoneIsBluetooth = isBluetooth
            // Another microphone starts at its own speed: measure it afresh.
            if changed { self.recentColdStartsMs = [] }
            self.applyKeepWarm()
        }
    }

    /// Keeps the microphone running between dictations only when cold starts are slow and it isn't
    /// a Bluetooth headset (`MacDictationPreferences.automaticKeepWarm`). A standby copy never
    /// touches the microphone.
    private func applyKeepWarm() {
        let warm = preferences.keepMicrophoneWarm || MacDictationPreferences.automaticKeepWarm(
            coldStartsMs: recentColdStartsMs, inputIsBluetooth: activeMicrophoneIsBluetooth
        )
        guard warm != isMicrophoneKeptWarm else { return }
        isMicrophoneKeptWarm = warm
        guard lockDescriptor >= 0 else { return }
        audio.setKeepWarm(warm)
        log.info("Dictation microphone \(warm ? "kept warm" : "starts on press") (cold starts \(recentColdStartsMs) ms)")
    }

    private func recordColdStart(_ ms: Int) {
        recentColdStartsMs = Array((recentColdStartsMs + [max(0, ms)]).suffix(5))
        applyKeepWarm()
    }

    /// What Settings says about the automatic keep-warm.
    var coldStartSummary: String {
        let base = "Automatic: the microphone starts when you press the hotkey, and stays on between dictations only if it starts slowly (over \(MacDictationPreferences.slowColdStartMs) ms) and isn't a Bluetooth headset."
        guard !recentColdStartsMs.isEmpty else { return base }
        let sorted = recentColdStartsMs.sorted()
        return base + " Recently it started in about \(sorted[sorted.count / 2]) ms."
    }

    private func applyEnabledState() {
        if preferences.isEnabled {
            enable()
        } else {
            disable()
        }
    }

    private func enable() {
        if hud == nil {
            hud = MacDictationHUD(controller: self)
        }
        startPolling()
        guard acquireOwnership() else {
            stopHotkey()
            setPhase(.unavailable(ownershipProblem ?? "Dictation is owned by another Afterword"))
            return
        }
        reloadPersistedState()
        refreshPermissions()
        isMicrophoneKeptWarm = preferences.keepMicrophoneWarm || MacDictationPreferences.automaticKeepWarm(
            coldStartsMs: recentColdStartsMs, inputIsBluetooth: activeMicrophoneIsBluetooth
        )
        audio.setKeepWarm(isMicrophoneKeptWarm)
        audio.prepare()
        audio.refreshActiveDeviceInfo()
        updatePasteLastShortcut()
        startHotkeyIfPossible()
        warmEngine()
        rescanPinnedProjects()
        // What the first dictation would otherwise wait for: the spelling dictionary, and the
        // keyboard layout its paste needs (about 34 ms once).
        Task.detached(priority: .utility) { _ = MacEnglishWordChecker.shared.isWord("the") }
        Task { @MainActor in _ = MacTextInserter.keyCodeForV() }
    }

    private func disable() {
        cancelCapture(reason: "dictation turned off")
        // Dictations still finishing may no longer insert or save.
        ownershipEpoch &+= 1
        stopHotkey()
        pasteLastShortcut?.unregister()
        pasteLastShortcut = nil
        isPasteLastShortcutRegistered = false
        startPolling()
        warmTask?.cancel()
        warmTask = nil
        audio.shutdown()
        if case .ipc = sharedSessionLock.currentOwner {
            // Leave the warm engine loaded while an external IPC client is mid-utterance.
        } else {
            let transcriber = transcriber
            Task { await transcriber.unload() }
        }
        engineStatus = "Not loaded"
        releaseOwnership()
        hud?.invalidate()
        hud = nil
        setPhase(.off)
    }

    private func handleWake() {
        guard preferences.isEnabled else { return }
        log.info("Dictation: Mac woke; re-arming the hotkey and microphone")
        refreshPermissions()
        // Not while the key is held: a new tap would never see its release.
        if capturing == nil {
            if isHotkeyActive {
                monitor.stop()
                isHotkeyActive = false
            }
            startHotkeyIfPossible()
            audio.prepare()
        }
        warmEngine()
    }

    // MARK: - Ownership (one hotkey owner per Mac)

    private func acquireOwnership() -> Bool {
        if lockDescriptor >= 0 { return true }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let problem = "Couldn't open the dictation lock (\(String(cString: strerror(errno))))"
            if ownershipProblem != problem {
                log.warning("Dictation: \(problem)")
            }
            ownershipProblem = problem
            return false
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            if ownershipProblem == nil {
                log.info("Dictation hotkey is owned by another Afterword; waiting")
            }
            ownershipProblem = "Dictation is owned by another running Afterword"
            return false
        }
        lockDescriptor = descriptor
        if ownershipProblem != nil {
            ownershipProblem = nil
        }
        return true
    }

    /// Hands the hotkey (and the history file) to another copy only after this copy's pending
    /// history and latency writes have landed, so it never reads a stale file.
    private func releaseOwnership() {
        guard lockDescriptor >= 0 else { return }
        let descriptor = lockDescriptor
        lockDescriptor = -1
        ownershipEpoch &+= 1
        let pendingWrites = [historySaveTask, latencySaveTask]
        Task.detached(priority: .utility) {
            for task in pendingWrites { _ = await task?.value }
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    /// Re-reads history and latency from disk (another copy may have owned them meanwhile) and
    /// persists any pruning.
    private func reloadPersistedState() {
        var loaded = DictationHistory.load(from: historyURL)
        let before = loaded.entries.count
        loaded.prune(now: Date(), retention: preferences.historyRetention)
        history = loaded
        lastDictation = loaded.last
        latency = Self.loadLatency(from: latencyURL)
        lastHistoryPrune = Date()
        if loaded.entries.count != before {
            saveHistory()
        }
    }

    // MARK: - Permissions and the hotkey

    /// Everything Settings shows about permissions, the microphone, API keys and on-device models.
    /// Too slow for the poll: the microphone's status alone asks another process (about 4 ms), and
    /// each Keychain read could bring back a prompt the user just denied.
    func refreshPermissions() {
        let microphone = MacDictationAudioCapture.authorizationStatus
        if microphone != permissions.microphone { permissions.microphone = microphone }
        audio.refreshActiveDeviceInfo()
        MacKeychainKeyCache.shared.refresh()
        let models = FoundationModelsCleanupStage.availabilityDescription().label
        if models != foundationModelsStatus { foundationModelsStatus = models }
        poll()
    }

    /// What macOS has no notification for, every 2 s (under 0.1 ms, and nothing is published when
    /// nothing changed): Accessibility and Secure Event Input, and whether another copy that held
    /// the hotkey or the shared-speech socket has quit.
    private func poll() {
        startSharedSpeechIPC()
        #if AFTERWORD_OWNER_BUILD
        handheldReceiver?.refresh(mayListen: preferences.isEnabled && lockDescriptor >= 0)
        #endif
        monitor.checkHealth()
        var state = permissions
        state.accessibility = MacDictationPermissions.isAccessibilityTrusted
        state.secureInputActive = MacDictationPermissions.isSecureInputActive
        state.needsInputMonitoring = isHotkeyActive && !monitor.receivesKeyEvents
            && !MacDictationPermissions.isInputMonitoringGranted
        if state != permissions {
            if state.secureInputActive != permissions.secureInputActive {
                log.info("Dictation: Secure Event Input \(state.secureInputActive ? "on (hotkey can't receive keys)" : "off")")
            }
            if state.accessibility != permissions.accessibility {
                log.info("Dictation: Accessibility \(state.accessibility ? "granted" : "not granted")")
            }
            permissions = state
        }
        guard preferences.isEnabled else { return }
        guard lockDescriptor >= 0 else {
            if acquireOwnership() {
                log.info("Dictation hotkey ownership acquired")
                enable()
            }
            return
        }
        if state.accessibility {
            startHotkeyIfPossible()
        } else if isHotkeyActive {
            // Permission revoked while running: the release can't arrive any more.
            finishEarly("Accessibility revoked")
            stopHotkey()
        }
        updateIdlePhase()
        pruneHistoryIfDue()
    }

    // MARK: - Phase 4 Cleanup, Keychain, & Custom Modes

    /// Keychain writes run on the Keychain's own queue (CBT-92); Settings updates when they finish.
    func editCloudAPIKeys(_ edit: ProviderKeyEdit, for provider: DictationCloudProvider) async -> Bool {
        guard await MacKeychainKeyCache.shared.edit(
            edit, for: provider, synchronizable: preferences.cloudCleanup.syncKeyInICloudKeychain
        ) else { return false }
        retryCloudAPIKeys(edit.touched(for: provider))
        return true
    }

    func updateCloudKeychainSync(_ synchronizable: Bool) {
        preferences.cloudCleanup.syncKeyInICloudKeychain = synchronizable
        MacKeychainKeyCache.shared.updateSynchronizable(synchronizable)
    }

    func addStarterCustomModes() {
        var existingIDs = Set(preferences.customModes.map(\.id))
        var updated = preferences.customModes
        for starter in DictationCustomMode.starterModes where existingIDs.insert(starter.id).inserted {
            updated.append(starter)
        }
        preferences.customModes = updated
    }

    func addCustomMode(name: String, prompt: String, baseStyle: DictationStyle = .clean, cleanupTier: DictationCleanupTier? = nil) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { return }
        let mode = DictationCustomMode(
            name: trimmedName,
            systemPrompt: trimmedPrompt,
            cleanupTier: cleanupTier,
            baseStyle: baseStyle
        )
        preferences.customModes.append(mode)
        preferences.activeCustomModeID = mode.id
    }

    func removeCustomMode(id: UUID) {
        preferences.customModes.removeAll { $0.id == id }
        if preferences.activeCustomModeID == id {
            preferences.activeCustomModeID = nil
        }
    }

    /// Settings' "Grant…": the deep link to the Accessibility list (the system prompt was already
    /// shown once at launch).
    func requestAccessibility() {
        MacDictationPermissions.openAccessibilitySettings()
        refreshPermissions()
    }

    /// Settings' Input Monitoring row (only shown when macOS withholds key presses from the tap).
    func requestInputMonitoring() {
        MacDictationPermissions.requestInputMonitoring()
        MacDictationPermissions.openInputMonitoringSettings()
        refreshPermissions()
    }

    func requestMicrophone() async {
        refreshPermissions()
        switch permissions.microphone {
        case .notDetermined:
            _ = await MacDictationAudioCapture.requestAccess()
        case .denied, .restricted:
            MacDictationPermissions.openMicrophoneSettings()
        default:
            break
        }
        refreshPermissions()
    }

    private func startHotkeyIfPossible() {
        guard preferences.isEnabled, lockDescriptor >= 0, !isHotkeyActive else { return }
        guard MacDictationPermissions.isAccessibilityTrusted else {
            if !didPromptForAccessibility {
                didPromptForAccessibility = true
                MacDictationPermissions.promptForAccessibility()
            }
            updateIdlePhase()
            return
        }
        monitor.hotkey = preferences.hotkey
        if monitor.start() {
            isHotkeyActive = true
            #if AFTERWORD_OWNER_BUILD
            if djiButton == nil {
                djiButton = MacDJIMicButton(log: log) { [weak self] in
                    self?.beginDJIGesture() ?? { _ in }
                }
            }
            #endif
            // A new tap knows nothing of a key already down.
            if capturing == nil { machine = PushToTalkMachine(configuration: preferences.machineConfiguration) }
            log.info("Dictation hotkey active (\(preferences.hotkey.rawValue), \(preferences.activation.rawValue))")
            if !monitor.receivesKeyEvents, !MacDictationPermissions.isInputMonitoringGranted {
                // Only modifier changes arrive: the hotkey works; Space/Escape/chords need this too.
                MacDictationPermissions.requestInputMonitoring()
                permissions.needsInputMonitoring = true
            }
        } else {
            log.warning("Dictation hotkey could not start (event tap unavailable)")
        }
        updateIdlePhase()
    }

    private func stopHotkey() {
        monitor.stop()
        #if AFTERWORD_OWNER_BUILD
        djiButton = nil
        #endif
        isHotkeyActive = false
        machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
        tickTask?.cancel()
        tickTask = nil
    }

    private func updatePasteLastShortcut() {
        if preferences.isEnabled, preferences.pasteLastShortcutEnabled, lockDescriptor >= 0 {
            if pasteLastShortcut == nil {
                let shortcut = MacGlobalShortcut(shortcut: .pasteLastDictation) { [weak self] in
                    self?.pasteLastDictation()
                }
                pasteLastShortcut = shortcut
                isPasteLastShortcutRegistered = shortcut.register()
                if !isPasteLastShortcutRegistered {
                    log.warning("Paste Last shortcut \(shortcut.shortcut.displayString) is taken by another app")
                }
            }
        } else {
            pasteLastShortcut?.unregister()
            pasteLastShortcut = nil
            isPasteLastShortcutRegistered = false
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        // With push-to-talk off, only the shared-speech socket is left to look after.
        let interval: Duration = preferences.isEnabled ? .seconds(2) : .seconds(30)
        pollTask = Task { @MainActor [weak self] in
            while (try? await Task.sleep(for: interval)) != nil {
                self?.poll()
            }
        }
    }

    /// Expired history leaves memory and disk even on a Mac that stays up for weeks.
    private func pruneHistoryIfDue() {
        guard Date().timeIntervalSince(lastHistoryPrune) > 600 else { return }
        lastHistoryPrune = Date()
        let before = history.entries.count
        history.prune(now: Date(), retention: preferences.historyRetention)
        if history.entries.count != before {
            if let last = lastDictation, !history.entries.contains(where: { $0.id == last.id }),
               last.createdAt < Date().addingTimeInterval(-preferences.historyRetention) {
                lastDictation = history.last
            }
            saveHistory()
        }
    }

    /// The resting phase for the current state (never interrupts a dictation's own phases).
    private func updateIdlePhase() {
        switch phase {
        case .listening, .transcribing:
            return
        case .inserted, .edited, .notInserted, .failed:
            // A result is on screen; `scheduleIdle` brings it back to rest.
            if phaseResetTask != nil { return }
        case .off, .unavailable, .idle:
            break
        }
        setPhase(restingPhase())
    }

    private func restingPhase() -> Phase {
        guard preferences.isEnabled else { return .off }
        if lockDescriptor < 0 {
            return .unavailable(ownershipProblem ?? "Dictation is owned by another running Afterword")
        }
        if !permissions.accessibility {
            return .unavailable("Allow Afterword in System Settings → Privacy & Security → Accessibility")
        }
        if !isHotkeyActive {
            return .unavailable("The dictation hotkey couldn't start")
        }
        return .idle
    }

    private func setPhase(_ newPhase: Phase) {
        if phase != newPhase {
            phase = newPhase
        }
    }

    // MARK: - Engine

    func reloadEngine() {
        let transcriber = transcriber
        warmTask?.cancel()
        warmTask = Task { @MainActor [weak self] in
            await transcriber.unload()
            self?.warmEngine(force: true)
        }
    }

    /// Loads the dictation engine, unless a load is already running (`force` starts over). A
    /// shared-speech client needs it even when push-to-talk is off on this Mac.
    func warmEngine(force: Bool = false, forIPC: Bool = false) {
        guard preferences.isEnabled || forIPC, force || warmTask == nil else { return }
        let (transcriber, preferences) = (transcriber, preferences)
        if !forIPC { engineStatus = "Loading…" }
        warmTask = Task { @MainActor [weak self] in
            var problem: Error?
            do {
                try await transcriber.warmUp(
                    engine: preferences.engine, parakeetVariant: preferences.parakeetVariant, locale: preferences.locale
                )
            } catch {
                problem = error
            }
            let status = await transcriber.status()
            await self?.readInstalledModels()
            guard let self, !Task.isCancelled else { return }
            if problem == nil {
                engineStatus = status
            } else if let problem, !forIPC {
                engineStatus = problem.localizedDescription
                log.warning("Dictation engine warm-up failed: \(problem.localizedDescription)")
            }
            warmTask = nil
        }
    }

    private func readInstalledModels() async {
        let parakeet = await transcriber.installedParakeetVariants()
        let cohere = await transcriber.installedCohereVariants()
        guard !Task.isCancelled else { return }
        installedParakeetVariants = parakeet
        installedCohereVariants = cohere
    }

    /// The library's model list changed (download or removal): refresh, and load the engine again
    /// if the model it should use changed or just arrived.
    func refreshInstalledModels() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func chosen() -> (model: MacDictationModel, isInstalled: Bool) {
                let model = dictationModel
                return (model, installedCohereVariants.union(installedParakeetVariants).contains(model.variant ?? ""))
            }
            let before = chosen()
            await readInstalledModels()
            let now = chosen()
            if now.model != before.model || (now.isInstalled && !before.isInstalled) { warmEngine(force: true) }
        }
    }

    /// Settings wants to delete a model: release it from dictation first. False (removal refused)
    /// while a dictation session is using it.
    func modelWillBeRemoved(_ ref: ASRModelRef) async -> Bool {
        guard let model = MacDictationModel(ref) else { return true }
        let affected = dictationModel == model
        if affected {
            warmTask?.cancel()
            warmTask = nil
        }
        let released = await transcriber.releaseForRemoval(model)
        if released, affected { engineStatus = "Not loaded" }
        return released
    }

    func ipcSessionSnapshot() -> MacSharedSpeechIPCBridge.SessionSnapshot {
        #if AFTERWORD_OWNER_BUILD
        let trainingCapturing = MacTrainingCapture.shared.isCapturing
        #else
        let trainingCapturing = false
        #endif
        MacKeychainKeyCache.shared.refreshSynced()
        return MacSharedSpeechIPCBridge.SessionSnapshot(
            preferences: preferences,
            projectSymbols: projectSymbols,
            configuredCloudProviders: configuredCloudProviders,
            cloudFailures: cloudCleanupFailures,
            recentDictations: recentDictations,
            isTrainingCapturing: trainingCapturing
        )
    }

    // MARK: - Key events (called synchronously inside the event tap; keep it quick)

    private func handleKeyEvent(_ event: MacHotkeyMonitor.Event, at time: TimeInterval) -> Bool {
        if machine.phase == .idle, machine.configuration != preferences.machineConfiguration {
            machine.configuration = preferences.machineConfiguration
        }
        let consumedSpaceBefore = machine.consumesSpace
        let consumedEscapeBefore = machine.consumesEscape
        let input: PushToTalkMachine.Input
        switch event {
        case .hotkeyDown: input = .hotkeyDown(at: time)
        case .hotkeyUp: input = .hotkeyUp(at: time)
        case .otherKeyDown: input = .otherKeyDown(at: time)
        case .spaceDown(let isRepeat): input = .spaceDown(at: time, isRepeat: isRepeat)
        case .spaceUp: input = .spaceUp(at: time)
        case .escapeDown: input = .escapeDown(at: time)
        }
        #if AFTERWORD_OWNER_BUILD
        let prior = capturing
        #endif
        let effects = machine.handle(input)
        for effect in effects {
            perform(effect, at: time)
        }
        #if AFTERWORD_OWNER_BUILD
        if event == .hotkeyDown, effects.contains(.startCapture), case .holding = machine.phase,
           t3HoldToSendEnabled,
           let live = capturing, !live.isPrivate, !live.isHandheld, live.dji != .clip,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "local.t3tabs.desktop" {
            let delay = machine.configuration.activation == .holdOnly ? 0 : machine.configuration.tapThreshold
            armT3HotkeyHold(for: live, delay: delay)
        } else if event == .hotkeyUp(physical: true) {
            if machine.phase == .latched, let live = capturing {
                // Quick tap became latched (draft-only): cancel any pending hold timer before talking to T3.
                live.t3HoldTask?.cancel()
                live.t3HoldTask = nil
                live.t3HoldArmed = false
                isT3HoldArmed = false
            } else if effects.contains(.finishCapture), let prior, !prior.isHandheld, prior.dji != .clip,
                      let press = prior.timings.keyDown,
                      machine.configuration.activation == .holdOnly || time >= press + machine.configuration.tapThreshold {
                prior.t3HoldReleased = true
            }
        }
        #endif
        if isLatched != (machine.phase == .latched) {
            isLatched = machine.phase == .latched
        }
        scheduleTickIfNeeded()
        switch event {
        case .spaceDown(let isRepeat):
            // A physical press goes one way from its first key-down to its release: an app that
            // saw the down always sees the up, and a swallowed press stays swallowed.
            if !isRepeat || spacePressSwallowed == nil {
                spacePressSwallowed = consumedSpaceBefore || machine.consumesSpace
            }
            return spacePressSwallowed ?? false
        case .spaceUp:
            let swallowed = spacePressSwallowed ?? false
            spacePressSwallowed = nil
            return swallowed
        case .escapeDown:
            return consumedEscapeBefore
        case .hotkeyDown, .hotkeyUp, .otherKeyDown:
            return false
        }
    }

    private func perform(_ effect: PushToTalkMachine.Effect, at time: TimeInterval) {
        switch effect {
        case .startCapture:
            startCapture(keyDownAt: time)
        case .finishCapture:
            finishCapture(keyUpAt: time)
        case .cancelCapture:
            cancelCapture(reason: "cancelled")
        case .mute:
            setMuted(true)
        case .unmute:
            setMuted(false)
        case .typeSpace:
            // Posted after the tap callback returns.
            Task { @MainActor [weak self] in self?.inserter.typeSpace() }
        }
    }

    private func scheduleTickIfNeeded() {
        tickTask?.cancel()
        tickTask = nil
        guard let deadline = machine.nextTickDeadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int((delay * 1_000).rounded(.up)) + 1))
            guard let self, !Task.isCancelled else { return }
            let now = ProcessInfo.processInfo.systemUptime
            for effect in self.machine.handle(.tick(at: now)) {
                self.perform(effect, at: now)
            }
            self.scheduleTickIfNeeded()
        }
    }

    private func setMuted(_ muted: Bool) {
        guard let dictation = capturing else { return }
        dictation.isMuted = muted
        audio.setMuted(muted)
        isMuted = muted
        log.info("Dictation \(muted ? "muted" : "unmuted")")
    }

    // MARK: - Capture

    /// From the last look at the permission (launch, wake, Settings); asked again only when that
    /// said no. Says why in the HUD, and prompts the first time.
    private func mayUseMicrophone() -> Bool {
        if permissions.microphone != .authorized {
            permissions.microphone = MacDictationAudioCapture.authorizationStatus
        }
        switch permissions.microphone {
        case .authorized:
            return true
        case .notDetermined:
            fail("Allow microphone access, then try again")
            Task { @MainActor [weak self] in await self?.requestMicrophone() }
        default:
            fail("Allow Afterword to use the microphone in System Settings → Privacy & Security")
        }
        return false
    }

    /// `handheld`: the audio comes from that device instead of this Mac's microphone.
    private func startCapture(keyDownAt: TimeInterval, handheld: MacHandheldDictation? = nil) {
        guard preferences.isEnabled, lockDescriptor >= 0 else { return }
        let sessionToken = sharedSessionLock.acquireOrReplaceHotkey()
        if sessionToken == nil {
            guard let handheld else {
                _ = machine.handle(.reset)
                log.info("Dictation hotkey skipped: shared-speech IPC session is active")
                fail("Dictation busy in another app")
                return
            }
            #if AFTERWORD_OWNER_BUILD
            // Only a reserved T3 editor that keeps the two recordings separate
            // can overlap the Mac mic. Each gets its own sink and recognition
            // session. MacDictationDecodeGate serializes access to the model.
            guard handheld.chat?.separateSpeech == true else { return }
            log.info("R1 send: independent capture during T3 voice input")
            #else
            return
            #endif
        }
        if let previous = capturing {
            // Shouldn't happen (the machine starts one capture at a time); never leak a microphone. Except a handheld's:
            // the key here goes first, and the handheld still has the whole recording and sends it again.
            discard(previous)
        }
        guard handheld != nil || mayUseMicrophone() else {
            if let sessionToken { sharedSessionLock.release(sessionToken) }
            _ = machine.handle(.reset)
            return
        }
        var privateNote = MacNoteTextView.focusedPrivate
        #if AFTERWORD_OWNER_BUILD
        // Its text is for another device, whatever has the cursor here.
        let usesCursor = handheld?.usesCursor != false
        if !usesCursor { privateNote = nil }
        #else
        let usesCursor = true
        #endif
        // Not on a page, it isn't typed anywhere, but what is said over the section is as private.
        let isPrivate = privateNote != nil || usesCursor && NSApp.isActive && showsPrivateSection()
        if let privateNote, isRefused(in: privateNote) {
            if let sessionToken { sharedSessionLock.release(sessionToken) }
            _ = machine.handle(.reset)
            fail("Not available in Private")
            return
        }

        // 1. The microphone, before anything that takes time (this runs inside the key event): every
        //    sample from now on is kept, buffered until the session attaches.
        generation &+= 1
        var keepsSamples = diagnostics.isActive && !isPrivate
        #if AFTERWORD_OWNER_BUILD
        // Training Capture keeps the samples too (its privacy checks run at the end), and the hub
        // race sends them.
        let mayRaceHub = !isPrivate && preferences.engine == .automatic
            && dictationModel != .cohere(CohereModelCatalog.cohere2BID)
        keepsSamples = keepsSamples || mayRaceHub || (!isPrivate && MacTrainingCapture.shared.isCapturing)
        #endif
        let sink = DictationForwardingSink(keepsSamples: keepsSamples)
        let dictation = Dictation(
            generation: generation,
            epoch: ownershipEpoch,
            preferences: preferences,
            isPrivate: isPrivate,
            sessionLockToken: sessionToken,
            sink: sink,
            // Also ends the previous dictation's tail, so these first words never go to it.
            microphone: handheld == nil ? audio.start(sink: sink) : nil
        )
        #if AFTERWORD_OWNER_BUILD
        dictation.handheld = handheld
        handheld?.sink = sink
        #endif
        dictation.timings.keyDown = keyDownAt
        // A cold start is timed from here to its first audio (automatic keep-warm, CBT-86).
        coldStartBegan = isMicrophoneKeptWarm || handheld != nil ? nil : .now
        capturing = dictation
        dictation.pressedNote = MacNoteSelection.focused
        phaseResetTask?.cancel()
        phaseResetTask = nil
        level = 0
        isMuted = false
        partialText = nil
        dictation.startedAt = Date(timeIntervalSinceNow: keyDownAt - ProcessInfo.processInfo.systemUptime)
        listeningSince = dictation.startedAt
        setPhase(.listening)
        signposter.emitEvent("Dictation start")
        #if AFTERWORD_OWNER_BUILD
        dictation.mayRaceHub = mayRaceHub
        let vault = MacTrainingCapture.shared.vault
        // Reads files other work can hold locked, so not on the main thread.
        dictation.hubEndpoint = isPrivate ? nil : Task.detached(priority: .userInitiated) {
            let endpoint = vault.localStore().hubEndpoint()
            if mayRaceHub { HubTranscriptionClient.shared.warmUp(endpoint: endpoint) }
            HubContextClient.shared.refresh(endpoint: endpoint)
            return endpoint
        }
        #endif

        // 2. The recognition session and the key-down target, concurrently.
        let transcriber = transcriber
        let engine = dictation.preferences.engine
        let variant = dictation.preferences.parakeetVariant
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        var context = MacDictationRecognitionContext(
            locale: dictation.preferences.locale,
            contextualStrings: dictation.preferences.vocabulary.recognitionHints,
            boostingTerms: dictation.preferences.vocabulary.boostingTerms(projectSymbols: projectSymbols),
            vocabularyBoostingEnabled: dictation.preferences.vocabularyBoostingEnabled,
            verbatim: dictation.preferences.resolvedProfile(forBundleID: frontBundle).style == .verbatim
        )
        #if AFTERWORD_OWNER_BUILD
        if !isPrivate {
            dictation.learnedTerms = MacLearnedTerms()
            context.learnedTerms = dictation.learnedTerms
        }
        #endif
        dictation.session = Task { @MainActor [weak self, context] in
            do {
                let session = try await transcriber.beginSession(engine: engine, parakeetVariant: variant, context: context)
                if dictation.isDiscarded {
                    session.cancel()
                    return .failure(.cancelled)
                }
                sink.attach(session)
                self?.observePartials(of: session, for: dictation)
                return .success(session)
            } catch {
                return .failure(.engine(error.localizedDescription))
            }
        }
        // A key added or replaced on another device since the last dictation is the one this asks with.
        MacKeychainKeyCache.shared.refreshSynced()
        let selectionPolicy = Self.selectionReadPolicy(for: dictation.preferences)
        let readsSurroundings = dictation.preferences.cloudCleanup.sendSurroundingContext
            && !DictationPrivacyDenyList.isDenied(bundleID: frontBundle)
        dictation.keyDownTarget = Task { @MainActor [weak self] in
            guard let self else { return .unknown }
            let target: MacDictationTarget
            #if AFTERWORD_OWNER_BUILD
            if dictation.handheld?.usesCursor == false {
                // The text is for another Apple device or a PM/Grok review. The Mac's selection and surrounding app are unrelated.
                target = .nowhere
            } else if let chat = dictation.handheld?.chat {
                target = chat.target
            } else {
                var cursorTarget = await self.inserter.currentTarget(
                    contextLength: isPrivate ? 0 : DictationCleanupPromptBuilder.surroundingCharacters,
                    readsSelection: selectionPolicy, readsSurroundings: readsSurroundings
                )
                if let composer = dictation.djiComposer, !cursorTarget.isSecure,
                   cursorTarget.appBundleID == "local.t3tabs.desktop", await composer.stillUnchanged() {
                    let context = composer.draft.context
                    cursorTarget.textBefore = context.before
                    cursorTarget.textAfter = context.after
                }
                target = cursorTarget
            }
            #else
            target = await self.inserter.currentTarget(
                contextLength: isPrivate ? 0 : DictationCleanupPromptBuilder.surroundingCharacters,
                readsSelection: selectionPolicy, readsSurroundings: readsSurroundings
            )
            #endif
            if self.capturing === dictation {
                self.targetAppName = target.appName
                let resolvedProfile = dictation.preferences.resolvedProfile(forBundleID: target.appBundleID)
                self.activeStyle = resolvedProfile.style
                let blocksSelectionEdit = target.isSecure || target.isSearchOrURLField
                self.isEditModeActive = dictation.usesCursor && Self.allowsEditMode(
                    dictation.preferences,
                    bundleID: target.appBundleID,
                    isSecure: blocksSelectionEdit
                ) && DictationPipeline.isSelectionToRewrite(target.selectedText, length: target.selectionLength)
                // Prewarm cleanup models and TLS connections while the user is still speaking so cold loads
                // hide behind capture time.
                let requestedTier = dictation.preferences.requestedCleanupTier(forBundleID: target.appBundleID)
                let keyDownTier = dictation.preferences.resolvedCleanupTier(
                    forBundleID: target.appBundleID,
                    windowTitle: target.windowTitle,
                    hasConfiguredCloudKey: self.hasCloudKey(for: requestedTier)
                )
                if keyDownTier == .localTagger {
                    // A no-op once loaded; otherwise it loads while the user speaks.
                    MacCleanupTaggerService.sharedTagger.prepare()
                }
                guard !target.isSecure, resolvedProfile.style != .verbatim else { return target }
                if keyDownTier == .foundationModels {
                    FoundationModelsCleanupStage.prewarm(
                        style: resolvedProfile.style,
                        vocabulary: dictation.preferences.vocabulary,
                        customMode: dictation.preferences.activeCustomMode,
                        includeSurroundingContext: dictation.preferences.cloudCleanup.sendSurroundingContext,
                        locale: dictation.preferences.locale
                    )
                } else if keyDownTier.usesCloud, !DictationPrivacyDenyList.isDenied(bundleID: target.appBundleID) {
                    if let targetModel = CloudCleanupFailover.prewarmModel(
                        primary: dictation.preferences.cloudCleanup.model,
                        isAutomatic: requestedTier == .automatic,
                        failures: self.cloudCleanupFailures,
                        apiKeys: { self.cloudKeys[$0] ?? [] }
                    ) {
                        CloudTextClient.openConnection(for: targetModel)
                    }
                }
            }
            return target
        }
        #if AFTERWORD_OWNER_BUILD
        if mayRaceHub { dictation.hubStream = Task { @MainActor [weak self] in await self?.streamToHub(dictation) } }
        #endif

        // 3. The maximum length counts wall time (muted time included), so a lost release or a
        //    long mute can never keep the microphone open indefinitely.
        dictation.lengthLimit = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: .seconds(MacDictationPreferences.maxUtteranceSeconds))) != nil else { return }
            #if AFTERWORD_OWNER_BUILD
            // A handheld stops itself before this. Here only part of its audio can have arrived: it sends all of it again.
            if let handheld = dictation.handheld { return self?.cancelHandheld(handheld) ?? () }
            #endif
            self?.finishEarly("maximum length")
        }

        // 4. Fail fast (in the HUD) when the microphone or the engine can't start.
        Task { @MainActor [weak self] in
            if let problem = await dictation.microphone?.problem.value {
                self?.abort(dictation, message: problem)
                return
            }
            if case .failure(.engine(let message)) = await dictation.session?.value {
                self?.abort(dictation, message: message)
            }
        }
    }

    private func observePartials(of session: any MacDictationRecognitionSession, for dictation: Dictation) {
        guard let partials = session.partials else { return }
        Task { @MainActor [weak self] in
            for await text in partials {
                guard let self, !dictation.isDiscarded else { return }
                // Only the dictation on screen updates the HUD.
                let isDisplayed = self.capturing === dictation
                    || (self.capturing == nil && dictation.generation == self.generation)
                guard isDisplayed else { continue }
                self.partialText = text.isEmpty ? nil : text
            }
        }
    }

    /// The microphone or engine couldn't start: stop and say why. No engine fallback.
    private func abort(_ dictation: Dictation, message: String) {
        guard !dictation.isDiscarded else { return }
        log.warning("Dictation could not start: \(message)")
        #if AFTERWORD_OWNER_BUILD
        dictation.handheld?.settle(.failed(why: message))
        #endif
        let wasCapturing = capturing === dictation
        discard(dictation)
        if wasCapturing {
            _ = machine.handle(.reset)
            isLatched = false
            scheduleTickIfNeeded()
        }
        // An older dictation's late failure never replaces a newer one's status.
        if wasCapturing || capturing == nil {
            fail(message)
        }
    }

    private func cancelCapture(reason: String) {
        guard let dictation = capturing else { return }
        log.info("Dictation cancelled (\(reason))")
        discard(dictation)
        _ = machine.handle(.reset)
        isLatched = false
        setPhase(restingPhase())
    }

    /// Stops the microphone and session for `dictation` and forgets it.
    private func discard(_ dictation: Dictation) {
        dictation.isDiscarded = true
        #if AFTERWORD_OWNER_BUILD
        dictation.t3HoldTask?.cancel()
        dictation.t3HoldTask = nil
        dictation.t3HoldArmed = false
        dictation.handheld?.interrupt()
        #endif
        dictation.lengthLimit?.cancel()
        dictation.sink.close()
        #if AFTERWORD_OWNER_BUILD
        Task { await dictation.hubStream?.value?.abort() }
        #endif
        if let token = dictation.sessionLockToken {
            dictation.sessionLockToken = nil
            sharedSessionLock.release(token)
        }
        if capturing === dictation {
            capturing = nil
            isMuted = false
            isEditModeActive = false
            #if AFTERWORD_OWNER_BUILD
            isT3HoldArmed = false
            #endif
            level = 0
            listeningSince = nil
            partialText = nil
        }
        // Only this dictation's stream: a newer dictation's recording is never touched.
        audio.cancel(ifSink: dictation.sink)
        Task { @MainActor in
            if case .success(let session) = await dictation.session?.value {
                session.cancel()
            }
        }
    }

    /// Something other than the key ends the dictation (the microphone went away, the release can't
    /// arrive any more, the maximum length): keep what was said.
    /// The key and this Mac's microphone have no part in a handheld's dictation.
    private func finishEarly(_ reason: String) {
        guard let capturing, !capturing.isHandheld else { return }
        log.warning("Dictation ended early: \(reason)")
        _ = machine.handle(.reset)
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Handheld microphones

    #if AFTERWORD_OWNER_BUILD
    /// Notes go to the library, which the controller has no part in; dictations come back here.
    func receiveHandhelds(saveNote: @escaping MacHandheldReceiver.SaveNote) {
        handheldReceiver = MacHandheldReceiver(
            controller: self, dictationDirectory: directoryURL, log: log, saveNote: saveNote
        )
    }

    /// Like the R1, the first stop click finishes immediately. The second confirms
    /// only this recording's verified insertion, even if transcription took longer.
    private func beginDJIGesture() -> MacDJIMicButton.Action {
        if let live = capturing, live.dji == .clip {
            toggleDictationFromMenu()
            let commit = commitChain
            return { [weak self] taps in
                guard taps == 2 else { return }
                await self?.confirmDJIDraft(live, after: commit)
            }
        }
        let start = ProcessInfo.processInfo.systemUptime
        let epoch = ownershipEpoch
        let recording = generation
        let idle = capturing == nil && finishingCount == 0
        let canSend = sharedSessionLock.currentOwner == nil
        let snapshot = Task { [inserter, log] () -> (MacDictationTarget, T3HandheldComposer?)? in
            guard idle else { return nil }
            let target = await inserter.currentTarget(contextLength: 0)
            guard !target.isSecure, target.element != nil else { return nil }
            return (target, await T3HandheldComposer.capture(target, log: log))
        }
        return { [weak self] taps in
            guard let self, self.isHotkeyActive, self.ownershipEpoch == epoch, self.generation == recording,
                  self.capturing?.isHandheld != true, !MacDictationPermissions.isSecureInputActive else { return }
            if taps == 1 {
                self.toggleDictationFromMenu()
                if let live = self.capturing {
                    live.dji = .clip
                    if let (_, composer) = await snapshot.value, self.lastAppSwitch <= start {
                        live.djiComposer = composer
                    }
                }
                return
            }
            guard let (target, composer) = await snapshot.value, !Task.isCancelled,
                  self.capturing == nil, self.finishingCount == 0, self.lastAppSwitch <= start else { return }
            let age = ProcessInfo.processInfo.systemUptime - start
            guard ![CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(where: {
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < age
            }) else { return }
            if taps == 2 {
                guard canSend, self.sharedSessionLock.currentOwner == nil else {
                    self.log.info("DJI double tap: another app is dictating")
                    return
                }
                let sent = await composer?.submitCurrentDraft() == true
                self.log.info("DJI double tap: \(sent ? "pressed T3 send" : "no matching T3 draft")")
            } else if taps == 3 {
                if let composer, !(await composer.stillUnchanged()) { return }
                await self.inserter.undo(in: target)
            }
        }
    }

    /// Arms T3 Tabs desktop release-to-send (`composer` `key: "dictate"`) once Afterword's hold
    /// threshold elapses while a genuine hotkey hold is still active in T3 Tabs. Quick taps that
    /// latch before `delay` cancel this task and never talk to T3.
    private func armT3HotkeyHold(for dictation: Dictation, delay: TimeInterval) {
        let opID = UUID()
        dictation.t3HoldTask = Task { @MainActor [weak self, weak dictation] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, let self, let dictation, self.t3HoldToSendEnabled,
                  self.capturing === dictation, case .holding = self.machine.phase,
                  !dictation.isDiscarded, !dictation.isPrivate, !self.isLatched,
                  dictation.dji != .clip, !self.isEditModeActive,
                  !MacDictationPermissions.isSecureInputActive,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "local.t3tabs.desktop" else {
                return .refused
            }
            if let keyTarget = await dictation.keyDownTarget?.value {
                guard !keyTarget.isSecure, !keyTarget.isSearchOrURLField,
                      keyTarget.selectedText?.isEmpty != false else { return .refused }
            }
            // Never start a new T3 reservation after physical release or focus departure.
            guard !Task.isCancelled, !dictation.isDiscarded, !dictation.isPrivate, dictation.dji != .clip,
                  self.capturing === dictation, case .holding = self.machine.phase,
                  !self.isLatched, !self.isEditModeActive else {
                return .refused
            }
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "local.t3tabs.desktop" else {
                return .targetLost
            }
            dictation.t3HoldAttempted = true
            guard let reservation = await self.handheldReceiver?.reserveHotkeyChat(opID) else {
                return .refused
            }
            guard !Task.isCancelled, !dictation.isDiscarded, !dictation.isPrivate, dictation.dji != .clip else {
                return .refused
            }
            guard case .armed(let chat) = reservation else { return reservation }
            if self.capturing === dictation {
                guard case .holding = self.machine.phase else { return .refused }
                dictation.t3HoldArmed = true
                self.isT3HoldArmed = true
            } else if dictation.t3HoldReleased {
                dictation.t3HoldArmed = true
            } else {
                return .refused
            }
            return .armed(chat)
        }
    }

    private func confirmDJIDraft(_ dictation: Dictation, after commit: Task<Void, Never>?) async {
        await commit?.value
        guard !Task.isCancelled, isHotkeyActive, ownershipEpoch == dictation.epoch,
              generation == dictation.generation, sharedSessionLock.currentOwner == nil,
              let release = dictation.timings.keyUp, ProcessInfo.processInfo.systemUptime - release < 4,
              let send = dictation.sendDJIDraft else { return }
        dictation.sendDJIDraft = nil
        let result = await send()
        log.info(result == nil ? "DJI: left the draft in T3" : "DJI: pressed T3 send")
    }

    var handheldAvailable: Bool { preferences.isEnabled && lockDescriptor >= 0 && capturing == nil }

    /// A handheld's button went down `pressed` seconds ago. A native T3 reservation
    /// can coexist with a T3 speech client, never with a second local capture.
    func startHandheld(_ handheld: MacHandheldDictation, pressed: TimeInterval) -> Bool {
        guard preferences.isEnabled, lockDescriptor >= 0, capturing == nil, machine.phase == .idle else { return false }
        startCapture(keyDownAt: ProcessInfo.processInfo.systemUptime - pressed, handheld: handheld)
        return capturing?.handheld === handheld
    }

    func showHandheldLevel(_ level: Float, of handheld: MacHandheldDictation) {
        if capturing?.handheld === handheld { self.level = level }
    }

    /// The button was let go `released` seconds ago and all of its audio is in the sink.
    func finishHandheld(_ handheld: MacHandheldDictation, released: TimeInterval, durationMs: Int) {
        guard let dictation = capturing, dictation.handheld === handheld else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let lastInput = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        handheld.wasLocked = session?["CGSSessionScreenIsLocked"] as? Bool == true
        handheld.delivery = handheld.isLive ? HandheldDelivery(
            released: released, lastAppSwitch: now - lastAppSwitch, lastInput: lastInput, launched: now - launchedAt,
            isLocked: handheld.wasLocked
        ) : .detached
        if handheld.reviewPM {
            // A PM review has its own destination. Switching apps on the Mac is immaterial.
            handheld.delivery = handheld.isLive && released <= HandheldDelivery.onTime && !handheld.wasLocked ? .insert : .detached
        }
        dictation.handheldDurationMs = durationMs
        log.info("Handheld dictation from \(handheld.deviceName): \(durationMs) ms, released \(Int(released * 1_000)) ms ago")
        finishCapture(keyUpAt: now - released)
    }

    /// The device went away before the end. It still has the whole recording.
    func cancelHandheld(_ handheld: MacHandheldDictation) {
        guard let dictation = capturing, dictation.handheld === handheld else { return }
        log.info("Handheld dictation from \(handheld.deviceName) lost its connection")
        discard(dictation)
        fail("Lost \(handheld.deviceName) — it will send this again")
    }

    #else
    private typealias MacHandheldDictation = Never
    #endif

    // MARK: - Finish: transcribe, format, insert

    private func finishCapture(keyUpAt: TimeInterval) {
        guard let dictation = capturing else { return }
        capturing = nil
        dictation.lengthLimit?.cancel()
        dictation.timings.keyUp = keyUpAt
        // The app in front at the release instant (no IPC): the AX read of the release target can
        // queue behind slower reads, so it must still agree with this.
        dictation.releaseProcessID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        dictation.releaseNote = MacNoteSelection.focused
        if !dictation.isPrivate, dictation.usesCursor,
           dictation.wasInPrivate || MacNoteTextView.focusedPrivate != nil || NSApp.isActive && showsPrivateSection() {
            // Started elsewhere, and spoken or let go in the Private section: private from here on.
            dictation.isPrivate = true
            #if AFTERWORD_OWNER_BUILD
            dictation.learnedTerms?.withhold()
            dictation.t3HoldTask?.cancel()
            dictation.t3HoldTask = nil
            dictation.t3HoldArmed = false
            Task { await dictation.hubStream?.value?.abort() }
            #endif
        }
        if dictation.isPrivate { finishingPrivate.append(dictation) }
        isLatched = false
        #if AFTERWORD_OWNER_BUILD
        isT3HoldArmed = false
        #endif
        isMuted = false
        level = 0
        listeningSince = nil
        setPhase(.transcribing)
        finishingCount += 1

        let audio = audio
        let captureDone = Task { @MainActor in
            // A handheld has already sent its own tail.
            guard let microphone = dictation.microphone else {
                dictation.timings.captureEnd = ProcessInfo.processInfo.systemUptime
                #if AFTERWORD_OWNER_BUILD
                return MacDictationCaptureSummary(durationMs: dictation.handheldDurationMs)
                #else
                return MacDictationCaptureSummary()
                #endif
            }
            let summary = await audio.finish(microphone, tailMs: dictation.preferences.effectiveTailPaddingMs)
            dictation.timings.captureEnd = ProcessInfo.processInfo.systemUptime
            return summary
        }

        // Recognition runs concurrently; insertions commit in release order.
        let previousCommit = commitChain
        let completion = Task { @MainActor [weak self] in
            await self?.complete(dictation, captureDone: captureDone, after: previousCommit)
        }
        // Also behind the earlier ones: one that ends without text doesn't wait for them itself.
        commitChain = Task {
            await previousCommit?.value
            await completion.value
        }
    }

    private func complete(
        _ dictation: Dictation,
        captureDone: Task<MacDictationCaptureSummary, Never>,
        after previousCommit: Task<Void, Never>?
    ) async {
        defer {
            finishingCount -= 1
            finishingPrivate.removeAll { $0 === dictation }
            #if AFTERWORD_OWNER_BUILD
            dictation.handheld?.interrupt() // ended without a result: turned off, or handed to another copy
            #endif
            dictation.sink.close()
            if let token = dictation.sessionLockToken {
                dictation.sessionLockToken = nil
                sharedSessionLock.release(token)
            }
        }
        #if AFTERWORD_OWNER_BUILD
        var prefs = dictation.preferences
        #else
        let prefs = dictation.preferences
        #endif
        // The insertion target is wherever focus is at release (toggle users may click into the
        // target after starting); read it while the tail and the engine run.
        #if AFTERWORD_OWNER_BUILD
        // Kept, not typed: what has the cursor now has nothing to do with it.
        let staysHere = dictation.handheld.map { $0.delivery != .insert || !$0.usesCursor } ?? false
        #else
        let staysHere = false
        #endif
        let releaseTargetRead = Task<MacDictationTarget, Never> {
            if staysHere { return .nowhere }
            #if AFTERWORD_OWNER_BUILD
            // The T3 editor will compare the original chat, draft and caret at commit.
            if let chat = dictation.handheld?.chat { return chat.target }
            #endif
            return await inserter.currentTarget(contextLength: 0)
        }

        // The session attaches to the sink before its task returns, so samples buffered while a
        // model was still loading are delivered before the sink closes.
        let sessionResult = await dictation.session?.value
        let summary = await captureDone.value
        #if AFTERWORD_OWNER_BUILD
        // Attached by then, so that even a single word reaches the hub.
        let stream = await dictation.hubStream?.value
        #endif
        dictation.sink.close()
        let samples = dictation.sink.takeSamples()
        guard !dictation.isDiscarded else { return }
        guard case .success(let session) = sessionResult else {
            // `abort` already reported the engine error.
            return
        }

        // Resolve key-down target before starting any remote hub race (it ran while speaking, so
        // it is normally already complete at key-up) so password fields and denied apps stay local.
        let spokenTo = await dictation.keyDownTarget?.value ?? .unknown
        #if AFTERWORD_OWNER_BUILD
        // Spoken into a password field, so it isn't kept either.
        if staysHere, let handheld = dictation.handheld, spokenTo.isSecure, handheld.isLive, !handheld.wasLocked {
            log.info("Handheld dictation dropped: it was for a password field")
            session.cancel()
            handheld.settle(.blocked)
            showResult(.notInserted(Self.secureMessage), for: dictation)
            return
        }
        // Keep the original key-down target when a live cursor dictation started in a denied app or search/URL field
        // and fell back to history (`staysHere`), so `Destination` and `hubMayHear` still block cloud cleanup and hub streaming.
        let keepSpokenPrivacy = dictation.handheld.map { $0.usesCursor && $0.isLive && !$0.wasLocked } == true
            && (spokenTo.isSecure || spokenTo.isSearchOrURLField || DictationPrivacyDenyList.isDenied(bundleID: spokenTo.appBundleID))
        let keyDownTarget = staysHere && !keepSpokenPrivacy ? .nowhere : spokenTo
        #else
        let keyDownTarget = staysHere ? .nowhere : spokenTo
        #endif
        dictation.timings.asrStart = ProcessInfo.processInfo.systemUptime
        let transcription: MacDictationTranscription
        #if AFTERWORD_OWNER_BUILD
        /// Which way the hub race went, for the log.
        let raceNote: String
        /// What the hub made of its text, when that text won.
        let hubCleanup: HubPipelinedCleanup?
        let hubASRMs: Int?
        #else
        let raceNote = ""
        #endif
        do {
            #if AFTERWORD_OWNER_BUILD
            (transcription, raceNote, hubCleanup, hubASRMs) = try await transcribe(
                dictation, session: session, samples: samples, keyDownTarget: keyDownTarget, releaseTarget: releaseTargetRead
            )
            #else
            transcription = try await session.finish()
            #endif
        } catch {
            log.warning("Dictation transcription failed: \(error.localizedDescription)")
            showResult(.failed(error.localizedDescription), for: dictation)
            return
        }
        dictation.timings.asrEnd = ProcessInfo.processInfo.systemUptime

        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseTarget = await releaseTargetRead.value
        guard !raw.isEmpty else {
            log.info("Dictation produced no text (\(summary.durationMs) ms of audio)")
            #if AFTERWORD_OWNER_BUILD
            dictation.handheld?.settle(.empty)
            #endif
            showResult(.failed(summary.sentNoAudio ? "The microphone sent no audio" : "No speech detected"), for: dictation)
            return
        }

        let destination = Destination(
            keyDown: keyDownTarget, release: releaseTarget,
            sameTarget: inserter.isSameTarget(keyDownTarget, releaseTarget), preferences: prefs
        )
        let sameTarget = destination.sameTarget
        let targetBundleID = destination.bundleID
        let targetWindowTitle = destination.windowTitle
        let secureTarget = destination.isSecure
        let blocksCleanup = destination.blocksCleanup
        let selection = destination.selection
        let hasSelection = destination.hasSelection
        #if AFTERWORD_OWNER_BUILD
        // Paste is one undoable edit. Direct accessibility writes can bypass the editor's undo stack.
        if dictation.dji == .clip { prefs.insertion = .paste }
        #endif
        let startedAsEdit = Self.allowsEditMode(
            prefs, bundleID: keyDownTarget.appBundleID, isSecure: keyDownTarget.isSecure || keyDownTarget.isSearchOrURLField
        ) && DictationPipeline.isSelectionToRewrite(keyDownTarget.selectedText, length: keyDownTarget.selectionLength)
        if startedAsEdit, !hasSelection {
            showResult(.notInserted("Selection changed, unchanged"), for: dictation)
            return
        }
        // What the provider answered, for the training record, even when Automatic then cleans up on-device; Settings
        // warns of a rejected key or an empty account until a cleanup works again.
        let cloudAsked = OSAllocatedUnfairLock<(provider: DictationCloudProvider, httpStatus: Int?, failure: String?)?>(initialState: nil)
        let usedLocalFallback = OSAllocatedUnfairLock(initialState: false)
        let failures = cloudCleanupFailures
        let requestedTier = prefs.requestedCleanupTier(forBundleID: targetBundleID)
        #if AFTERWORD_OWNER_BUILD
        let cleanupModel = OSAllocatedUnfairLock<CloudTextModel?>(initialState: nil)
        let deviceHasKey = hasCloudKey(for: requestedTier)
        let hubTriedCloud = hubCleanup?.triedCloud(deviceHasKey: deviceHasKey) == true
        let prepared = hubCleanup?.prepared(for: requestedTier, deviceHasKey: deviceHasKey)
        if let hubCleanup, let provider = hubCleanup.provider {
            cloudAsked.withLock { $0 = (provider, hubCleanup.httpStatus, nil) }
        }
        #else
        let hubTriedCloud = false
        let prepared: DictationPipeline.Prepared? = nil
        #endif
        let hasCloudKey = !hubTriedCloud && hasCloudKey(for: requestedTier)
        let cleanupResolution = MacDictationCleanupFactory.resolve(
            preferences: prefs,
            targetBundleID: targetBundleID,
            targetWindowTitle: targetWindowTitle,
            isSecure: blocksCleanup,
            hasSelectionForEdit: hasSelection,
            hasConfiguredCloudKey: hasCloudKey,
            failures: failures,
            log: log,
            onCloudOutcome: { [weak self] model, outcome in
                let error: (any Error)? = if case .failure(let error) = outcome { error } else { nil }
                cloudAsked.withLock {
                    $0 = (model.provider, error.flatMap(CloudTextError.httpStatus(of:)), error.map(CloudTextError.label(for:)))
                }
                #if AFTERWORD_OWNER_BUILD
                cleanupModel.withLock { $0 = model }
                #endif
                Task { @MainActor in self?.refreshCloudKeyFailures() }
            },
            onLocalFallback: { usedLocalFallback.withLock { $0 = true } }
        )
        if cleanupResolution.usesCloud, !hasCloudKey, prepared == nil {
            log.warning("Cloud cleanup skipped: no \(prefs.cloudCleanup.model.provider.displayName) API key saved in Keychain")
        }
        cleansUpInCloud = cleanupResolution.usesCloud && hasCloudKey && prepared == nil
        isEditModeActive = hasSelection && cleanupResolution.stage != nil
        let background = dictation.isPrivate ? MacCleanupBackground(recentDictations: []) : MacCleanupBackground.now(recentDictations)
        // Only to space and capitalize it where it goes: without surrounding context no model gets this.
        let neighbors = dictation.isPrivate ? dictation.releaseNote?.neighbors : nil
        #if AFTERWORD_OWNER_BUILD
        let resolvedHotkeyReservation: MacHandheldReceiver.HotkeyChatReservation
        if dictation.handheld == nil, dictation.t3HoldReleased, !dictation.isPrivate {
            resolvedHotkeyReservation = await dictation.t3HoldTask?.value ?? .refused
        } else {
            dictation.t3HoldTask?.cancel()
            resolvedHotkeyReservation = .refused
        }
        let resolvedHotkeyChat: MacHandheldDictation.Chat? = if case .armed(let chat) = resolvedHotkeyReservation {
            chat
        } else {
            nil
        }
        let formattedBefore = neighbors?.before ?? resolvedHotkeyChat?.target.textBefore ?? destination.textBefore
        let formattedAfter = neighbors?.after ?? resolvedHotkeyChat?.target.textAfter ?? destination.textAfter
        #else
        let formattedBefore = neighbors?.before ?? destination.textBefore
        let formattedAfter = neighbors?.after ?? destination.textAfter
        #endif
        var input = DictationPipeline.Input(
            rawText: raw,
            appBundleID: targetBundleID,
            textBefore: formattedBefore,
            textAfter: formattedAfter,
            selectedText: selection.0,
            selectionLength: selection.1,
            isSecureTarget: secureTarget,
            preferences: prefs,
            projectSymbols: projectSymbols,
            isWord: Self.continuationWordChecker(for: prefs),
            applyCleanupGuards: true,
            appName: destination.appName,
            windowTitle: targetWindowTitle,
            recentDictations: background.recentDictations,
            domainPhrases: background.domainPhrases,
            activeWorkContext: background.activeWorkContext
        )
        #if AFTERWORD_OWNER_BUILD
        input.activeThreadSnippet = background.activeThreadSnippet
        input.windowContext = destination.windowText
        input.clipboardContext = destination.copiedText
        input.autoDomainTerms = background.autoDomainTerms
        #endif
        let output = await DictationPipeline.process(
            input,
            cleanup: cleanupResolution.stage,
            cleanupDeadline: cleanupResolution.deadline,
            prepared: prepared
        )
        if capturing == nil {
            isEditModeActive = false
            activeStyle = output.style
        }
        cleansUpInCloud = nil
        dictation.timings.formatEnd = ProcessInfo.processInfo.systemUptime

        var cloudFailure: CloudFailure?
        if output.cleanup != .applied || usedLocalFallback.withLock({ $0 }), output.cleanup != .skipped,
           cleanupResolution.usesCloud, prepared == nil {
            let asked = cloudAsked.withLock { $0 }
            cloudFailure = CloudCleanupFailover.failure(
                label: !hasCloudKey ? "missing_key" : output.cleanup == .timedOut ? "deadline" : asked?.failure ?? output.cleanupReason,
                primary: prefs.cloudCleanup.model, isAutomatic: requestedTier == .automatic, failures: failures,
                apiKeys: { cloudKeys[$0] ?? [] }
            )
        }
        #if AFTERWORD_OWNER_BUILD
        if hubTriedCloud { cloudFailure = hubCleanup?.failure }
        #endif
        // Said on the overlay as the keyboard says it: at once when a key was refused just now, else every ten minutes.
        let isFresh = cloudAsked.withLock { $0?.httpStatus }.map(CloudCleanupFailure.isAuthOrBillingStatus) == true
        let result = output.cleanup == .applied ? "Used on-device cleanup" : "Text not cleaned up"
        cleanupProblem = cloudFailure.flatMap { failure in
            failure.isAccountProblem ? [failure.message, result, failure.cleanupFix].compactMap(\.self).joined(separator: " · ") : nil
        }
        cleanupNotice = cleanupProblem != nil && failures.isNoticeDue(isFresh: isFresh) ? cleanupProblem : nil

        if output.selectionRewriteFailed {
            showResult(.failed(cloudFailure.map { "\($0.message). Selection unchanged" } ?? "Rewrite failed, selection unchanged"), for: dictation)
            return
        }
        let text = output.insertionText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            #if AFTERWORD_OWNER_BUILD
            dictation.handheld?.settle(.empty)
            #endif
            showResult(.failed("No speech detected"), for: dictation)
            return
        }

        // Never into a password field (or while secure input is on), and never remembered.
        if releaseTarget.isSecure || keyDownTarget.isSecure && sameTarget {
            log.info("Dictation not inserted: secure input")
            #if AFTERWORD_OWNER_BUILD
            dictation.handheld?.settle(.blocked)
            #endif
            showResult(.notInserted(Self.secureMessage), for: dictation)
            return
        }

        // Earlier dictations insert first.
        await previousCommit?.value
        // Dictation was turned off (or ownership moved) since this one started: drop it.
        guard dictation.epoch == ownershipEpoch, preferences.isEnabled, lockDescriptor >= 0 else {
            log.info("Dictation dropped: dictation was turned off or handed to another Afterword")
            return
        }
        // The Private section locked meanwhile.
        guard !dictation.isDiscarded else { return }

        // Focus moved since release (the AX read disagrees with the app in front at the release
        // instant), or the target is Afterword's own menu/settings: keep it for Paste Last
        // instead of typing into the wrong place. The inserter re-checks the target right before
        // writing. Of Afterword's own windows, only a note being edited takes a dictation.
        let ownApp = releaseTarget.processID == ProcessInfo.processInfo.processIdentifier
        // A panel that takes focus without activating (Spotlight, Raycast) has a focused element in
        // its own process while another app is frontmost; that is still the target when the
        // dictation also started there.
        let movedDuringRead = dictation.releaseProcessID != nil
            && releaseTarget.processID != dictation.releaseProcessID
            && releaseTarget.processID != keyDownTarget.processID
        var insertion: DictationHistoryEntry.Insertion = .notInserted
        var resultPhase: Phase
        // A late one from a handheld never becomes Paste Last over something said here since.
        var isNewest = true
        #if AFTERWORD_OWNER_BUILD
        var submission: HandheldOutcome?
        var keptFor: String? = switch dictation.handheld {
        case let handheld? where handheld.wasLocked: "The Mac was locked"
        case let handheld? where handheld.delivery != .insert: "Arrived late"
        case .some where !inserter.isSameTarget(keyDownTarget, releaseTarget): "Focus changed"
        default: nil
        }
        let hotkeyChat: MacHandheldDictation.Chat? = output.isSelectionRewrite ? nil : resolvedHotkeyChat
        let nativeChat = dictation.handheld?.chat ?? hotkeyChat
        let isHotkeyNative = dictation.handheld == nil && hotkeyChat != nil
        // A delayed Command-V can paste a previous clipboard image after the clipboard is restored.
        // All R1 sends and all R1 typing into T3 require a native chat reservation.
        if keptFor == nil, let handheld = dictation.handheld, handheld.usesCursor, nativeChat == nil {
            if keyDownTarget.appBundleID == "local.t3tabs.desktop" || releaseTarget.appBundleID == "local.t3tabs.desktop"
                || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "local.t3tabs.desktop" {
                keptFor = "T3 editor unavailable"
            } else if handheld.sendToT3 {
                // Only a hold that began outside T3 can use normal cursor insertion.
                // The same-field check above and the inserter also check focus through delivery.
                let pid = handheld.cursorHoldPID
                if pid == nil || keyDownTarget.processID != pid
                    || NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
                    || lastAppSwitch > (dictation.timings.keyDown ?? 0) {
                    keptFor = "Focus changed"
                }
            }
        }
        if keptFor == nil, isHotkeyNative, let hotkeyChat {
            if releaseTarget.processID != hotkeyChat.target.processID
                || NSWorkspace.shared.frontmostApplication?.processIdentifier != hotkeyChat.target.processID {
                keptFor = "T3 left the foreground"
            } else if handheldReceiver?.isUnlocked == false {
                keptFor = "The Mac was locked"
            }
        } else if keptFor == nil, dictation.handheld == nil, dictation.t3HoldAttempted {
            // A hold started in T3 Tabs and attempted reservation: never redirect it into another app
            // if focus left T3 while the reservation was pending or refused.
            if case .targetLost = resolvedHotkeyReservation {
                keptFor = "Focus changed"
            } else if releaseTarget.appBundleID != "local.t3tabs.desktop"
                || NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "local.t3tabs.desktop" {
                keptFor = "Focus changed"
            }
        }
        var composer = sameTarget && summary.deviceName == "DJI MIC MINI" ? dictation.djiComposer : nil
        if keptFor == nil, nativeChat != nil || (dictation.dji != nil && composer != nil) {
            var refusal: String?
            let unchanged = nativeChat != nil ? true : await composer?.stillUnchanged() == true
            if unchanged, let pressed = dictation.timings.keyDown, !output.isSelectionRewrite, lastAppSwitch <= pressed {
                let age = ProcessInfo.processInfo.systemUptime - pressed
                if [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(where: {
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < age
                }) { refusal = "The Mac was in use" }
            } else {
                refusal = "Check the T3 draft and cursor"
            }
            if nativeChat != nil { keptFor = refusal }
            else if refusal != nil { composer = nil }
        }
        // Once T3 has reserved an editor, never follow this request with a paste or a second send,
        // and never redirect the transcript into another field, app, or thread on failure.
        if keptFor == nil, let chat = nativeChat {
            let state = await chat.insert(text)
            dictation.timings.insertEnd = ProcessInfo.processInfo.systemUptime
            let tag = isHotkeyNative ? "Hotkey send" : "R1 send"
            switch state {
            case "recordingDraft":
                // The same editor owns another recording. Never arm a second click
                // that would submit that recording along with these words.
                insertion = .accessibility
                log.info("\(tag): left a draft alongside T3's mic in this chat")
            case "submitted", "inserted":
                insertion = .accessibility
                if state == "submitted" {
                    submission = .submitted(confirmed: true)
                } else if let handheld = dictation.handheld, let pressed = dictation.timings.keyDown {
                    // A native "inserted" receipt guarantees T3 hasn't clicked Send.
                    // A later explicit double-click can finish an R1 hold as well as a tap.
                    handheld.sendDraft = { [weak self] in
                        guard let self, self.preferences.isEnabled, self.lockDescriptor >= 0, self.capturing == nil,
                              self.lastAppSwitch <= pressed, !Task.isCancelled else { return nil }
                        return await chat.submit()
                    }
                }
                log.info("\(tag): native T3 \(state)")
            case "unconfirmed":
                keptFor = "Check T3 before sending again"
                submission = .submitted(confirmed: false)
            case "foreground", "declined-background":
                keptFor = "T3 left the foreground"
            case "declined-thread":
                keptFor = "T3 chat changed"
            case "declined-text", "declined-caret":
                keptFor = "T3 draft or selection changed"
            case "declined-attachments":
                keptFor = "T3 attachments changed"
            case "declined-otherInput", "declined-overlay", "declined-question":
                keptFor = "Another control is open in T3"
            case "declined-editor", "declined-missing", "declined-timeout":
                keptFor = "T3 editor unavailable"
            default:
                log.info("\(tag): native T3 delivery unavailable (\(state))")
                keptFor = "Check the T3 draft and cursor"
            }
        }
        let reviewingPM = dictation.handheld?.reviewPM == true
        if reviewingPM, text.utf8.count > 16_000 { keptFor = "Too long to review on the R1" }
        var copied = false
        if keptFor == nil, dictation.handheld?.copyOnly == true {
            copied = await inserter.copyForHandoff(text.trimmingCharacters(in: .whitespacesAndNewlines))
            if copied { log.info("Handheld dictation copied for Universal Clipboard") }
            else { keptFor = "Clipboard unavailable" }
        }
        #else
        let copied = false
        let reviewingPM = false
        let keptFor: String? = nil
        #endif
        if insertion != .notInserted {
            resultPhase = .inserted(.accessibility)
        } else if copied || (reviewingPM && keptFor == nil) {
            resultPhase = .idle
        } else if let keptFor {
            // With the history off there is nowhere else for it.
            isNewest = !(prefs.historyEnabled && preferences.historyEnabled)
                || (lastDictation?.createdAt ?? .distantPast) < dictation.startedAt
            #if AFTERWORD_OWNER_BUILD
            let label = isHotkeyNative ? "Hotkey" : "Handheld"
            #else
            let label = "Handheld"
            #endif
            log.info("\(label) dictation not inserted: \(keptFor)")
            resultPhase = .notInserted(
                keptFor + " — " + (isNewest ? "press \(pasteLastShortcutDisplay) to paste" : "it's in the dictation history")
            )
        } else if ownApp, let released = dictation.releaseNote, let note = released.view, note === MacNoteTextView.focused {
            if output.isSelectionRewrite,
               dictation.pressedNote?.isUnchanged != true || note.selectedText != keyDownTarget.selectedText {
                showResult(.notInserted("Selection changed, unchanged"), for: dictation)
                return
            }
            // A rewrite goes over what it rewrote. What was selected since the release isn't replaced.
            note.insertDictation(text, replacingSelection: output.isSelectionRewrite || released.isUnchanged)
            dictation.timings.insertEnd = ProcessInfo.processInfo.systemUptime
            insertion = .accessibility
            resultPhase = output.isSelectionRewrite ? .edited(.accessibility) : .inserted(.accessibility)
        } else if ownApp || movedDuringRead {
            if output.isSelectionRewrite {
                showResult(.notInserted("Selection changed, unchanged"), for: dictation)
                return
            }
            log.info("Dictation not inserted: focus changed before insertion")
            resultPhase = .notInserted("Focus changed — press \(pasteLastShortcutDisplay) to paste")
        } else {
            do {
                let outcome = try await inserter.insert(
                    text, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard,
                    expectedTarget: releaseTarget,
                    expectedSelection: output.isSelectionRewrite ? keyDownTarget : nil
                )
                dictation.timings.insertEnd = ProcessInfo.processInfo.systemUptime
                insertion = outcome == .accessibility ? .accessibility : .paste
                #if AFTERWORD_OWNER_BUILD
                if dictation.dji != nil, let composer, let pressed = dictation.timings.keyDown {
                    let send: @MainActor () async -> HandheldOutcome? = { [weak self] in
                        guard let self, self.preferences.isEnabled, self.lockDescriptor >= 0, self.capturing == nil,
                              self.lastAppSwitch <= pressed, !Task.isCancelled,
                              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                              session[kCGSessionOnConsoleKey as String] as? Bool == true,
                              session["CGSSessionScreenIsLocked"] as? Bool != true else { return nil }
                        return await composer.submit(text, requireCaret: true, log: self.log)
                    }
                    dictation.sendDJIDraft = send
                }
                #endif
                resultPhase = output.isSelectionRewrite ? .edited(outcome) : .inserted(outcome)
            } catch MacTextInserter.InsertionError.secureField {
                // Focus reached a password field (or secure input came on) after the checks above:
                // nothing inserted, nothing remembered.
                log.info("Dictation not inserted: secure input at insertion")
                #if AFTERWORD_OWNER_BUILD
                dictation.handheld?.settle(.blocked)
                #endif
                showResult(.notInserted(Self.secureMessage), for: dictation)
                return
            } catch MacTextInserter.InsertionError.selectionChanged {
                showResult(.notInserted("Selection changed, unchanged"), for: dictation)
                return
            } catch MacTextInserter.InsertionError.focusChanged {
                if output.isSelectionRewrite {
                    showResult(.notInserted("Selection changed, unchanged"), for: dictation)
                    return
                }
                log.info("Dictation not inserted: focus changed before insertion")
                resultPhase = .notInserted("Focus changed — press \(pasteLastShortcutDisplay) to paste")
            } catch {
                log.warning("Dictation insertion failed: \(error.localizedDescription)")
                if output.isSelectionRewrite {
                    showResult(.notInserted("Rewrite failed, selection unchanged"), for: dictation)
                    return
                }
                resultPhase = .notInserted("\(error.localizedDescription) — press \(pasteLastShortcutDisplay) to paste")
            }
        }

        let timings = dictation.timings
        let finished = MacFinishedDictation(
            entry: DictationHistoryEntry(
                createdAt: isNewest ? Date() : dictation.startedAt,
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                rawText: raw,
                engineID: transcription.engineID,
                model: transcription.model,
                style: output.style,
                appBundleID: releaseTarget.appBundleID,
                appName: releaseTarget.appName,
                audioDurationMs: transcription.audioDurationMs,
                insertion: insertion,
                timings: timings
            ),
            output: output,
            selectedEngine: prefs.engine,
            samples: samples,
            cleanupHTTPStatus: cloudAsked.withLock { $0?.httpStatus },
            cleanupProvider: cloudAsked.withLock { $0?.provider.rawValue }
        )
        guard !dictation.isDiscarded else { return }
        record(finished.entry, historyAllowed: prefs.historyEnabled, isNewest: isNewest, isPrivate: dictation.isPrivate)
        let isPrivacyBlocked = dictation.isPrivate || releaseTarget.isSecure
            || (keyDownTarget.isSecure && sameTarget)
            || DictationPrivacyDenyList.isDenied(bundleID: targetBundleID)
            || (!sameTarget && DictationPrivacyDenyList.isDenied(bundleID: keyDownTarget.appBundleID))
        if !isPrivacyBlocked {
            remember(finished.entry)
            if output.isSelectionRewrite, insertion != .notInserted, let originalSelection = selection.0 {
                editUndoHistory.record(DictationEditUndoRecord(
                    originalSelection: originalSelection,
                    rewrittenText: text,
                    instruction: output.formattedText,
                    appBundleID: releaseTarget.appBundleID,
                    appName: releaseTarget.appName
                ))
                lastEditUndo = editUndoHistory.latest
            }
        }
        #if AFTERWORD_OWNER_BUILD
        if !isPrivacyBlocked {
            tellHub(finished.entry, heard: stream.map {
                hubASRMs == nil ? HubHeardDictation(id: $0.streamID)
                    : HubHeardDictation(id: $0.streamID, raw: transcription.rawText, cleanup: hubCleanup)
            })
        }
        if !dictation.isPrivate, let winner = RecentDictationDiagnostic.Winner(
            engine: transcription.engineID, model: transcription.model, streamed: hubASRMs != nil
        ) {
            let usedFoundationFallback = usedLocalFallback.withLock { $0 }
            let fellBack = usedFoundationFallback || (hubTriedCloud && prepared == nil
                && cleanupResolution.stage != nil && output.cleanup != .skipped)
            let attemptedModel = cleanupModel.withLock { $0 }?.rawValue ?? hubCleanup?.engine
            let localModel: String? = switch cleanupResolution.stage {
            case is FoundationModelsCleanupStage: "apple-fm"
            case is LocalLLMCleanupStage: prefs.cloudCleanup.localLLMModel
            case is CleanupTaggerStage: "fast-local"
            default: nil
            }
            let model = prepared != nil ? nil : usedFoundationFallback ? "apple-fm" : localModel
            let usedFullContext = cleanupResolution.usesCloud && (model == nil || attemptedModel != nil)
            let localContext = RecentDictationDiagnostic.Context(
                surrounding: model != "fast-local" && prefs.cloudCleanup.sendSurroundingContext
                    && [destination.textBefore, destination.textAfter].contains { $0?.isEmpty == false },
                recent: usedFullContext && !background.recentDictations.isEmpty,
                symbols: usedFullContext && !projectSymbols.isEmpty,
                hubT3: usedFullContext && background.activeWorkContext?.isEmpty == false
            )
            let hubContext = (prepared != nil || hubTriedCloud) ? hubCleanup?.context : nil
            RecentDictationDiagnostics.record(.init(
                timestamp: finished.entry.createdAt,
                appName: releaseTarget.appName,
                winner: winner,
                audioSeconds: Double(transcription.audioDurationMs) / 1_000,
                stopTailBytes: stream?.stopTailBytes,
                asrMs: hubASRMs ?? transcription.finishMs,
                cleanup: .init(
                    provider: model == nil ? attemptedModel.flatMap(CloudTextModel.init(rawValue:))?.provider.rawValue
                        ?? finished.cleanupProvider : model == "apple-fm" ? "apple" : "local",
                    model: model ?? attemptedModel,
                    outcome: output.cleanup,
                    reason: output.skippedShortClean ? "short_clean" : output.cleanupReason,
                    httpStatus: finished.cleanupHTTPStatus,
                    milliseconds: output.cleanupMs + (prepared == nil && hubTriedCloud ? hubCleanup?.ms ?? 0 : 0),
                    localFallback: fellBack,
                    cloudFailure: cloudFailure
                ),
                stopToInsertMs: timings.releaseToInsertMs,
                context: hubContext ?? (output.cleanup == .skipped ? .init() : localContext)
            ), in: defaults)
        }
        // Training Capture: only a dictation that went in, into the same non-secure target it
        // started in, outside the privacy deny list.
        if MacTrainingCapture.shared.isCapturing, !isPrivacyBlocked, sameTarget, !keyDownTarget.isSecure,
           insertion != .notInserted || (reviewingPM && keptFor == nil) {
            var record = finished.trainingRecord(delivery: dictation.handheld?.reviewDelivery ?? insertion.rawValue)
            if dictation.handheld?.deviceName == "Rabbit R1" { record.micReason = "rabbit-r1" }
            if reviewingPM {
                // Keep the confirmed speech without the T3 role context or Grok reference.
                dictation.handheld?.keepPMTraining = { [record] in
                    guard MacTrainingCapture.shared.isCapturing else { return }
                    MacTrainingCapture.shared.keep(record, samples: samples)
                }
            } else {
                MacTrainingCapture.shared.keep(record, samples: samples)
            }
        }
        #endif
        if diagnostics.isActive, !isPrivacyBlocked {
            let diagnostics = diagnostics
            Task.detached(priority: .utility) { [weak self] in
                diagnostics.record(finished)
                await self?.refreshDiagnosticsSummary()
            }
        }
        let cleanup = output.cleanup.rawValue + (output.cleanupReason.map { " (\($0))" } ?? "")
        log.info("Dictation \(insertion.rawValue) into \(releaseTarget.appBundleID ?? "unknown app"): \(text.count) chars, audio \(transcription.audioDurationMs) ms, \(timings.summary), cleanup \(cleanup)\(raceNote)")
        signposter.emitEvent("Dictation done", "\(timings.summary, privacy: .public)")
        lastTimingSummary = timings.summary
        #if AFTERWORD_OWNER_BUILD
        if let handheld = dictation.handheld {
            if reviewingPM && keptFor == nil {
                handheld.settle(.pmDraft(text))
            } else if copied {
                handheld.settle(.copied)
            } else if let submission {
                handheld.settle(submission)
            } else if insertion != .notInserted {
                handheld.settle(handheld.cursorHoldPID != nil
                    ? .cursorInserted(app: releaseTarget.appName) : .inserted(app: releaseTarget.appName))
            } else if case .notInserted(let why) = resultPhase {
                // Its own copy goes once it hears this, so not before the text is on disk (with the history on).
                let isSaved = await historySaveTask?.value ?? true
                handheld.settle(isSaved ? .kept(why: why) : .failed(why: "Couldn't save the dictation history"))
            }
        }
        #endif
        showResult(resultPhase, for: dictation)
    }

    #if AFTERWORD_OWNER_BUILD
    /// Whether the hub may hear a dictation into `target`: never Private, a password field or a denied app, and not Verbatim,
    /// whose fillers the hub leaves out.
    private func hubMayHear(_ dictation: Dictation, into target: MacDictationTarget) -> Bool {
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return !dictation.isPrivate && dictation.mayRaceHub && dictation.preferences.resolvedProfile(forBundleID: frontBundle).style != .verbatim
            && !target.isSecure && !MacDictationPermissions.isSecureInputActive
            && !DictationPrivacyDenyList.isDenied(bundleID: target.appBundleID)
            && !DictationPrivacyDenyList.isDenied(bundleID: frontBundle)
    }

    /// Starts sending a dictation to the hub while it's spoken, from its first sample: the sink kept what was said
    /// while the hub's address and the target were read.
    private func streamToHub(_ dictation: Dictation) async -> HubStreamingSession? {
        guard let endpoint = await dictation.hubEndpoint?.value, let target = await dictation.keyDownTarget?.value,
              !dictation.isDiscarded, hubMayHear(dictation, into: target) else { return nil }
        let stream = HubStreamingSession(endpoint: endpoint)
        return dictation.sink.attach(stream) ? stream : nil
    }

    /// What the hub needs to clean up a dictation into `destination` as this Mac would, or nil when that isn't a cloud
    /// model's work (Edit Mode, a password or search field, another cleanup chosen).
    private func hubCleanupRequest(for dictation: Dictation, into destination: Destination) -> HubCleanupRequest? {
        let prefs = dictation.preferences
        let profile = prefs.resolvedProfile(forBundleID: destination.bundleID)
        guard !destination.hasSelection, !destination.blocksCleanup, profile.style != .verbatim,
              // The hub has the keys.
              prefs.resolvedCleanupTier(
                  forBundleID: destination.bundleID, windowTitle: destination.windowTitle, hasConfiguredCloudKey: true
              ).usesCloud,
              !DictationPrivacyDenyList.isDenied(bundleID: destination.bundleID) else { return nil }
        var request = HubCleanupRequest()
        request.wantsCleanup = true
        request.style = profile.style
        request.options = profile.options
        request.flattensNewlines = profile.flattensNewlines
        request.vocabulary = prefs.vocabulary
        request.customMode = prefs.activeCustomMode
        request.appBundleID = destination.bundleID
        request.appName = destination.appName
        request.windowTitle = destination.windowTitle
        request.textBefore = destination.textBefore
        request.textAfter = destination.textAfter
        request.windowContext = destination.windowText
        request.clipboardContext = destination.copiedText
        request.ignoredTerms = AutoDomainTermBlocklist.shared.terms
        request.projectSymbols = projectSymbols
        request.recentDictations = MacCleanupBackground.now(recentDictations).recentDictations
        request.cleanupTier = prefs.requestedCleanupTier(forBundleID: destination.bundleID)
        request.cloudModel = prefs.cloudCleanup.model
        request.useCloudInAutomatic = prefs.cloudCleanup.useCloudInAutomatic
        request.sendSurroundingContext = prefs.cloudCleanup.sendSurroundingContext
        request.cleanupTimeoutMs = HubTranscriptionClient.pipelinedCleanupTimeoutMs(within: HubTranscriptionClient.macPipelinedDeadline)
        return request
    }

    /// The dictation's text from this Mac's model, raced by the hub's better one where the hub is paired and what is
    /// being dictated into allows it. The hub already has the audio, and cleans its text up too when it can.
    private func transcribe(
        _ dictation: Dictation, session: any MacDictationRecognitionSession, samples: [Float],
        keyDownTarget: MacDictationTarget, releaseTarget: Task<MacDictationTarget, Never>
    ) async throws -> (MacDictationTranscription, raceNote: String, HubPipelinedCleanup?, hubASRMs: Int?) {
        guard let endpoint = await dictation.hubEndpoint?.value, let stream = await dictation.hubStream?.value else {
            return (try await session.finish(), "", nil, nil)
        }
        let release = await releaseTarget.value
        guard hubMayHear(dictation, into: keyDownTarget), hubMayHear(dictation, into: release), !samples.isEmpty else {
            stream.abort()
            return (try await session.finish(), "", nil, nil)
        }
        let localeID = dictation.preferences.locale?.identifier
        let destination = Destination(
            keyDown: keyDownTarget, release: release,
            sameTarget: inserter.isSameTarget(keyDownTarget, release), preferences: dictation.preferences
        )
        let cleanupRequest = hubCleanupRequest(for: dictation, into: destination)
        let deadline = cleanupRequest != nil
            ? HubTranscriptionClient.macPipelinedDeadline : HubTranscriptionClient.defaultMacDeadline
        let raced = try await HubTranscriptionRacer.race(
            // A hub that didn't answer when last asked (the press's ping, a chunk) isn't waited for.
            hubDeadline: HubTranscriptionClient.isAnswering(endpoint) ? deadline : .zero,
            hub: {
                await stream.finish(metadata: HubFinishMetadata(locale: localeID, cleanup: cleanupRequest))
            },
            local: { try await session.finish() }
        )
        switch raced {
        case .hub(let text, let engine, let asrMs, let totalMs, let cleanup):
            session.cancel()
            let transcription = MacDictationTranscription(
                rawText: text,
                engineID: HubTranscriptionClient.hubCohere2BEngineID,
                model: engine,
                audioDurationMs: samples.count / 16,
                finishMs: totalMs
            )
            let cleaned = cleanup.map { " cleanup=\($0.status.rawValue) \($0.ms)ms" } ?? ""
            return (transcription, ", hub=hit asr=\(asrMs)ms total=\(totalMs)ms\(cleaned)", cleanup, asrMs)
        case .local(let transcription, let hub):
            if hub.missReason == .unauthorized {
                _ = MacTrainingCapture.shared.vault.localStore().removeHubEndpoint()
            }
            return (transcription, ", hub=miss(\(hub.missReason?.rawValue ?? "miss")) \(hub.totalMs)ms", nil, nil)
        }
    }
    #endif

    /// Keeps a finished dictation a few minutes as background for the next ones' cleanup. Callers pass none from a secure
    /// field or a denied app.
    private func remember(_ entry: DictationHistoryEntry) {
        recentDictations.record(entry.text, isSecureTarget: false, appBundleID: entry.appBundleID, now: entry.createdAt)
    }

    #if AFTERWORD_OWNER_BUILD
    /// The same for the owner's other devices. `heard`: what the hub has of it already.
    private func tellHub(_ entry: DictationHistoryEntry, heard: HubHeardDictation? = nil) {
        let vault = MacTrainingCapture.shared.vault
        Task.detached(priority: .utility) {
            HubContextClient.shared.post(entry.text, heard: heard, endpoint: vault.localStore().hubEndpoint())
        }
    }
    #endif

    private func record(_ entry: DictationHistoryEntry, historyAllowed: Bool, isNewest: Bool = true, isPrivate: Bool = false) {
        if isPrivate {
            lastPrivateDictation = entry
        } else if isNewest {
            lastDictation = entry
            lastPrivateDictation = nil
        }
        if let releaseToInsert = entry.timings.releaseToInsertMs {
            latency.record(DictationLatencySample(
                date: entry.createdAt,
                releaseToInsertMs: releaseToInsert,
                asrMs: entry.timings.asrMs ?? 0,
                audioDurationMs: entry.audioDurationMs,
                engineID: entry.engineID
            ))
            saveLatency()
        }
        // History must have been on when the dictation started and still be on now.
        guard historyAllowed, preferences.historyEnabled else { return }
        history.add(entry, now: Date(), retention: preferences.historyRetention, isNewest: isNewest)
        saveHistory()
    }

    /// A shared-speech client has its text: remember it like this Mac's own dictations.
    func recordIPCDictation(_ finished: MacFinishedDictation, historyAllowed: Bool, trainingAllowed: Bool) {
        record(finished.entry, historyAllowed: historyAllowed)
        let isDenied = DictationPrivacyDenyList.isDenied(bundleID: finished.entry.appBundleID)
        if !isDenied { remember(finished.entry) }
        #if AFTERWORD_OWNER_BUILD
        if !isDenied { tellHub(finished.entry, heard: finished.hubHeard) }
        if let diagnostic = finished.diagnostic { RecentDictationDiagnostics.record(diagnostic, in: defaults) }
        if trainingAllowed, MacTrainingCapture.shared.isCapturing, !isDenied {
            MacTrainingCapture.shared.keep(finished.trainingRecord(delivery: "ipc"), samples: finished.samples)
        }
        #endif
    }

    /// Shows a dictation's result, unless a newer dictation is already on screen.
    private func showResult(_ result: Phase, for dictation: Dictation) {
        #if AFTERWORD_OWNER_BUILD
        switch result {
        // Settled already where the text was typed or kept. Anywhere else it's gone from here, so the device keeps it.
        case .notInserted(let why), .failed(let why): dictation.handheld?.settle(.failed(why: why))
        default: break
        }
        #endif
        guard capturing == nil, !dictation.isDiscarded else { return }
        if finishingCount > 1, case .failed = result {
            // Another dictation is still finishing; its result will show.
            return
        }
        partialText = nil
        setPhase(result)
        switch result {
        case .inserted:
            scheduleIdle(after: .milliseconds(1_500))
        case .edited:
            scheduleIdle(after: .milliseconds(2_600))
        default:
            scheduleIdle(after: .seconds(4))
        }
    }

    private func fail(_ message: String) {
        partialText = nil
        listeningSince = nil
        setPhase(.failed(message))
        scheduleIdle(after: .seconds(4))
    }

    private func scheduleIdle(after delay: Duration) {
        phaseResetTask?.cancel()
        phaseResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.phaseResetTask = nil
            guard self.capturing == nil else { return }
            switch self.phase {
            case .listening:
                return
            case .transcribing where self.finishingCount > 0:
                return
            default:
                self.setPhase(self.restingPhase())
            }
        }
    }

    // MARK: - Menu bar, Paste Last, history

    var djiListeningHint: String? {
        #if AFTERWORD_OWNER_BUILD
        if let live = capturing, let trigger = live.dji {
            if trigger == .clip { return live.djiComposer == nil ? "Tap mic to stop" : "2 taps to send" }
        }
        if isT3HoldArmed, !isLatched, capturing != nil { return "Release to send" }
        #endif
        return nil
    }

    /// Menu bar button: start a latched dictation, or finish the current one.
    func toggleDictationFromMenu() {
        let now = ProcessInfo.processInfo.systemUptime
        if let capturing, !capturing.isHandheld {
            _ = machine.handle(.reset)
            finishCapture(keyUpAt: now)
            return
        }
        guard preferences.isEnabled, lockDescriptor >= 0, machine.phase == .idle else { return }
        // A latched dictation through the state machine itself (as a tap would start it), so
        // Hold Space to Mute, Escape, and the hotkey's stopping press all work as usual. The
        // machine's configuration returns to the preferences' at its next rest.
        var configuration = preferences.machineConfiguration
        configuration.activation = .toggleOnly
        machine = PushToTalkMachine(configuration: configuration)
        for input in [PushToTalkMachine.Input.hotkeyDown(at: now), .hotkeyUp(at: now)] {
            for effect in machine.handle(input) {
                perform(effect, at: now)
            }
        }
        isLatched = machine.phase == .latched
        scheduleTickIfNeeded()
    }

    func pasteLastDictation() {
        guard let entry = lastPrivateDictation ?? lastDictation ?? history.last else {
            fail("Nothing to paste yet")
            return
        }
        paste(entry, isPrivate: entry.id == lastPrivateDictation?.id)
    }

    // MARK: Private section

    /// What a private dictation says it can't do, rather than do less without a word: Edit Mode over a selection, and a
    /// custom mode that asks a model elsewhere.
    private func isRefused(in note: MacNoteTextView) -> Bool {
        preferences.customModeNeedsNetwork
            || Self.allowsEditMode(preferences, bundleID: Bundle.main.bundleIdentifier, isSecure: false)
            && DictationPipeline.isSelectionToRewrite(note.selectedText, length: note.selectedRange().length)
    }

    /// The Private section came to the front while something is spoken into the cursor: the hub hears no more of it, and it
    /// is private once it is let go, wherever that is.
    func privateSectionAppeared() {
        guard let dictation = capturing, dictation.usesCursor else { return }
        dictation.wasInPrivate = true
        #if AFTERWORD_OWNER_BUILD
        dictation.learnedTerms?.withhold()
        dictation.t3HoldTask?.cancel()
        dictation.t3HoldTask = nil
        dictation.t3HoldArmed = false
        isT3HoldArmed = false
        guard dictation.mayRaceHub else { return }
        dictation.mayRaceHub = false
        Task { await dictation.hubStream?.value?.abort() }
        #endif
    }

    /// The Private section locked: its last dictation can't be pasted any more, and one still being spoken or worked on
    /// ends without a result.
    func forgetPrivateDictation() {
        lastPrivateDictation = nil
        #if AFTERWORD_OWNER_BUILD
        // Dropped here, so the device doesn't send it again.
        for dictation in finishingPrivate + [capturing].compactMap(\.self) where dictation.isPrivate {
            dictation.handheld?.settle(.blocked)
        }
        #endif
        let isFinishing = !finishingPrivate.isEmpty
        finishingPrivate.forEach { $0.isDiscarded = true }
        finishingPrivate = []
        if capturing?.isPrivate == true {
            cancelCapture(reason: "Private locked")
        } else if capturing == nil, isFinishing {
            partialText = nil
            setPhase(restingPhase())
        }
    }

    // MARK: Paste and history

    func paste(_ entry: DictationHistoryEntry, isPrivate: Bool = false) {
        let text = entry.text
        guard !text.isEmpty else { return }
        let prefs = preferences
        let note = MacNoteSelection.focused
        Task { @MainActor [weak self] in
            guard let self else { return }
            let target = await self.inserter.currentTarget(contextLength: 0)
            if target.isSecure {
                self.fail(Self.secureMessage)
                return
            }
            if target.processID == ProcessInfo.processInfo.processIdentifier {
                if let note, let view = note.view, view === MacNoteTextView.focused {
                    view.insertDictation(text, replacingSelection: note.isUnchanged)
                    if self.capturing == nil {
                        self.setPhase(.inserted(.accessibility))
                        self.scheduleIdle(after: .milliseconds(1_200))
                    }
                    return
                }
                // Afterword's own window or menu is focused: put it on the clipboard instead, which other devices share.
                if isPrivate { self.fail("Click where it goes, then press \(self.pasteLastShortcutDisplay)") } else { self.copy(entry) }
                return
            }
            // A terminal gets one line here too (a pasted newline could run a command).
            let pasted = prefs.flattensNewlines(forBundleID: target.appBundleID)
                ? DictationPipeline.flattenedToOneLine(text) : text
            do {
                let outcome = try await self.inserter.insert(
                    pasted, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard || isPrivate,
                    expectedTarget: target
                )
                self.log.info("Pasted last dictation (\(text.count) chars, \(outcome.rawValue))")
                if self.capturing == nil {
                    self.setPhase(.inserted(outcome))
                    self.scheduleIdle(after: .milliseconds(1_200))
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    func copy(_ entry: DictationHistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.text, forType: .string)
    }

    /// Copies the exact pre-edit selection replaced by the most recent Voice Edit Mode rewrite
    /// for 1-step fallback recovery when ⌘Z isn't available in the target app.
    func copyLastEditOriginal() {
        guard let record = lastEditUndo else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(record.originalSelection, forType: .string)
    }

    func deleteHistoryEntry(id: UUID) {
        history.remove(id: id)
        if lastDictation?.id == id {
            lastDictation = history.last
        }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        lastDictation = nil
        lastPrivateDictation = nil
        editUndoHistory.clear()
        lastEditUndo = nil
        saveHistory()
    }

    func clearLatencyStats() {
        latency = DictationLatencyStats()
        saveLatency()
    }

    /// True when this process owns persisted dictation history/latency — either via the push-to-talk
    /// ownership flock or, when push-to-talk is disabled, via the single-owner shared-speech IPC flock.
    private var ownsPersistedDictationState: Bool {
        lockDescriptor >= 0 || (sharedSpeechBridge?.isRunning == true)
    }

    /// Only the owning copy writes; a standby copy's in-memory history is stale by definition.
    private func saveHistory() {
        guard ownsPersistedDictationState else { return }
        let (history, url) = (history, historyURL)
        historySaveTask = write("dictation history", after: historySaveTask) { try history.save(to: url) }
    }

    private func saveLatency() {
        guard ownsPersistedDictationState else { return }
        let (latency, url) = (latency, latencyURL)
        latencySaveTask = write("dictation latency", after: latencySaveTask) {
            try JSONEncoder().encode(latency).write(to: url, options: .atomic)
        }
    }

    /// Off the main thread, after the last write of the same file.
    private func write(
        _ what: String, after previous: Task<Bool, Never>?, _ write: @escaping @Sendable () throws -> Void
    ) -> Task<Bool, Never> {
        Task.detached(priority: .utility) { [log] in
            _ = await previous?.value
            do {
                try write()
                return true
            } catch {
                log.error("Failed saving \(what): \(error.localizedDescription)")
                return false
            }
        }
    }

    /// The Dictation folder is owner-only (it holds text history).
    private static func createPrivateDirectory(_ url: URL) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func loadLatency(from url: URL) -> DictationLatencyStats {
        (try? JSONDecoder().decode(DictationLatencyStats.self, from: Data(contentsOf: url))) ?? DictationLatencyStats()
    }

    // MARK: - Pinned projects, CTC vocabulary boosting, & CloudKit sync

    func rescanPinnedProjects() {
        let paths = preferences.pinnedProjectPaths
        projectScanTask?.cancel()
        guard !paths.isEmpty else {
            localProjectSymbols = []
            projectScannedFilesCount = 0
            isScanningProjects = false
            updateCombinedProjectSymbols()
            // Nothing pinned: empties this Mac's earlier CloudKit list, if it ever published one.
            onLocalProjectSymbolsScanned?([])
            return
        }
        isScanningProjects = true
        projectScanTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                ProjectVocabularyScanner.scan(folderPaths: paths)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.localProjectSymbols = result.symbols
            self.projectScannedFilesCount = result.scannedFiles
            self.isScanningProjects = false
            self.log.info("Scanned \(result.foldersScanned) pinned project folder(s): \(result.symbols.count) multi-part symbols from \(result.scannedFiles) files")
            self.updateCombinedProjectSymbols(warmBoosterIfUnchanged: true)
            // A scan of pinned folders that found nothing (a drive not mounted yet) never clears
            // what this Mac shared earlier; only unpinning everything does.
            if !result.symbols.isEmpty {
                self.onLocalProjectSymbolsScanned?(result.symbols)
            }
        }
    }

    /// Applies another Mac's pinned-project symbols fetched from CloudKit, persists them under
    /// `Dictation/synced-project-symbols.json`, and refreshes `projectSymbols`.
    func applySyncedProjectSymbols(_ change: DictationProjectSymbolsChange) {
        var synced = syncedProjectSymbols
        switch change {
        case .updated(let snapshot):
            if let existing = synced[snapshot.hostID], existing.updatedAt > snapshot.updatedAt { return }
            synced[snapshot.hostID] = snapshot.symbols.isEmpty ? nil : snapshot
        case .removed(let hostID):
            synced[hostID] = nil
        }
        guard synced != syncedProjectSymbols else { return }
        syncedProjectSymbols = synced
        saveSyncedProjectSymbols()
        let total = synced.values.reduce(0) { $0 + $1.symbols.count }
        log.info("Applied CloudKit pinned-project symbols: \(total) from \(synced.count) other Mac(s)")
        updateCombinedProjectSymbols()
    }

    /// Recomputes `projectSymbols` from the local scan and the synced lists, and re-warms CTC
    /// vocabulary boosting when they changed (or after every scan, as scans always have).
    private func updateCombinedProjectSymbols(warmBoosterIfUnchanged: Bool = false) {
        let combined = Self.combinedProjectSymbols(local: localProjectSymbols, synced: syncedProjectSymbols)
        let changed = combined != projectSymbols
        if changed { projectSymbols = combined }
        if changed || warmBoosterIfUnchanged, preferences.isEnabled { warmVocabularyBooster() }
    }

    /// The CTC booster only helps Parakeet: with Cohere or Apple Speech it isn't loaded at all.
    private func warmVocabularyBooster() {
        guard preferences.vocabularyBoostingEnabled, case .parakeet = dictationModel else { return }
        let (booster, terms) = (vocabularyBooster, preferences.vocabulary.boostingTerms(projectSymbols: projectSymbols))
        Task.detached(priority: .utility) { await booster.warmUp(terms: terms) }
    }

    /// Local symbols first, then each other Mac's (newest list first), de-duplicated
    /// case-insensitively (first spelling wins), at most `maxCombinedProjectSymbols`.
    nonisolated static func combinedProjectSymbols(
        local: [String],
        synced: [String: DictationProjectSymbols]
    ) -> [String] {
        let remote = synced.values
            .sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.hostID < $1.hostID }
            .flatMap(\.symbols)
        var seen = Set<String>()
        var combined: [String] = []
        for symbol in local + remote {
            guard seen.insert(symbol.lowercased()).inserted else { continue }
            combined.append(symbol)
            if combined.count >= maxCombinedProjectSymbols { break }
        }
        return combined
    }

    private func saveSyncedProjectSymbols() {
        let snapshots = syncedProjectSymbols.values.sorted { $0.hostID < $1.hostID }
        let url = syncedProjectSymbolsURL
        syncedSymbolsSaveTask = write("synced project symbols", after: syncedSymbolsSaveTask) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshots).write(to: url, options: .atomic)
        }
    }

    private static func loadSyncedProjectSymbols(from url: URL) -> [String: DictationProjectSymbols] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshots = (try? decoder.decode([DictationProjectSymbols].self, from: Data(contentsOf: url))) ?? []
        return snapshots.reduce(into: [:]) { byHost, saved in
            // Re-sanitized on load: the file is only ever bounded identifier names.
            let clean = DictationProjectSymbols(
                hostID: saved.hostID, hostLabel: saved.hostLabel, symbols: saved.symbols, updatedAt: saved.updatedAt
            )
            if !clean.symbols.isEmpty { byHost[clean.hostID] = clean }
        }
    }

    /// This Mac's computer name ("M5 Hub") for the synced record's display label.
    static var hostLabel: String {
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? ""
        return name.isEmpty ? "Mac" : name
    }

    func downloadVocabularyBoostModel() async {
        guard !isDownloadingVocabularyBoost else { return }
        vocabularyBoostError = nil
        isDownloadingVocabularyBoost = true
        vocabularyBoostDownloadProgress = 0
        defer {
            isDownloadingVocabularyBoost = false
            vocabularyBoostDownloadProgress = 0
        }
        do {
            try await vocabularyBooster.downloadModel { [weak self] fraction in
                Task { @MainActor [weak self] in
                    self?.vocabularyBoostDownloadProgress = fraction
                }
            }
            followInstalledBooster()
        } catch {
            vocabularyBoostError = "Download failed: \(error.localizedDescription)"
            log.error("Vocabulary boosting CTC model download failed: \(error)")
        }
    }

    /// Automatic (CBT-86): an installed booster is on (`preferencesDidChange` then warms it).
    private func followInstalledBooster() {
        isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
        if preferences.vocabularyBoostingEnabled != isVocabularyBoostInstalled {
            preferences.vocabularyBoostingEnabled = isVocabularyBoostInstalled
        }
    }

    func removeVocabularyBoostModel() async {
        vocabularyBoostError = nil
        do {
            try await vocabularyBooster.removeModel()
            followInstalledBooster()
        } catch {
            vocabularyBoostError = "Could not remove model: \(error.localizedDescription)"
            log.error("Vocabulary boosting CTC model removal failed: \(error)")
        }
    }

    /// Applies remote personal-dictionary & per-app profile changes received from CloudKit without
    /// re-triggering a local upload loop. An edit made here that the ledger hasn't recorded yet stays.
    func applySyncedLedger(_ ledger: DictationSyncLedger) {
        var vocabulary = preferences.vocabulary
        ledger.applyVocabulary(to: &vocabulary)
        vocabulary = vocabulary.alphabetized()
        var appProfiles = preferences.appProfiles
        ledger.applyAppProfiles(to: &appProfiles)
        guard vocabulary != preferences.vocabulary || appProfiles != preferences.appProfiles else { return }
        isApplyingSyncedLedger = true
        defer { isApplyingSyncedLedger = false }
        if vocabulary != preferences.vocabulary {
            preferences.vocabulary = vocabulary
        }
        if appProfiles != preferences.appProfiles {
            preferences.appProfiles = appProfiles
        }
        log.info("Applied CloudKit dictation dictionary (\(vocabulary.cleanedTerms.count) terms, \(vocabulary.replacements.count) replacements)")
    }

    /// Takes on the cleanup settings another device chose, without sending them back.
    func applySyncedCloudSettings(_ settings: DictationCloudSettings) {
        isApplyingSyncedLedger = true
        defer { isApplyingSyncedLedger = false }
        preferences.cloudSettings = settings
        MacKeychainKeyCache.shared.refreshSynced()
        log.info("Applied CloudKit cleanup settings (\(settings.cleanupTier.rawValue), \(settings.cloudModel.rawValue))")
    }

    // MARK: - Preferences

    private func preferencesDidChange(from oldValue: MacDictationPreferences) {
        guard preferences != oldValue else { return }
        preferences.save(to: defaults)
        if preferences.vocabulary != oldValue.vocabulary {
            mirrorSharedSpeechVocabulary()
        }
        if !isApplyingSyncedLedger,
           preferences.vocabulary != oldValue.vocabulary || preferences.appProfiles != oldValue.appProfiles
            || preferences.cloudSettings != oldValue.cloudSettings {
            onSyncedPreferencesChanged?()
        }
        if preferences.pinnedProjectPaths != oldValue.pinnedProjectPaths {
            rescanPinnedProjects()
        }
        if preferences.vocabularyBoostingEnabled != oldValue.vocabularyBoostingEnabled
            || preferences.vocabulary != oldValue.vocabulary {
            isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
            warmVocabularyBooster()
        }
        if preferences.mayUseLocalTagger != oldValue.mayUseLocalTagger || preferences.isEnabled != oldValue.isEnabled {
            MacCleanupTaggerService.shared.sync(with: preferences)
        }
        guard isStarted else { return }

        if preferences.isEnabled != oldValue.isEnabled {
            applyEnabledState()
            return
        }
        guard preferences.isEnabled else { return }

        if preferences.machineConfiguration != oldValue.machineConfiguration, capturing == nil {
            machine.configuration = preferences.machineConfiguration
        }
        if preferences.hotkey != oldValue.hotkey {
            monitor.hotkey = preferences.hotkey
            if capturing == nil {
                machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
            }
        }
        // A standby copy never touches the microphone (the owner applies these on taking over).
        if preferences.keepMicrophoneWarm != oldValue.keepMicrophoneWarm {
            applyKeepWarm()
        }
        if preferences.pasteLastShortcutEnabled != oldValue.pasteLastShortcutEnabled {
            updatePasteLastShortcut()
        }
        if lockDescriptor >= 0, preferences.engine != oldValue.engine
            || preferences.parakeetVariant != oldValue.parakeetVariant
            || preferences.localeIdentifier != oldValue.localeIdentifier {
            reloadEngine()
        }
        if preferences.historyRetentionDays != oldValue.historyRetentionDays {
            history.prune(now: Date(), retention: preferences.historyRetention)
            saveHistory()
        }
        if capturing == nil {
            activeStyle = preferences.style
        }
    }

    #if DEBUG
    /// Cross-app insertion and robustness checks (`scripts/dictation-matrix.swift`). Only in DEBUG builds and only when the
    /// microphone is a fixture (`AFTERWORD_DICTATION_FIXTURE`): the distributed notification
    /// `com.kmedved.afterword.debug.dictate` (userInfo `holdMs`) makes Afterword post a real hotkey
    /// press and release at the HID level, so the event tap, capture, pipeline, insertion, and
    /// clipboard restore all run exactly as for a person holding the key. Posting needs the
    /// Accessibility grant Afterword already has; the test driver needs none.
    private func installDebugTriggerIfRequested() {
        let environment = ProcessInfo.processInfo.environment
        let hasFixture = !(environment["AFTERWORD_DICTATION_FIXTURE"] ?? "").isEmpty
        guard hasFixture || environment["AFTERWORD_DICTATION_DEBUG_HOOKS"] == "1" else { return }
        log.info("Dictation DEBUG hooks armed (\(hasFixture ? "fixture microphone" : "real microphone"))")
        // `com.kmedved.afterword.debug.command` (userInfo "command" + string arguments): drives the
        // controller directly, without the hotkey or Accessibility, for the G1 robustness checks.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.kmedved.afterword.debug.command"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = (note.userInfo as? [String: String]) ?? [:]
            MainActor.assumeIsolated { self?.debugRun(command: info["command"] ?? "", info: info) }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.kmedved.afterword.debug.dictate"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let holdMs = (note.userInfo?["holdMs"] as? String).flatMap(Int.init)
                ?? (note.userInfo?["holdMs"] as? Int)
                ?? 3_000
            MainActor.assumeIsolated { self?.debugPostHotkeyPress(holdMs: holdMs) }
        })
    }

    private func debugRun(command: String, info: [String: String]) {
        switch command {
        case "start":
            if capturing == nil { toggleDictationFromMenu() }
        case "stop":
            if capturing != nil { toggleDictationFromMenu() }
        case "cancel":
            cancelCapture(reason: "DEBUG cancel")
        case "cycle":
            // N rapid start → cancel cycles, `holdMs` apart (the microphone must end up stopped).
            let count = info["count"].flatMap(Int.init) ?? 100
            let holdMs = info["holdMs"].flatMap(Int.init) ?? 40
            Task { @MainActor [weak self] in
                for index in 0..<count {
                    guard let self else { return }
                    self.toggleDictationFromMenu()
                    try? await Task.sleep(for: .milliseconds(holdMs))
                    self.cancelCapture(reason: "DEBUG cycle \(index + 1)/\(count)")
                    try? await Task.sleep(for: .milliseconds(max(5, holdMs / 4)))
                }
                try? await Task.sleep(for: .milliseconds(800))
                self?.log.info("Dictation DEBUG cycle done (\(count)×)")
                self?.debugLogStatus()
            }
        case "set":
            if let engine = info["engine"].flatMap(MacDictationEngineChoice.init(rawValue:)) {
                preferences.engine = engine
            }
            if let variant = info["parakeetVariant"] {
                preferences.parakeetVariant = variant
            }
            if let keepWarm = info["keepMicrophoneWarm"] {
                preferences.keepMicrophoneWarm = keepWarm == "1"
            }
            if let enabled = info["isEnabled"] {
                preferences.isEnabled = enabled == "1"
            }
        case "status":
            debugLogStatus()
        default:
            log.warning("Dictation DEBUG: unknown command '\(command)'")
        }
    }

    /// One state line for scripted checks (never any dictated text).
    private func debugLogStatus() {
        let micStatus: String = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "notDetermined"
        @unknown default: "unknown"
        }
        log.info(
            "Dictation DEBUG status: phase=\(phase) capturing=\(capturing != nil) micStreaming=\(audio.isCapturing) "
                + "finishing=\(finishingCount) hotkey=\(isHotkeyActive) owner=\(lockDescriptor >= 0) "
                + "ownership=\(ownershipProblem ?? "-") accessibility=\(permissions.accessibility) "
                + "mic=\(micStatus) secureInput=\(permissions.secureInputActive) "
                + "engine=\(preferences.engine.rawValue)/\(preferences.parakeetVariant) "
                + "engineStatus=\(engineStatus) history=\(history.entries.count) latencySamples=\(latency.count)"
        )
    }

    private func debugPostHotkeyPress(holdMs: Int) {
        let hotkey = preferences.hotkey
        let (flag, deviceFlag): (CGEventFlags, UInt64) = switch hotkey {
        case .rightOption: (.maskAlternate, 0x40)
        case .rightCommand: (.maskCommand, 0x10)
        case .rightControl: (.maskControl, 0x2000)
        }
        func post(down: Bool) {
            guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState),
                                      virtualKey: CGKeyCode(hotkey.keyCode), keyDown: down) else { return }
            event.type = .flagsChanged
            event.flags = down ? CGEventFlags(rawValue: flag.rawValue | deviceFlag) : []
            event.post(tap: .cghidEventTap)
        }
        log.info("Dictation DEBUG trigger: \(hotkey.rawValue) held \(holdMs) ms")
        post(down: true)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(max(50, holdMs)))
            post(down: false)
        }
    }
    #endif
}

// MARK: - One dictation

/// What history, Training Capture and Local Diagnostics keep of a finished dictation.
struct MacFinishedDictation: Sendable {
    var entry: DictationHistoryEntry
    var output: DictationPipeline.Output
    var selectedEngine: MacDictationEngineChoice
    /// The whole 16 kHz audio, when any of them may keep it.
    var samples: [Float]
    /// The HTTP status cloud cleanup failed with (even when Automatic went on-device), and the provider asked.
    var cleanupHTTPStatus: Int? = nil
    var cleanupProvider: String? = nil

    #if AFTERWORD_OWNER_BUILD
    /// A shared-speech session's: what the hub has of it already, and its line in the recent dictations.
    var hubHeard: HubHeardDictation? = nil
    var diagnostic: RecentDictationDiagnostic? = nil

    func trainingRecord(delivery: String) -> TrainingDictationRecord {
        var kept = TrainingDictationRecord(
            capturedAt: entry.createdAt.timeIntervalSince1970, source: .macPushToTalk, rawText: entry.rawText
        )
        kept.selectedEngine = selectedEngine.rawValue
        kept.actualEngine = TrainingDictationRecord.macActualEngine(engineID: entry.engineID, model: entry.model)
        kept.style = output.style.rawValue
        kept.audioSeconds = Double(entry.audioDurationMs) / 1_000
        kept.sampleRate = 16_000
        kept.formattedText = output.formattedText
        kept.cleanedText = output.cleanedText
        kept.insertedText = output.insertionText
        kept.cleanupStatus = output.cleanup.rawValue
        kept.cleanupReason = output.cleanupReason
        kept.cleanupRejectedText = output.rejectedCleanup
        kept.cleanupMs = output.cleanupMs
        kept.cleanupHTTPStatus = cleanupHTTPStatus
        kept.cleanupProvider = cleanupProvider
        kept.delivery = delivery
        kept.appBundleID = entry.appBundleID
        kept.totalMs = entry.timings.releaseToInsertMs
        kept.levels = MacDictationDiagnosticCapture.trainingLevels(samples)
        kept.appBuild = TrainingDictationRecord.currentAppBuild
        return kept
    }
    #endif
}

/// Where a dictation goes, and what its cleanup may read there. Context (the text around the cursor and a selection for
/// Select-to-Rewrite) comes from the key-down read, done while the user spoke; it only applies when the insertion target
/// is the same element.
private struct Destination {
    let sameTarget: Bool
    let bundleID: String?
    let appName: String?
    let windowTitle: String?
    let isSecure: Bool
    let blocksCleanup: Bool
    let textBefore: String?
    let textAfter: String?
    #if AFTERWORD_OWNER_BUILD
    let windowText: String?
    let copiedText: String?
    #endif
    /// Select-to-Rewrite only when opted in, never into a secure target, and never in a terminal-style profile (a
    /// highlighted selection there is scrollback; the dictation is inserted literally instead of rewriting it).
    let selection: (text: String?, length: Int)

    init(keyDown: MacDictationTarget, release: MacDictationTarget, sameTarget: Bool, preferences: MacDictationPreferences) {
        self.sameTarget = sameTarget
        bundleID = release.appBundleID ?? keyDown.appBundleID
        appName = release.appName ?? keyDown.appName
        windowTitle = release.windowTitle ?? keyDown.windowTitle
        isSecure = keyDown.isSecure || release.isSecure
        blocksCleanup = isSecure || keyDown.isSearchOrURLField || release.isSearchOrURLField
            || (!sameTarget && DictationPrivacyDenyList.isDenied(bundleID: keyDown.appBundleID))
        textBefore = sameTarget && !blocksCleanup ? keyDown.textBefore : nil
        textAfter = sameTarget && !blocksCleanup ? keyDown.textAfter : nil
        #if AFTERWORD_OWNER_BUILD
        windowText = sameTarget && !blocksCleanup ? keyDown.windowText : nil
        copiedText = blocksCleanup ? nil : keyDown.copiedText
        #endif
        let editModeAllowed = MacDictationController.allowsEditMode(preferences, bundleID: bundleID, isSecure: blocksCleanup)
        selection = sameTarget && editModeAllowed ? (keyDown.selectedText, keyDown.selectionLength) : (nil, 0)
    }

    var hasSelection: Bool { DictationPipeline.isSelectionToRewrite(selection.text, length: selection.length) }
}

@MainActor
private final class Dictation {
    enum SessionFailure: Error {
        case cancelled
        case engine(String)
    }

    let generation: UInt64
    /// `ownershipEpoch` at the key press.
    let epoch: UInt64
    /// Spoken into the Private section. Every later step reads this or, through it, `preferences`: on this Mac's own
    /// models, with nothing read around it and nothing kept.
    var isPrivate: Bool
    /// The Private section was in front while it was spoken.
    var wasInPrivate = false
    /// Preferences as of the key press (a Settings change mid-dictation applies to the next one).
    var preferences: MacDictationPreferences { isPrivate ? chosenPreferences.onThisDeviceOnly : chosenPreferences }
    private let chosenPreferences: MacDictationPreferences
    /// The frontmost app's process at the release instant.
    var releaseProcessID: pid_t?
    /// The note being edited in Afterword at the key press, and at the release instant.
    var pressedNote: MacNoteSelection?
    var releaseNote: MacNoteSelection?
    var sessionLockToken: SharedSpeechSessionLock.Token?
    let sink: DictationForwardingSink
    /// nil when a handheld microphone is speaking instead of this Mac's.
    let microphone: MacDictationAudioCapture.Start?
    #if AFTERWORD_OWNER_BUILD
    var handheld: MacHandheldDictation?
    enum DJITrigger { case clip }
    var dji: DJITrigger?
    var djiComposer: T3HandheldComposer?
    var sendDJIDraft: (@MainActor () async -> HandheldOutcome?)?
    var t3HoldTask: Task<MacHandheldReceiver.HotkeyChatReservation, Never>?
    var t3HoldAttempted = false
    var t3HoldArmed = false
    var t3HoldReleased = false
    var handheldDurationMs = 0
    var isHandheld: Bool { handheld != nil }
    var usesCursor: Bool { handheld?.usesCursor != false }
    #else
    var isHandheld: Bool { false }
    var usesCursor: Bool { true }
    #endif
    /// The press, on this Mac's clock.
    var startedAt = Date()
    var timings = DictationStageTimings()
    var isMuted = false
    var isDiscarded = false
    /// Ends the dictation at the maximum length; cancelled when it ends before that.
    var lengthLimit: Task<Void, Never>?
    var session: Task<Result<any MacDictationRecognitionSession, SessionFailure>, Never>?
    var keyDownTarget: Task<MacDictationTarget, Never>?
    #if AFTERWORD_OWNER_BUILD
    var hubEndpoint: Task<TrainingHubEndpoint?, Never>?
    /// The hub's model is better than the one this Mac dictates with, so they race.
    var mayRaceHub = false
    /// The audio on its way to the hub, once its address and the target are known; nil when the hub may not hear it.
    var hubStream: Task<HubStreamingSession?, Never>?
    /// Nil from the start in the Private section.
    var learnedTerms: MacLearnedTerms?
    #endif

    init(
        generation: UInt64,
        epoch: UInt64,
        preferences: MacDictationPreferences,
        isPrivate: Bool,
        sessionLockToken: SharedSpeechSessionLock.Token?,
        sink: DictationForwardingSink,
        microphone: MacDictationAudioCapture.Start?
    ) {
        self.generation = generation
        self.epoch = epoch
        chosenPreferences = preferences
        self.isPrivate = isPrivate
        self.sessionLockToken = sessionLockToken
        self.sink = sink
        self.microphone = microphone
    }
}

/// Receives microphone samples from the first buffer on, holding them until the recognition
/// session exists, then forwarding in order. Called on the audio thread; never blocks for long.
final class DictationForwardingSink: MacDictationSampleSink {
    private struct State {
        var pending: [Float] = []
        var kept: [Float] = []
        var target: (any MacDictationRecognitionSession)?
        #if AFTERWORD_OWNER_BUILD
        var hub: HubStreamingSession?
        #endif
        var isClosed = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Also keep the whole dictation's samples (diagnostics, Training Capture, the hub race).
    private let keepsSamples: Bool
    /// Each buffer holds up to a whole dictation (the session normally attaches within
    /// milliseconds, but a cold model load must not silently drop audio).
    private static let maxSamples = Int(16_000 * MacDictationPreferences.maxUtteranceSeconds)

    init(keepsSamples: Bool) {
        self.keepsSamples = keepsSamples
    }

    func append(_ samples: [Float]) {
        let target = state.withLockUnchecked { state -> (any MacDictationRecognitionSession)? in
            guard !state.isClosed else { return nil }
            if keepsSamples, state.kept.count + samples.count <= Self.maxSamples { state.kept += samples }
            #if AFTERWORD_OWNER_BUILD
            state.hub?.appendFloat(samples) // only hands them to its own queue
            #endif
            if state.target == nil, state.pending.count + samples.count <= Self.maxSamples { state.pending += samples }
            return state.target
        }
        target?.append(samples)
    }

    /// Returns and clears the whole dictation's 16 kHz samples (empty unless `keepsSamples`).
    func takeSamples() -> [Float] {
        state.withLockUnchecked { state in
            defer { state.kept = [] }
            return state.kept
        }
    }

    /// Flushes the buffered samples into `session` (in order) and forwards from then on.
    func attach(_ session: any MacDictationRecognitionSession) {
        state.withLockUnchecked { state in
            guard !state.isClosed, state.target == nil else { return }
            if !state.pending.isEmpty { session.append(state.pending) }
            state.pending = []
            state.target = session
        }
    }

    #if AFTERWORD_OWNER_BUILD
    /// Hands `hub` what was said so far (`keepsSamples`), and the rest as it comes. False once closed.
    func attach(_ hub: HubStreamingSession) -> Bool {
        state.withLockUnchecked { state in
            guard !state.isClosed else { return false }
            if !state.kept.isEmpty { hub.appendFloat(state.kept) }
            state.hub = hub
            return true
        }
    }
    #endif

    /// Drops everything from now on.
    func close() {
        state.withLockUnchecked { state in
            state.isClosed = true
            state.pending = []
            state.target = nil
            #if AFTERWORD_OWNER_BUILD
            state.hub = nil
            #endif
        }
    }
}

// MARK: - Opt-In Local Mac Dictation Diagnostics

/// Off-by-default, 7-day-expiring, local-only diagnostic capture for Mac push-to-talk dictation.
/// Never syncs, never writes to `AppLog`, and never captures secure inputs or privacy-denied apps.
final class MacDictationDiagnosticCapture: @unchecked Sendable {
    struct Summary: Equatable, Sendable {
        var isEnabled: Bool
        var saveAudio: Bool
        var logBytes: Int64
        var audioFileCount: Int
        var audioBytes: Int64

        var totalBytes: Int64 { logBytes + audioBytes }

        static let empty = Summary(
            isEnabled: false, saveAudio: true, logBytes: 0, audioFileCount: 0, audioBytes: 0
        )
    }

    private struct AudioLevels: Codable {
        var peakDBFS: Double
        var rmsDBFS: Double
        var activeP90DBFS: Double
        var noiseFloorDBFS: Double
    }

    private struct Record: Codable {
        var version: Int = 1
        var id: String
        var timestamp: TimeInterval
        var source: String = "mac-ptt"
        var selectedEngine: String
        var actualEngine: String
        var model: String?
        var style: String
        var appBundleID: String?
        var audioDurationMs: Int
        var levels: AudioLevels?
        var rawText: String
        var formattedText: String
        var cleanedText: String
        var cleanupStatus: String
        var insertion: String
        var timingSummary: String
        var wavFile: String?
    }

    static let defaultDuration: TimeInterval = 7 * 24 * 60 * 60
    static let maxLogBytes: Int64 = 2_000_000
    static let maxAudioFiles: Int = 30
    static let maxAudioBytes: Int64 = 48_000_000

    private enum Key {
        static let enabled = "macDictation.diagnostics.enabled"
        static let expiresAt = "macDictation.diagnostics.expiresAt"
        static let saveAudio = "macDictation.diagnostics.saveAudio"
    }

    let rootDirectory: URL
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.kmedved.afterword.mac.diagnostics", qos: .utility)

    init(rootDirectory: URL, defaults: UserDefaults) {
        self.rootDirectory = rootDirectory
        self.defaults = defaults
    }

    var isActive: Bool {
        guard defaults.bool(forKey: Key.enabled) else { return false }
        return !enforceExpiry()
    }

    /// Past the 7-day expiry (whether or not capture is still on), turns capture off and deletes
    /// every file it kept. Called at launch and whenever capture is checked. Returns whether it expired.
    @discardableResult
    func enforceExpiry(now: Date = Date()) -> Bool {
        let expires = defaults.double(forKey: Key.expiresAt)
        guard expires > 0, now.timeIntervalSince1970 > expires else { return false }
        defaults.set(false, forKey: Key.enabled)
        defaults.removeObject(forKey: Key.expiresAt)
        queue.async { [rootDirectory] in
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        return true
    }

    var savesAudio: Bool {
        guard isActive else { return false }
        if defaults.object(forKey: Key.saveAudio) == nil { return true }
        return defaults.bool(forKey: Key.saveAudio)
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Key.enabled)
        if enabled {
            defaults.set(Date().addingTimeInterval(Self.defaultDuration).timeIntervalSince1970, forKey: Key.expiresAt)
            if defaults.object(forKey: Key.saveAudio) == nil {
                defaults.set(true, forKey: Key.saveAudio)
            }
            ensureDirectoryIfNeeded()
        }
    }

    func setSaveAudio(_ save: Bool) {
        defaults.set(save, forKey: Key.saveAudio)
    }

    func ensureDirectoryIfNeeded() {
        queue.sync {
            try? FileManager.default.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
            Self.excludeFromBackup(self.rootDirectory)
        }
    }

    func record(_ dictation: MacFinishedDictation) {
        guard isActive else { return }
        let (entry, output, samples) = (dictation.entry, dictation.output, dictation.samples)
        var record = Record(
            id: UUID().uuidString,
            timestamp: Date().timeIntervalSince1970,
            selectedEngine: dictation.selectedEngine.rawValue,
            actualEngine: entry.engineID,
            model: entry.model,
            style: output.style.rawValue,
            appBundleID: entry.appBundleID,
            audioDurationMs: entry.audioDurationMs,
            levels: Self.measureLevels(samples),
            rawText: entry.rawText,
            formattedText: output.formattedText,
            cleanedText: entry.text,
            cleanupStatus: output.cleanup.rawValue,
            insertion: entry.insertion.rawValue,
            timingSummary: entry.timings.summary
        )
        let shouldSaveWAV = savesAudio && !samples.isEmpty
        queue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
            Self.excludeFromBackup(self.rootDirectory)
            if shouldSaveWAV {
                let audioDir = self.rootDirectory.appendingPathComponent("audio", isDirectory: true)
                try? fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                Self.excludeFromBackup(audioDir)
                let fileName = "\(record.id).wav"
                let wavURL = audioDir.appendingPathComponent(fileName)
                if Self.writeInt16WAV(samples: samples, sampleRate: 16_000, to: wavURL) {
                    Self.excludeFromBackup(wavURL)
                    record.wavFile = fileName
                    Self.pruneAudioRing(in: audioDir)
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard var data = try? encoder.encode(record) else { return }
            data.append(0x0A)
            let active = self.rootDirectory.appendingPathComponent("dictations-0.jsonl")
            let rotated = self.rootDirectory.appendingPathComponent("dictations-1.jsonl")
            if Self.fileSize(active, fm: fm) + Int64(data.count) > Self.maxLogBytes {
                try? fm.removeItem(at: rotated)
                if fm.fileExists(atPath: active.path) { try? fm.moveItem(at: active, to: rotated) }
            }
            if !fm.fileExists(atPath: active.path) {
                fm.createFile(atPath: active.path, contents: nil, attributes: [.posixPermissions: 0o600])
                Self.excludeFromBackup(active)
            }
            if let handle = try? FileHandle(forWritingTo: active) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    func summary() -> Summary {
        var logBytes: Int64 = 0
        var audioCount = 0
        var audioBytes: Int64 = 0
        queue.sync {
            let fm = FileManager.default
            for name in ["dictations-0.jsonl", "dictations-1.jsonl"] {
                logBytes += Self.fileSize(self.rootDirectory.appendingPathComponent(name), fm: fm)
            }
            let audioDir = self.rootDirectory.appendingPathComponent("audio", isDirectory: true)
            if let urls = try? fm.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles) {
                for url in urls where url.pathExtension.lowercased() == "wav" {
                    audioCount += 1
                    audioBytes += Self.fileSize(url, fm: fm)
                }
            }
        }
        return Summary(
            isEnabled: isActive,
            saveAudio: savesAudio,
            logBytes: logBytes,
            audioFileCount: audioCount,
            audioBytes: audioBytes
        )
    }

    func purgeAll() {
        queue.sync {
            try? FileManager.default.removeItem(at: self.rootDirectory)
        }
    }

    private static func measureLevels(_ samples: [Float]) -> AudioLevels? {
        guard !samples.isEmpty else { return nil }
        let overall = dBFS(vDSP.rootMeanSquare(samples))
        let frames = stride(from: 0, through: samples.count - 320, by: 320) // 20 ms at 16 kHz
            .map { dBFS(vDSP.rootMeanSquare(samples[$0..<($0 + 320)])) }
            .sorted()
        func percentile(_ share: Double) -> Double? {
            frames.isEmpty ? nil : frames[min(frames.count - 1, Int(Double(frames.count) * share))]
        }
        return AudioLevels(
            peakDBFS: dBFS(vDSP.maximumMagnitude(samples)),
            rmsDBFS: overall,
            activeP90DBFS: percentile(0.90) ?? overall,
            noiseFloorDBFS: percentile(0.10) ?? -120
        )
    }

    #if AFTERWORD_OWNER_BUILD
    /// Training Capture's loudness for a kept dictation.
    static func trainingLevels(_ samples: [Float]) -> TrainingAudioLevels? {
        measureLevels(samples).map {
            TrainingAudioLevels(peakDBFS: $0.peakDBFS, rmsDBFS: $0.rmsDBFS, activeP90DBFS: $0.activeP90DBFS, noiseFloorDBFS: $0.noiseFloorDBFS)
        }
    }
    #endif

    /// Rounded to 0.01 dB.
    private static func dBFS(_ amplitude: Float) -> Double {
        guard amplitude.isFinite, amplitude > 1e-6 else { return -120 }
        return (max(-120, 20 * log10(Double(amplitude))) * 100).rounded() / 100
    }

    static func writeInt16WAV(samples: [Float], sampleRate: Int, to url: URL) -> Bool {
        let dataBytes = UInt32(samples.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) &+ dataBytes)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataBytes)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            appendLE(Int16((clamped * 32_767.0).rounded()))
        }
        return (try? data.write(to: url, options: [.atomic])) != nil
    }

    private static func pruneAudioRing(in audioDir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }
        var wavs: [(url: URL, date: Date, size: Int64)] = urls.compactMap { url in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url, vals?.contentModificationDate ?? .distantPast, Int64(vals?.fileSize ?? 0))
        }
        wavs.sort { $0.date < $1.date }
        var total = wavs.reduce(Int64(0)) { $0 + $1.size }
        while wavs.count > maxAudioFiles || total > maxAudioBytes, let oldest = wavs.first {
            try? fm.removeItem(at: oldest.url)
            total -= oldest.size
            wavs.removeFirst()
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func fileSize(_ url: URL, fm: FileManager) -> Int64 {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }
}

/// Whether a lowercase word is in the English spelling dictionary (`NSSpellChecker`), for
/// lowercasing a dictation's first word that continues a sentence: "because" and "tests" are
/// words, while "paris", "monday", "iphone", "kubectl", and "github" are not (the dictionary knows
/// them only capitalized, or not at all), so "Paris", "Monday", and "GitHub" keep their case.
///
/// `NSSpellChecker.shared` is one process-wide object, so checks are serialized by a lock and
/// answers cached (bounded): a repeat is a hash lookup, a first check ~65 µs.
final class MacEnglishWordChecker: Sendable {
    static let shared = MacEnglishWordChecker()

    private static let maxCachedWords = 4_096
    private let cache = OSAllocatedUnfairLock(initialState: [String: Bool]())

    func isWord(_ word: String) -> Bool {
        let key = word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        guard !key.isEmpty, key.count <= 48,
              key.allSatisfy({ $0.isLetter || $0 == "'" }),
              key.contains(where: \.isLetter) else { return false }
        return cache.withLock { cache in
            if let known = cache[key] { return known }
            let misspelled = NSSpellChecker.shared.checkSpelling(
                of: key,
                startingAt: 0,
                language: "en",
                wrap: false,
                inSpellDocumentWithTag: 0,
                wordCount: nil
            )
            let known = misspelled.location == NSNotFound
            if cache.count >= Self.maxCachedWords { cache.removeAll(keepingCapacity: true) }
            cache[key] = known
            return known
        }
    }
}
#endif

extension MacChipClass {
    /// This Mac's Apple silicon tier, read once from the Metal device name. Base chips (e.g. a MacBook
    /// Air) get Cohere Nano before Cohere 2B in Automatic push-to-talk (docs/DECISIONS.md §22).
    static let current: MacChipClass = {
        MTLCreateSystemDefaultDevice().map { MacChipClass(metalDeviceName: $0.name) } ?? .unknown
    }()
}
