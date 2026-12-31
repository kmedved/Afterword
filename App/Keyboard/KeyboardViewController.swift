import AfterwordCore
import AfterwordKeyboardKit
import UIKit

/// Afterword's keyboard: an everyday QWERTY keyboard (AfterwordKeyboardKit) with a Dictate key.
///
/// Typing works without Full Access. Dictation needs it (the App Group bridge and the
/// microphone) and takes one of three paths, decided by `KeyboardDictationRoute`:
/// 1. Afterword's warm session, when one is live: a command over the App Group bridge plus a
///    Darwin notification; the app records and transcribes, and writes the result back.
/// 2. In the keyboard (iOS 26+): `KeyboardLocalDictation`.
/// 3. Otherwise Afterword opens (`afterword://keyboard/record`) and records the dictation in its
///    warm session; the result goes in when you come back.
final class KeyboardViewController: UIInputViewController {
    private struct WeakController {
        weak var value: KeyboardViewController?
    }

    private struct DeinitCleanupBox: @unchecked Sendable {
        let host: AfterwordKeyboardHost?
        let pollTimer: Timer?
    }

    /// Live controllers in this extension process, so an appearing controller can evict heavy
    /// subviews and idle web captures left behind in hidden controllers iOS still caches.
    private static var controllers: [WeakController] = []
    private weak static var activeController: KeyboardViewController?

    private static var firstLiveController: KeyboardViewController? {
        controllers.first(where: { $0.value != nil })?.value
    }

    private let model = KeyboardDictationModel()
    nonisolated(unsafe) private var host: AfterwordKeyboardHost?
    private var localDictation: KeyboardLocalDictation?
    private var heightConstraint: NSLayoutConstraint?
    private var observers: [KeyboardBridgeSignalObserver] = []
    nonisolated(unsafe) private var pollTimer: Timer?
    private var pollInterval: TimeInterval = 0
    private var isShown = false
    /// When the neural typing model's load was last offered (`syncTypingModel`), throttled to about 1 s.
    private var lastTypingModelSync: TimeInterval = 0
    private var cachedBridge: KeyboardBridge?
    private var preferences = KeyboardPreferences.default
    /// In-keyboard dictation failed to capture, or Apple Speech's model needs Afterword: the warm
    /// session takes dictations until the keyboard next appears.
    private var inKeyboardUnavailable = false
    /// The warm-session dictation this keyboard started (or adopted), when, and the field it
    /// started in (nil for an adopted job: its result names its own field).
    private var warmJobID: String?
    private var warmJobSentAt: TimeInterval = 0
    private var warmJobDocument: UUID?
    /// Warm-session jobs this keyboard is done with (delivered, cancelled, or failed): never adopted again.
    private var settledJobIDs: Set<String> = []
    /// The field an in-keyboard dictation started in, for holding its result.
    private var localJobDocument: UUID?
    /// Per-document style overrides chosen from the keyboard strip (bounded to 32 documents so
    /// switching a Mail draft to Polished doesn't overwrite the user's default style back in WhatsApp).
    private var documentStyleOverrides: [UUID: DictationStyle] = [:]
    private var documentStyleOrder: [UUID] = []
    /// Finished dictations: typed in where they belong, else offered as Paste dictation until
    /// pasted, dismissed, or expired (`KeyboardDictationDelivery`).
    private let delivery = KeyboardDictationDelivery()
    /// A retry of a saved recording is waiting for its model or running (the strip says so).
    private var savedRetryScheduled = false
    /// Set once the keyboard has been up long enough for its engine to start loading: saved
    /// recordings are then transcribed one after another (`retryNextSavedRecording`).
    private var retriesSavedRecordings = false
    /// Whether Apple Speech's model is installed for in-keyboard dictation (iOS 26+), as last
    /// checked: unknown until the check run when the keyboard appears finishes.
    private enum SpeechAssets { case unknown, checking, ready, unavailable }
    private var speechAssets = SpeechAssets.unknown
    /// Dictate was tapped while that check was still running: it resumes once the check is done.
    private var dictateAwaitsAssetCheck = false
    private var failureClear: DispatchWorkItem?
    private var fallbackClear: DispatchWorkItem?
    /// The speech model's warm-up waiting for the typing model's load to finish (`warmUpEngine`).
    private var engineWarmUpRetry: DispatchWorkItem?
    /// A dictation handed to Afterword by opening it, and its field; its result goes in on
    /// return, in that field only.
    private static var handoffJob: (id: String, document: UUID?)?

    private var supportsInKeyboardCapture: Bool {
        if #available(iOS 26.0, *) { true } else { false }
    }

    /// The capture page last found WebKit without a microphone on this iOS version (Lockdown Mode,
    /// Hex #3765): in-keyboard dictation can't record, so a tap says why and goes to Afterword.
    private var captureBlockedHere: Bool {
        KeyboardLocalDictation.captureAvailability.isUnavailable
    }

    /// In-keyboard capture is out for now: it failed in this keyboard, or Lockdown Mode blocks it.
    private var inKeyboardBlocked: Bool {
        inKeyboardUnavailable || captureBlockedHere
    }

    /// The App Group bridge: only with Full Access (the shared container is closed without it).
    private var bridge: KeyboardBridge? {
        guard hasFullAccess else { return nil }
        if cachedBridge == nil { cachedBridge = KeyboardKitStorage.bridge }
        return cachedBridge
    }

    private var currentDocument: UUID? { textDocumentProxy.safeDocumentIdentifier }

    /// The field an in-keyboard dictation started in, for the second privacy check (diagnostics,
    /// and Training Capture in personal builds) as it finishes.
    /// `translates`: a hold on 中 started it, so it goes in as Mandarin.
    private var captureStart: (traits: KeyboardFieldTraits, document: UUID?, translates: Bool)?
    #if AFTERWORD_OWNER_BUILD
    private var handheld: KeyboardHandheld?
    private var insertHandheld: ((String, DictationStyle) -> String?)?

    private var canReceiveHandheld: Bool {
        isShown && Self.activeController === self && hasFullAccess && host != nil && bridge != nil &&
            localDictation?.isActive != true && warmJobID == nil && tabsReleaseOp == nil &&
            !model.translatesNextDictation && !KeyboardPrivateField.isOn &&
            KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(textDocumentProxy)) &&
            textDocumentProxy.selectedText?.isEmpty != false && currentDocument != nil
    }

    /// Pin the keyboard, document and cursor when the authenticated stream opens.
    /// Any change, including a late upload, leaves the words for Paste.
    private func prepareHandheld(sendToT3: Bool) -> KeyboardHandheld.Target? {
        guard canReceiveHandheld, let document = currentDocument, let keyboard = handheld else { return nil }
        let before = textDocumentProxy.documentContextBeforeInput
        let after = textDocumentProxy.documentContextAfterInput
        let sameField = { [weak self, weak keyboard] in
            guard let self, let keyboard, self.handheld === keyboard else { return false }
            return self.isShown && self.hasFullAccess && self.currentDocument == document &&
                self.textDocumentProxy.selectedText?.isEmpty != false &&
                self.textDocumentProxy.documentContextBeforeInput == before &&
                self.textDocumentProxy.documentContextAfterInput == after &&
                KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(self.textDocumentProxy))
        }
        // Keep this operation separate from a hold on the keyboard's own Dictate key.
        let hold = sendToT3 ? makeTabsReleaseHold() : nil
        return KeyboardHandheld.Target(hold: hold) { [weak self] audio, live, receipt in
            guard let self, self.canReceiveHandheld else { return false }
            let insert = live && sameField()
            if insert { hold?.markReleasedByFinger() } else { hold?.cancelIfArmed() }
            let traits = KeyboardFieldTraits(self.textDocumentProxy)
            self.insertHandheld = { [weak self] text, style in
                guard let self, insert, sameField() else { return nil }
                hold?.pollResponse()
                let submit = hold?.readyToReleaseAfterInsert == true &&
                    self.localDictation?.lastCaptureWasInterrupted != true
                let words = submit ? DictationPipeline.flattenedToOneLine(text) : text
                guard let put = self.host?.insertDictation(words, style: style), !put.isEmpty else { return nil }
                if submit { hold?.sendRelease(insertedText: put) }
                return put
            }
            self.localJobDocument = insert ? document : nil
            self.captureStart = (traits, self.localJobDocument, false)
            KeyboardTrainingHooks.skipsCurrentDictation = false
            self.host?.typingModelYieldsForDictation()
            let accepted = self.makeLocalDictation().receiveHandheld(
                audio, style: self.model.style, field: Self.summary(of: traits),
                around: insert ? self.textAroundCursor : (nil, nil), receipt: receipt
            )
            if !accepted || self.localDictation?.isActive != true {
                self.insertHandheld = nil
                self.localJobDocument = nil
                self.captureStart = nil
            }
            return accepted
        }
    }

    /// The same for a warm-session dictation, before its clip is kept.
    private var warmCaptureStart: (job: String, traits: KeyboardFieldTraits, document: UUID?, translates: Bool)?
    /// Another keyboard's job whose clip this one settled as its result was first offered.
    private var offeredClipJobID: String?
    /// Active Dictate-key hold exchange with the owner's T3 Tabs app (v2 Keychain digest contract).
    private var tabsReleaseOp: TabsReleaseOperation?
    /// Most recently cancelled operation still awaiting a possible late `armed` response so we can
    /// send a single terminal `cancel` instead of dropping it.
    private var lastCancelledTabsReleaseOp: TabsReleaseOperation?
    private var tabsReleaseObserver: TabsReleaseResponseObserver?
    private var isInsertingForTabsRelease = false
    #endif

    // MARK: - Lifecycle

    deinit {
        // iOS 27 retains `UIInputView` after its controller deallocates; detaching the keyboard
        // host here ensures its subviews and backing stores are released instead of trapped.
        let box = DeinitCleanupBox(host: host, pollTimer: pollTimer)
        let cleanup: @MainActor () -> Void = {
            box.pollTimer?.invalidate()
            box.host?.view.removeFromSuperview()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { cleanup() }
        } else {
            Task { @MainActor in cleanup() }
        }
    }

    override func loadView() {
        super.loadView()
        let system = inputView
        let input = KeyboardInputView(frame: system?.frame ?? .zero, inputViewStyle: system?.inputViewStyle ?? .keyboard)
        input.allowsSelfSizing = system?.allowsSelfSizing ?? false
        input.autoresizingMask = system?.autoresizingMask ?? []
        input.translatesAutoresizingMaskIntoConstraints = system?.translatesAutoresizingMaskIntoConstraints ?? true
        inputView = input
        if viewIfLoaded !== input { view = input }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Recordings an earlier keyboard couldn't transcribe (or was ended during) are kept for
        // `retryPendingRecording`; an expired one goes now.
        KeyboardPendingRecordings.installLog()
        // Any other WAV an earlier keyboard left behind (a press that never became a dictation) goes
        // right away. Only unprotected files: one an earlier controller in this process is still
        // capturing or transcribing is never touched.
        if KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge) { KeyboardCaptureFiles.sweepStale() }
        if #available(iOS 26.0, *) {
            KeyboardSpeechEngine.log = { KeyboardDiagnostics.log.info($0) }
        }
        view.backgroundColor = .clear
        reloadPreferences()
        registerController()
        attachHost()
        configureModel()
        observeBridge()
    }

    private func registerController() {
        Self.controllers.removeAll { $0.value == nil }
        if !Self.controllers.contains(where: { $0.value === self }) {
            Self.controllers.append(WeakController(value: self))
        }
    }

    private func evictOtherControllers() {
        Self.controllers.removeAll { $0.value == nil }
        for entry in Self.controllers {
            if let other = entry.value, other !== self, !other.isShown {
                other.evictOffscreenResources()
            }
        }
    }

    private func attachHost() {
        guard host == nil else { return }
        let host = AfterwordKeyboardHost(inputViewController: self, model: model)
        host.allowsHaptics = { [weak self] in
            guard let self else { return false }
            return self.hasFullAccess && self.preferences.haptics
        }
        host.onPreferredHeightChange = { [weak self] in
            guard let self, let host = self.host else { return }
            self.applyHeight(host.preferredHeight)
        }
        // The typing model's loads and releases (memory and times, never typed text) go to the
        // diagnostics log beside the speech model's.
        host.setTypingModelLog { KeyboardDiagnostics.log.info($0) }
        // The 中 key (Settings › Keyboard › Translation): the BYOK cloud model from the shared
        // Keychain, then Apple Foundation Models. Its log lines name engines and times, never text.
        let translator = KeyboardTranslator()
        translator.log = { KeyboardDiagnostics.log.info($0) }
        host.translator = translator
        #if AFTERWORD_OWNER_BUILD
        host.onDictationOutcome = { record in KeyboardTrainingCapture.shared?.keepOutcome(record) }
        #endif
        self.host = host
        let keys = host.view
        keys.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(keys, at: 0)
        NSLayoutConstraint.activate([
            keys.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keys.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keys.topAnchor.constraint(equalTo: view.topAnchor),
            keys.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        applyHeight(host.preferredHeight)
    }

    /// Drops heavy view hierarchy, bridge observers, and idle web capture from a hidden
    /// controller so iOS's cached controllers don't accumulate ~2 MB each across app switches.
    /// Everything dropped here is rebuilt transparently in `viewWillAppear` if iOS re-shows it.
    private func evictOffscreenResources() {
        guard !isShown else { return }
        engineWarmUpRetry?.cancel()
        engineWarmUpRetry = nil
        failureClear?.cancel()
        failureClear = nil
        fallbackClear?.cancel()
        fallbackClear = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if let host {
            host.view.removeFromSuperview()
            self.host = nil
        }
        observers.removeAll()
        #if AFTERWORD_OWNER_BUILD
        tabsReleaseOp?.cancelIfArmed()
        tabsReleaseOp = nil
        lastCancelledTabsReleaseOp = nil
        tabsReleaseObserver = nil
        #endif
        if localDictation?.isActive != true {
            localDictation = nil
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isShown = true
        registerController()
        Self.activeController = self
        evictOtherControllers()
        if let bridge {
            // Left by an Afterword that was ended with its Private section open.
            Task.detached(priority: .utility) { if !bridge.keepsPrivateText() { bridge.forgetPrivateText() } }
        }
        inKeyboardUnavailable = false
        KeyboardCohereNano.shared.keyboardWillShow()
        if MicCalibrationSession.current() != nil { MicCalibrationMarks.keyboard(shown: true) }
        bridge?.recordFullAccess(hasFullAccess)
        reloadPreferences()
        if host == nil { attachHost() }
        if observers.isEmpty { observeBridge() }
        // Opt-in diagnostics past their 7 days are deleted, whether or not they're still on.
        if hasFullAccess { KeyboardDiagnosticCapture.shared.enforceExpiry() }
        #if AFTERWORD_OWNER_BUILD
        if hasFullAccess {
            KeyboardTrainingCapture.shared?.keyboardWillAppear { [weak self] in
                guard let self else { return false }
                return KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(self.textDocumentProxy))
            }
        }
        #endif
        model.style = effectiveStyleForCurrentField()
        host?.prepareForField()
        checkSpeechAssets()
        syncDictation()
        schedulePoll()
    }

    /// iOS 26+: whether the keyboard can transcribe, checked as it appears so a dictation that
    /// couldn't be transcribed here goes to Afterword before anything records. With Parakeet or
    /// Cohere Nano able to take dictations, the keyboard is ready at once and Apple Speech's check
    /// (up to 12 s when its model isn't installed) runs in the background, never holding a tap.
    private func checkSpeechAssets() {
        guard #available(iOS 26.0, *), hasFullAccess else { return }
        let readyNow = localEngineCanTake
        settleSpeechAssets(readyNow ? .ready : .checking)
        Task { [weak self] in
            let readiness = await KeyboardSpeechEngine.readiness()
            guard let self else { return }
            let localCanTake = self.localEngineCanTake
            let result: SpeechAssets = readiness == .installed || localCanTake ? .ready : .unavailable
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("assets:", [
                "appleSpeech": "\(readiness)",
                "engine": self.preferences.warmEngine.rawValue,
                "localCanTake": "\(localCanTake)",
                "result": "\(result)",
                "checked": readyNow ? "background" : nil,
            ]))
            self.settleSpeechAssets(result)
        }
    }

    /// Takes the check's answer; a Dictate tap that waited for it goes on.
    private func settleSpeechAssets(_ assets: SpeechAssets) {
        speechAssets = assets
        // Only when nothing in the keyboard can transcribe does a dictation go to Afterword.
        if assets == .unavailable {
            inKeyboardUnavailable = true
            syncDictation()
        }
        guard assets != .checking, dictateAwaitsAssetCheck else { return }
        dictateAwaitsAssetCheck = false
        if isShown { dictateTapped() } else { syncDictation() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // iOS delays touches near the screen's side edges in a keyboard's window while it waits
        // for system gestures; the edge keys would lag. Every recognizer, the system gate's
        // included, as Hex does (CBT-57): skipping the gate to spare a console warning left the
        // delay in place (the Duo's edge taps arrived up to 104 ms late, shift's p90 84 ms
        // against 26 ms for the other keys, in Training Capture's keystrokes).
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
        host?.keyboardDidAppear()
        #if AFTERWORD_OWNER_BUILD
        if hasFullAccess, handheld == nil {
            handheld = KeyboardHandheld { [weak self] send in self?.prepareHandheld(sendToT3: send) }
        }
        #endif
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShown else { return }
            self.syncGlobeKey()
            self.reprobeCaptureIfBlocked()
            self.prepareCaptureIfUseful()
        }
        // After the first frame and the keyboard's own launch work: Parakeet or Cohere Nano loads
        // off the main thread when it's the engine and fits (`KeyboardParakeet`, `KeyboardCohereNano`).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.warmUpEngine()
        }
        // Then the recordings an earlier keyboard couldn't transcribe (they wait for a model still loading).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.isShown else { return }
            KeyboardPendingRecordingStore.keyboardAppeared()
            self.retriesSavedRecordings = true
            self.syncDictation()
        }
        // UIKit invokes this completion on com.apple.TextInput.lexicon-request (not main);
        // building the closure in a nonisolated helper prevents Swift 6's @MainActor thunk
        // from trapping on the background XPC reply queue, and hopping before reading
        // `UILexicon` avoids off-main UIKit property warnings.
        requestSupplementaryLexicon(completion: Self.lexiconCompletion { [weak self] lexicon in
            self?.host?.loadLexicon(lexicon)
        })
    }

    private struct LexiconBox: @unchecked Sendable {
        let lexicon: UILexicon
    }

    private nonisolated static func lexiconCompletion(
        deliver: @escaping @MainActor (UILexicon) -> Void
    ) -> (UILexicon) -> Void {
        { lexicon in
            let box = LexiconBox(lexicon: lexicon)
            Task { @MainActor in
                deliver(box.lexicon)
            }
        }
    }

    private func syncGlobeKey() {
        let needsGlobe = needsInputModeSwitchKey
        if model.needsGlobeKey != needsGlobe {
            model.needsGlobeKey = needsGlobe
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isShown = false
        retriesSavedRecordings = false
        dictateAwaitsAssetCheck = false
        engineWarmUpRetry?.cancel()
        engineWarmUpRetry = nil
        // A load held back for the typing model's won't happen now that the keyboard hides.
        KeyboardParakeet.shared.cancelQueuedLoad()
        KeyboardCohereNano.shared.cancelQueuedLoad()
        KeyboardCohereNano.shared.keyboardWillHide()
        if MicCalibrationSession.current() != nil { MicCalibrationMarks.keyboard(shown: false) }
        // A dictation under way finishes without the keyboard; its text is held for the next one.
        // First: iOS may end the keyboard at any moment now.
        localDictation?.keyboardWillHide()
        host?.keyboardWillDisappear()
        #if AFTERWORD_OWNER_BUILD
        handheld?.stop()
        handheld = nil
        cancelTabsReleaseOp()
        KeyboardTrainingCapture.shared?.keyboardWillDisappear()
        #endif
        pollTimer?.invalidate()
        pollTimer = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isShown else { return }
        host?.keyboardDidDisappear()
        if Self.activeController !== self {
            evictOffscreenResources()
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Drop any idle web capture or live preview on every controller first.
        localDictation?.handleMemoryWarning()
        // UIKit sends memory warnings to every live controller in the extension. Only the active
        // controller (or the first remaining live controller when none is active) releases the
        // process-wide singletons and logs the warning, avoiding duplicate bursts; hidden
        // controllers drop their view hierarchy and idle capture so iOS reclaims the footprint.
        let handlesShared = isShown
            || Self.activeController === self
            || (Self.activeController == nil && (Self.firstLiveController === self || Self.firstLiveController == nil))
        if handlesShared {
            if let host {
                host.handleMemoryWarning()
            } else {
                AfterwordKeyboardHost.handleSharedMemoryWarning()
            }
            KeyboardParakeet.shared.handleMemoryWarning()
            KeyboardCohereNano.shared.handleMemoryWarning()
            KeyboardTaggerCleanup.handleMemoryWarning()
            KeyboardDiagnostics.log.warning("memory warning \(ProcessMemory.current())")
        }
        if !isShown {
            evictOffscreenResources()
        }
    }

    /// Loads the chosen in-keyboard engine, and lets go of the one not chosen (loading one also
    /// unloads the other). Never while the typing model loads: two Core ML loads at once could
    /// pass the keyboard's memory limit, so the speech model waits for it (up to
    /// `typingModelPatience`).
    private func warmUpEngine(waitingSince: Date? = nil) {
        engineWarmUpRetry?.cancel()
        engineWarmUpRetry = nil
        guard isShown, #available(iOS 26.0, *), hasFullAccess else { return }
        switch preferences.warmEngine {
        case .parakeet: KeyboardCohereNano.shared.releaseIfUnused()
        case .cohereNano: KeyboardParakeet.shared.releaseIfUnused()
        case .appleSpeech:
            KeyboardCohereNano.shared.releaseIfUnused()
            KeyboardParakeet.shared.releaseIfUnused()
            return
        }
        let since = waitingSince ?? Date()
        if host?.typingModelIsLoading == true, Date().timeIntervalSince(since) < Self.typingModelPatience {
            if waitingSince == nil { KeyboardDiagnostics.log.info("engine: waits for the typing model's load") }
            // Queued, not "not loaded": a dictation meanwhile waits for this load (it's still
            // loading, as far as it knows) rather than fall over to Apple Speech or be kept.
            switch preferences.warmEngine {
            case .parakeet: KeyboardParakeet.shared.queueLoad(variant: preferences.parakeetVariant)
            case .cohereNano: KeyboardCohereNano.shared.queueLoad()
            case .appleSpeech: break
            }
            let retry = DispatchWorkItem { [weak self] in self?.warmUpEngine(waitingSince: since) }
            engineWarmUpRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: retry)
            return
        }
        switch preferences.warmEngine {
        case .parakeet:
            KeyboardParakeet.shared.warmUp(variant: preferences.parakeetVariant)
        case .cohereNano:
            KeyboardCohereNano.shared.warmUp()
        case .appleSpeech:
            break
        }
    }

    /// Longest the speech model waits for the typing model's load before loading anyway.
    private static let typingModelPatience: TimeInterval = 20

    /// A speech model is loading in this keyboard now (the typing model waits for it).
    private var speechModelIsLoading: Bool {
        KeyboardParakeet.shared.isLoading || KeyboardCohereNano.shared.isLoading
    }

    /// The typing model's state as the diagnostics log names it.
    private var typingModelState: String {
        host?.typingModelState(hasFullAccess: hasFullAccess) ?? "off"
    }

    /// Whether Parakeet or Cohere Nano in the keyboard can take dictations once loaded (installed,
    /// and the chosen engine): Apple Speech's model is then not needed to dictate here.
    private var localEngineCanTake: Bool {
        switch preferences.warmEngine {
        case .parakeet: KeyboardParakeet.shared.isInstalled(preferences.parakeetVariant)
        case .cohereNano: KeyboardCohereNano.shared.canTake()
        case .appleSpeech: false
        }
    }

    /// The saved recordings are transcribed one at a time, oldest first, whenever the keyboard has
    /// nothing else to do: as it appears, after one settles, when a dictation here ends, once held
    /// text has been taken, or when the warm session hands one over. One this keyboard couldn't
    /// transcribe waits for Retry or the next keyboard.
    private func retryNextSavedRecording(bridge: KeyboardBridge) {
        guard retriesSavedRecordings, !savedRetryScheduled, model.savedRecording?.isRetrying == false,
              KeyboardPendingRecordingStore.canRetry(bridge: bridge) else { return }
        retryPendingRecording()
    }

    /// Transcribes the next saved recording (`KeyboardPendingRecordingStore`): its text is held
    /// (and read back) before its WAV goes, so it types itself into its own field when that's
    /// safe, or is offered as Paste dictation, even if this controller is gone by then. The
    /// strip's Retry calls it too (`again`: with one this keyboard already couldn't transcribe).
    private func retryPendingRecording(again: Bool = false, checks: Int = 0) {
        guard #available(iOS 26.0, *), isShown, hasFullAccess, localDictation?.isActive != true, let bridge,
              KeyboardPendingRecordingStore.canRetry(bridge: bridge, again: again) else {
            savedRetryScheduled = false
            return
        }
        // The chosen model may still be waiting for the typing model's load: the retry waits until
        // it is loading or loaded (then `recognize` waits for it), rather than spend an attempt on
        // Apple Speech. A model that never starts loading (set aside, short of memory) gets 20 s.
        let localLoaded: Bool = switch preferences.warmEngine {
        case .parakeet: KeyboardParakeet.shared.loadedVariant == preferences.parakeetVariant
        case .cohereNano: KeyboardCohereNano.shared.isLoaded
        case .appleSpeech: true
        }
        if localEngineCanTake, !localLoaded, !speechModelIsLoading, checks < 20 {
            savedRetryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.retryPendingRecording(again: again, checks: checks + 1)
            }
            return
        }
        savedRetryScheduled = false
        // The store holds the bridge for the whole retry; this controller only hears about it.
        KeyboardPendingRecordings.retry(bridge: bridge, preferences: preferences, typingState: typingModelState, again: again) { [weak self] notice in
            if let notice { self?.showFallbackNotice(notice) }
            self?.syncDictation()
        }
        syncDictation()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if let host { applyHeight(host.preferredHeight) }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        host?.textDidChange()
        #if AFTERWORD_OWNER_BUILD
        validateTabsReleaseTarget()
        #endif
        if localDictation?.isActive != true, warmJobID == nil {
            let resolved = effectiveStyleForCurrentField()
            if model.style != resolved { model.style = resolved }
        }
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        host?.textDidChange()
        #if AFTERWORD_OWNER_BUILD
        validateTabsReleaseTarget()
        #endif
    }

    /// The keyboard's height, never animated: iOS sizes the panel from it while it swaps keyboards.
    private func applyHeight(_ height: CGFloat) {
        guard let heightConstraint else {
            let constraint = view.heightAnchor.constraint(equalToConstant: height)
            constraint.priority = UILayoutPriority(999)
            constraint.isActive = true
            heightConstraint = constraint
            preferredContentSize.height = height
            return
        }
        guard heightConstraint.constant != height else { return }
        UIView.performWithoutAnimation {
            heightConstraint.constant = height
            preferredContentSize.height = height
        }
    }

    // MARK: - Wiring

    private func configureModel() {
        model.onDictateKeyPress = { [weak self] at in self?.dictateKeyPressed(at: at) }
        model.onDictateKeyAbandon = { [weak self] in
            guard let self else { return }
            if self.dictateAwaitsAssetCheck {
                self.dictateAwaitsAssetCheck = false
                self.setPhase(.idle)
            }
            self.localDictation?.discard()
        }
        model.onDictateTap = { [weak self] in self?.dictateTapped() }
        #if AFTERWORD_OWNER_BUILD
        model.onDictateHoldStart = { [weak self] in self?.beginTabsReleaseHold() }
        model.onDictateHoldRelease = { [weak self] in self?.tabsReleaseOp?.markReleasedByFinger() }
        model.onDictateHoldInterrupted = { [weak self] in self?.cancelTabsReleaseOp() }
        #endif
        model.onStopTap = { [weak self] in self?.stopTapped() }
        model.onCancelTap = { [weak self] in self?.cancelTapped() }
        model.onStyleSelected = { [weak self] style in self?.select(style) }
        model.onOpenURL = { [weak self] url in
            guard let self else { return }
            let opening = ContainingAppOpener.open(url, from: self) { [weak self] opened in
                guard let self, !opened else { return }
                self.showFailure("Open Afterword to continue")
            }
            if !opening {
                self.showFailure("Open Afterword to continue")
            }
        }
        model.onPasteDictation = { [weak self] in self?.pasteOffered() }
        model.onDismissOfferedDictation = { [weak self] in self?.dismissOffered() }
        model.onRetrySavedRecording = { [weak self] in
            guard let self, !self.savedRetryScheduled else { return }
            self.retryPendingRecording(again: true)
        }
        model.onDismissSavedRecording = { [weak self] in
            guard let self, let saved = self.model.savedRecording, !saved.isRetrying else { return }
            KeyboardPendingRecordingStore.discardSaved(id: saved.id, bridge: self.bridge)
            self.syncDictation()
        }
        model.onDictationBlockAction = { [weak self] _ in self?.openAppToRecord() }
    }

    private func observeBridge() {
        observers = [
            KeyboardBridgeSignalObserver(.snapshot) { [weak self] in
                MainActor.assumeIsolated { self?.syncDictation() }
            },
            KeyboardBridgeSignalObserver(.privateField) { [weak self] in
                MainActor.assumeIsolated {
                    #if AFTERWORD_OWNER_BUILD
                    if KeyboardPrivateField.isOn {
                        self?.cancelTabsReleaseOp()
                    }
                    #endif
                    // Typing capture ends or starts again, and a private text is no longer offered.
                    self?.host?.syncSettings()
                    self?.syncDictation()
                }
            },
            KeyboardBridgeSignalObserver(.preferences) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let before = self.preferences
                    self.reloadPreferences()
                    self.host?.syncSettings()
                    self.syncDictation()
                    // A new engine or model takes effect in a keyboard that's already showing,
                    // not only the next one.
                    let after = self.preferences
                    if self.isShown, before.warmEngine != after.warmEngine
                        || before.parakeetVariant != after.parakeetVariant {
                        KeyboardDiagnostics.log.info("engine: settings changed to \(after.warmEngine.rawValue)")
                        self.checkSpeechAssets()
                        self.warmUpEngine()
                    }
                }
            },
        ]
    }

    private func reloadPreferences() {
        // While Mic Calibration runs a round, use the same capture and cleanup for both microphones (CBT-75).
        preferences = MicCalibration.effective(KeyboardKitPreferences.current, session: MicCalibrationSession.current())
    }

    private func makeLocalDictation() -> KeyboardLocalDictation {
        if let localDictation { return localDictation }
        let dictation = KeyboardLocalDictation(hostView: view)
        dictation.preferences = { [weak self] in self?.preferences ?? .default }
        dictation.typingModelState = { [weak self] in self?.typingModelState ?? "off" }
        dictation.isKeyboardShown = { [weak self] in self?.isShown ?? false }
        dictation.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            self.syncDictation()
            self.schedulePoll()
            if phase == .idle, !self.isShown, Self.activeController !== self {
                // Defer past the caller's synchronous `onOutcome` delivery before dropping the capture.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isShown, Self.activeController !== self,
                          self.localDictation?.isActive != true else { return }
                    self.localDictation = nil
                }
            }
        }
        dictation.onLoudness = { [weak self] db in self?.model.liveLoudnessDB = db }
        dictation.onOutcome = { [weak self] outcome in
            guard let self else { return false }
            return self.finishLocal(outcome)
        }
        dictation.onFallback = { [weak self] notice in self?.showFallbackNotice(notice) }
        dictation.onLivePreview = { [weak self] text in self?.model.livePreviewText = text }
        dictation.heldDictationBridge = { [weak self] in self?.bridge }
        dictation.onCaptureUnavailable = { [weak self] in self?.inKeyboardUnavailable = true }
        dictation.onCaptureAvailabilityChange = { [weak self] in self?.syncDictation() }
        #if AFTERWORD_OWNER_BUILD
        dictation.onTrainingKept = { [weak self] record in
            self?.host?.trackDictationOutcome(id: record.id, capturedAt: record.capturedAt)
        }
        #endif
        localDictation = dictation
        return dictation
    }

    /// Wakes once a second while shown (every change is signalled; this catches what only time
    /// changes, like a heartbeat stopping), and 20 times while the warm session records, for its level.
    private func schedulePoll() {
        guard isShown else { return }
        let interval: TimeInterval = warmJobID != nil ? 0.05 : 1
        guard pollTimer == nil || interval != pollInterval else { return }
        pollInterval = interval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDictation() }
        }
    }

    // MARK: - Dictation state

    /// Reads the bridge and the in-keyboard dictation into the model, and delivers results.
    private func syncDictation() {
        let now = Date().timeIntervalSince1970
        if model.hasFullAccess != hasFullAccess { model.hasFullAccess = hasFullAccess }
        guard let bridge else {
            model.isWarmAvailable = false
            model.canDictateInKeyboard = false
            return
        }
        let snapshot = bridge.snapshot().normalized(at: now)
        let warm = snapshot.isAvailable(at: now)
        if model.isWarmAvailable != warm { model.isWarmAvailable = warm }
        let inKeyboard = supportsInKeyboardCapture && !inKeyboardBlocked
        if model.canDictateInKeyboard != inKeyboard { model.canDictateInKeyboard = inKeyboard }

        adoptWarmJobIfNeeded(snapshot: snapshot, now: now)
        // Results first, so a finished job's text goes in before its state reads as done.
        if isShown { deliverResults(bridge: bridge, now: now) }
        syncSavedRecording(bridge: bridge)
        if let local = localDictation, local.isVisible {
            let canStop = local.canStopBeforeSound
            if model.canStopWhileStarting != canStop { model.canStopWhileStarting = canStop }
            setPhase(local.phase == .transcribing ? .transcribing : (local.isHearing ? .recording : .starting))
        } else if let job = warmJobID {
            if model.canStopWhileStarting { model.canStopWhileStarting = false }
            syncWarmJob(job, snapshot: snapshot, now: now)
        } else if dictateAwaitsAssetCheck {
            if model.canStopWhileStarting { model.canStopWhileStarting = false }
            setPhase(.starting)
        } else if model.stagePhase != .failed {
            if model.canStopWhileStarting { model.canStopWhileStarting = false }
            setPhase(.idle)
        }
        syncTypingModel(now: now)
        schedulePoll()
        retryNextSavedRecording(bridge: bridge)
    }

    /// Smart context autocorrect: about once a second while the keys show, offers the neural
    /// typing model a load (after the keys are up, never while the keyboard dictates), and
    /// brings back one set aside for a dictation that has ended.
    private func syncTypingModel(now: TimeInterval) {
        guard isShown, let host, now - lastTypingModelSync >= 0.9 else { return }
        lastTypingModelSync = now
        // `isActive`, not `isVisible`: a touch-down's arming capture has already set the model aside.
        guard localDictation?.isActive != true else { return }
        // Never beside a speech model's load: the two would load at once (see `warmUpEngine`).
        guard !speechModelIsLoading else { return }
        host.typingModelResumesAfterDictation()
        host.syncTypingModel(hasFullAccess: hasFullAccess)
    }

    /// A dictation the warm session is recording that this keyboard didn't start (one handed to
    /// Afterword by opening it, or started before iOS relaunched the keyboard) becomes this
    /// keyboard's: it shows Stop, and its text goes in here.
    private func adoptWarmJobIfNeeded(snapshot: KeyboardSnapshot, now: TimeInterval) {
        guard warmJobID == nil, localDictation?.isVisible != true, let job = snapshot.jobID,
              !settledJobIDs.contains(job),
              snapshot.state == .starting || snapshot.state == .recording || snapshot.state == .transcribing,
              snapshot.isAvailable(at: now) else { return }
        warmJobID = job
        warmJobSentAt = now
        // Unknown field: only a result naming this very field goes in by itself.
        warmJobDocument = Self.handoffJob?.id == job ? Self.handoffJob?.document : nil
    }

    private func settleWarmJob() {
        #if AFTERWORD_OWNER_BUILD
        if let op = tabsReleaseOp, op.warmJobID != nil, op.warmJobID == warmJobID {
            cancelTabsReleaseOp()
        }
        #endif
        if let warmJobID { settledJobIDs.insert(warmJobID) }
        warmJobID = nil
        warmJobDocument = nil
    }

    private func setPhase(_ phase: KeyboardDictationModel.StagePhase) {
        if model.stagePhase != phase { model.stagePhase = phase }
        if phase == .starting || phase == .recording, model.failureMessage != nil { model.failureMessage = nil }
    }

    private func syncWarmJob(_ job: String, snapshot: KeyboardSnapshot, now: TimeInterval) {
        guard snapshot.jobID == job else {
            // The app hasn't picked the command up: give up after the orphan timeout.
            if now - warmJobSentAt > KeyboardSnapshot.orphanedJobTimeout {
                settleWarmJob()
                showFailure("Afterword didn't respond")
            } else {
                setPhase(.starting)
            }
            return
        }
        switch snapshot.state {
        case .starting:
            setPhase(.starting)
        case .recording:
            setPhase(.recording)
            model.liveLoudnessDB = 20 * log10(max(snapshot.audioLevel, 0.000_8))
        case .transcribing:
            setPhase(.transcribing)
        case .ready:
            // Finished (its result was delivered first) or cancelled.
            settleWarmJob()
            setPhase(.idle)
        case .failed:
            settleWarmJob()
            showFailure(snapshot.message ?? "Dictation failed")
        case .offline:
            settleWarmJob()
            setPhase(.idle)
        }
    }

    /// "Dictated with Apple Speech" over why, for a few seconds (or until ✕).
    private func showFallbackNotice(_ notice: KeyboardFallbackNotice) {
        model.fallbackNotice = notice
        fallbackClear?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.fallbackNotice == notice else { return }
            self.model.fallbackNotice = nil
        }
        fallbackClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func showFailure(_ message: String) {
        model.failureMessage = message
        setPhase(.failed)
        failureClear?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.model.failureMessage = nil
            if self.model.stagePhase == .failed { self.setPhase(.idle) }
        }
        failureClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - Dictate key

    /// Touch-down: in-keyboard capture opens the microphone now so the first words aren't lost.
    /// `at`: the touch's own time (wall clock), where the start's timeline begins.
    private func dictateKeyPressed(at: TimeInterval) {
        guard model.route == .inKeyboard, warmJobID == nil, speechAssets == .ready else { return }
        model.fallbackNotice = nil
        let pressedAt = ContinuousClock.now - .milliseconds(Int((max(0, min(1, Date().timeIntervalSince1970 - at)) * 1_000).rounded()))
        // Where the keyboard's memory is tight, the typing model makes room before capture opens.
        host?.typingModelYieldsForDictation()
        _ = makeLocalDictation().arm(pressedAt: pressedAt)
    }

    /// The capture page loads as the keyboard appears, after its first frame, without the
    /// microphone (Hex #2089), wherever a Dictate tap would record here: the first press then
    /// opens the microphone at once instead of waiting for the page to load (CBT-78).
    private func prepareCaptureIfUseful() {
        guard supportsInKeyboardCapture, hasFullAccess, !inKeyboardBlocked,
              !model.isWarmAvailable, localDictation?.isActive != true else { return }
        makeLocalDictation().prepareCapture()
    }

    /// With Lockdown Mode's verdict kept, the microphone never arms here, so the capture page
    /// loads alone after the first frame to check whether WebKit has it again; a changed verdict
    /// re-routes the Dictate key (`onCaptureAvailabilityChange`).
    private func reprobeCaptureIfBlocked() {
        guard captureBlockedHere, hasFullAccess, supportsInKeyboardCapture,
              localDictation?.isVisible != true else { return }
        makeLocalDictation().prepareCapture()
    }

    /// A tap: the route table in `KeyboardDictationRoute` decides.
    private func dictateTapped() {
        model.dismissDictationBlock()
        // A check skipped at appearance (memory was tight) runs now, so turning Lockdown Mode
        // off reaches the Dictate key by the next press.
        reprobeCaptureIfBlocked()
        // A tap before the model check finished waits for it (it's quick), so a dictation that
        // couldn't be transcribed here goes to Afterword before anything records.
        if #available(iOS 26.0, *), hasFullAccess, !inKeyboardBlocked, !model.isWarmAvailable, speechAssets != .ready {
            #if AFTERWORD_OWNER_BUILD
            cancelTabsReleaseOp()
            #endif
            if speechAssets == .unavailable {
                inKeyboardUnavailable = true
            } else {
                dictateAwaitsAssetCheck = true
                if speechAssets == .unknown { checkSpeechAssets() }
                setPhase(.starting)
                return
            }
        }
        // Where the keyboard's memory is tight, the typing model makes room before the memory
        // check, but only for a dictation that would record here (a warm session records in
        // Afterword, and the model would only load again a second later).
        let recordsHere = KeyboardDictationRoute.resolve(
            hasFullAccess: hasFullAccess,
            supportsInKeyboardCapture: supportsInKeyboardCapture,
            inKeyboardUnavailable: inKeyboardBlocked,
            isWarmSessionAvailable: model.isWarmAvailable,
            memory: .allowed
        ) == .inKeyboard
        if recordsHere { host?.typingModelYieldsForDictation() }
        let memory: KeyboardMemoryGuard.Decision
        if let local = localDictation {
            // A capture the touch-down already opened has its memory.
            memory = local.phase == .arming ? .allowed : local.captureMemory
        } else {
            memory = KeyboardLocalDictation.memoryDecision(for: .coldCapture)
        }
        let route = KeyboardDictationRoute.resolve(
            hasFullAccess: hasFullAccess,
            supportsInKeyboardCapture: supportsInKeyboardCapture,
            inKeyboardUnavailable: inKeyboardBlocked,
            isWarmSessionAvailable: model.isWarmAvailable,
            memory: memory
        )
        if route != .inKeyboard { localDictation?.discard() }
        let typing = typingModelState
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("route:", [
            ("route", "\(route)"),
            ("access", "\(hasFullAccess)"),
            ("engine", preferences.warmEngine.rawValue),
            ("unavailable", "\(inKeyboardUnavailable)"),
            ("lockdown", "\(captureBlockedHere)"),
            ("assets", "\(speechAssets)"),
            ("warm", "\(model.isWarmAvailable)"),
            ("typing", typing),
            ("typingReady", typing == "loaded" ? "true" : "false"),
        ] + ProcessMemory.current().fields))
        switch route {
        case .needsFullAccess:
            #if AFTERWORD_OWNER_BUILD
            cancelTabsReleaseOp()
            #endif
            host?.showFullAccessHint()
        case .warmSession:
            if rejectsEditSelection() {
                #if AFTERWORD_OWNER_BUILD
                cancelTabsReleaseOp()
                #endif
                return
            }
            startWarm()
            #if AFTERWORD_OWNER_BUILD
            tabsReleaseOp?.warmJobID = warmJobID
            #endif
        case .inKeyboard:
            if rejectsEditSelection() {
                #if AFTERWORD_OWNER_BUILD
                cancelTabsReleaseOp()
                #endif
                return
            }
            localJobDocument = currentDocument
            let local = makeLocalDictation()
            local.jobDocument = localJobDocument
            let traits = KeyboardFieldTraits(textDocumentProxy)
            captureStart = (traits, localJobDocument, model.translatesNextDictation)
            #if AFTERWORD_OWNER_BUILD
            KeyboardTrainingHooks.skipsCurrentDictation = false
            #endif
            if !local.begin(
                style: model.style,
                isSearchOrURLField: isSearchOrURLTarget,
                blocksCapture: !KeyboardCapturePolicy.allowsCapture(traits),
                fieldTraits: Self.summary(of: traits),
                textAround: textAroundCursor,
                selectedText: selectionForEdit
            ) {
                #if AFTERWORD_OWNER_BUILD
                cancelTabsReleaseOp()
                #endif
                model.dictationBlock = .memory
            }
        case .insufficientMemory:
            #if AFTERWORD_OWNER_BUILD
            cancelTabsReleaseOp()
            #endif
            model.dictationBlock = .memory
        case .openAppForWarmSession where captureBlockedHere:
            #if AFTERWORD_OWNER_BUILD
            cancelTabsReleaseOp()
            #endif
            // Lockdown Mode: say why, with Open Afterword (which records there) and ✕.
            model.dictationBlock = .captureUnavailable(KeyboardCaptureAvailability.lockdownLine)
        case .openAppForWarmSession:
            #if AFTERWORD_OWNER_BUILD
            cancelTabsReleaseOp()
            #endif
            openAppToRecord()
        }
    }

    /// True when the active host text field leaves dictation as heard: a login, URL, email, code or
    /// card field, a number pad, and in distribution builds a search box or terminal. Shared with the
    /// keys' literal typing (`KeyboardFieldPolicy`), so typing and dictation agree.
    private var isSearchOrURLTarget: Bool {
        KeyboardFieldPolicy.blocksTextCleanup(KeyboardFieldTraits(textDocumentProxy))
    }

    /// What the field holds on each side of the cursor, for cleanup: as much as iOS gives, up to what a model gets.
    /// Nothing with the switch off, or from a field nothing may be kept of (passwords, codes, addresses).
    private var textAroundCursor: (before: String?, after: String?) {
        let proxy = textDocumentProxy
        guard preferences.hostSendsSurroundingContext,
              KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(proxy)) else { return (nil, nil) }
        let limit = DictationCleanupPromptBuilder.surroundingCharacters
        return (
            proxy.documentContextBeforeInput.map { String($0.suffix(limit)) },
            proxy.documentContextAfterInput.map { String($0.prefix(limit)) }
        )
    }

    /// Selected text for Select-to-Rewrite Voice Edit Mode when opted in on a non-literal, non-secure field.
    private var selectionForEdit: String? {
        guard editModeApplies,
              let selected = textDocumentProxy.selectedText,
              selected.contains(where: { !$0.isWhitespace }),
              KeyboardSelectionGuard.editRejection(selected) == nil else {
            return nil
        }
        return selected
    }

    /// Voice Edit Mode is on, and this field and this dictation may use it.
    private var editModeApplies: Bool {
        preferences.editModeEnabled
            && !model.translatesNextDictation
            && KeyboardCapturePolicy.allowsEdit(KeyboardFieldTraits(textDocumentProxy))
    }

    /// A selection Voice Edit Mode would rewrite but can't safely replace (`KeyboardSelectionGuard`): says so, and drops
    /// what the touch-down armed, which only a committed dictation would ever stop. Every way a dictation starts asks
    /// first, so that selection is neither rewritten nor typed over by an ordinary dictation.
    private func rejectsEditSelection() -> Bool {
        if KeyboardPrivateField.isOn, preferences.editModeEnabled, !model.translatesNextDictation,
           textDocumentProxy.selectedText?.contains(where: { !$0.isWhitespace }) == true {
            localDictation?.discard()
            showFailure("Not available in Private")
            return true
        }
        guard editModeApplies, let rejection = KeyboardSelectionGuard.editRejection(textDocumentProxy.selectedText) else {
            return false
        }
        localDictation?.discard()
        showFailure(rejection.message)
        return true
    }

    /// Privacy-safe summary of `UITextInputTraits` (never text) for keyboard diagnostics.
    private static func summary(of traits: KeyboardFieldTraits) -> String {
        let kb = traits.keyboardType?.rawValue ?? -1
        let ret = traits.returnKeyType?.rawValue ?? -1
        let ac = traits.autocorrectionType?.rawValue ?? -1
        let cap = traits.autocapitalizationType?.rawValue ?? -1
        let ct = traits.textContentType?.rawValue ?? "none"
        return "kb=\(kb),ret=\(ret),ac=\(ac),cap=\(cap),ct=\(ct)"
    }

    private func effectiveStyleForCurrentField() -> DictationStyle {
        if let doc = currentDocument, let override = documentStyleOverrides[doc] {
            return override
        }
        return preferences.style
    }

    private func stopTapped() {
        #if AFTERWORD_OWNER_BUILD
        if let op = tabsReleaseOp, !op.isReleasedByFinger {
            // Stopped via Done (not a finger release off the held Dictate key): stay draft-only.
            cancelTabsReleaseOp()
        }
        #endif
        if dictateAwaitsAssetCheck {
            dictateAwaitsAssetCheck = false
            localDictation?.discard()
            setPhase(.idle)
            return
        }
        if let local = localDictation, local.isVisible {
            local.stop()
        } else if let job = warmJobID, let bridge {
            bridge.send(.stop, jobID: job, style: model.style) { command in
                #if AFTERWORD_OWNER_BUILD
                if KeyboardTrainingHooks.skipsCurrentDictation { command.keepsForTraining = false }
                #endif
            }
            KeyboardBridgeSignal.command.post()
        }
    }

    private func cancelTapped() {
        #if AFTERWORD_OWNER_BUILD
        insertHandheld = nil
        cancelTabsReleaseOp()
        #endif
        dictateAwaitsAssetCheck = false
        if let local = localDictation, local.isActive {
            local.cancel()
        } else if let job = warmJobID, let bridge {
            bridge.send(.cancel, jobID: job, style: model.style)
            KeyboardBridgeSignal.command.post()
            // A result that still comes for it is consumed without going in.
            delivery.cancel(jobID: job)
            settleWarmJob()
        }
        setPhase(.idle)
    }

    private func select(_ style: DictationStyle) {
        model.style = style
        localDictation?.updateStyle(style)
        if let doc = currentDocument {
            documentStyleOverrides[doc] = style
            documentStyleOrder.removeAll { $0 == doc }
            documentStyleOrder.append(doc)
            if documentStyleOrder.count > 32, let oldest = documentStyleOrder.first {
                documentStyleOrder.removeFirst()
                documentStyleOverrides.removeValue(forKey: oldest)
            }
        }
    }

    // MARK: - Warm session

    private func startWarm() {
        guard let bridge else { return }
        let job = UUID().uuidString
        warmJobID = job
        warmJobSentAt = Date().timeIntervalSince1970
        warmJobDocument = currentDocument
        #if AFTERWORD_OWNER_BUILD
        let traits = KeyboardFieldTraits(textDocumentProxy)
        warmCaptureStart = (job, traits, currentDocument, model.translatesNextDictation)
        KeyboardTrainingHooks.skipsCurrentDictation = false
        #endif
        let around = textAroundCursor
        let isPrivate = KeyboardPrivateField.isOn
        bridge.send(
            .start, jobID: job, style: model.style, sentAt: warmJobSentAt, document: warmJobDocument,
            blocksCleanup: isSearchOrURLTarget, textBefore: around.before, textAfter: around.after,
            selectedText: selectionForEdit
        ) { command in
            if isPrivate { command.isPrivate = true }
            #if AFTERWORD_OWNER_BUILD
            command.keepsForTraining = KeyboardCapturePolicy.allowsCapture(traits)
            #endif
        }
        KeyboardBridgeSignal.command.post()
        setPhase(.starting)
        schedulePoll()
    }

    /// Opens Afterword to record this dictation in its warm session (and warm it for the next).
    /// The link carries no authority by itself: the keyboard first writes a private,
    /// single-use `KeyboardHandoffIntent` the app must consume before it opens the microphone.
    private func openAppToRecord() {
        guard let bridge else {
            host?.showFullAccessHint()
            return
        }
        // Here too: a blocked dictation's button comes straight here.
        if rejectsEditSelection() { return }
        let job = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let document = currentDocument
        let around = textAroundCursor
        var handoff = KeyboardHandoffIntent(
            id: job, createdAt: now, document: document, blocksCleanup: isSearchOrURLTarget,
            textBefore: around.before, textAfter: around.after, selectedText: selectionForEdit
        )
        if KeyboardPrivateField.isOn { handoff.isPrivate = true }
        #if AFTERWORD_OWNER_BUILD
        let traits = KeyboardFieldTraits(textDocumentProxy)
        var intent = handoff
        intent.keepsForTraining = KeyboardCapturePolicy.allowsCapture(traits)
        #else
        let intent = handoff
        #endif
        guard bridge.registerHandoff(intent, at: Date(timeIntervalSince1970: now)) else {
            showFailure("Open Afterword to dictate")
            return
        }
        Self.handoffJob = (job, document)
        #if AFTERWORD_OWNER_BUILD
        warmCaptureStart = (job, traits, document, model.translatesNextDictation)
        KeyboardTrainingHooks.skipsCurrentDictation = false
        #endif
        let request = KeyboardLaunchRequest.startRecording(jobID: job, requestedAt: now, style: model.style)
        let opening = ContainingAppOpener.open(request.url, from: self) { [weak self] opened in
            // iOS can still decline (another app in front, a Focus filter): say so plainly.
            guard !opened, Self.handoffJob?.id == job else { return }
            Self.handoffJob = nil
            self?.showFailure("Open Afterword to dictate")
        }
        if !opening {
            Self.handoffJob = nil
            showFailure("Open Afterword to dictate")
        }
    }

    // MARK: - Results

    /// A finished in-keyboard dictation. Returns whether its text was typed into its field; when
    /// it wasn't, `KeyboardLocalDictation` holds it (written and read back before its audio goes)
    /// and it's offered as Paste dictation.
    @discardableResult
    private func finishLocal(_ outcome: KeyboardLocalDictation.Outcome) -> Bool {
        var typed = false
        #if AFTERWORD_OWNER_BUILD
        let releaseOp = tabsReleaseOp
        defer {
            insertHandheld = nil
            if tabsReleaseOp === releaseOp {
                if let releaseOp, !releaseOp.hasSentTerminal, !releaseOp.isRefused {
                    releaseOp.cancelIfArmed()
                    if !releaseOp.hasSentTerminal { lastCancelledTabsReleaseOp = releaseOp }
                }
                tabsReleaseOp = nil
            }
        }
        releaseOp?.pollResponse()
        #endif
        // The second privacy check: still the field it started in, with the same allowed traits.
        let start = captureStart
        let finishedTraits = KeyboardFieldTraits(textDocumentProxy)
        let finishedAllowsCapture = start.map {
            KeyboardCapturePolicy.allowsFinishedCapture(
                started: $0.traits, startedIn: $0.document, finished: finishedTraits, finishedIn: currentDocument
            )
        } ?? false
        captureStart = nil
        localDictation?.finishedFieldAllowsCapture = finishedAllowsCapture
        switch outcome {
        case .text(let text, let style):
            let canInsert = KeyboardDocument.autoInserts(isShown: isShown, started: localJobDocument, current: currentDocument)
            #if AFTERWORD_OWNER_BUILD
            let inserted: String?
            let audioInterrupted = localDictation?.lastCaptureWasInterrupted == true
            if let insertHandheld {
                inserted = canInsert ? insertHandheld(text, style) : nil
                typed = inserted != nil
                localDictation?.holdWithoutAutoInsert = !typed
            } else if let releaseOp, releaseOp.wasEverArmed {
                let targetOK = canInsert && !KeyboardPrivateField.isOn && !model.translatesNextDictation
                    && textDocumentProxy.selectedText?.isEmpty != false
                    && !releaseOp.isTargetInvalidated
                if !audioInterrupted, releaseOp.readyToReleaseAfterInsert, targetOK {
                    let singleLine = DictationPipeline.flattenedToOneLine(text)
                    isInsertingForTabsRelease = true
                    let put = host?.insertDictation(singleLine, style: style) ?? ""
                    isInsertingForTabsRelease = false
                    if !put.isEmpty {
                        typed = true
                        inserted = put
                        _ = releaseOp.sendRelease(insertedText: put)
                    } else {
                        inserted = nil
                        releaseOp.cancelIfArmed()
                    }
                } else if audioInterrupted, targetOK {
                    // Interrupted/incomplete audio: never auto-submit, keep partial words in draft.
                    releaseOp.cancelIfArmed()
                    let put = host?.insertDictation(text, style: style) ?? ""
                    typed = !put.isEmpty
                    inserted = typed ? put : nil
                } else {
                    // Armed target changed, selection became non-empty, or cancelled: never overwrite
                    // the new selection or auto-reinsert into the same field; hold as Paste dictation.
                    releaseOp.cancelIfArmed()
                    localDictation?.holdWithoutAutoInsert = true
                    typed = false
                    inserted = nil
                }
            } else {
                releaseOp?.cancelIfArmed()
                typed = canInsert
                inserted = typed ? host?.insertDictation(text, style: style) ?? "" : nil
            }
            localDictation?.trainingDelivery = KeyboardTrainingDelivery.decide(
                started: start?.traits, startedIn: start?.document, finished: finishedTraits, finishedIn: currentDocument,
                inserted: inserted, translates: start?.translates == true, isSkipped: KeyboardTrainingHooks.skipsCurrentDictation
            )
            #else
            typed = canInsert
            _ = typed ? host?.insertDictation(text, style: style) ?? "" : nil
            #endif
            // Otherwise (hidden, or now in another or an unnamed field) it's held and offered as
            // Paste dictation rather than typed into a field it wasn't meant for.
            // Stop to the text in the field, timed in the keyboard (never the text itself).
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("inserted:", [
                "how": typed ? "typed" : "held",
                "stopToField": localDictation?.lastStoppedAt.map {
                    KeyboardDiagnosticsLine.seconds($0.duration(to: .now).seconds)
                },
            ]))
            setPhase(.idle)
        case .edit(let replacement, let originalSelection, _):
            #if AFTERWORD_OWNER_BUILD
            releaseOp?.cancelIfArmed()
            #endif
            let canInsert = KeyboardDocument.autoInserts(isShown: isShown, started: localJobDocument, current: currentDocument)
            if canInsert, let host, host.insertEditRewrite(replacement, replacing: originalSelection) != nil {
                typed = true
                setPhase(.idle)
            } else {
                showFailure("Selection changed, unchanged")
            }
        case .nothingHeard:
            #if AFTERWORD_OWNER_BUILD
            releaseOp?.cancelIfArmed()
            #endif
            showFailure("No speech heard")
        case .blocked(let block):
            #if AFTERWORD_OWNER_BUILD
            releaseOp?.cancelIfArmed()
            #endif
            switch block {
            // Apple Speech's model is missing, but Parakeet or Cohere Nano still takes the next
            // dictation here once loaded: only without one does the next go to Afterword.
            case .speechModel: inKeyboardUnavailable = !localEngineCanTake
            case .captureUnavailable: inKeyboardUnavailable = true
            case .memory: break
            }
            setPhase(.idle)
            model.dictationBlock = block
        case .failed(let message):
            #if AFTERWORD_OWNER_BUILD
            releaseOp?.cancelIfArmed()
            #endif
            showFailure(message)
        }
        localJobDocument = nil
        syncDictation()
        return typed
    }

    /// The warm session's result for this keyboard's job (or a dictation handed to Afterword
    /// just now) goes in by itself only while the keyboard shows in the field it started in;
    /// anywhere else it, any other fresh result, and a held one for another field are offered,
    /// and stay offered on every poll until pasted, dismissed, or expired.
    private func deliverResults(bridge: KeyboardBridge, now: TimeInterval) {
        let handoff = Self.handoffJob
        #if AFTERWORD_OWNER_BUILD
        let activeOp = tabsReleaseOp.flatMap { $0.warmJobID != nil && $0.warmJobID == warmJobID ? $0 : nil }
        activeOp?.pollResponse()
        let armedForRelease = activeOp?.readyToReleaseAfterInsert == true
        let armedTargetBlocked = armedForRelease && (
            KeyboardPrivateField.isOn || model.translatesNextDictation || textDocumentProxy.selectedText?.isEmpty == false
        )
        let blockAutoInsert = (activeOp?.wasEverArmed == true && !armedForRelease) || armedTargetBlocked
        let context = KeyboardDictationDelivery.Context(
            isShown: isShown && !blockAutoInsert,
            currentDocument: currentDocument,
            warmJobID: warmJobID,
            warmJobDocument: warmJobDocument,
            handoffJobID: handoff?.id,
            handoffDocument: handoff?.document
        )
        #else
        let context = KeyboardDictationDelivery.Context(
            isShown: isShown,
            currentDocument: currentDocument,
            warmJobID: warmJobID,
            warmJobDocument: warmJobDocument,
            handoffJobID: handoff?.id,
            handoffDocument: handoff?.document
        )
        #endif
        var inserted: [String] = []
        let report = delivery.poll(bridge: bridge, context: context, at: now, insert: { [weak self] text, style in
            #if AFTERWORD_OWNER_BUILD
            if armedForRelease, !armedTargetBlocked {
                let singleLine = DictationPipeline.flattenedToOneLine(text)
                self?.isInsertingForTabsRelease = true
                let out = self?.host?.insertDictation(singleLine, style: style) ?? ""
                self?.isInsertingForTabsRelease = false
                inserted.append(out)
                return
            }
            #endif
            inserted.append(self?.host?.insertDictation(text, style: style) ?? "")
        }, insertEdit: { [weak self] replacement, originalSelection in
            guard let applied = self?.host?.insertEditRewrite(replacement, replacing: originalSelection) else { return false }
            inserted.append(applied)
            return true
        })
        if report.finishedJobEditSelectionChanged {
            showFailure("Selection changed, unchanged")
        }
        #if AFTERWORD_OWNER_BUILD
        if let activeOp, report.finishedJobID == activeOp.warmJobID {
            if report.finishedJobInserted, !blockAutoInsert, let text = inserted.first, !text.isEmpty,
               activeOp.readyToReleaseAfterInsert {
                _ = activeOp.sendRelease(insertedText: text)
            } else {
                activeOp.cancelIfArmed()
                if !activeOp.hasSentTerminal, !activeOp.isRefused {
                    lastCancelledTabsReleaseOp = activeOp
                }
            }
            if tabsReleaseOp === activeOp { tabsReleaseOp = nil }
        }
        for (id, text) in zip(report.insertedIDs, inserted) where !text.isEmpty {
            if let diagnostic = report.insertedDiagnostics[id] {
                RecentDictationDiagnostics.record(diagnostic, in: KeyboardKitStorage.defaults)
            }
        }
        // Another keyboard's job (iOS ended it, or it hid): its clip is settled once, as it's first offered.
        if let job = report.offeredJobID, job != report.finishedJobID, job != offeredClipJobID {
            offeredClipJobID = job
            settleWarmTraining(job: job, inserted: nil, isOffered: true)
        }
        #endif
        if let job = report.finishedJobID {
            #if AFTERWORD_OWNER_BUILD
            settleWarmTraining(
                job: job, inserted: report.finishedJobInserted ? inserted.first : nil, isOffered: report.offeredJobID == job
            )
            #endif
            // It went into the field it started in, so this field's traits are that one's.
            if report.finishedJobInserted, let text = inserted.first,
               KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(textDocumentProxy)) {
                KeyboardLocalDictation.remember(text)
                #if AFTERWORD_OWNER_BUILD
                KeyboardLocalDictation.tellHub(text, heard: report.finishedJobHubDictation)
                #endif
            }
            if report.finishedHandoff { Self.handoffJob = nil }
            settledJobIDs.insert(job)
            if job == warmJobID { settleWarmJob() }
            if let notice = report.finishedJobCleanupNotice {
                showFallbackNotice(notice)
            }
        }
        let text = delivery.offer?.text
        if model.offeredDictation != text { model.offeredDictation = text }
    }

    #if AFTERWORD_OWNER_BUILD
    private func cancelTabsReleaseOp() {
        guard let op = tabsReleaseOp else { return }
        op.cancelIfArmed()
        if !op.hasSentTerminal, !op.isRefused {
            lastCancelledTabsReleaseOp = op
        }
        tabsReleaseOp = nil
    }

    /// A hold on the R1 or the Dictate key can ask T3 to reserve its focused composer.
    /// The two input sources keep separate operations, each with its own request ID.
    private func makeTabsReleaseHold() -> TabsReleaseOperation? {
        guard hasFullAccess,
              !KeyboardPrivateField.isOn,
              !model.translatesNextDictation,
              selectionForEdit == nil,
              textDocumentProxy.selectedText?.isEmpty != false,
              !isSearchOrURLTarget,
              let accessGroup = TabsReleaseContract.accessGroup() else { return nil }
        let op = TabsReleaseOperation(startedDocument: currentDocument, transport: TabsReleaseTransport(accessGroup: accessGroup))
        return op.beginHold() ? op : nil
    }

    private func beginTabsReleaseHold() {
        cancelTabsReleaseOp()
        if tabsReleaseObserver == nil {
            tabsReleaseObserver = TabsReleaseResponseObserver { [weak self] in
                Task { @MainActor [weak self] in
                    self?.tabsReleaseOp?.pollResponse()
                    if let stale = self?.lastCancelledTabsReleaseOp {
                        stale.pollResponse()
                        if stale.hasSentTerminal || stale.isRefused {
                            self?.lastCancelledTabsReleaseOp = nil
                        }
                    }
                }
            }
        }
        tabsReleaseOp = makeTabsReleaseHold()
    }

    private func validateTabsReleaseTarget() {
        guard !isInsertingForTabsRelease, let op = tabsReleaseOp else { return }
        if currentDocument != op.startedDocument || textDocumentProxy.selectedText?.isEmpty == false {
            op.invalidateTarget()
        }
    }

    /// Keeps the warm session's clip for a finished dictation (`KeyboardTrainingDelivery.decide`), or
    /// drops it: also when its text was neither typed nor offered here (another keyboard took it, or
    /// an edit's selection changed). The app stages a clip only when the field it was said in allows
    /// it, which is all this keyboard knows of one it didn't start.
    private func settleWarmTraining(job: String, inserted: String?, isOffered: Bool) {
        guard let capture = KeyboardTrainingCapture.shared else { return }
        let start = warmCaptureStart?.job == job ? warmCaptureStart : nil
        if start != nil { warmCaptureStart = nil }
        let traits = KeyboardFieldTraits(textDocumentProxy)
        guard inserted != nil || isOffered, let delivery = KeyboardTrainingDelivery.decide(
            started: start?.traits ?? traits, startedIn: start?.document, finished: traits, finishedIn: currentDocument,
            inserted: inserted, translates: start?.translates == true, isSkipped: KeyboardTrainingHooks.skipsCurrentDictation
        ) else {
            capture.discardWarmDictation(jobID: job)
            return
        }
        let kept = capture.keepWarmDictation(
            jobID: job, delivery: delivery, fieldTraits: start.map { Self.summary(of: $0.traits) }, typingModelState: typingModelState
        )
        if let kept, delivery.followsOutcome { host?.trackDictationOutcome(id: kept.id, capturedAt: kept.capturedAt) }
    }
    #endif

    /// The strip's saved-recording notice: Retry while a recording is kept to try again.
    private func syncSavedRecording(bridge: KeyboardBridge) {
        var saved: KeyboardSavedRecording?
        if #available(iOS 26.0, *), localDictation?.isActive != true {
            saved = KeyboardPendingRecordingStore.savedRecording(bridge: bridge)
            if savedRetryScheduled { saved?.isRetrying = true }
        }
        if model.savedRecording != saved { model.savedRecording = saved }
    }

    private func pasteOffered() {
        guard let bridge else { return }
        #if AFTERWORD_OWNER_BUILD
        let diagnostic = delivery.offer?.pipelineDiagnostic
        #endif
        delivery.paste(bridge: bridge) { [weak self] text, style in
            let inserted = self?.host?.insertDictation(text, style: style)
            #if AFTERWORD_OWNER_BUILD
            if inserted?.isEmpty == false, var diagnostic {
                diagnostic.didInsert()
                RecentDictationDiagnostics.record(diagnostic, in: KeyboardKitStorage.defaults)
            }
            #else
            _ = inserted
            #endif
        }
        model.offeredDictation = delivery.offer?.text
    }

    private func dismissOffered() {
        guard let bridge else { return }
        delivery.dismiss(bridge: bridge)
        model.offeredDictation = delivery.offer?.text
    }
}
