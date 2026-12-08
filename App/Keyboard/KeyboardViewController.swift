import AfterwordCore
import AfterwordKeyboardKit
import UIKit

/// Afterword's keyboard: an everyday QWERTY keyboard (AfterwordKeyboardKit) with a Dictate key.
///
/// Typing works without Full Access. Dictation needs it (the App Group bridge and the
/// microphone) and takes one of three paths, decided by `KeyboardDictationRoute`:
/// 1. Afterword's warm session, when one is live: a command over the App Group bridge plus a
///    Darwin notification; the app records and transcribes, and writes the result back.
/// 2. In the keyboard (iOS 26+, Capture Mode Automatic): `KeyboardLocalDictation`.
/// 3. Otherwise Afterword opens (`afterword://keyboard/record`) and records the dictation in its
///    warm session; the result goes in when you come back.
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardDictationModel()
    private var host: AfterwordKeyboardHost?
    private var localDictation: KeyboardLocalDictation?
    private var heightConstraint: NSLayoutConstraint?
    private var observers: [KeyboardBridgeSignalObserver] = []
    private var pollTimer: Timer?
    private var pollInterval: TimeInterval = 0
    private var isShown = false
    /// iOS warned this keyboard process about memory (the typing model then waits before loading).
    private var memoryWarned = false
    /// When the neural typing model's load was last offered (`syncTypingModel`), throttled to 1 s.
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
    /// What the strip's Paste dictation inserts.
    private var offered: (id: String, text: String, held: Bool, style: DictationStyle?)?
    /// Whether Apple Speech's model is installed for in-keyboard dictation (iOS 26+), as last
    /// checked: unknown until the check run when the keyboard appears finishes.
    private enum SpeechAssets { case unknown, checking, ready, unavailable }
    private var speechAssets = SpeechAssets.unknown
    /// Dictate was tapped while that check was still running: it resumes once the check is done.
    private var dictateAwaitsAssetCheck = false
    private var lastFullAccessReport: TimeInterval = 0
    private var failureClear: DispatchWorkItem?
    /// The speech model's warm-up waiting for the typing model's load to finish (`warmUpEngine`).
    private var engineWarmUpRetry: DispatchWorkItem?
    /// A dictation handed to Afterword by opening it, and its field; its result goes in on
    /// return, in that field only.
    private static var handoffJob: (id: String, document: UUID?)?

    private var supportsInKeyboardCapture: Bool {
        if #available(iOS 26.0, *) { true } else { false }
    }

    /// The App Group bridge: only with Full Access (the shared container is closed without it).
    private var bridge: KeyboardBridge? {
        guard hasFullAccess else { return nil }
        if cachedBridge == nil { cachedBridge = KeyboardKitStorage.bridge }
        return cachedBridge
    }

    private var currentDocument: UUID? { textDocumentProxy.safeDocumentIdentifier }

    // MARK: - Lifecycle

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
        // A recording an earlier keyboard couldn't transcribe (or was ended during) is kept for
        // `retryPendingRecording`; an expired one goes now.
        KeyboardPendingRecordings.protectFromSweep(bridge: bridge)
        // Any other WAV a keyboard iOS terminated mid-dictation left behind (speech) goes right
        // away. Only unprotected files: one an earlier controller in this process is still
        // capturing or transcribing is never touched.
        KeyboardCaptureFiles.sweepStale()
        if #available(iOS 26.0, *) {
            KeyboardSpeechEngine.log = { KeyboardDiagnostics.log.info($0) }
        }
        view.backgroundColor = .clear
        reloadPreferences()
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
        self.host = host
        let keys = host.view
        keys.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(keys)
        NSLayoutConstraint.activate([
            keys.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keys.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keys.topAnchor.constraint(equalTo: view.topAnchor),
            keys.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        applyHeight(host.preferredHeight)
        configureModel()
        observeBridge()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isShown = true
        inKeyboardUnavailable = false
        reportFullAccess(force: true)
        reloadPreferences()
        model.style = preferences.style
        host?.prepareForField()
        checkSpeechAssets()
        syncDictation()
        schedulePoll()
    }

    /// iOS 26+: whether Apple Speech's model is installed, checked as the keyboard appears so a
    /// dictation that couldn't be transcribed here goes to Afterword before anything records.
    private func checkSpeechAssets(then action: (() -> Void)? = nil) {
        guard #available(iOS 26.0, *), hasFullAccess, preferences.captureMode == .automatic else {
            action?()
            return
        }
        speechAssets = .checking
        Task { [weak self] in
            let readiness = await KeyboardSpeechEngine.readiness()
            guard let self else { return }
            // Parakeet or Cohere Nano in the keyboard takes the dictation without Apple Speech's model.
            let localCanTake = self.localEngineCanTake
            self.speechAssets = readiness == .installed || localCanTake ? .ready : .unavailable
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("assets:", [
                "appleSpeech": "\(readiness)",
                "engine": self.preferences.warmEngine.rawValue,
                "localCanTake": "\(localCanTake)",
                "result": "\(self.speechAssets)",
            ]))
            // Only when nothing in the keyboard can transcribe does a dictation go to Afterword.
            if self.speechAssets == .unavailable {
                self.inKeyboardUnavailable = true
                self.syncDictation()
            }
            action?()
            if self.dictateAwaitsAssetCheck {
                self.dictateAwaitsAssetCheck = false
                if self.isShown { self.dictateTapped() } else { self.syncDictation() }
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // iOS delays touches near the screen's side edges in a keyboard's window while it waits
        // for system gestures; the edge keys would lag. Skip UIKit's system gate recognizers,
        // which warn on `delaysTouchesBegan` changes.
        for recognizer in view.window?.gestureRecognizers ?? [] {
            let className = String(describing: type(of: recognizer))
            guard !className.contains("SystemGestureGate") else { continue }
            recognizer.delaysTouchesBegan = false
        }
        host?.keyboardDidAppear()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isShown else { return }
            self.syncGlobeKey()
        }
        #if AFTERWORD_BENCH
        KeyboardBench.runIfRequested { [weak self] marker in self?.textDocumentProxy.insertText(marker) }
        #endif
        // After the first frame and the keyboard's own launch work: Parakeet or Cohere Nano loads
        // off the main thread when it's the engine and fits (`KeyboardParakeet`, `KeyboardCohereNano`).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.warmUpEngine()
        }
        // Then a recording an earlier keyboard couldn't transcribe (it waits for a model still loading).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.retryPendingRecording()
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
        dictateAwaitsAssetCheck = false
        engineWarmUpRetry?.cancel()
        engineWarmUpRetry = nil
        host?.keyboardWillDisappear()
        // A dictation under way finishes without the keyboard; its text is held for the next one.
        localDictation?.keyboardWillHide()
        pollTimer?.invalidate()
        pollTimer = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isShown else { return }
        host?.keyboardDidDisappear()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        memoryWarned = true
        host?.handleMemoryWarning()
        localDictation?.handleMemoryWarning()
        KeyboardParakeet.shared.handleMemoryWarning()
        KeyboardCohereNano.shared.handleMemoryWarning()
        KeyboardDiagnostics.log.warning("memory warning \(KeyboardParakeet.memory())")
    }

    /// Loads the chosen in-keyboard engine, and lets go of the one not chosen (loading one also
    /// unloads the other). Never while the typing model loads: two Core ML loads at once could
    /// pass the keyboard's memory limit, so the speech model waits for it (up to
    /// `typingModelPatience`).
    private func warmUpEngine(waitingSince: Date? = nil) {
        engineWarmUpRetry?.cancel()
        engineWarmUpRetry = nil
        #if AFTERWORD_BENCH
        guard !KeyboardBench.isActive else { return }
        #endif
        guard isShown, #available(iOS 26.0, *), hasFullAccess, preferences.captureMode == .automatic else { return }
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
            let retry = DispatchWorkItem { [weak self] in self?.warmUpEngine(waitingSince: since) }
            engineWarmUpRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: retry)
            return
        }
        switch preferences.warmEngine {
        case .parakeet:
            KeyboardParakeet.shared.warmUp(variant: preferences.parakeetVariant, memoryWarned: memoryWarned)
        case .cohereNano:
            KeyboardCohereNano.shared.warmUp(memoryWarned: memoryWarned)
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

    /// Transcribes a recording an earlier keyboard left (`KeyboardPendingRecordings`): its text
    /// is held, so it types itself into its own field when that's safe, or is offered as Paste
    /// dictation.
    private func retryPendingRecording(checks: Int = 0) {
        guard #available(iOS 26.0, *), isShown, hasFullAccess, localDictation?.isActive != true,
              preferences.captureMode == .automatic, bridge?.pendingRecording != nil else { return }
        // The chosen model may still be waiting for the typing model's load: the retry waits until
        // it is loading or loaded (then `recognize` waits for it), rather than spend an attempt on
        // Apple Speech. A model that never starts loading (set aside, short of memory) gets 20 s.
        let localLoaded: Bool = switch preferences.warmEngine {
        case .parakeet: KeyboardParakeet.shared.loadedVariant == preferences.parakeetVariant
        case .cohereNano: KeyboardCohereNano.shared.isLoaded
        case .appleSpeech: true
        }
        if localEngineCanTake, !localLoaded, !speechModelIsLoading, checks < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.retryPendingRecording(checks: checks + 1)
            }
            return
        }
        KeyboardPendingRecordings.retry(bridge: bridge, preferences: preferences, typingState: typingModelState) { [weak self] text, style, document in
            guard let self, let bridge = self.bridge else { return }
            bridge.setHeldDictation(KeyboardHeldDictation(text: text, document: document, style: style))
            self.syncDictation()
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if let host { applyHeight(host.preferredHeight) }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        host?.textDidChange()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        host?.textDidChange()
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
        model.onDictateKeyPress = { [weak self] _ in self?.dictateKeyPressed() }
        model.onDictateKeyAbandon = { [weak self] in
            guard let self else { return }
            if self.dictateAwaitsAssetCheck {
                self.dictateAwaitsAssetCheck = false
                self.setPhase(.idle)
            }
            self.localDictation?.discard()
        }
        model.onDictateTap = { [weak self] in self?.dictateTapped() }
        model.onLocalDictateTap = { [weak self] in self?.dictateTapped() }
        model.onOpenAppToDictate = { [weak self] in self?.dictateTapped() }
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
        model.onDictationBlockAction = { [weak self] _ in self?.openAppToRecord() }
    }

    private func observeBridge() {
        observers = [
            KeyboardBridgeSignalObserver(.snapshot) { [weak self] in
                MainActor.assumeIsolated { self?.syncDictation() }
            },
            KeyboardBridgeSignalObserver(.preferences) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let before = self.preferences
                    self.reloadPreferences()
                    self.host?.syncSettings()
                    self.syncDictation()
                    // A new engine, model, or capture mode takes effect in a keyboard that's
                    // already showing, not only the next one.
                    let after = self.preferences
                    if self.isShown, before.warmEngine != after.warmEngine
                        || before.parakeetVariant != after.parakeetVariant || before.captureMode != after.captureMode {
                        KeyboardDiagnostics.log.info("engine: settings changed to \(after.warmEngine.rawValue)")
                        self.checkSpeechAssets()
                        self.warmUpEngine()
                    }
                }
            },
        ]
    }

    private func reloadPreferences() {
        preferences = KeyboardKitPreferences.current
    }

    private func makeLocalDictation() -> KeyboardLocalDictation {
        if let localDictation { return localDictation }
        let dictation = KeyboardLocalDictation(hostView: view)
        dictation.preferences = { [weak self] in self?.preferences ?? .default }
        dictation.typingModelState = { [weak self] in self?.typingModelState ?? "off" }
        dictation.onPhaseChange = { [weak self] _ in
            self?.syncDictation()
            self?.schedulePoll()
        }
        dictation.onLoudness = { [weak self] db in self?.model.liveLoudnessDB = db }
        dictation.onOutcome = { [weak self] outcome in
            guard let self else { return false }
            self.finishLocal(outcome)
            return true
        }
        dictation.heldDictationBridge = { [weak self] in self?.bridge }
        dictation.onCaptureUnavailable = { [weak self] in self?.inKeyboardUnavailable = true }
        localDictation = dictation
        return dictation
    }

    /// Wakes 4 times a second while shown, 20 while a dictation is under way (the warm
    /// session's level), so the snapshot heartbeat and results show without a Darwin wake-up.
    private func schedulePoll() {
        guard isShown else { return }
        let busy = localDictation?.isVisible == true || warmJobID != nil
        let interval: TimeInterval = busy ? 0.05 : 0.25
        guard pollTimer == nil || interval != pollInterval else { return }
        pollInterval = interval
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDictation() }
        }
    }

    private func reportFullAccess(force: Bool) {
        let now = Date().timeIntervalSince1970
        guard force || now - lastFullAccessReport > 5 else { return }
        lastFullAccessReport = now
        bridge?.recordFullAccess(hasFullAccess, at: now)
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
        reportFullAccess(force: false)
        let snapshot = bridge.snapshot().normalized(at: now)
        let warm = snapshot.isAvailable(at: now)
        if model.isWarmAvailable != warm { model.isWarmAvailable = warm }
        let inKeyboard = preferences.captureMode == .automatic && supportsInKeyboardCapture && !inKeyboardUnavailable
        if model.canDictateInKeyboard != inKeyboard { model.canDictateInKeyboard = inKeyboard }

        adoptWarmJobIfNeeded(snapshot: snapshot, now: now)
        // Results first, so a finished job's text goes in before its state reads as done.
        if isShown { deliverResults(bridge: bridge, now: now) }
        if let local = localDictation, local.isVisible {
            setPhase(local.phase == .transcribing ? .transcribing : (local.phase == .recording ? .recording : .starting))
        } else if let job = warmJobID {
            syncWarmJob(job, snapshot: snapshot, now: now)
        } else if dictateAwaitsAssetCheck {
            setPhase(.starting)
        } else if model.stagePhase != .failed {
            setPhase(.idle)
        }
        syncTypingModel(now: now)
        schedulePoll()
    }

    /// Smart context autocorrect: about once a second while the keys show, offers the neural
    /// typing model a load (after the keys are up, never while the keyboard dictates), and
    /// brings back one set aside for a dictation that has ended.
    private func syncTypingModel(now: TimeInterval) {
        guard isShown, let host, now - lastTypingModelSync >= 1 else { return }
        lastTypingModelSync = now
        // `isActive`, not `isVisible`: a touch-down's arming capture has already set the model aside.
        guard localDictation?.isActive != true else { return }
        // Never beside a speech model's load: the two would load at once (see `warmUpEngine`).
        guard !speechModelIsLoading else { return }
        host.typingModelResumesAfterDictation(memoryWarned: memoryWarned)
        host.syncTypingModel(hasFullAccess: hasFullAccess, memoryWarned: memoryWarned)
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
        if let warmJobID { settledJobIDs.insert(warmJobID) }
        warmJobID = nil
        warmJobDocument = nil
    }

    private func setPhase(_ phase: KeyboardDictationModel.StagePhase) {
        if model.stagePhase != phase { model.stagePhase = phase }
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

    private func showFailure(_ message: String) {
        model.failureMessage = message
        setPhase(.failed)
        failureClear?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.stagePhase == .failed else { return }
            self.model.failureMessage = nil
            self.setPhase(.idle)
        }
        failureClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - Dictate key

    /// Touch-down: in-keyboard capture opens the microphone now so the first words aren't lost.
    private func dictateKeyPressed() {
        guard model.route == .inKeyboard, warmJobID == nil, speechAssets == .ready else { return }
        // Where the keyboard's memory is tight, the typing model makes room before capture opens.
        host?.typingModelYieldsForDictation()
        _ = makeLocalDictation().arm()
    }

    /// A tap: the route table in `KeyboardDictationRoute` decides.
    private func dictateTapped() {
        model.dismissDictationBlock()
        // A tap before the model check finished waits for it (it's quick), so a dictation that
        // couldn't be transcribed here goes to Afterword before anything records.
        if #available(iOS 26.0, *), hasFullAccess, preferences.captureMode == .automatic,
           !inKeyboardUnavailable, !model.isWarmAvailable, speechAssets != .ready {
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
            captureMode: preferences.captureMode,
            supportsInKeyboardCapture: supportsInKeyboardCapture,
            inKeyboardUnavailable: inKeyboardUnavailable,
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
            captureMode: preferences.captureMode,
            supportsInKeyboardCapture: supportsInKeyboardCapture,
            inKeyboardUnavailable: inKeyboardUnavailable,
            isWarmSessionAvailable: model.isWarmAvailable,
            memory: memory
        )
        if route != .inKeyboard { localDictation?.discard() }
        let typing = typingModelState
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("route:", [
            ("route", "\(route)"),
            ("access", "\(hasFullAccess)"),
            ("mode", preferences.captureMode.rawValue),
            ("engine", preferences.warmEngine.rawValue),
            ("unavailable", "\(inKeyboardUnavailable)"),
            ("assets", "\(speechAssets)"),
            ("warm", "\(model.isWarmAvailable)"),
            ("typing", typing),
            ("typingReady", typing == "loaded" ? "true" : "false"),
        ] + KeyboardParakeet.memory().fields))
        switch route {
        case .needsFullAccess:
            host?.showFullAccessHint()
        case .warmSession:
            startWarm()
        case .inKeyboard:
            localJobDocument = currentDocument
            let local = makeLocalDictation()
            local.jobDocument = localJobDocument
            if !local.begin(style: model.style) {
                model.dictationBlock = .memory
            }
        case .insufficientMemory:
            model.dictationBlock = .memory
        case .openAppForWarmSession:
            openAppToRecord()
        }
    }

    private func stopTapped() {
        if dictateAwaitsAssetCheck {
            dictateAwaitsAssetCheck = false
            setPhase(.idle)
            return
        }
        if let local = localDictation, local.isVisible {
            local.stop()
        } else if let job = warmJobID, let bridge {
            bridge.send(.stop, jobID: job, style: model.style)
            KeyboardBridgeSignal.command.post()
        }
    }

    private func cancelTapped() {
        dictateAwaitsAssetCheck = false
        if let local = localDictation, local.isActive {
            local.cancel()
        } else if let job = warmJobID, let bridge {
            bridge.send(.cancel, jobID: job, style: model.style)
            KeyboardBridgeSignal.command.post()
            settleWarmJob()
        }
        setPhase(.idle)
    }

    private func select(_ style: DictationStyle) {
        model.style = style
        localDictation?.updateStyle(style)
        preferences.style = style
        if let bridge {
            bridge.updatePreferences { $0.style = style }
            KeyboardBridgeSignal.preferences.post()
        }
    }

    // MARK: - Warm session

    private func startWarm() {
        guard let bridge else { return }
        let job = UUID().uuidString
        warmJobID = job
        warmJobSentAt = Date().timeIntervalSince1970
        warmJobDocument = currentDocument
        bridge.send(.start, jobID: job, style: model.style, sentAt: warmJobSentAt, document: warmJobDocument)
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
        let job = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let document = currentDocument
        guard bridge.registerHandoff(
            KeyboardHandoffIntent(id: job, kind: .startRecording, createdAt: now, document: document),
            at: Date(timeIntervalSince1970: now)
        ) else {
            showFailure("Open Afterword to dictate")
            return
        }
        Self.handoffJob = (job, document)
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

    private func finishLocal(_ outcome: KeyboardLocalDictation.Outcome) {
        switch outcome {
        case .text(let text, let style):
            let typed = KeyboardDocument.autoInserts(isShown: isShown, started: localJobDocument, current: currentDocument)
            if typed {
                host?.insertDictation(text, style: style)
            } else {
                // Hidden, or now in another (or an unnamed) field: held, and offered as Paste
                // dictation rather than typed into a field it wasn't meant for.
                bridge?.setHeldDictation(KeyboardHeldDictation(text: text, document: localJobDocument, style: style))
            }
            // Stop to the text in the field, timed in the keyboard (never the text itself).
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("inserted:", [
                "how": typed ? "typed" : "held",
                "stopToField": localDictation?.lastStoppedAt.map {
                    KeyboardDiagnosticsLine.seconds(KeyboardLocalDictation.seconds($0.duration(to: .now)))
                },
            ]))
            setPhase(.idle)
        case .nothingHeard:
            showFailure("No speech heard")
        case .blocked(let block):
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
            showFailure(message)
        }
        localJobDocument = nil
        syncDictation()
    }

    /// The warm session's result for this keyboard's job (or a dictation handed to Afterword
    /// just now) goes in by itself only while the keyboard shows in the field it started in;
    /// anywhere else it, any other fresh result, and a held one for another field are offered.
    private func deliverResults(bridge: KeyboardBridge, now: TimeInterval) {
        var offer: (id: String, text: String, held: Bool, style: DictationStyle?)?
        if let result = bridge.pendingResult(at: now) {
            if settledJobIDs.contains(result.jobID) {
                // Already cancelled or settled by this keyboard: consume quietly without inserting.
                _ = bridge.claimResult(result.id)
            } else {
                let handoff = Self.handoffJob?.id == result.jobID ? Self.handoffJob : nil
                let ours = result.jobID == warmJobID || handoff != nil
                if ours {
                    let started = handoff?.document ?? warmJobDocument ?? result.document
                    if handoff != nil { Self.handoffJob = nil }
                    settledJobIDs.insert(result.jobID)
                    if result.jobID == warmJobID { settleWarmJob() }
                    if KeyboardDocument.autoInserts(isShown: isShown, started: started, current: currentDocument),
                       bridge.claimResult(result.id) {
                        host?.insertDictation(result.text, style: result.style)
                    } else {
                        offer = (result.id, result.text, false, result.style)
                    }
                } else {
                    offer = (result.id, result.text, false, result.style)
                }
            }
        }
        if let held = bridge.heldDictation {
            switch held.delivery(in: currentDocument, at: now) {
            case .insert:
                bridge.setHeldDictation(nil)
                host?.insertDictation(held.text, style: held.style)
            case .offer:
                if offer == nil { offer = (held.id, held.text, true, held.style) }
            case .expired:
                bridge.setHeldDictation(nil)
            }
        }
        offered = offer
        if model.offeredDictation != offer?.text { model.offeredDictation = offer?.text }
    }

    private func pasteOffered() {
        guard let offer = offered, let bridge else { return }
        if offer.held {
            bridge.setHeldDictation(nil)
        } else if !bridge.claimResult(offer.id) {
            return
        }
        host?.insertDictation(offer.text, style: offer.style)
        offered = nil
        model.offeredDictation = nil
    }
}
