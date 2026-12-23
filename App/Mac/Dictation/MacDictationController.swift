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

    struct LastResult: Equatable {
        var text: String
        var appName: String?
        var outcome: DictationHistoryEntry.Insertion
        var timingSummary: String
    }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var isMuted = false
    /// A tap latched dictation on (toggle); release no longer stops it.
    @Published private(set) var isLatched = false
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
    @Published private(set) var installedCohereBackends: [String: CohereRuntimeBackend] = [:]
    @Published private(set) var lastResult: LastResult?
    /// The newest dictation (saved or not): what Paste Last pastes. Kept even with history off.
    @Published private(set) var lastDictation: DictationHistoryEntry?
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
    /// True when the active cleanup tier will send text to BYOK Cloud AI (always surfaced in HUD).
    @Published private(set) var isCloudCleanupActive = false
    /// True when Select-to-Rewrite Edit Mode is rewriting a non-empty selection.
    @Published private(set) var isEditModeActive = false
    @Published private(set) var configuredCloudProviders: Set<DictationCloudProvider> = []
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

    var hasSelectedCloudAPIKey: Bool {
        configuredCloudProviders.contains(preferences.cloudCleanup.model.provider)
    }

    var hasAnthropicAPIKey: Bool {
        configuredCloudProviders.contains(.anthropic)
    }

    /// Fired when the user modifies `vocabulary` or `appProfiles` locally so CloudKit syncs them.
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
    private var pollTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private var phaseResetTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// The dictation being captured (at most one); finishing ones live on in their own tasks.
    private var capturing: Dictation?
    /// Bumped for every dictation; stale async work checks it before touching shared state.
    private var generation: UInt64 = 0
    /// Microphone operations run strictly in order (begin → finish/cancel → begin …), so a rapid
    /// press/cancel can never leave the microphone running.
    private var audioChain: Task<Void, Never>?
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
    private var historySaveTask: Task<Void, Never>?
    private var latencySaveTask: Task<Void, Never>?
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
        self.configuredCloudProviders = MacKeychainKeyCache.shared.configuredProviders
        self.foundationModelsStatus = FoundationModelsCleanupStage.availabilityDescription().label
        self.isCloudCleanupActive = Self.cloudCleanupCanRun(
            preferences: preferences,
            configuredProviders: configuredCloudProviders
        )
        // Opt-in diagnostics past their 7 days are deleted at launch, whether or not they're still on.
        diagnostics.enforceExpiry()
        self.diagnosticSummary = diagnostics.summary()
        mirrorSharedSpeechVocabulary()
        MacKeychainKeyCache.shared.setOnChange { [weak self] providers, allRead in
            self?.applyCloudKeys(providers, allRead: allRead)
        }
        MacKeychainKeyCache.shared.refresh()
    }

    /// The Keychain queue finished a read, save, delete or sync change (CBT-92). The cloud model is
    /// never moved to another provider here: without its key, cleanup stays local (Option B).
    private func applyCloudKeys(_ providers: Set<DictationCloudProvider>, allRead _: Bool) {
        configuredCloudProviders = providers
        isCloudCleanupActive = Self.cloudCleanupCanRun(
            preferences: preferences,
            configuredProviders: configuredCloudProviders
        )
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

    static func cloudCleanupCanRun(
        preferences: MacDictationPreferences,
        configuredProviders: Set<DictationCloudProvider>
    ) -> Bool {
        let tier = preferences.effectiveCleanupTier
        if tier.usesCloud { return true }
        return tier == .automatic
            && preferences.cloudCleanup.useCloudInAutomatic
            && configuredProviders.contains(preferences.cloudCleanup.model.provider)
    }

    /// True when the user selected a cloud-capable cleanup tier (`Cloud AI` or `Automatic` with
    /// BYOK cloud enabled) but has no Keychain API key for the chosen model's provider.
    var missingCloudKeyWarning: String? {
        let wantsCloud = preferences.effectiveCleanupTier.usesCloud
            || (preferences.effectiveCleanupTier == .automatic && preferences.cloudCleanup.useCloudInAutomatic)
        guard wantsCloud, !hasSelectedCloudAPIKey else { return nil }
        let provider = preferences.cloudCleanup.model.provider
        if preferences.effectiveCleanupTier == .automatic {
            return "No \(provider.displayName) key saved. Automatic uses on-device cleanup."
        }
        return "No \(provider.displayName) key saved. Dictation uses Rules Only until you save a key."
    }

    /// The CTC booster only helps Parakeet: with Cohere or Apple Speech it isn't loaded at all.
    private var boosterServesEngine: Bool { resolvedEngineChoice.engine == .parakeet }

    /// Effective engine and Parakeet variant after resolving `.automatic` against installed models.
    var resolvedEngineChoice: (engine: MacDictationEngineChoice, parakeetVariant: String) {
        let appleSupported: Bool = {
            if #available(macOS 26.0, *) { return true }
            return false
        }()
        return preferences.engine.resolved(
            installedCohereVariants: installedCohereVariants,
            installedParakeetVariants: installedParakeetVariants,
            preferredParakeetVariant: preferences.parakeetVariant,
            supportsAppleSpeech: appleSupported,
            chip: .current
        )
    }


    /// Short engine name for the HUD ("Cohere 2.0 (2B)", "Fluid Speech Pro", "Apple Speech").
    var engineDisplayName: String {
        let resolved = resolvedEngineChoice
        switch resolved.engine {
        case .automatic, .appleSpeech:
            return "Apple Speech"
        case .cohere2B:
            return "Cohere 2.0 (2B)"
        case .cohereNano:
            return "Cohere 2.0 Nano"
        case .parakeet:
            let name = ParakeetModelCatalog.preset(for: resolved.parakeetVariant)?.displayName ?? resolved.parakeetVariant
            // "Fluid Speech Pro (Multilingual)" → "Fluid Speech Pro"
            if let paren = name.firstIndex(of: "(") {
                return name[..<paren].trimmingCharacters(in: .whitespaces)
            }
            return name
        }
    }

    var pasteLastShortcutDisplay: String { MacGlobalShortcut.Shortcut.pasteLastDictation.displayString }

    /// Why text bound for a secure context isn't typed: a password field, or secure keyboard entry
    /// left on by another app (Terminal's Secure Keyboard Entry, some password managers).
    private static var secureMessage: String {
        MacDictationPermissions.isSecureInputActive
            ? "Secure keyboard entry is on in another app; not inserted"
            : "Not inserted into a password field"
    }

    /// What the key-down read may capture for Select-to-Rewrite: nothing unless Edit Mode is on
    /// (off by default), and never in an app whose profile flattens newlines (terminals: a
    /// highlighted selection there is scrollback, never text to hand to a rewrite).
    nonisolated static func selectionReadPolicy(
        for preferences: MacDictationPreferences
    ) -> (@Sendable (String?) -> Bool)? {
        guard preferences.editModeEnabled else { return nil }
        return { bundleID in !preferences.flattensNewlines(forBundleID: bundleID) }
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
            MainActor.assumeIsolated { self?.refreshPermissions() }
        })
        // A quit inside the clipboard-restore delay must still give the user's clipboard back.
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inserter.settlePendingRestore()
                self?.stopSharedSpeechIPC()
            }
        })
        startSharedSpeechIPCIfAllowed()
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

    /// Tears everything down (app quitting).
    func shutdown() {
        stopSharedSpeechIPC()
        disable()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        observers.removeAll()
    }

    /// Starts the private shared-speech Unix-domain socket (`engine.sock`) unconditionally on launch
    /// (including silent `open -g -j` launches and Macs where global hotkey is off or Accessibility
    /// isn't granted), skipped only for headless CLI verifier/snapshot/nightly runs.
    private func startSharedSpeechIPCIfAllowed() {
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
            let server = HubTranscribeSocketServer(
                socketURL: hubSocketURL,
                onWarm: { await transcriber.warmCohere2BForHub() },
                onTranscribe: { samples, locale in
                    await transcriber.transcribeForHub(samples: samples, locale: locale)
                },
                log: { message in log.info(message) }
            )
            do {
                try server.start()
                hubTranscribeServer = server
            } catch {
                log.warning("Could not start hub transcribe socket: \(error.localizedDescription)")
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
            self.endCaptureForLostHotkey(reason: "hotkey stopped")
            self.refreshPermissions()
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
            self?.handleAudioInterruption(reason)
        }
        audio.onLimitReached = { [weak self] in
            self?.handleLimitReached()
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
        guard acquireOwnership() else {
            stopHotkey()
            setPhase(.unavailable(ownershipProblem ?? "Dictation is owned by another Afterword"))
            startPolling()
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
        // Loads the spelling dictionary off the main thread so the first dictation doesn't pay it.
        Task.detached(priority: .utility) { _ = MacEnglishWordChecker.shared.isWord("the") }
        startPolling()
    }

    private func disable() {
        cancelCapture(reason: "dictation turned off")
        // Dictations still finishing may no longer insert or save.
        ownershipEpoch &+= 1
        stopHotkey()
        pasteLastShortcut?.unregister()
        pasteLastShortcut = nil
        isPasteLastShortcutRegistered = false
        pollTask?.cancel()
        pollTask = nil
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
        if isHotkeyActive {
            monitor.stop()
            isHotkeyActive = false
        }
        startHotkeyIfPossible()
        if capturing == nil {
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
            for task in pendingWrites { await task?.value }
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

    func refreshPermissions() {
        audio.refreshActiveDeviceInfo()
        let state = PermissionState(
            accessibility: MacDictationPermissions.isAccessibilityTrusted,
            microphone: MacDictationAudioCapture.authorizationStatus,
            secureInputActive: MacDictationPermissions.isSecureInputActive,
            needsInputMonitoring: isHotkeyActive && !monitor.receivesKeyEvents
                && !MacDictationPermissions.isInputMonitoringGranted
        )
        if state != permissions {
            if state.secureInputActive != permissions.secureInputActive {
                log.info("Dictation: Secure Event Input \(state.secureInputActive ? "on (hotkey can't receive keys)" : "off")")
            }
            if state.accessibility != permissions.accessibility {
                log.info("Dictation: Accessibility \(state.accessibility ? "granted" : "not granted")")
            }
            permissions = state
        }
        guard preferences.isEnabled, lockDescriptor >= 0 else { return }
        if state.accessibility {
            startHotkeyIfPossible()
        } else if isHotkeyActive {
            // Permission revoked while running: the release can't arrive any more.
            endCaptureForLostHotkey(reason: "Accessibility revoked")
            stopHotkey()
        }
        MacKeychainKeyCache.shared.refresh()
        foundationModelsStatus = FoundationModelsCleanupStage.availabilityDescription().label
        isCloudCleanupActive = Self.cloudCleanupCanRun(
            preferences: preferences,
            configuredProviders: configuredCloudProviders
        )
        updateIdlePhase()
    }

    // MARK: - Phase 4 Cleanup, Keychain, & Custom Modes

    /// Keychain writes run on the Keychain's own queue (CBT-92); Settings updates when they finish.
    func saveCloudAPIKey(_ key: String, for provider: DictationCloudProvider) {
        let sync = preferences.cloudCleanup.syncKeyInICloudKeychain
        MacKeychainKeyCache.shared.save(key, for: provider, synchronizable: sync) { [weak self] _, providers in
            guard let self else { return }
            configuredCloudProviders = providers
            isCloudCleanupActive = Self.cloudCleanupCanRun(
                preferences: preferences,
                configuredProviders: configuredCloudProviders
            )
        }
    }

    func clearCloudAPIKey(for provider: DictationCloudProvider) {
        MacKeychainKeyCache.shared.delete(provider)
    }

    func updateCloudKeychainSync(_ synchronizable: Bool) {
        preferences.cloudCleanup.syncKeyInICloudKeychain = synchronizable
        MacKeychainKeyCache.shared.updateSynchronizable(synchronizable)
    }

    func saveAnthropicAPIKey(_ key: String) { saveCloudAPIKey(key, for: .anthropic) }
    func clearAnthropicAPIKey() { clearCloudAPIKey(for: .anthropic) }
    func updateAnthropicKeychainSync(_ synchronizable: Bool) { updateCloudKeychainSync(synchronizable) }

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
        switch MacDictationAudioCapture.authorizationStatus {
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

    /// Polls what macOS has no notification for: Accessibility grants/revocations, Secure Event
    /// Input, and (when another copy owns the hotkey) whether it has quit.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                guard self.preferences.isEnabled else { continue }
                if self.lockDescriptor < 0 {
                    if self.acquireOwnership() {
                        self.log.info("Dictation hotkey ownership acquired")
                        self.enable()
                    }
                    continue
                }
                self.refreshPermissions()
                self.pruneHistoryIfDue()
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
        case .inserted, .notInserted, .failed:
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

    /// Warms the dictation engine for incoming shared-speech IPC clients, even when the global
    /// push-to-talk hotkey is turned off on this Mac.
    func warmEngineForIPC() {
        if warmTask != nil { return }
        let transcriber = transcriber
        let engine = preferences.engine
        let variant = preferences.parakeetVariant
        let locale = preferences.locale
        warmTask = Task { @MainActor [weak self] in
            let installed = await transcriber.installedParakeetVariants()
            let installedCohere = await transcriber.installedCohereVariants()
            let cohereBackends = await transcriber.installedCohereBackends()
            do {
                try await transcriber.warmUp(engine: engine, parakeetVariant: variant, locale: locale)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.installedParakeetVariants = installed
                self.installedCohereVariants = installedCohere
                self.installedCohereBackends = cohereBackends
                self.warmTask = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.installedParakeetVariants = installed
            self.installedCohereVariants = installedCohere
            self.installedCohereBackends = cohereBackends
            self.engineStatus = await transcriber.status()
            self.warmTask = nil
        }
    }

    func ipcSessionSnapshot() -> MacSharedSpeechIPCBridge.SessionSnapshot {
        #if AFTERWORD_OWNER_BUILD
        let trainingCapturing = MacTrainingCapture.shared.isCapturing
        #else
        let trainingCapturing = false
        #endif
        return MacSharedSpeechIPCBridge.SessionSnapshot(
            preferences: preferences,
            projectSymbols: projectSymbols,
            hasSelectedCloudAPIKey: hasSelectedCloudAPIKey,
            transcriber: transcriber,
            isTrainingCapturing: trainingCapturing
        )
    }

    func recordIPCDictation(
        text: String,
        rawText: String,
        formattedText: String,
        cleanedText: String,
        engineID: String,
        model: String?,
        selectedEngine: String,
        style: DictationStyle,
        cleanupOutcome: DictationCleanupOutcome,
        cleanupMs: Int,
        appBundleID: String?,
        appName: String?,
        audioDurationMs: Int,
        timings: DictationStageTimings,
        samples: [Float],
        historyAllowedAtStart: Bool,
        trainingAllowedAtStart: Bool
    ) {
        let entry = DictationHistoryEntry(
            createdAt: Date(),
            text: text,
            rawText: rawText,
            engineID: engineID,
            model: model,
            style: style,
            appBundleID: appBundleID,
            appName: appName,
            audioDurationMs: audioDurationMs,
            insertion: .accessibility,
            timings: timings
        )
        let transcription = MacDictationTranscription(
            rawText: rawText,
            engineID: engineID,
            model: model,
            audioDurationMs: audioDurationMs,
            finishMs: timings.asrMs ?? 0
        )
        record(entry, transcription: transcription, historyAllowed: historyAllowedAtStart)

        #if AFTERWORD_OWNER_BUILD
        let isPrivacyBlocked = DictationPrivacyDenyList.isDenied(
            bundleID: appBundleID,
            extraDenied: preferences.deniedCloudBundleIDs
        )
        if trainingAllowedAtStart, MacTrainingCapture.shared.isCapturing, !isPrivacyBlocked {
            var kept = TrainingDictationRecord(
                capturedAt: entry.createdAt.timeIntervalSince1970,
                source: .macPushToTalk,
                rawText: rawText
            )
            kept.selectedEngine = selectedEngine
            kept.actualEngine = TrainingDictationRecord.macActualEngine(engineID: engineID, model: model)
            kept.style = style.rawValue
            kept.audioSeconds = Double(audioDurationMs) / 1_000
            kept.sampleRate = 16_000
            kept.formattedText = formattedText
            kept.cleanedText = cleanedText
            kept.insertedText = text
            kept.cleanupStatus = cleanupOutcome.rawValue
            kept.cleanupMs = cleanupMs
            kept.delivery = "ipc"
            kept.appBundleID = appBundleID
            kept.totalMs = timings.releaseToInsertMs
            kept.levels = MacDictationDiagnosticCapture.trainingLevels(samples)
            MacTrainingCapture.shared.keep(kept, samples: samples)
        }
        #endif
    }

    private func warmEngine(force: Bool = false) {
        guard preferences.isEnabled else { return }
        if !force, warmTask != nil { return }
        let transcriber = transcriber
        let engine = preferences.engine
        let variant = preferences.parakeetVariant
        let locale = preferences.locale
        engineStatus = "Loading…"
        warmTask = Task { @MainActor [weak self] in
            let installed = await transcriber.installedParakeetVariants()
            let installedCohere = await transcriber.installedCohereVariants()
            let cohereBackends = await transcriber.installedCohereBackends()
            do {
                try await transcriber.warmUp(engine: engine, parakeetVariant: variant, locale: locale)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.installedParakeetVariants = installed
                self.installedCohereVariants = installedCohere
                self.installedCohereBackends = cohereBackends
                self.engineStatus = error.localizedDescription
                self.log.warning("Dictation engine warm-up failed: \(error.localizedDescription)")
                self.warmTask = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.installedParakeetVariants = installed
            self.installedCohereVariants = installedCohere
            self.installedCohereBackends = cohereBackends
            self.engineStatus = await transcriber.status()
            self.warmTask = nil
        }
    }

    /// The library's model list changed (download or removal): refresh, and load the selected
    /// model if it just arrived.
    func refreshInstalledModels() {
        let transcriber = transcriber
        Task { @MainActor [weak self] in
            let installed = await transcriber.installedParakeetVariants()
            let installedCohere = await transcriber.installedCohereVariants()
            let cohereBackends = await transcriber.installedCohereBackends()
            guard let self else { return }
            let previousResolved = self.resolvedEngineChoice
            let previouslyParakeet = self.installedParakeetVariants
            let previouslyCohere = self.installedCohereVariants
            let previousBackends = self.installedCohereBackends
            self.installedParakeetVariants = installed
            self.installedCohereVariants = installedCohere
            self.installedCohereBackends = cohereBackends
            let nextResolved = self.resolvedEngineChoice
            let selected = nextResolved.parakeetVariant
            if self.preferences.isEnabled, self.preferences.engine == .automatic,
               (previousResolved.engine != nextResolved.engine
                || previousResolved.parakeetVariant != nextResolved.parakeetVariant
                || (nextResolved.engine.cohereVariantID.map { previousBackends[$0] != cohereBackends[$0] } ?? false)) {
                self.warmEngine(force: true)
            } else if self.preferences.isEnabled, self.preferences.engine == .parakeet,
               installed.contains(selected), !previouslyParakeet.contains(selected) {
                self.warmEngine(force: true)
            } else if self.preferences.isEnabled,
                      let cohereVariant = self.preferences.engine.cohereVariantID,
                      installedCohere.contains(cohereVariant),
                      (!previouslyCohere.contains(cohereVariant) || previousBackends[cohereVariant] != cohereBackends[cohereVariant]) {
                self.warmEngine(force: true)
            }
        }
    }

    /// Settings wants to delete a Cohere model: release it from dictation first.
    func cohereModelWillBeRemoved(variant: String) async -> Bool {
        let affected = resolvedEngineChoice.engine.cohereVariantID == variant
        if affected {
            warmTask?.cancel()
            warmTask = nil
        }
        let released = await transcriber.releaseCohereForRemoval(variant: variant)
        if released, affected {
            engineStatus = "Not loaded"
        }
        if !released {
            log.info("Dictation is using Cohere '\(variant)'; removal refused for now")
        }
        return released
    }

    /// Settings wants to delete a Parakeet model: release it from dictation first. Returns false
    /// (removal refused) while a dictation session is using it.
    func modelWillBeRemoved(variant: String) async -> Bool {
        let affected = resolvedEngineChoice.engine == .parakeet && resolvedEngineChoice.parakeetVariant == variant
        if affected {
            warmTask?.cancel()
            warmTask = nil
        }
        let released = await transcriber.releaseForRemoval(variant: variant)
        if released, affected {
            engineStatus = "Not loaded"
        }
        if !released {
            log.info("Dictation is using Parakeet '\(variant)'; removal refused for now")
        }
        return released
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
        let effects = machine.handle(input)
        for effect in effects {
            perform(effect, at: time)
        }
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

    private func startCapture(keyDownAt: TimeInterval) {
        guard preferences.isEnabled, lockDescriptor >= 0 else { return }
        guard let sessionToken = sharedSessionLock.acquireOrReplaceHotkey() else {
            _ = machine.handle(.reset)
            isLatched = false
            log.info("Dictation hotkey skipped: shared-speech IPC session is active")
            fail("Dictation busy in another app")
            return
        }
        if let previous = capturing {
            // Shouldn't happen (the machine starts one capture at a time); never leak a microphone.
            discard(previous)
        }
        switch MacDictationAudioCapture.authorizationStatus {
        case .authorized:
            break
        case .notDetermined:
            sharedSessionLock.release(sessionToken)
            _ = machine.handle(.reset)
            fail("Allow microphone access, then try again")
            Task { @MainActor [weak self] in await self?.requestMicrophone() }
            return
        default:
            sharedSessionLock.release(sessionToken)
            _ = machine.handle(.reset)
            fail("Allow Afterword to use the microphone in System Settings → Privacy & Security")
            return
        }

        generation &+= 1
        var captureDiagSamples = diagnostics.isActive
        #if AFTERWORD_OWNER_BUILD
        // Training Capture keeps the samples too (its privacy checks run at the end).
        captureDiagSamples = captureDiagSamples || MacTrainingCapture.shared.isCapturing
        let hubEndpoint: TrainingHubEndpoint?
        if preferences.engine == .automatic,
           resolvedEngineChoice.engine != .cohere2B,
           let endpoint = MacTrainingCapture.shared.vault.localStore().hubEndpoint() {
            hubEndpoint = endpoint
            captureDiagSamples = true
            HubTranscriptionClient.shared.warmUp(endpoint: endpoint)
        } else {
            hubEndpoint = nil
        }
        #endif
        let dictation = Dictation(
            generation: generation,
            epoch: ownershipEpoch,
            preferences: preferences,
            captureDiagnosticSamples: captureDiagSamples,
            sessionLockToken: sessionToken
        )
        #if AFTERWORD_OWNER_BUILD
        dictation.hubEndpoint = hubEndpoint
        #endif
        dictation.timings.keyDown = keyDownAt
        capturing = dictation
        if finishingCount > 0 {
            // The previous dictation may still be recording its tail: end it now, so this
            // dictation's first words never go to the previous one.
            audio.endTailNow()
        }
        phaseResetTask?.cancel()
        phaseResetTask = nil
        level = 0
        isMuted = false
        partialText = nil
        listeningSince = Date()
        setPhase(.listening)
        signposter.emitEvent("Dictation start")

        // 1. Microphone first: every sample from now on is kept (buffered until the session attaches).
        let audio = audio
        let sink = dictation.sink
        let previousAudio = audioChain
        // A cold start is timed from here to its first audio (automatic keep-warm, CBT-86).
        coldStartBegan = isMicrophoneKeptWarm ? nil : .now
        dictation.audioStarted = Task { @MainActor in
            await previousAudio?.value
            do {
                // A Space held before the stream existed is honored from its first sample.
                try await audio.begin(sink: sink, muted: dictation.isMuted)
                if dictation.isMuted { audio.setMuted(true) }
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        audioChain = Task { _ = await dictation.audioStarted?.value }

        // 2. The recognition session and the key-down target, concurrently.
        let transcriber = transcriber
        let engine = dictation.preferences.engine
        let variant = dictation.preferences.parakeetVariant
        let context = MacDictationRecognitionContext(
            locale: dictation.preferences.locale,
            contextualStrings: dictation.preferences.vocabulary.recognitionHints,
            boostingTerms: dictation.preferences.vocabulary.boostingTerms(projectSymbols: projectSymbols),
            vocabularyBoostingEnabled: dictation.preferences.vocabularyBoostingEnabled
        )
        dictation.session = Task { @MainActor [weak self] in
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
        let selectionPolicy = Self.selectionReadPolicy(for: dictation.preferences)
        dictation.keyDownTarget = Task { @MainActor [weak self] in
            guard let self else { return .unknown }
            let target = await self.inserter.currentTarget(readsSelection: selectionPolicy)
            if self.capturing === dictation {
                self.targetAppName = target.appName
                let resolvedProfile = dictation.preferences.resolvedProfile(forBundleID: target.appBundleID)
                self.activeStyle = resolvedProfile.style
                // Prewarm Apple Foundation Models while the user is still speaking so cold loads
                // hide behind capture time.
                let keyDownTier = dictation.preferences.resolvedCleanupTier(
                    forBundleID: target.appBundleID,
                    windowTitle: target.windowTitle,
                    hasConfiguredCloudKey: self.hasSelectedCloudAPIKey
                )
                if keyDownTier == .localTagger {
                    // A no-op once loaded; otherwise it loads while the user speaks.
                    MacCleanupTaggerService.sharedTagger.prepare()
                }
                if !target.isSecure,
                   resolvedProfile.style != .verbatim,
                   keyDownTier == .foundationModels {
                    FoundationModelsCleanupStage.prewarm(
                        style: resolvedProfile.style,
                        vocabulary: dictation.preferences.vocabulary,
                        customMode: dictation.preferences.activeCustomMode,
                        locale: dictation.preferences.locale
                    )
                }
            }
            return target
        }

        // 3. The maximum length counts wall time (muted time included), so a lost release or a
        //    long mute can never keep the microphone open indefinitely.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(MacDictationPreferences.maxUtteranceSeconds))
            guard let self, self.capturing === dictation else { return }
            self.log.info("Dictation reached its maximum length; finishing")
            _ = self.machine.handle(.reset)
            self.isLatched = false
            self.finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
        }

        // 4. Fail fast (in the HUD) when the microphone or the engine can't start.
        Task { @MainActor [weak self] in
            if let problem = await dictation.audioStarted?.value {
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
        dictation.sink.close()
        if let token = dictation.sessionLockToken {
            dictation.sessionLockToken = nil
            sharedSessionLock.release(token)
        }
        if capturing === dictation {
            capturing = nil
            isMuted = false
            level = 0
            listeningSince = nil
            partialText = nil
        }
        let audio = audio
        let sink = dictation.sink
        let previousAudio = audioChain
        audioChain = Task { @MainActor in
            await previousAudio?.value
            // Only this dictation's stream: a newer dictation's recording is never touched.
            audio.cancel(ifSink: sink)
        }
        Task { @MainActor in
            if case .success(let session) = await dictation.session?.value {
                session.cancel()
            }
        }
    }

    private func handleAudioInterruption(_ reason: String) {
        guard capturing != nil else { return }
        log.warning("Dictation microphone interrupted: \(reason)")
        // Keep what was said: finish with the audio captured so far.
        _ = machine.handle(.reset)
        isLatched = false
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    private func handleLimitReached() {
        guard capturing != nil else { return }
        log.info("Dictation reached its maximum length; finishing")
        _ = machine.handle(.reset)
        isLatched = false
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    /// The event tap or Accessibility went away mid-dictation: the release can't arrive, so
    /// finish with what was said instead of recording on.
    private func endCaptureForLostHotkey(reason: String) {
        guard capturing != nil else { return }
        log.warning("Dictation ended early: \(reason)")
        _ = machine.handle(.reset)
        isLatched = false
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Finish: transcribe, format, insert

    private func finishCapture(keyUpAt: TimeInterval) {
        guard let dictation = capturing else { return }
        capturing = nil
        dictation.isFinishing = true
        dictation.timings.keyUp = keyUpAt
        // The app in front at the release instant (no IPC): the AX read of the release target can
        // queue behind slower reads, so it must still agree with this.
        dictation.releaseProcessID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        isLatched = false
        isMuted = false
        level = 0
        listeningSince = nil
        setPhase(.transcribing)
        finishingCount += 1

        let audio = audio
        let previousAudio = audioChain
        let captureDone = Task { @MainActor () -> MacDictationCaptureSummary? in
            await previousAudio?.value
            // The microphone never started: nothing to finish.
            if await dictation.audioStarted?.value != nil { return nil }
            let summary = await audio.finish(tailMs: dictation.preferences.effectiveTailPaddingMs)
            dictation.timings.captureEnd = ProcessInfo.processInfo.systemUptime
            return summary
        }
        audioChain = Task { _ = await captureDone.value }

        // Recognition runs concurrently; insertions commit in release order.
        let previousCommit = commitChain
        let completion = Task { @MainActor [weak self] in
            await self?.complete(dictation, captureDone: captureDone, after: previousCommit)
        }
        commitChain = Task { await completion.value }
    }

    private func complete(
        _ dictation: Dictation,
        captureDone: Task<MacDictationCaptureSummary?, Never>,
        after previousCommit: Task<Void, Never>?
    ) async {
        defer {
            finishingCount -= 1
            dictation.sink.close()
            if let token = dictation.sessionLockToken {
                dictation.sessionLockToken = nil
                sharedSessionLock.release(token)
            }
        }
        let prefs = dictation.preferences
        // The insertion target is wherever focus is at release (toggle users may click into the
        // target after starting); read it while the tail and the engine run.
        async let releaseTargetRead = inserter.currentTarget(contextLength: 0)

        // The session attaches to the sink before its task returns, so samples buffered while a
        // model was still loading are delivered before the sink closes.
        let sessionResult = await dictation.session?.value
        let summary = await captureDone.value
        dictation.sink.close()
        let diagSamples = dictation.sink.takeDiagnosticSamples()
        guard !dictation.isDiscarded else { return }
        guard case .success(let session) = sessionResult else {
            // `abort` already reported the engine error.
            return
        }

        // Resolve key-down target before starting any remote hub race (it ran while speaking, so
        // it is normally already complete at key-up) so password fields and denied apps stay local.
        let keyDownTarget = await dictation.keyDownTarget?.value ?? .unknown
        dictation.timings.asrStart = ProcessInfo.processInfo.systemUptime
        let transcription: MacDictationTranscription
        #if AFTERWORD_OWNER_BUILD
        var hubSummary: String?
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let allowHubRace = dictation.hubEndpoint != nil
            && prefs.engine == .automatic
            && !diagSamples.isEmpty
            && !keyDownTarget.isSecure
            && !MacDictationPermissions.isSecureInputActive
            && !DictationPrivacyDenyList.isDenied(bundleID: keyDownTarget.appBundleID, extraDenied: prefs.deniedCloudBundleIDs)
            && !DictationPrivacyDenyList.isDenied(bundleID: frontBundle, extraDenied: prefs.deniedCloudBundleIDs)
        if allowHubRace, let endpoint = dictation.hubEndpoint {
            let pcm = HubTranscriptionClient.encodePCM16kInt16(fromFloatSamples: diagSamples)
            let localeID = prefs.locale?.identifier
            let audioMs = Int((Double(diagSamples.count) / 16.0).rounded())
            do {
                let raced = try await HubTranscriptionRacer.race(
                    hubDeadline: HubTranscriptionClient.defaultMacDeadline,
                    hub: {
                        await HubTranscriptionClient.shared.transcribe(
                            pcm16kInt16: pcm,
                            locale: localeID,
                            endpoint: endpoint
                        )
                    },
                    local: {
                        try await session.finish()
                    }
                )
                switch raced {
                case .hub(let text, let engine, let asrMs, let totalMs):
                    session.cancel()
                    transcription = MacDictationTranscription(
                        rawText: text,
                        engineID: HubTranscriptionClient.hubCohere2BEngineID,
                        model: engine,
                        audioDurationMs: audioMs,
                        finishMs: totalMs
                    )
                    hubSummary = "hub=hit asr=\(asrMs)ms total=\(totalMs)ms"
                case .local(let localTranscription, let hubAttempt):
                    transcription = localTranscription
                    let reason = hubAttempt.missReason?.rawValue ?? "miss"
                    hubSummary = "hub=miss(\(reason)) \(hubAttempt.totalMs)ms"
                    if hubAttempt.missReason == .unauthorized {
                        _ = MacTrainingCapture.shared.vault.localStore().removeHubEndpoint()
                    }
                }
            } catch {
                log.warning("Dictation transcription failed: \(error.localizedDescription)")
                showResult(.failed(error.localizedDescription), for: dictation)
                return
            }
        } else {
            do {
                transcription = try await session.finish()
            } catch {
                log.warning("Dictation transcription failed: \(error.localizedDescription)")
                showResult(.failed(error.localizedDescription), for: dictation)
                return
            }
        }
        #else
        do {
            transcription = try await session.finish()
        } catch {
            log.warning("Dictation transcription failed: \(error.localizedDescription)")
            showResult(.failed(error.localizedDescription), for: dictation)
            return
        }
        #endif
        dictation.timings.asrEnd = ProcessInfo.processInfo.systemUptime

        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseTarget = await releaseTargetRead
        guard !raw.isEmpty else {
            log.info("Dictation produced no text (\(summary?.durationMs ?? 0) ms of audio)")
            showResult(.failed("No speech detected"), for: dictation)
            return
        }

        // Context (text around the cursor + optional selected text for Select-to-Rewrite) comes
        // from the key-down read, done while the user spoke; it only applies when the insertion
        // target is the same element.
        let sameTarget = inserter.isSameTarget(keyDownTarget, releaseTarget)
        let targetBundleID = releaseTarget.appBundleID ?? keyDownTarget.appBundleID
        let targetWindowTitle = releaseTarget.windowTitle ?? keyDownTarget.windowTitle
        let secureTarget = keyDownTarget.isSecure || releaseTarget.isSecure
        let blocksCleanup = secureTarget || keyDownTarget.isSearchOrURLField || releaseTarget.isSearchOrURLField
            || (!sameTarget && DictationPrivacyDenyList.isDenied(
                bundleID: keyDownTarget.appBundleID, extraDenied: prefs.deniedCloudBundleIDs
            ))
        // Select-to-Rewrite only when opted in, never into a secure target, and never in a
        // terminal-style profile (a highlighted selection there is scrollback; the dictation is
        // inserted literally instead of rewriting it).
        let editModeAllowed = Self.allowsEditMode(
            prefs,
            bundleID: targetBundleID,
            isSecure: blocksCleanup
        )
        let selectedForEdit: String? = (sameTarget && editModeAllowed)
            ? keyDownTarget.selectedText
            : nil
        let hasSelection = selectedForEdit?.contains { !$0.isWhitespace } == true
        let cleanupResolution = MacDictationCleanupFactory.resolve(
            preferences: prefs,
            targetBundleID: targetBundleID,
            targetWindowTitle: targetWindowTitle,
            isSecure: blocksCleanup,
            hasSelectionForEdit: hasSelection,
            hasConfiguredCloudKey: hasSelectedCloudAPIKey,
            log: log
        )
        if cleanupResolution.usesCloud && !hasSelectedCloudAPIKey {
            log.warning("Cloud cleanup skipped: no \(prefs.cloudCleanup.model.provider.displayName) API key saved in Keychain")
        }
        isCloudCleanupActive = cleanupResolution.usesCloud && hasSelectedCloudAPIKey
        isEditModeActive = hasSelection && cleanupResolution.stage != nil
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: raw,
                appBundleID: targetBundleID,
                textBefore: sameTarget && !blocksCleanup ? keyDownTarget.textBefore : nil,
                textAfter: sameTarget && !blocksCleanup ? keyDownTarget.textAfter : nil,
                selectedText: hasSelection ? selectedForEdit : nil,
                isSecureTarget: secureTarget,
                preferences: prefs,
                projectSymbols: projectSymbols,
                isWord: Self.continuationWordChecker(for: prefs),
                applyCleanupGuards: true
            ),
            cleanup: cleanupResolution.stage,
            cleanupDeadline: cleanupResolution.deadline
        )
        isEditModeActive = false
        isCloudCleanupActive = Self.cloudCleanupCanRun(
            preferences: prefs,
            configuredProviders: configuredCloudProviders
        )
        dictation.timings.formatEnd = ProcessInfo.processInfo.systemUptime
        activeStyle = output.style

        if output.selectionRewriteFailed {
            showResult(.failed("Rewrite failed, selection unchanged"), for: dictation)
            return
        }
        let text = output.insertionText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showResult(.failed("No speech detected"), for: dictation)
            return
        }

        // Never into a password field (or while secure input is on), and never remembered.
        if releaseTarget.isSecure || keyDownTarget.isSecure && sameTarget {
            log.info("Dictation not inserted: secure input")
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

        // Focus moved since release (the AX read disagrees with the app in front at the release
        // instant), or the target is Afterword's own menu/settings: keep it for Paste Last
        // instead of typing into the wrong place. The inserter re-checks the target right before
        // writing.
        let ownApp = releaseTarget.processID == ProcessInfo.processInfo.processIdentifier
        // A panel that takes focus without activating (Spotlight, Raycast) has a focused element in
        // its own process while another app is frontmost; that is still the target when the
        // dictation also started there.
        let movedDuringRead = dictation.releaseProcessID != nil
            && releaseTarget.processID != dictation.releaseProcessID
            && releaseTarget.processID != keyDownTarget.processID
        var insertion: DictationHistoryEntry.Insertion = .notInserted
        var resultPhase: Phase
        if ownApp || movedDuringRead {
            log.info("Dictation not inserted: focus changed before insertion")
            resultPhase = .notInserted("Focus changed — press \(pasteLastShortcutDisplay) to paste")
        } else {
            do {
                let outcome = try await inserter.insert(
                    text, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard,
                    expectedTarget: releaseTarget
                )
                dictation.timings.insertEnd = ProcessInfo.processInfo.systemUptime
                insertion = outcome == .accessibility ? .accessibility : .paste
                resultPhase = .inserted(outcome)
            } catch MacTextInserter.InsertionError.secureField {
                // Focus reached a password field (or secure input came on) after the checks above:
                // nothing inserted, nothing remembered.
                log.info("Dictation not inserted: secure input at insertion")
                showResult(.notInserted(Self.secureMessage), for: dictation)
                return
            } catch MacTextInserter.InsertionError.focusChanged {
                log.info("Dictation not inserted: focus changed before insertion")
                resultPhase = .notInserted("Focus changed — press \(pasteLastShortcutDisplay) to paste")
            } catch {
                log.warning("Dictation insertion failed: \(error.localizedDescription)")
                resultPhase = .notInserted("\(error.localizedDescription) — press \(pasteLastShortcutDisplay) to paste")
            }
        }

        let timings = dictation.timings
        let entry = DictationHistoryEntry(
            createdAt: Date(),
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
        )
        record(entry, transcription: transcription, historyAllowed: dictation.preferences.historyEnabled)
        let isPrivacyBlocked = releaseTarget.isSecure
            || (keyDownTarget.isSecure && sameTarget)
            || DictationPrivacyDenyList.isDenied(bundleID: targetBundleID, extraDenied: prefs.deniedCloudBundleIDs)
        #if AFTERWORD_OWNER_BUILD
        // Training Capture: only a dictation that went in, into the same non-secure target it
        // started in, outside the privacy deny list.
        if MacTrainingCapture.shared.isCapturing, !isPrivacyBlocked, sameTarget, !keyDownTarget.isSecure,
           insertion != .notInserted {
            var kept = TrainingDictationRecord(capturedAt: entry.createdAt.timeIntervalSince1970, source: .macPushToTalk, rawText: raw)
            kept.selectedEngine = prefs.engine.rawValue
            kept.actualEngine = TrainingDictationRecord.macActualEngine(engineID: transcription.engineID, model: transcription.model)
            kept.style = output.style.rawValue
            kept.audioSeconds = Double(transcription.audioDurationMs) / 1_000
            kept.sampleRate = 16_000
            kept.formattedText = output.formattedText
            kept.cleanedText = output.cleanedText
            kept.insertedText = output.insertionText
            kept.cleanupStatus = output.cleanup.rawValue
            kept.cleanupMs = output.cleanupMs
            kept.delivery = insertion.rawValue
            kept.appBundleID = releaseTarget.appBundleID
            kept.totalMs = timings.releaseToInsertMs
            kept.levels = MacDictationDiagnosticCapture.trainingLevels(diagSamples)
            MacTrainingCapture.shared.keep(kept, samples: diagSamples)
        }
        #endif
        if diagnostics.isActive, !isPrivacyBlocked {
            let diagnosticsStore = diagnostics
            let recordID = UUID().uuidString
            let selectedChoice = prefs.engine.rawValue
            let actualEngine = transcription.engineID
            let modelName = transcription.model
            let styleName = output.style.rawValue
            let bundleID = releaseTarget.appBundleID
            let audioMs = transcription.audioDurationMs
            let formattedText = output.formattedText
            let finalText = entry.text
            let cleanupStatus = output.cleanup.rawValue
            let insertionName = insertion.rawValue
            let timingText = timings.summary
            Task.detached(priority: .utility) { [weak self] in
                diagnosticsStore.recordDictation(
                    id: recordID,
                    selectedEngine: selectedChoice,
                    actualEngine: actualEngine,
                    model: modelName,
                    style: styleName,
                    appBundleID: bundleID,
                    audioDurationMs: audioMs,
                    samples: diagSamples,
                    rawText: raw,
                    formattedText: formattedText,
                    cleanedText: finalText,
                    cleanupStatus: cleanupStatus,
                    insertion: insertionName,
                    timingSummary: timingText
                )
                await MainActor.run { self?.refreshDiagnosticsSummary() }
            }
        }
        #if AFTERWORD_OWNER_BUILD
        let hubSuffix = hubSummary.map { ", \($0)" } ?? ""
        #else
        let hubSuffix = ""
        #endif
        log.info("Dictation \(insertion.rawValue) into \(releaseTarget.appBundleID ?? "unknown app"): \(text.count) chars, audio \(transcription.audioDurationMs) ms, \(timings.summary), cleanup \(output.cleanup.rawValue)\(hubSuffix)")
        signposter.emitEvent("Dictation done", "\(timings.summary, privacy: .public)")
        lastResult = LastResult(
            text: entry.text,
            appName: releaseTarget.appName,
            outcome: insertion,
            timingSummary: timings.summary
        )
        showResult(resultPhase, for: dictation)
    }

    private func record(_ entry: DictationHistoryEntry, transcription: MacDictationTranscription, historyAllowed: Bool) {
        lastDictation = entry
        if let releaseToInsert = entry.timings.releaseToInsertMs {
            latency.record(DictationLatencySample(
                date: entry.createdAt,
                releaseToInsertMs: releaseToInsert,
                asrMs: entry.timings.asrMs ?? transcription.finishMs,
                audioDurationMs: entry.audioDurationMs,
                engineID: entry.engineID
            ))
            saveLatency()
        }
        // History must have been on when the dictation started and still be on now.
        guard historyAllowed, preferences.historyEnabled else { return }
        history.add(entry, now: Date(), retention: preferences.historyRetention)
        saveHistory()
    }

    /// Shows a dictation's result, unless a newer dictation is already on screen.
    private func showResult(_ result: Phase, for dictation: Dictation) {
        guard capturing == nil, !dictation.isDiscarded else { return }
        if finishingCount > 1, case .failed = result {
            // Another dictation is still finishing; its result will show.
            return
        }
        partialText = nil
        setPhase(result)
        if case .inserted = result {
            scheduleIdle(after: .milliseconds(1_500))
        } else {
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

    /// Menu bar button: start a latched dictation, or finish the current one.
    func toggleDictationFromMenu() {
        let now = ProcessInfo.processInfo.systemUptime
        if capturing != nil {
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
        guard let entry = lastDictation ?? history.last else {
            fail("Nothing to paste yet")
            return
        }
        paste(entry)
    }

    func paste(_ entry: DictationHistoryEntry) {
        let text = entry.text
        guard !text.isEmpty else { return }
        let prefs = preferences
        Task { @MainActor [weak self] in
            guard let self else { return }
            let target = await self.inserter.currentTarget(contextLength: 0)
            if target.isSecure {
                self.fail(Self.secureMessage)
                return
            }
            if target.processID == ProcessInfo.processInfo.processIdentifier {
                // Afterword's own window or menu is focused: put it on the clipboard instead.
                self.copy(entry)
                return
            }
            // A terminal gets one line here too (a pasted newline could run a command).
            let pasted = prefs.flattensNewlines(forBundleID: target.appBundleID)
                ? DictationPipeline.flattenedToOneLine(text) : text
            do {
                let outcome = try await self.inserter.insert(
                    pasted, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard,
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
        let snapshot = history
        let url = historyURL
        let log = log
        let previous = historySaveTask
        historySaveTask = Task.detached(priority: .utility) {
            await previous?.value
            do {
                try snapshot.save(to: url)
            } catch {
                log.error("Failed saving dictation history: \(error.localizedDescription)")
            }
        }
    }

    private func saveLatency() {
        guard ownsPersistedDictationState else { return }
        let snapshot = latency
        let url = latencyURL
        let previous = latencySaveTask
        latencySaveTask = Task.detached(priority: .utility) {
            await previous?.value
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// The Dictation folder is owner-only (it holds text history).
    private static func createPrivateDirectory(_ url: URL) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func loadLatency(from url: URL) -> DictationLatencyStats {
        guard let data = try? Data(contentsOf: url),
              let stats = try? JSONDecoder().decode(DictationLatencyStats.self, from: data) else {
            return DictationLatencyStats()
        }
        return stats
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
            if snapshot.symbols.isEmpty {
                synced.removeValue(forKey: snapshot.hostID)
            } else {
                synced[snapshot.hostID] = snapshot
            }
        case .removed(let hostID):
            synced.removeValue(forKey: hostID)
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
        guard changed || warmBoosterIfUnchanged else { return }
        if preferences.isEnabled, preferences.vocabularyBoostingEnabled, boosterServesEngine {
            let terms = preferences.vocabulary.boostingTerms(projectSymbols: combined)
            let booster = vocabularyBooster
            Task.detached(priority: .utility) { await booster.warmUp(terms: terms) }
        }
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
        let log = log
        Task.detached(priority: .utility) {
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(snapshots).write(to: url, options: [.atomic])
            } catch {
                log.error("Failed saving synced project symbols: \(error.localizedDescription)")
            }
        }
    }

    private static func loadSyncedProjectSymbols(from url: URL) -> [String: DictationProjectSymbols] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let snapshots = try? decoder.decode([DictationProjectSymbols].self, from: data) else { return [:] }
        var byHost: [String: DictationProjectSymbols] = [:]
        for snapshot in snapshots {
            // Re-sanitized on load: the file is only ever bounded identifier names.
            let clean = DictationProjectSymbols(
                hostID: snapshot.hostID,
                hostLabel: snapshot.hostLabel,
                symbols: snapshot.symbols,
                updatedAt: snapshot.updatedAt
            )
            guard !clean.symbols.isEmpty else { continue }
            byHost[clean.hostID] = clean
        }
        return byHost
    }

    /// This Mac's computer name ("M5 Hub") for the synced record's display label.
    static var hostLabel: String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        return "Mac"
    }

    func downloadVocabularyBoostModel() async {
        guard !isDownloadingVocabularyBoost else { return }
        vocabularyBoostError = nil
        isDownloadingVocabularyBoost = true
        vocabularyBoostDownloadProgress = 0
        defer {
            isDownloadingVocabularyBoost = false
            vocabularyBoostDownloadProgress = 0
            isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
        }
        do {
            try await vocabularyBooster.downloadModel { [weak self] fraction in
                Task { @MainActor [weak self] in
                    self?.vocabularyBoostDownloadProgress = fraction
                }
            }
            isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
            // Automatic (CBT-86): an installed booster is on.
            if preferences.vocabularyBoostingEnabled != isVocabularyBoostInstalled {
                preferences.vocabularyBoostingEnabled = isVocabularyBoostInstalled
            }
            if preferences.vocabularyBoostingEnabled, boosterServesEngine {
                let terms = preferences.vocabulary.boostingTerms(projectSymbols: projectSymbols)
                await vocabularyBooster.warmUp(terms: terms)
            }
        } catch {
            vocabularyBoostError = "Download failed: \(error.localizedDescription)"
            log.error("Vocabulary boosting CTC model download failed: \(error)")
        }
    }

    func removeVocabularyBoostModel() async {
        vocabularyBoostError = nil
        do {
            try await vocabularyBooster.removeModel()
            isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
            if preferences.vocabularyBoostingEnabled != isVocabularyBoostInstalled {
                preferences.vocabularyBoostingEnabled = isVocabularyBoostInstalled
            }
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

    // MARK: - Preferences

    private func preferencesDidChange(from oldValue: MacDictationPreferences) {
        guard preferences != oldValue else { return }
        preferences.save(to: defaults)
        if preferences.vocabulary != oldValue.vocabulary {
            mirrorSharedSpeechVocabulary()
        }
        if !isApplyingSyncedLedger,
           preferences.vocabulary != oldValue.vocabulary || preferences.appProfiles != oldValue.appProfiles {
            onSyncedPreferencesChanged?()
        }
        if preferences.pinnedProjectPaths != oldValue.pinnedProjectPaths {
            rescanPinnedProjects()
        }
        if preferences.vocabularyBoostingEnabled != oldValue.vocabularyBoostingEnabled
            || preferences.vocabulary != oldValue.vocabulary {
            isVocabularyBoostInstalled = vocabularyBooster.isInstalled()
            if preferences.vocabularyBoostingEnabled && isVocabularyBoostInstalled && boosterServesEngine {
                let terms = preferences.vocabulary.boostingTerms(projectSymbols: projectSymbols)
                let booster = vocabularyBooster
                Task.detached(priority: .utility) { await booster.warmUp(terms: terms) }
            }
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
    /// Automated cross-app checks (G1 insertion matrix). Only in DEBUG builds and only when the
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
            debugLogStatus(jsonOut: info["out"])
        case "ax-read":
            let outPath = info["out"] ?? "/tmp/afterword-debug-ax.json"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let target = await self.inserter.currentTarget(contextLength: 4000)
                var axValue: String?
                if let el = target.element {
                    var raw: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &raw) == .success {
                        axValue = raw as? String
                    }
                }
                let payload: [String: Any] = [
                    "bundleID": target.appBundleID ?? "",
                    "appName": target.appName ?? "",
                    "windowTitle": target.windowTitle ?? "",
                    "isSecure": target.isSecure,
                    "value": axValue ?? "",
                    "textBefore": target.textBefore ?? "",
                    "textAfter": target.textAfter ?? "",
                    "selectedText": target.selectedText ?? "",
                ]
                if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
                }
            }
        case "copy-all":
            debugPostKey(keyCode: 0, flags: .maskCommand) // ⌘A
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                self.debugPostKey(keyCode: 8, flags: .maskCommand) // ⌘C
            }
        case "clear-all":
            debugPostKey(keyCode: 0, flags: .maskCommand) // ⌘A
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                self.debugPostKey(keyCode: 51, flags: []) // Delete (never Return)
            }
        case "key":
            // Safe allow-list only (explicitly refuses Return/Enter 36/76).
            if let code = info["code"].flatMap(UInt16.init),
               [0, 8, 13, 45, 48, 51, 53, 125].contains(Int(code)) {
                var flags: CGEventFlags = []
                if info["cmd"] == "1" { flags.insert(.maskCommand) }
                if info["shift"] == "1" { flags.insert(.maskShift) }
                debugPostKey(keyCode: CGKeyCode(code), flags: flags)
            }
        case "click-window-center":
            if let bundleID = info["bundleID"],
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                app.activate(options: [.activateAllWindows])
                let pid = app.processIdentifier
                let yRatio = info["yRatio"].flatMap(Double.init) ?? 0.5
                let xRatio = info["xRatio"].flatMap(Double.init) ?? 0.5
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    if let rect = self.debugFrontWindowBounds(forPID: pid) {
                        let pt = CGPoint(x: rect.minX + rect.width * xRatio, y: rect.minY + rect.height * yRatio)
                        self.debugPostClick(at: pt)
                    }
                }
            }
        default:
            log.warning("Dictation DEBUG: unknown command '\(command)'")
        }
    }

    /// One state line for scripted checks (never any dictated text).
    private func debugLogStatus(jsonOut: String? = nil) {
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
        if let jsonOut {
            let payload: [String: Any] = [
                "phase": "\(phase)",
                "capturing": capturing != nil,
                "micStreaming": audio.isCapturing,
                "finishing": finishingCount,
                "hotkey": isHotkeyActive,
                "owner": lockDescriptor >= 0,
                "ownership": ownershipProblem ?? "",
                "accessibility": permissions.accessibility,
                "mic": micStatus,
                "secureInput": permissions.secureInputActive,
                "engine": preferences.engine.rawValue,
                "parakeetVariant": preferences.parakeetVariant,
                "engineStatus": engineStatus,
                "historyCount": history.entries.count,
                "latencySamples": latency.count,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: jsonOut), options: .atomic)
            }
        }
    }

    private func debugPostKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard keyCode != 36, keyCode != 76 else { return } // Never Return/Enter
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            ev.flags = flags
            ev.setIntegerValueField(.eventSourceUserData, value: MacHotkeyMonitor.syntheticEventUserData)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func debugPostClick(at point: CGPoint) {
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, CGEventType.leftMouseUp] {
            guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { continue }
            ev.setIntegerValueField(.eventSourceUserData, value: MacHotkeyMonitor.syntheticEventUserData)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func debugFrontWindowBounds(forPID pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            if CGRectMakeWithDictionaryRepresentation(boundsDict, &rect), rect.width >= 200, rect.height >= 150 {
                return rect
            }
        }
        return nil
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

    /// Drives the published HUD state for snapshots and previews only.
    func debugSetPreviewState(
        phase: Phase,
        level: Float = 0.5,
        isMuted: Bool = false,
        isLatched: Bool = false,
        partialText: String? = nil,
        targetAppName: String? = "Notes"
    ) {
        self.phase = phase
        self.level = level
        self.isMuted = isMuted
        self.isLatched = isLatched
        self.partialText = partialText
        self.targetAppName = targetAppName
        self.listeningSince = phase == .listening ? Date().addingTimeInterval(-4) : nil
    }
    #endif
}

// MARK: - One dictation

@MainActor
private final class Dictation {
    enum SessionFailure: Error {
        case cancelled
        case engine(String)
    }

    let generation: UInt64
    /// `ownershipEpoch` at the key press.
    let epoch: UInt64
    /// Preferences as of the key press (a Settings change mid-dictation applies to the next one).
    let preferences: MacDictationPreferences
    /// The frontmost app's process at the release instant.
    var releaseProcessID: pid_t?
    var sessionLockToken: SharedSpeechSessionLock.Token?
    let sink: DictationForwardingSink
    var timings = DictationStageTimings()
    var isMuted = false
    var isFinishing = false
    var isDiscarded = false
    /// nil on success, else why the microphone couldn't start.
    var audioStarted: Task<String?, Never>?
    var session: Task<Result<any MacDictationRecognitionSession, SessionFailure>, Never>?
    var keyDownTarget: Task<MacDictationTarget, Never>?
    #if AFTERWORD_OWNER_BUILD
    var hubEndpoint: TrainingHubEndpoint?
    #endif

    init(
        generation: UInt64,
        epoch: UInt64,
        preferences: MacDictationPreferences,
        captureDiagnosticSamples: Bool = false,
        sessionLockToken: SharedSpeechSessionLock.Token? = nil
    ) {
        self.generation = generation
        self.epoch = epoch
        self.preferences = preferences
        self.sessionLockToken = sessionLockToken
        self.sink = DictationForwardingSink(captureDiagnosticSamples: captureDiagnosticSamples)
    }
}

/// Receives microphone samples from the first buffer on, holding them until the recognition
/// session exists, then forwarding in order. Called on the audio thread; never blocks for long.
final class DictationForwardingSink: MacDictationSampleSink, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var pending: [Float] = []
    private var diagnosticSamples: [Float] = []
    private let captureDiagnosticSamples: Bool
    private var target: (any MacDictationRecognitionSession)?
    private var isClosed = false
    /// The pre-attach buffer holds up to a whole dictation (the session normally attaches within
    /// milliseconds, but a cold model load must not silently drop audio).
    private let maxPendingSamples = Int(16_000 * MacDictationPreferences.maxUtteranceSeconds)

    init(captureDiagnosticSamples: Bool = false) {
        self.captureDiagnosticSamples = captureDiagnosticSamples
    }

    func append(_ samples: [Float]) {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        if captureDiagnosticSamples, diagnosticSamples.count + samples.count <= maxPendingSamples {
            diagnosticSamples.append(contentsOf: samples)
        }
        if let target {
            lock.unlock()
            target.append(samples)
            return
        }
        if pending.count + samples.count <= maxPendingSamples {
            pending.append(contentsOf: samples)
        }
        lock.unlock()
    }

    /// Returns and clears captured 16 kHz samples when opt-in diagnostics were enabled for this dictation.
    func takeDiagnosticSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let out = diagnosticSamples
        diagnosticSamples = []
        return out
    }

    /// Flushes the buffered samples into `session` (in order) and forwards from then on.
    func attach(_ session: any MacDictationRecognitionSession) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, target == nil else { return }
        if !pending.isEmpty {
            session.append(pending)
            pending = []
        }
        target = session
    }

    /// Drops everything from now on.
    func close() {
        lock.lock()
        isClosed = true
        pending = []
        target = nil
        lock.unlock()
    }
}

// MARK: - Opt-In Local Mac Dictation Diagnostics

/// Off-by-default, 7-day-expiring, local-only diagnostic capture for Mac push-to-talk dictation.
/// Never syncs, never writes to `AppLog`, and never captures secure inputs or privacy-denied apps.
final class MacDictationDiagnosticCapture: @unchecked Sendable {
    struct Summary: Equatable, Sendable {
        var isEnabled: Bool
        var saveAudio: Bool
        var expiresAt: Date?
        var logBytes: Int64
        var audioFileCount: Int
        var audioBytes: Int64

        var totalBytes: Int64 { logBytes + audioBytes }

        static let empty = Summary(
            isEnabled: false, saveAudio: true, expiresAt: nil,
            logBytes: 0, audioFileCount: 0, audioBytes: 0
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

    var expiresAt: Date? {
        guard isActive else { return nil }
        let raw = defaults.double(forKey: Key.expiresAt)
        return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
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

    func recordDictation(
        id: String,
        selectedEngine: String,
        actualEngine: String,
        model: String?,
        style: String,
        appBundleID: String?,
        audioDurationMs: Int,
        samples: [Float],
        rawText: String,
        formattedText: String,
        cleanedText: String,
        cleanupStatus: String,
        insertion: String,
        timingSummary: String
    ) {
        guard isActive else { return }
        let levels = Self.measureLevels(samples)
        let shouldSaveWAV = savesAudio && !samples.isEmpty
        queue.sync {
            let fm = FileManager.default
            try? fm.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
            Self.excludeFromBackup(self.rootDirectory)
            var wavName: String?
            if shouldSaveWAV {
                let audioDir = self.rootDirectory.appendingPathComponent("audio", isDirectory: true)
                try? fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                Self.excludeFromBackup(audioDir)
                let fileName = "\(id).wav"
                let wavURL = audioDir.appendingPathComponent(fileName)
                if Self.writeInt16WAV(samples: samples, sampleRate: 16_000, to: wavURL) {
                    Self.excludeFromBackup(wavURL)
                    wavName = fileName
                    Self.pruneAudioRing(in: audioDir)
                }
            }
            let record = Record(
                id: id,
                timestamp: Date().timeIntervalSince1970,
                selectedEngine: selectedEngine,
                actualEngine: actualEngine,
                model: model,
                style: style,
                appBundleID: appBundleID,
                audioDurationMs: audioDurationMs,
                levels: levels,
                rawText: rawText,
                formattedText: formattedText,
                cleanedText: cleanedText,
                cleanupStatus: cleanupStatus,
                insertion: insertion,
                timingSummary: timingSummary,
                wavFile: wavName
            )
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
            expiresAt: expiresAt,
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
        var peak: Float = 0
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buf.count))
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(buf.count))
        }
        let frameSize = 320 // 20 ms at 16 kHz
        var frameDBs: [Double] = []
        frameDBs.reserveCapacity(samples.count / frameSize + 1)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset + frameSize <= buf.count {
                var frameRMS: Float = 0
                vDSP_rmsqv(base.advanced(by: offset), 1, &frameRMS, vDSP_Length(frameSize))
                frameDBs.append(dBFS(Double(frameRMS)))
                offset += frameSize
            }
        }
        frameDBs.sort()
        let floorIdx = frameDBs.isEmpty ? 0 : min(frameDBs.count - 1, Int(Double(frameDBs.count) * 0.10))
        let activeIdx = frameDBs.isEmpty ? 0 : min(frameDBs.count - 1, Int(Double(frameDBs.count) * 0.90))
        return AudioLevels(
            peakDBFS: round2(dBFS(Double(peak))),
            rmsDBFS: round2(dBFS(Double(rms))),
            activeP90DBFS: frameDBs.isEmpty ? round2(dBFS(Double(rms))) : round2(frameDBs[activeIdx]),
            noiseFloorDBFS: frameDBs.isEmpty ? -120 : round2(frameDBs[floorIdx])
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

    private static func dBFS(_ amplitude: Double) -> Double {
        guard amplitude.isFinite, amplitude > 1e-6 else { return -120 }
        return max(-120, 20 * log10(amplitude))
    }

    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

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
