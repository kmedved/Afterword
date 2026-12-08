#if os(macOS)
import AfterwordCore
import AppKit
import AVFoundation
import Combine
import Foundation
import os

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
    @Published private(set) var lastResult: LastResult?
    /// Whether the event tap is live.
    @Published private(set) var isHotkeyActive = false
    @Published private(set) var isPasteLastShortcutRegistered = false

    /// Changing any preference applies it live and saves it.
    @Published var preferences = MacDictationPreferences() {
        didSet { preferencesDidChange(from: oldValue) }
    }

    let log: AppLog

    private let defaults: UserDefaults
    private let directoryURL: URL
    private let historyURL: URL
    private let latencyURL: URL
    private let lockURL: URL
    private let audio: MacDictationAudioCapture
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
    /// Started from the menu bar rather than the hotkey (the machine is idle meanwhile).
    private var isMenuDictation = false
    /// Paste Last works even with history off.
    private var lastEntry: DictationHistoryEntry?
    private var historySaveTask: Task<Void, Never>?

    init(rootURL: URL, parakeetModelsRootURL: URL, defaults: UserDefaults, log: AppLog) {
        self.log = log
        self.defaults = defaults
        let directory = rootURL.appendingPathComponent("Dictation", isDirectory: true)
        self.directoryURL = directory
        self.historyURL = directory.appendingPathComponent("History.json")
        self.latencyURL = directory.appendingPathComponent("Latency.json")
        self.lockURL = directory.appendingPathComponent("hotkey.lock")
        let preferences = MacDictationPreferences.load(from: defaults)
        self.preferences = preferences
        self.machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
        self.audio = MacDictationAudioCapture(log: log)
        self.transcriber = MacDictationTranscriber(parakeetModelsRootURL: parakeetModelsRootURL, log: log)
        self.inserter = MacTextInserter(log: log)
        self.monitor = MacHotkeyMonitor(hotkey: preferences.hotkey, log: log)
        self.activeStyle = preferences.style

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var history = DictationHistory.load(from: historyURL)
        history.prune(now: Date(), retention: preferences.historyRetention)
        self.history = history
        self.lastEntry = history.last
        self.latency = Self.loadLatency(from: latencyURL)
    }

    /// Short engine name for the HUD ("Fluid Speech Pro", "Apple Speech").
    var engineDisplayName: String {
        switch preferences.engine {
        case .appleSpeech:
            return "Apple Speech"
        case .parakeet:
            let name = ParakeetModelCatalog.preset(for: preferences.parakeetVariant)?.displayName ?? preferences.parakeetVariant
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
        applyEnabledState()
        #if DEBUG
        installDebugTriggerIfRequested()
        #endif
    }

    /// Tears everything down (app quitting).
    func shutdown() {
        disable()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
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
            self.refreshPermissions()
        }
        audio.onLevel = { [weak self] level in
            self?.level = level
        }
        audio.onInterruption = { [weak self] reason in
            self?.handleAudioInterruption(reason)
        }
        audio.onLimitReached = { [weak self] in
            self?.handleLimitReached()
        }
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
        refreshPermissions()
        audio.setKeepWarm(preferences.keepMicrophoneWarm)
        audio.setPreferBuiltInMicWithBluetooth(preferences.preferBuiltInMicWithBluetooth)
        audio.prepare()
        updatePasteLastShortcut()
        startHotkeyIfPossible()
        warmEngine()
        startPolling()
    }

    private func disable() {
        cancelCapture(reason: "dictation turned off")
        stopHotkey()
        pasteLastShortcut?.unregister()
        pasteLastShortcut = nil
        isPasteLastShortcutRegistered = false
        pollTask?.cancel()
        pollTask = nil
        warmTask?.cancel()
        warmTask = nil
        audio.shutdown()
        let transcriber = transcriber
        Task { await transcriber.unload() }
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
            ownershipProblem = "Couldn't open the dictation lock (\(String(cString: strerror(errno))))"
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

    private func releaseOwnership() {
        guard lockDescriptor >= 0 else { return }
        _ = flock(lockDescriptor, LOCK_UN)
        close(lockDescriptor)
        lockDescriptor = -1
    }

    // MARK: - Permissions and the hotkey

    func refreshPermissions() {
        let state = PermissionState(
            accessibility: MacDictationPermissions.isAccessibilityTrusted,
            microphone: MacDictationAudioCapture.authorizationStatus,
            secureInputActive: MacDictationPermissions.isSecureInputActive,
            needsInputMonitoring: isHotkeyActive && !monitor.receivesKeyEvents
                && !MacDictationPermissions.isInputMonitoringGranted
        )
        if state != permissions {
            permissions = state
        }
        guard preferences.isEnabled, lockDescriptor >= 0 else { return }
        if state.accessibility {
            startHotkeyIfPossible()
        } else if isHotkeyActive {
            // Permission revoked while running.
            stopHotkey()
        }
        updateIdlePhase()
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
            }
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
            do {
                try await transcriber.warmUp(engine: engine, parakeetVariant: variant, locale: locale)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.installedParakeetVariants = installed
                self.engineStatus = error.localizedDescription
                self.log.warning("Dictation engine warm-up failed: \(error.localizedDescription)")
                self.warmTask = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.installedParakeetVariants = installed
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
            guard let self else { return }
            let previously = self.installedParakeetVariants
            self.installedParakeetVariants = installed
            let selected = self.preferences.parakeetVariant
            if self.preferences.isEnabled, self.preferences.engine == .parakeet,
               installed.contains(selected), !previously.contains(selected) {
                self.warmEngine(force: true)
            }
        }
    }

    /// Settings removed a Parakeet model: unload it from dictation first.
    func modelWillBeRemoved(variant: String) async {
        guard preferences.parakeetVariant == variant else { return }
        warmTask?.cancel()
        warmTask = nil
        await transcriber.unload()
        engineStatus = "Not loaded"
    }

    // MARK: - Key events (called synchronously inside the event tap; keep it quick)

    private func handleKeyEvent(_ event: MacHotkeyMonitor.Event, at time: TimeInterval) -> Bool {
        if isMenuDictation {
            return handleKeyEventDuringMenuDictation(event, at: time)
        }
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
        case .spaceDown, .spaceUp:
            return consumedSpaceBefore || machine.consumesSpace
        case .escapeDown:
            return consumedEscapeBefore
        case .hotkeyDown, .hotkeyUp, .otherKeyDown:
            return false
        }
    }

    private func handleKeyEventDuringMenuDictation(_ event: MacHotkeyMonitor.Event, at time: TimeInterval) -> Bool {
        switch event {
        case .hotkeyDown:
            // The hotkey ends a dictation started from the menu (its release then does nothing).
            isMenuDictation = false
            machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
            finishCapture(keyUpAt: time)
            _ = machine.handle(.hotkeyDown(at: time))
            _ = machine.handle(.reset)
            return false
        case .escapeDown:
            isMenuDictation = false
            cancelCapture(reason: "Escape")
            return true
        case .hotkeyUp, .otherKeyDown, .spaceDown, .spaceUp:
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
        if let previous = capturing {
            // Shouldn't happen (the machine starts one capture at a time); never leak a microphone.
            discard(previous)
        }
        switch MacDictationAudioCapture.authorizationStatus {
        case .authorized:
            break
        case .notDetermined:
            _ = machine.handle(.reset)
            fail("Allow microphone access, then try again")
            Task { @MainActor [weak self] in await self?.requestMicrophone() }
            return
        default:
            _ = machine.handle(.reset)
            fail("Allow Afterword to use the microphone in System Settings → Privacy & Security")
            return
        }

        generation &+= 1
        let dictation = Dictation(generation: generation, preferences: preferences)
        dictation.timings.keyDown = keyDownAt
        capturing = dictation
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
        dictation.audioStarted = Task { @MainActor in
            await previousAudio?.value
            do {
                try await audio.begin(sink: sink)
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
            contextualStrings: dictation.preferences.vocabulary.recognitionHints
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
        dictation.keyDownTarget = Task { @MainActor [weak self] in
            guard let self else { return .unknown }
            let target = await self.inserter.currentTarget()
            if self.capturing === dictation {
                self.targetAppName = target.appName
                self.activeStyle = dictation.preferences.resolvedProfile(forBundleID: target.appBundleID).style
            }
            return target
        }

        // 3. Fail fast (in the HUD) when the microphone or the engine can't start.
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
                guard let self, self.capturing === dictation || dictation.isFinishing else { return }
                guard !dictation.isDiscarded else { return }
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
        fail(message)
    }

    private func cancelCapture(reason: String) {
        guard let dictation = capturing else { return }
        log.info("Dictation cancelled (\(reason))")
        discard(dictation)
        isLatched = false
        isMenuDictation = false
        setPhase(restingPhase())
    }

    /// Stops the microphone and session for `dictation` and forgets it.
    private func discard(_ dictation: Dictation) {
        dictation.isDiscarded = true
        dictation.sink.close()
        if capturing === dictation {
            capturing = nil
            isMuted = false
            level = 0
            listeningSince = nil
            partialText = nil
        }
        let audio = audio
        let previousAudio = audioChain
        audioChain = Task { @MainActor in
            await previousAudio?.value
            audio.cancel()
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
        isMenuDictation = false
        isLatched = false
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    private func handleLimitReached() {
        guard capturing != nil else { return }
        log.info("Dictation reached its maximum length; finishing")
        _ = machine.handle(.reset)
        isMenuDictation = false
        isLatched = false
        finishCapture(keyUpAt: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Finish: transcribe, format, insert

    private func finishCapture(keyUpAt: TimeInterval) {
        guard let dictation = capturing else { return }
        capturing = nil
        dictation.isFinishing = true
        dictation.timings.keyUp = keyUpAt
        isLatched = false
        isMuted = false
        level = 0
        listeningSince = nil
        setPhase(.transcribing)
        finishingCount += 1

        let audio = audio
        let tailMs = dictation.preferences.effectiveTailPaddingMs
        let previousAudio = audioChain
        let captureDone = Task { @MainActor () -> MacDictationCaptureSummary? in
            await previousAudio?.value
            // The microphone never started: nothing to finish.
            if await dictation.audioStarted?.value != nil { return nil }
            let summary = await audio.finish(tailMs: tailMs)
            dictation.timings.captureEnd = ProcessInfo.processInfo.systemUptime
            return summary
        }
        audioChain = Task { _ = await captureDone.value }

        Task { @MainActor [weak self] in
            await self?.complete(dictation, captureDone: captureDone)
        }
    }

    private func complete(_ dictation: Dictation, captureDone: Task<MacDictationCaptureSummary?, Never>) async {
        defer {
            finishingCount -= 1
            dictation.sink.close()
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
        guard !dictation.isDiscarded else { return }
        guard case .success(let session) = sessionResult else {
            // `abort` already reported the engine error.
            return
        }

        dictation.timings.asrStart = ProcessInfo.processInfo.systemUptime
        let transcription: MacDictationTranscription
        do {
            transcription = try await session.finish()
        } catch {
            log.warning("Dictation transcription failed: \(error.localizedDescription)")
            showResult(.failed(error.localizedDescription), for: dictation)
            return
        }
        dictation.timings.asrEnd = ProcessInfo.processInfo.systemUptime

        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseTarget = await releaseTargetRead
        guard !raw.isEmpty else {
            log.info("Dictation produced no text (\(summary?.durationMs ?? 0) ms of audio)")
            showResult(.failed("No speech detected"), for: dictation)
            return
        }

        // Context (text around the cursor) comes from the key-down read, done while the user
        // spoke; it only applies when the insertion target is the same element.
        let keyDownTarget = await dictation.keyDownTarget?.value ?? .unknown
        let sameTarget = inserter.isSameTarget(keyDownTarget, releaseTarget)
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: raw,
                appBundleID: releaseTarget.appBundleID ?? keyDownTarget.appBundleID,
                textBefore: sameTarget && !releaseTarget.isSecure ? keyDownTarget.textBefore : nil,
                textAfter: sameTarget && !releaseTarget.isSecure ? keyDownTarget.textAfter : nil,
                preferences: prefs
            )
        )
        dictation.timings.formatEnd = ProcessInfo.processInfo.systemUptime
        activeStyle = output.style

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

        // Focus moved since release (or the target is Afterword's own menu/settings): keep it for
        // Paste Last instead of typing into the wrong place.
        let insertTarget = await inserter.currentTarget(contextLength: 0)
        let ownApp = insertTarget.processID == ProcessInfo.processInfo.processIdentifier
        var insertion: DictationHistoryEntry.Insertion = .notInserted
        var resultPhase: Phase
        if insertTarget.isSecure {
            log.info("Dictation not inserted: secure input")
            showResult(.notInserted(Self.secureMessage), for: dictation)
            return
        } else if !inserter.isSameTarget(releaseTarget, insertTarget) || ownApp {
            log.info("Dictation not inserted: focus changed before insertion")
            resultPhase = .notInserted("Focus changed — press \(pasteLastShortcutDisplay) to paste")
        } else {
            do {
                let outcome = try await inserter.insert(text, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard)
                dictation.timings.insertEnd = ProcessInfo.processInfo.systemUptime
                insertion = outcome == .accessibility ? .accessibility : .paste
                resultPhase = .inserted(outcome)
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
        record(entry, transcription: transcription)
        log.info("Dictation \(insertion.rawValue) into \(releaseTarget.appBundleID ?? "unknown app"): \(text.count) chars, audio \(transcription.audioDurationMs) ms, \(timings.summary), cleanup \(output.cleanup.rawValue)")
        signposter.emitEvent("Dictation done", "\(timings.summary, privacy: .public)")
        lastResult = LastResult(
            text: entry.text,
            appName: releaseTarget.appName,
            outcome: insertion,
            timingSummary: timings.summary
        )
        showResult(resultPhase, for: dictation)
    }

    private func record(_ entry: DictationHistoryEntry, transcription: MacDictationTranscription) {
        lastEntry = entry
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
        guard preferences.historyEnabled else { return }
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
            isMenuDictation = false
            _ = machine.handle(.reset)
            finishCapture(keyUpAt: now)
            return
        }
        guard preferences.isEnabled, lockDescriptor >= 0 else { return }
        machine = PushToTalkMachine(configuration: preferences.machineConfiguration)
        isMenuDictation = true
        startCapture(keyDownAt: now)
        if capturing == nil {
            isMenuDictation = false
        } else {
            isLatched = true
        }
    }

    func pasteLastDictation() {
        guard let entry = history.last ?? lastEntry else {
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
            do {
                let outcome = try await self.inserter.insert(text, method: prefs.insertion, restoreClipboard: prefs.restoreClipboard)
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
        if lastEntry?.id == id {
            lastEntry = history.last
        }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        lastEntry = nil
        saveHistory()
    }

    func clearLatencyStats() {
        latency = DictationLatencyStats()
        saveLatency()
    }

    private func saveHistory() {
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
        let snapshot = latency
        let url = latencyURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }

    private static func loadLatency(from url: URL) -> DictationLatencyStats {
        guard let data = try? Data(contentsOf: url),
              let stats = try? JSONDecoder().decode(DictationLatencyStats.self, from: data) else {
            return DictationLatencyStats()
        }
        return stats
    }

    // MARK: - Preferences

    private func preferencesDidChange(from oldValue: MacDictationPreferences) {
        guard preferences != oldValue else { return }
        preferences.save(to: defaults)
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
        if preferences.keepMicrophoneWarm != oldValue.keepMicrophoneWarm {
            audio.setKeepWarm(preferences.keepMicrophoneWarm)
        }
        if preferences.preferBuiltInMicWithBluetooth != oldValue.preferBuiltInMicWithBluetooth {
            audio.setPreferBuiltInMicWithBluetooth(preferences.preferBuiltInMicWithBluetooth)
        }
        if preferences.pasteLastShortcutEnabled != oldValue.pasteLastShortcutEnabled {
            updatePasteLastShortcut()
        }
        if preferences.engine != oldValue.engine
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
        guard let fixture = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"], !fixture.isEmpty else { return }
        log.info("Dictation DEBUG trigger armed (fixture microphone)")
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
    /// Preferences as of the key press (a Settings change mid-dictation applies to the next one).
    let preferences: MacDictationPreferences
    let sink = DictationForwardingSink()
    var timings = DictationStageTimings()
    var isMuted = false
    var isFinishing = false
    var isDiscarded = false
    /// nil on success, else why the microphone couldn't start.
    var audioStarted: Task<String?, Never>?
    var session: Task<Result<any MacDictationRecognitionSession, SessionFailure>, Never>?
    var keyDownTarget: Task<MacDictationTarget, Never>?

    init(generation: UInt64, preferences: MacDictationPreferences) {
        self.generation = generation
        self.preferences = preferences
    }
}

/// Receives microphone samples from the first buffer on, holding them until the recognition
/// session exists, then forwarding in order. Called on the audio thread; never blocks for long.
final class DictationForwardingSink: MacDictationSampleSink, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var pending: [Float] = []
    private var target: (any MacDictationRecognitionSession)?
    private var isClosed = false
    /// Bounds the pre-attach buffer (the session normally attaches within milliseconds).
    private let maxPendingSamples = Int(DictationSampleBuffer.sampleRate * 30)

    func append(_ samples: [Float]) {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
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
#endif
