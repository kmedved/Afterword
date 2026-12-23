import Combine
import UIKit
import AfterwordCore

/// The experimental full keyboard: a 3-slot suggestion strip, QWERTY keys with the Dictate key
/// right of space, long-press accents, and the recording panel that replaces both while Afterword records.
/// Dictation state comes from the same `KeyboardDictationModel` the dictation bar uses.
@MainActor
final class FullKeyboardView: UIView {
    let model: KeyboardDictationModel
    let engine: FullKeyboardEngine
    weak var hostController: UIInputViewController? {
        didSet {
            configureGlobe()
            // The host spells and autocorrects in the input mode's language.
            hostController?.primaryLanguage = engine.language.inputModeLanguage
        }
    }

    /// Fixtures force the orientation; the keyboard follows its field.
    var orientationOverride: KeyboardOrientation? { didSet { setNeedsLayout() } }
    /// Haptics need Full Access.
    var allowsHaptics: () -> Bool = { false }
    /// Draws a stand-in backdrop where there is no system keyboard behind the view.
    var drawsBackdrop = false { didSet { applyAppearance() } }
    /// The keys typed, deleted, or pasted something (Learn how I type follows dictations).
    var onTextEdit: (() -> Void)?
    /// Undo dictation took the last dictation back.
    var onUndoDictation: (() -> Void)?
    /// The return key is about to type its line break.
    var onReturnKey: (() -> Void)?

    let stripView = KeyboardStripView()
    /// The keys' touch surface; tests feed it touch samples.
    let plane: KeyboardKeyPlaneView
    let callout = KeyCalloutView()
    let accentCallout = AccentCalloutView()
    let dictateKey = DictateKeyControl()
    /// The 中 key and its state (Settings › Keyboard › Translation; `FullKeyboardView+Translation`).
    let translateKey = TranslateKeyControl()
    let translation = KeyboardTranslationState()
    let globeButton = UIButton(type: .custom)
    /// The words' side of the soft edge the recording bar's dots come out of the Dictate key behind
    /// (`StripRevealMask`); only while the bar is coming, shown, or going.
    var wordsMask: StripRevealMask?
    var recordingPanel: DictateRecordingPanel?
    private var styleMenu: DictationStyleMenuView?
    private(set) var palette = FullKeyboardPalette(isDark: false)
    private var didApplyPalette = false
    private var subscriptions: Set<AnyCancellable> = []
    private var modelRefreshPending = false
    var showsRecording = false
    /// The Dictate key's last tap or hold started a dictation here (not by opening Afterword).
    private var dictatingFromDictateKey = false
    /// A finger on the bar where no word is: holding it dictates as holding the Dictate key does.
    private var barHold = DictateKeyGesture()
    private var barHoldTouch: UITouch?
    private var barHoldWork: DispatchWorkItem?
    private(set) var lastDictation: DictationUndo?
    private let inputModeListTouch = InputModeListTouch()

    /// A word you typed whose slot you held: the strip offers Add to vocabulary until the text
    /// changes (`FullKeyboardView+Vocabulary`).
    var vocabularyOffer: String?
    private var undoHideWork: DispatchWorkItem?
    /// The Dictate key was tapped without Full Access: the strip says what dictation needs.
    var showsFullAccessHint = false
    var fullAccessHintHideWork: DispatchWorkItem?
    /// How long the Full Access hint stays unless a key or the strip is used first.
    static let fullAccessHintDuration: TimeInterval = 8
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    /// Every key's touch-down tick, straight through `CHHapticEngine`. The Dictate key's hold and
    /// its menu keep `haptics`' fuller thud.
    var coreHapticsTicks: CoreHapticsKeyTickDriver?

    func activeCoreHapticsTicks() -> CoreHapticsKeyTickDriver {
        if let existing = coreHapticsTicks { return existing }
        let created = CoreHapticsKeyTickDriver()
        coreHapticsTicks = created
        return created
    }

    private let selectionHaptics = UISelectionFeedbackGenerator()
    private(set) lazy var trackpadHaptics: TrackpadHapticFeedback = {
        let feedback = TrackpadHapticFeedback(driver: UIKitTrackpadHapticDriver(selectionGenerator: selectionHaptics))
        feedback.allowsHaptics = { [weak self] in self?.allowsHaptics() ?? false }
        return feedback
    }()
    let clipboard = KeyboardClipboardTracker()
    /// What the strip's Paste chip offers now.
    var stripOffer: KeyboardClipboardOffer?
    struct TapOffsetsKey: Equatable {
        let hasModel: Bool
        let journalID: ObjectIdentifier?
        let keysRevision: Int
        let layoutRevision: Int
    }
    var lastTapOffsetsKey: TapOffsetsKey?
    /// A paste iOS asked about or refused: the strip points to the setting that stops it.
    var showsAllowPasteHint = false
    var allowPasteHintHideWork: DispatchWorkItem?
    static let allowPasteHintDuration: TimeInterval = 8

    // MARK: Emoji (Settings › Keyboard › Emoji; FullKeyboardView+Emoji.swift)

    /// The keys' target: the field, or the emoji search while you search.
    let routedTarget: EmojiRoutedTarget
    /// Fixtures turn the emoji key, and with it the emoji suggestions, on or off; otherwise the
    /// App Group's switches.
    var emojiOverride: Bool? { didSet { refreshEmojiKey() } }
    /// The strip offers emoji here: a field that takes emoji.
    var showsEmojiSuggestions = false
    /// Where emoji use is kept; fixtures give a seeded store.
    var makeEmojiUsage: () -> EmojiUsageStore = { EmojiUsageStore() } {
        didSet { cachedEmojiUsage = nil }
    }
    private var cachedEmojiUsage: EmojiUsageStore?
    var currentEmojiUsage: EmojiUsageStore {
        if let cachedEmojiUsage { return cachedEmojiUsage }
        let created = makeEmojiUsage()
        cachedEmojiUsage = created
        return created
    }
    var emojiLibrary: EmojiLibrary?
    var emojiPanel: EmojiPanelView?
    var emojiSearchField: EmojiSearchField?
    var emojiResults: EmojiRowView?
    var emojiResultEntries: [Int] = []
    var emojiSearchLift: CGFloat = 0

    init(model: KeyboardDictationModel, target: KeyboardTextTarget, autocorrect: AutocorrectEngine? = nil) {
        self.model = model
        routedTarget = EmojiRoutedTarget(document: target)
        engine = FullKeyboardEngine(target: routedTarget, autocorrect: autocorrect)
        plane = KeyboardKeyPlaneView(engine: engine)
        super.init(frame: .zero)
        backgroundColor = .clear

        addSubview(stripView)
        // Under the keys' plane (which passes strip touches through) and the recording panel.
        addSubview(translateKey)
        translateKey.isHidden = true
        addSubview(plane)
        addSubview(dictateKey)
        addSubview(globeButton)
        addSubview(callout)
        addSubview(accentCallout)
        accentCallout.isHidden = true

        stripView.onSelectSuggestion = { [weak self] suggestion in
            guard let self else { return }
            self.keyFeedback()
            if suggestion.kind == .emoji {
                self.recordEmojiUse(suggestion.replacement)
            }
            #if AFTERWORD_DISTRIBUTION
            self.engine.acceptSuggestion(suggestion)
            #else
            self.engine.acceptSuggestionNotingTraining(suggestion)
            #endif
        }
        stripView.onHoldSuggestion = { [weak self] suggestion in self?.offerVocabulary(suggestion) }
        stripView.onPullUndo = { [weak self] in
            // Never while dictation owns the bar (the recording panel and its Live Word Preview).
            guard let self, !self.showsRecording, self.recordingPanel == nil,
                  self.engine.undoCorrectionFromPull() else { return }
            self.keyFeedback()
        }
        stripView.onUndoDictation = { [weak self] in self?.undoDictation() }
        stripView.onUndoTranslation = { [weak self] in self?.undoTranslation() }
        translation.onPendingHoldChange = { [weak model] pending in model?.translatesNextDictation = pending }
        translateKey.onTap = { [weak self] in self?.translateKeyTapped() }
        translateKey.onHold = { [weak self] in self?.translateKeyHeld() }
        translateKey.onHoldRelease = { [weak self] in self?.translateKeyReleased() }
        translateKey.yieldsTouch = { [weak self] point in
            guard let self else { return false }
            return self.engine.takesStripTouch(at: self.translateKey.convert(point, to: self.plane))
        }
        stripView.onPaste = { [weak self] in self?.pasteFromClipboard() }
        stripView.onOpenAppFromHint = { [weak self] in self?.openSetupFromHint() }
        stripView.onDismissNotice = { [weak self] in self?.dismissStripNotice() }
        stripView.onOpenNotice = { [weak self] in
            guard let self else { return }
            self.keyFeedback()
            if self.dictationBlockNotice != nil { return self.model.performDictationBlockAction() }
            if self.showsAllowPasteHint {
                self.openPasteSettingsFromHint()
                return
            }
            if let word = self.vocabularyOffer {
                self.addToVocabulary(word)
                return
            }
            if self.stoppedNotice != nil {
                self.model.onPasteDictation?()
                return self.refreshStrip()
            }
            if self.savedRecordingNotice != nil {
                self.model.onRetrySavedRecording?()
                return self.refreshStrip()
            }
            if self.translationNotice != nil { return self.performTranslationNoticeAction() }
            if self.showsFullAccessHint { return self.openSetupFromHint() }
        }
        stripView.onNextKeyboard = { [weak self] in
            // Never where Apple's keyboard is split, where the strip doesn't offer it either
            // (`InputModeListTouch`).
            guard let self, self.currentPosture?.splitsKeyboard == false else { return }
            self.hostController?.advanceToNextInputMode()
        }
        stripView.onKeyboardListTouch = { [weak self] chip, event in
            if event.touches(for: chip)?.first?.phase == .began { _ = self }
            guard let self, let controller = self.hostController else { return }
            self.inputModeListTouch.forward(chip, with: event, to: controller, alwaysHoldsBackTap: true)
        }

        globeButton.accessibilityLabel = String(localized: "Next keyboard")
        globeButton.isAccessibilityElement = true

        dictateKey.onPress = { [weak self] at in self?.model.onDictateKeyPress?(at) }
        dictateKey.onPressAbandoned = { [weak self] in self?.model.onDictateKeyAbandon?() }
        dictateKey.onHold = { [weak self] in self?.dictateKeyHeld() }
        dictateKey.onHoldRelease = { [weak self] in self?.dictateKeyReleased() }
        dictateKey.onMenuOpen = { [weak self] point in
            guard let self else { return }
            // Styles and languages are for dictation, which needs Full Access.
            guard self.model.hasFullAccess else {
                self.showFullAccessHint()
                return
            }
            self.showStyleMenu()
            self.forwardMenuPoint(point, release: false)
        }
        dictateKey.onMenuDrag = { [weak self] point in self?.forwardMenuPoint(point, release: false) }
        dictateKey.onMenuRelease = { [weak self] point in self?.forwardMenuPoint(point, release: true) }
        dictateKey.yieldsTouch = { [weak self] point in
            guard let self, self.dictateKey.inStrip else { return false }
            return self.engine.takesStripTouch(at: self.dictateKey.convert(point, to: self.plane))
        }

        plane.onKeyDown = { [weak self] _ in self?.keyFeedback() }
        plane.onAccentMenuOpened = { [weak self] in self?.selectionFeedback() }
        engine.onSelectionStep = { [weak self] in self?.selectionFeedback() }
        engine.onTrackpadHaptic = { [weak self] event in self?.trackpadHaptics.handle(event) }
        engine.onTrackpadMovement = { [weak self] time in self?.trackpadHaptics.keepWarmDuringMovement(at: time) }
        engine.onChange = { [weak self] in self?.engineChanged() }
        engine.onEdit = { [weak self] in
            guard let self else { return }
            if self.routedTarget.isSearching {
                self.refreshEmojiSearch()
                return
            }
            if self.routedTarget.isComposing {
                self.refreshTranslationCompose()
                return
            }
            self.hideUndo()
            self.translationDidEdit()
            self.vocabularyOffer = nil
            self.hideFullAccessHint()
            self.hideAllowPasteHint()
            self.refreshReturnKey()
            self.refreshStrip()
            self.onTextEdit?()
        }
        engine.onReturn = { [weak self] in
            guard self?.routedTarget.isRouted == false else { return }
            self?.onReturnKey?()
        }
        engine.onEmojiKey = { [weak self] in self?.emojiKeyTapped() }
        engine.onHoldSpaceDictate = { [weak self] in self?.dictateKeyHeld(from: "space_hold") }
        // A dictation under way keeps its job: the hold is the trackpad then, so it can't start a
        // second dictation whose Done would stop the wrong one.
        engine.mayHoldSpaceDictate = { [weak self] in
            guard let self, !self.showsRecording, self.recordingPanel == nil else { return false }
            return self.model.stagePhase == .idle || self.model.stagePhase == .failed
        }
        routedTarget.onSearchReturn = { [weak self] in self?.endEmojiSearch() }

        model.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefreshFromModel() }
            .store(in: &subscriptions)
        // A live preview's words redraw the recording panel alone, not the whole keyboard.
        model.onLivePreviewChange = { [weak self] in
            guard let self, let panel = self.recordingPanel, self.showsRecording else { return }
            panel.setPreview(self.model.livePreviewText)
        }

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitVerticalSizeClass.self]) { (view: FullKeyboardView, _) in
            view.applyAppearance()
            view.setNeedsLayout()
        }

        let initialSettings = FullKeyboardSettings()
        engine.performBatchUpdates {
            engine.autocorrect.isEnabled = initialSettings.autocorrect
            engine.autocorrect.setVocabulary(KeyboardKitPreferences.current.vocabulary.cleanedTerms)
            engine.autoCapitalizes = initialSettings.autoCapitalization
            stripView.pullUndoEnabled = initialSettings.pullDownToUndoAutocorrect
            engine.periodPunctuation = initialSettings.periodPunctuation
            engine.holdSpaceDictates = initialSettings.holdSpaceDictates
            syncCommaPeriodKeys()
            refreshEmojiKey()
            syncSpatialAutocorrect()
            syncSwipeTyping()
            engine.configureForField()
        }
        applyAppearance()
        refreshFromModel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Size

    static func orientation(for traits: UITraitCollection) -> KeyboardOrientation {
        traits.verticalSizeClass == .compact ? .landscape : .portrait
    }

    var orientation: KeyboardOrientation {
        orientationOverride ?? Self.orientation(for: traitCollection)
    }

    var preferredHeight: CGFloat {
        keysHeight + lift
    }

    /// The strip and the keys, without the lift.
    private var keysHeight: CGFloat {
        KeyboardLayout.height(
            for: orientation, posture: engine.posture, phoneSize: engine.phoneSize
        )
    }

    /// Room above the strip for the emoji search results. The strip itself keeps its height in
    /// every state, the recording bar's included.
    private var lift: CGFloat { emojiSearchLift + translation.composeLift }

    /// Asks the host to apply `preferredHeight` now (the keyboard extension resizes itself).
    var onPreferredHeightChange: (() -> Void)?

    /// How much of the lift the view actually has yet, so nothing jumps before the host grows it.
    var appliedLift: CGFloat {
        max(0, min(lift, bounds.height - keysHeight))
    }

    /// Reads which device and posture the keyboard is on, and how far iOS set it in from the
    /// screen's sides, from its window. The Duo's unfolded screen has regular size classes either
    /// way up, so the size classes alone can't tell its postures apart.
    private func syncPosture() {
        guard let screen = window?.windowScene?.screen ?? window?.screen else { return }
        let size = Self.simulatedFoldableScreen ?? screen.bounds.size
        let posture = KeyboardPosture.current(screenSize: size, isFoldable: Self.simulatedFoldableScreen != nil || Self.isFoldable)
        let inset = posture == .phone ? 0 : max(0, (size.width - bounds.width) / 2)
        let phoneSize = KeyboardPhoneSize.current(screenSize: size)
        let postureChanges = posture != engine.posture
        let heightChanges = postureChanges || phoneSize != engine.phoneSize
        engine.posture = posture
        engine.phoneSize = phoneSize
        engine.windowInset = inset
        syncGlobe()
        if postureChanges { refreshStrip() }
        if heightChanges { onPreferredHeightChange?() }
    }

    /// The posture as the keyboard's window shows it now; nil on the Duo before it has one.
    var currentPosture: KeyboardPosture? { KeyboardPosture.current(in: window) }

    /// Afterword's globe key where iOS asks for one.
    private func syncGlobe() {
        let globe = model.needsGlobeKey
        guard engine.showsGlobe != globe else { return }
        engine.showsGlobe = globe
        setNeedsLayout()
    }

    /// Afterword (CBT-57): the real-tap replay bench (`TypingReplayBenchTests`) sets the Duo's
    /// screen here so its keys land where the recorded taps were; nil everywhere else.
    static var simulatedFoldableScreen: CGSize?

    /// The iPhone Duo (`KeyboardPosture.foldableModels`), read once per process.
    static let isFoldable: Bool = {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return KeyboardPosture.foldableModels.contains(simulated)
        }
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return KeyboardPosture.foldableModels.contains(model)
    }()

    // MARK: - Host events

    private var warmedTextChecker = false

    func warmUpTextCheckerAsync() {
        guard !warmedTextChecker else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let checker = self.engine.autocorrect.checker as? SystemTextChecker else { return }
            self.warmedTextChecker = true
            checker.warmUp()
            self.engine.refreshSuggestions()
        }
    }

    func loadLexicon(_ lexicon: UILexicon) {
        engine.autocorrect.loadLexicon(lexicon)
        engine.refreshSuggestions()
    }

    func loadLexiconEntries(_ entries: [(userInput: String, documentText: String)]) {
        engine.autocorrect.loadLexiconEntries(entries)
        engine.refreshSuggestions()
    }

    /// The field or its contents changed outside these keys.
    func textDidChange() {
        applyAppearance()
        // While you search emoji the keys still type the query, whatever the host changed.
        if routedTarget.isSearching {
            refreshReturnKey()
            return
        }
        // The compose bar likewise. Moved to another field (or this one turned literal), the bar
        // closes and the field change is handled as any other, its logging check included.
        if routedTarget.isComposing {
            translationTextDidChange()
            if routedTarget.isComposing {
                refreshReturnKey()
                return
            }
        }
        if engine.didSwitchField {
            plane.cancelAllTouches()
            // Afterword: nothing of the new field is logged before its traits are checked.
            engine.typingLog = nil
            engine.configureForField()
            syncDiagnosticLogging()
            refreshEmojiKey()
        } else {
            syncDiagnosticLogging()
            engine.textDidChange()
        }
        // Another field, or somewhere it can't take the dictation back from: no Undo there.
        if let undo = lastDictation, !undo.belongs(to: engine.target.documentIdentifier) || undoPlan(undo) == nil {
            hideUndo()
        }
        translationTextDidChange()
        refreshReturnKey()
        refreshStrip()
    }

    /// The keyboard came on screen for a (possibly new) field.
    func prepareForField() {
        stripView.appearing = true
        // A dictation's Undo never follows the keyboard into another field.
        hideUndo()
        translationPrepareForField()
        closeEmojiPanel()
        syncSettings()
        engine.journal?.refreshNow()
        plane.cancelAllTouches()
        trackpadHaptics.tearDown()
        // Afterword: nothing of the new field is logged before its traits are checked.
        engine.typingLog = nil
        engine.configureForField()
        syncDiagnosticLogging()
        refreshReturnKey()
        applyAppearance()
        refreshStrip()
        dismissStyleMenu()
        if allowsHaptics() {
            activeCoreHapticsTicks().prepare()
            selectionHaptics.prepare()
        }
    }

    /// The keyboard is on screen: from here the strip's words roll as they change.
    func keyboardDidAppear() {
        stripView.appearing = false
    }

    /// Releases transient popups and idle Metal panels when the keyboard hides while keeping the
    /// core key plane and lexicon warm for instant re-appearance.
    func keyboardDidDisappear() {
        closeEmojiPanel()
        dismissStyleMenu()
        plane.cancelAllTouches()
        endCalloutLinger()
        if !showsRecording, let panel = recordingPanel {
            panel.tearDown()
            panel.removeFromSuperview()
            recordingPanel = nil
        }
    }

    /// Frees non-essential UI and Metal drawables when the extension approaches its memory ceiling.
    func handleMemoryWarning() {
        KeyboardKeyPlaneView.purgeCaches()
        dismissStyleMenu()
        if !engine.isTrackpadActive {
            trackpadHaptics.tearDown()
        }
        coreHapticsTicks?.tearDown()
        coreHapticsTicks = nil
        if emojiPanel == nil {
            emojiLibrary = nil
            EmojiLibrary.evictCached()
        }
        emojiPanel?.glyphs.purge()
        if !showsRecording, let panel = recordingPanel {
            panel.tearDown()
            panel.removeFromSuperview()
            recordingPanel = nil
        }
    }

    /// Afterword inserted a dictation between `before` and `after`; offer to take it back until the
    /// next edit, or until it can't be found from the cursor.
    func didInsertDictation(_ text: String, before: String = "", after: String = "") {
        lastDictation = DictationUndo(text: text, before: before, after: after, document: engine.target.documentIdentifier)
        refreshStrip()
        undoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideUndo() }
        undoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        refreshReturnKey()
        // A hold on 中 started this dictation: it goes in as Mandarin.
        translateDictationIfHeld(text, before: before, after: after)
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let lift = appliedLift
        engine.performBatchUpdates {
            syncPosture()
            let isLandscape = orientation == .landscape
            engine.typingLog?.viewGeometry(size: bounds.size, safeArea: safeAreaInsets)
            engine.orientation = orientation
            engine.horizontalInset = isLandscape ? max(safeAreaInsets.left, safeAreaInsets.right) : 0
            engine.width = bounds.width
            engine.availableHeight = bounds.height - lift
        }
        engine.typingLog?.commitGeometry()
        syncSpatialAutocorrect()
        let layout = engine.layout

        let content = CGRect(x: 0, y: lift, width: bounds.width, height: bounds.height - lift)
        plane.frame = content
        callout.origin = content.origin
        accentCallout.frame = content
        stripView.frame = layout.stripFrame.offsetBy(dx: 0, dy: lift)
        // 中 (Settings › Keyboard › Translation) takes its room from the slot beside it.
        stripView.slotFrames = translationTrimmed(slots: layout.stripSlotFrames.map { $0.offsetBy(dx: -layout.stripFrame.minX, dy: -layout.stripFrame.minY) })
        stripView.pillInset = layout.metrics.stripInset
        stripView.textCenterY = layout.metrics.stripTextCenter
        stripView.chipHeight = layout.metrics.stripChipHeight
        stripView.appleBar = layout.metrics.appleBar
        stripView.dividerBesideDictate = layout.metrics.appleBar && layout.key(.dictate).map { $0.row < 0 } == true
        stripView.hintBand = layout.stripHintBand.offsetBy(dx: -layout.stripFrame.minX, dy: -layout.stripFrame.minY)
        stripView.barMidX = layout.stripBarFrame.midX - layout.stripFrame.minX
        // The bar from the keyboard's top to the strip's bottom, stopping before the Afterword cell's buffer.
        var bar = CGRect(x: layout.stripBarFrame.minX, y: 0, width: layout.stripBarFrame.width, height: layout.stripBarFrame.maxY)
        if let dictate = layout.key(.dictate), dictate.row < 0 {
            bar.size.width = min(layout.stripFrame.maxX, dictate.hitFrame.minX) - bar.minX
        }
        stripView.barTouchFrame = translationTrimmed(bar: bar.offsetBy(dx: -layout.stripFrame.minX, dy: -layout.stripFrame.minY))

        dictateKey.cornerRadius = layout.metrics.cornerRadius
        if let dictate = layout.key(.dictate) {
            dictateKey.inStrip = dictate.row < 0
            // Bounds and centre: the key may be mid-scale as the recording bar comes and goes.
            let hit = dictate.hitFrame.offsetBy(dx: 0, dy: lift)
            dictateKey.bounds = CGRect(origin: .zero, size: hit.size)
            dictateKey.center = CGPoint(x: hit.midX, y: hit.midY)
            dictateKey.keycapFrame = dictate.frame.offsetBy(dx: -dictate.hitFrame.minX, dy: -dictate.hitFrame.minY)
            dictateKey.markCenterY = layout.metrics.stripTop + layout.metrics.stripTextCenter - dictate.hitFrame.minY
        }
        if let globe = layout.key(.globe), (emojiPanel == nil || routedTarget.isSearching) {
            globeButton.isHidden = false
            globeButton.frame = globe.hitFrame.offsetBy(dx: 0, dy: lift)
        } else {
            globeButton.isHidden = true
        }
        layoutEmoji(content: content, lift: lift)

        if let panel = recordingPanel {
            applyRecordingPanelLayout(panel)
        }
        if let menu = styleMenu, let dictate = layout.key(.dictate) {
            menu.frame = bounds
            menu.anchor = dictate.frame
        }
        layoutTranslation()
        plane.setNeedsDisplay()
        updateCallout()
    }

    // MARK: - State

    func applyAppearance() {
        let next = FullKeyboardPalette(isDark: FullKeyboardPalette.isDark(traits: traitCollection))
        backgroundColor = drawsBackdrop ? next.backdrop : .clear
        stripView.inSystemPlatter = !drawsBackdrop
        guard next != palette || !didApplyPalette else { return }
        didApplyPalette = true
        palette = next
        stripView.palette = next
        plane.palette = next
        callout.palette = next
        callout.setNeedsDisplay()
        accentCallout.palette = next
        dictateKey.palette = next
        translateKey.palette = next
        translation.composeBar?.palette = next
        translation.previewRow?.palette = next
        recordingPanel?.palette = next
        styleMenu?.palette = next
        emojiPanel?.palette = next
        emojiSearchField?.palette = next
        emojiResults?.palette = next
    }

    func refreshReturnKey() {
        plane.returnStyle = ReturnKeyStyle(engine.target.returnKeyType)
        plane.returnIsEnabled = ReturnKeyStyle.isEnabled(
            automatically: engine.target.enablesReturnKeyAutomatically,
            hasText: engine.target.hasText
        )
    }

    private func scheduleRefreshFromModel() {
        guard !modelRefreshPending else { return }
        modelRefreshPending = true
        // The main run loop's block runs on the main thread; the package has no default
        // main-actor isolation (Hex's app target does), so say so.
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.modelRefreshPending = false
                self.refreshFromModel()
            }
        }
    }

    private func refreshFromModel() {
        dictateKey.isWarm = model.dictatesThroughApp
        dictateKey.opensAppToDictate = model.dictationTapOpensApp
        syncGlobe()
        let recording = model.stagePhase == .starting || model.stagePhase == .recording || model.stagePhase == .transcribing
        if recording != showsRecording {
            setRecording(recording)
        }
        refreshRecordingPanel()
        if let menu = styleMenu {
            menu.style = model.style
        }
        syncTranslationHold()
        refreshStrip()
    }

    func refreshStrip() {
        // Without Full Access the strip suggests and corrects like any keyboard's; what
        // dictation needs shows only once the Dictate key is tapped (`showFullAccessHint`).
        let status = model.failureMessage ?? translationStatus
        let translationResult = translationStripState
        let fieldIsEmpty = !engine.target.hasText && (engine.typingContext ?? "").isEmpty
        var clipboardOffer = clipboard.offer(
            textContentType: engine.target.textContentType,
            keyboardType: engine.target.keyboardType,
            autocorrectionType: engine.target.autocorrectionType,
            fieldIsEmpty: fieldIsEmpty,
            hasFullAccess: model.hasFullAccess,
            canSwitchKeyboard: currentPosture.map { !$0.splitsKeyboard } ?? false
        )
        // A dictation that didn't go in by itself comes before a copy, but not in a code field.
        if model.hasFullAccess, model.offeredDictation != nil {
            if clipboardOffer?.leadsToAppleKeyboard != true { clipboardOffer = .dictation }
        }
        stripOffer = clipboardOffer
        let quiet = lastDictation != nil || status != nil || clipboardOffer != nil || translationResult != nil
        let contextTail = String((engine.typingContext ?? engine.textBefore ?? "").suffix(48))
        let stripEmojiKey = StripEmojiCacheKey(
            raw: engine.suggestions,
            contextTail: contextTail,
            quiet: quiet,
            showsEmoji: showsEmojiSuggestions
        )
        var suggestions: [KeyboardSuggestion]
        if let cached = lastStripEmoji, cached.key == stripEmojiKey {
            suggestions = cached.result
        } else {
            let computed = withStripEmoji(engine.suggestions, quiet: quiet)
            lastStripEmoji = (stripEmojiKey, computed)
            suggestions = computed
        }
        // "Translating…" and a translation's Undo take the strip from the words.
        if translationStatus != nil || translationResult != nil { suggestions = [] }
        let fullAccessHint = showsFullAccessHint && !model.hasFullAccess
        let notice = dictationBlockNotice ?? allowPasteNotice ?? vocabularyNotice ?? stoppedNotice ?? savedRecordingNotice ?? fallbackStripNotice ?? translationNotice
        stripView.update(
            suggestions: suggestions,
            showsUndo: lastDictation != nil && translationResult == nil,
            statusText: status,
            clipboard: clipboardOffer,
            fullAccessHint: fullAccessHint,
            notice: notice,
            translation: translationResult
        )
        // 中 follows the strip's state (shown, hidden by a notice's chip, busy).
        translation.stripShowsNotice = fullAccessHint || notice != nil
        if translateKey.isHidden != (!showsTranslateKey && !translateKey.isHolding) || translateKey.isBusy != translation.isBusy {
            setNeedsLayout()
        }
    }

    private struct StripEmojiCacheKey: Equatable {
        let raw: [KeyboardSuggestion]
        let contextTail: String
        let quiet: Bool
        let showsEmoji: Bool
    }
    private var lastStripEmoji: (key: StripEmojiCacheKey, result: [KeyboardSuggestion])?

    /// Why the Dictate key can't dictate here, from iOS 26 (`KeyboardDictationBlock`): one line, Open
    /// Afterword, and ✕.
    var dictationBlockNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let block = model.dictationBlock else { return nil }
        return KeyboardStripNotice(title: block.line, detail: "", button: block.buttonTitle, dismissible: true)
    }

    /// The notice's ✕ puts away the notice that shows (only dismissible ones have one).
    func dismissStripNotice() {
        if dictationBlockNotice != nil { return model.dismissDictationBlock() }
        guard allowPasteNotice == nil, vocabularyNotice == nil else { return }
        if stoppedNotice != nil {
            model.onDismissOfferedDictation?()
            return refreshStrip()
        }
        if savedRecordingNotice != nil {
            model.onDismissSavedRecording?()
            return refreshStrip()
        }
        if fallbackStripNotice != nil {
            model.fallbackNotice = nil
            return refreshStrip()
        }
        if translationNotice != nil { hideTranslationNotice() }
    }

    /// The last dictation went to another engine than the one chosen: which, and why, with ✕.
    var fallbackStripNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let fallback = model.fallbackNotice else { return nil }
        return KeyboardStripNotice(title: fallback.title, detail: fallback.detail, button: "", dismissible: true)
    }

    /// A dictation that didn't go in by itself (it finished after the keyboard hid, or in
    /// another field): offered with Paste and ✕ until one is tapped.
    var stoppedNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let text = model.offeredDictation, !text.isEmpty else { return nil }
        return KeyboardStripNotice(
            title: model.fallbackNotice?.title ?? "Dictation ready", detail: text, button: "Paste", dismissible: true
        )
    }

    /// A recording the keyboard couldn't transcribe yet: Retry and ✕ until one is tapped, or
    /// the keyboard transcribes it by itself.
    var savedRecordingNotice: KeyboardStripNotice? {
        guard model.hasFullAccess, let saved = model.savedRecording else { return nil }
        let length = String(localized: "\(max(1, Int(saved.seconds.rounded()))) s recording")
        if saved.isRetrying {
            return KeyboardStripNotice(title: String(localized: "Transcribing saved dictation…"), detail: length, button: "")
        }
        return KeyboardStripNotice(
            title: String(localized: "Dictation saved"),
            detail: String(localized: "Couldn't transcribe yet · ") + length,
            button: String(localized: "Retry"),
            dismissible: true
        )
    }

    func refreshRecordingPanel() {
        guard let panel = recordingPanel, showsRecording else { return }
        panel.update(
            phase: model.recordingPhase,
            style: model.style
        )
        panel.setPreview(model.livePreviewText)
    }

    func makeRecordingPanel() -> DictateRecordingPanel {
        let panel = DictateRecordingPanel(loudness: { [weak model] in model?.liveLoudnessDB ?? -62 })
        panel.alpha = 0
        panel.onDone = { [weak self] in
            self?.model.onStopTap?()
        }
        panel.onCancel = { [weak self] in
            self?.model.onCancelTap?()
        }
        panel.onCycleStyle = { [weak self] in
            guard let self else { return }
            self.model.onStyleSelected?(self.model.style.next)
        }
        applyRecordingPanelLayout(panel)
        insertSubview(panel, belowSubview: callout)
        recordingPanel = panel
        setNeedsLayout()
        return panel
    }

    func applyRecordingPanelLayout(_ panel: DictateRecordingPanel) {
        let layout = engine.layout
        panel.frame = recordingPanelFrame
        panel.horizontalInset = layout.horizontalInset
        panel.metrics = layout.metrics
        panel.sideKeyWidth = layout.modifierWidth
        panel.column = layout.isSplit ? layout.liveColumn : nil
    }

    private func engineChanged() {
        if !engine.isTrackpadActive {
            trackpadHaptics.tearDown()
        }
        plane.invalidateChanges()
        updateCallout()
        refreshStrip()
        let showsGlobe = engine.layout.key(.globe) != nil && (emojiPanel == nil || routedTarget.isSearching)
        let expectedHex = engine.layout.key(.dictate)?.hitFrame.offsetBy(dx: 0, dy: appliedLift)
        if globeButton.isHidden == showsGlobe || (expectedHex != nil && dictateKey.frame != expectedHex) {
            setNeedsLayout()
        }
    }

    private func updateCallout() {
        if let menu = engine.activeAccentMenu {
            endCalloutLinger()
            callout.show(nil, label: "")
            accentCallout.show(menu)
            return
        }
        accentCallout.show(nil)
        let layout = engine.layout
        if let key = engine.previewKey, let balloon = layout.balloon(for: key) {
            endCalloutLinger()
            let label = KeyboardKeyPlaneView.keycapLabel(engine.displayLabel(for: key))
            callout.show(balloon, label: label, style: KeyCalloutView.style(for: label))
            shownPreviewKind = key.kind
        } else if let kind = shownPreviewKind, calloutLingerWork == nil, engine.touches.isEmpty {
            // The finger lifted: Apple's pop-up and its grey key stay up 3 frames more (about
            // 50 ms after the letter lands, iOS 27.2 at 60 fps), then go in one frame.
            plane.lingeringKind = kind
            let work = DispatchWorkItem { [weak self] in self?.endCalloutLinger() }
            calloutLingerWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + KeyCalloutView.linger, execute: work)
        } else if calloutLingerWork == nil {
            shownPreviewKind = nil
            callout.show(nil, label: "")
        }
    }

    /// The key whose pop-up is up, or lingering after the finger lifted.
    private var shownPreviewKind: KeyKind?
    private var calloutLingerWork: DispatchWorkItem?

    private func endCalloutLinger() {
        calloutLingerWork?.cancel()
        calloutLingerWork = nil
        guard plane.lingeringKind != nil || shownPreviewKind != nil else { return }
        plane.lingeringKind = nil
        if engine.previewKey == nil {
            shownPreviewKind = nil
            callout.show(nil, label: "")
        }
    }

    // MARK: - Actions

    /// The system key click (`KeyboardInputView`), one for every key, delete and shift too:
    /// Apple's keyboard plays other sounds for those, but the click is the only keyboard sound
    /// a keyboard may play. Tests count it.
    var playInputClick: () -> Void = { UIDevice.current.playInputClick() }

    /// Releases Core Haptics resources when the keyboard hides or tears down.
    func tearDownKeyHaptics() {
        coreHapticsTicks?.tearDown()
        coreHapticsTicks = nil
    }

    /// A key went down (or delete repeated): its click, and its tick while haptics are allowed.
    func keyFeedback() {
        playInputClick()
        if allowsHaptics() { activeCoreHapticsTicks().tick() }
    }

    func selectionFeedback() {
        if allowsHaptics() {
            selectionHaptics.selectionChanged()
            selectionHaptics.prepare()
        }
    }

    /// A tap or still hold on the Dictate key, or a hold on the bar where no word is (`from`).
    func dictateKeyHeld(from source: String = "dictate_key") {
        if allowsHaptics() { haptics.impactOccurred() }
        dismissStyleMenu()
        switch model.route {
        case .setUp:
            // Dictation needs Full Access (the microphone and the App Group): say so,
            // instead of a dictation that can't start.
            dictatingFromDictateKey = false
            showFullAccessHint()
        case .warm:
            dictatingFromDictateKey = true
            model.onDictateTap?()
        case .inKeyboard:
            dictatingFromDictateKey = true
            model.onLocalDictateTap?()
        case .opensApp:
            // The strip says why (with its button) when there's a reason; otherwise Afterword
            // opens to record through its warm session.
            dictatingFromDictateKey = false
            model.dictateWhereUnavailable()
        }
    }

    /// Push to talk: lifting the finger after a hold finishes the dictation the hold started,
    /// as Done does. A hold that opened Afterword has nothing to finish here.
    func dictateKeyReleased(from source: String = "dictate_key_release") {
        guard dictatingFromDictateKey else { return }
        dictatingFromDictateKey = false
        model.onStopTap?()
    }

    // MARK: - Holding the bar

    /// Apple's long press: a still finger this long on the bar where no word is dictates.
    static let barHoldDuration: TimeInterval = 0.4

    /// Whether a finger at `point` may hold the bar to dictate. Only touches nothing else took
    /// reach here (an empty slot, beside the Dictate key, a bar with no words); a word's slot,
    /// the Dictate key and the keys take their own. Not while the bar shows the Full Access hint
    /// or a notice, or a dictation, the emoji panel or the style menu is up.
    private func takesBarHold(at point: CGPoint) -> Bool {
        let m = engine.layout.metrics
        let bar = CGRect(x: 0, y: appliedLift, width: bounds.width, height: m.stripTop + m.stripHeight)
        guard bar.contains(point), !showsRecording, emojiPanel == nil, styleMenu == nil,
              !(showsFullAccessHint && !model.hasFullAccess), vocabularyNotice == nil, stoppedNotice == nil, translationNotice == nil,
              fallbackStripNotice == nil
        else { return false }
        return model.stagePhase == .idle || model.stagePhase == .failed
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard barHoldTouch == nil, let touch = touches.first, takesBarHold(at: touch.location(in: self)) else {
            super.touchesBegan(touches, with: event)
            return
        }
        barHoldTouch = touch
        barHold.touchDown(at: touch.location(in: self))
        let work = DispatchWorkItem { [weak self] in self?.barHoldElapsed() }
        barHoldWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.barHoldDuration, execute: work)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesMoved(touches, with: event)
            return
        }
        // A slide before the hold is no hold (the bar has no menu); after it, moves don't matter.
        if barHold.touchMoved(to: touch.location(in: self)) == .openMenu { endBarHold() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesEnded(touches, with: event)
            return
        }
        // A tap does nothing; lifting after the hold finishes the dictation it started.
        let output = barHold.touchUp()
        endBarHold()
        if output == .release { dictateKeyReleased(from: "bar_release") }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = barHoldTouch, touches.contains(touch) else {
            super.touchesCancelled(touches, with: event)
            return
        }
        // As the Dictate key's: a hold that already fired keeps dictating (Done finishes it).
        endBarHold()
    }

    private func barHoldElapsed() {
        barHoldWork = nil
        guard barHoldTouch != nil, barHold.holdElapsed() == .hold else { return }
        guard let touch = barHoldTouch, takesBarHold(at: touch.location(in: self)) else {
            endBarHold()
            return
        }
        // The Dictate key's own path: its press (in-keyboard dictation arms) then its hold.
        model.onDictateKeyPress?(Date().timeIntervalSince1970)
        dictateKeyHeld(from: "bar_hold")
    }

    private func endBarHold() {
        barHoldWork?.cancel()
        barHoldWork = nil
        barHold.cancel()
        barHoldTouch = nil
    }

    /// Hold and slide: light the row under the finger, and pick it on release.
    private func forwardMenuPoint(_ point: CGPoint, release: Bool) {
        guard let menu = styleMenu else { return }
        let local = dictateKey.convert(point, to: menu)
        if release {
            menu.finishDrag(at: local)
        } else {
            menu.updateDrag(at: local)
        }
    }

    private func showStyleMenu() {
        guard styleMenu == nil, !showsRecording else { return }
        if allowsHaptics() {
            haptics.impactOccurred()
            haptics.prepare()
        }
        plane.cancelAllTouches()
        let menu = DictationStyleMenuView()
        menu.palette = palette
        menu.style = model.style
        menu.onHoverChanged = { [weak self] in self?.selectionFeedback() }
        menu.onOpenApp = { [weak self] in
            self?.dismissStyleMenu()
            self?.model.onOpenURL?(KeyboardLaunchRequest.home.url)
        }
        menu.onStyle = { [weak self] style in
            self?.model.onStyleSelected?(style)
            self?.dismissStyleMenu()
        }
        menu.onDismiss = { [weak self] in self?.dismissStyleMenu() }
        addSubview(menu)
        styleMenu = menu
        setNeedsLayout()
        layoutIfNeeded()
    }

    func dismissStyleMenu() {
        styleMenu?.removeFromSuperview()
        styleMenu = nil
    }

    /// Where the dictation is from the cursor, or nil when it can't be told apart from other
    /// text: right before the cursor (perhaps only its end shown), or found once around it.
    private func undoPlan(_ undo: DictationUndo) -> DictationUndo.Plan? {
        let target = engine.target
        guard undo.belongs(to: target.documentIdentifier) else { return nil }
        let selected = target.selectedText
        guard selected?.isEmpty ?? true else { return nil }
        let text = undo.text
        let before = target.documentContextBeforeInput ?? ""
        let after = target.documentContextAfterInput ?? ""
        // Right before the cursor, with what followed it when it went in still after the cursor.
        if after.hasPrefix(undo.after) || undo.after.hasPrefix(after),
           before.hasSuffix(text) || (!before.isEmpty && before.count < text.count && text.hasSuffix(before)) {
            return DictationUndo.Plan(toEnd: 0, delete: text.count, back: 0)
        }
        return undo.plan(before: before, after: after, selected: selected)
    }

    private func undoDictation() {
        guard let undo = lastDictation else { return }
        if let plan = undoPlan(undo) {
            // The host may show only the end of it; replay removes what the keys remove.
            // Moves stay inside the text the host showed, so it doesn't drop them.
            if plan.toEnd != 0 { engine.target.adjustTextPosition(byCharacterOffset: plan.toEnd) }
            for _ in 0..<plan.delete {
                engine.target.deleteBackward()
            }
            if plan.back != 0 { engine.target.adjustTextPosition(byCharacterOffset: plan.back) }
            onUndoDictation?()
        }
        hideUndo()
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        refreshReturnKey()
    }

    func hideUndo() {
        undoHideWork?.cancel()
        undoHideWork = nil
        if lastDictation != nil {
            lastDictation = nil
            refreshStrip()
        }
    }

    /// The globe's touches go to UIKit's keyboard list (`InputModeListTouch`).
    private func configureGlobe() {
        globeButton.removeTarget(self, action: #selector(globeTouch(_:with:)), for: .allTouchEvents)
        guard hostController != nil else { return }
        globeButton.addTarget(self, action: #selector(globeTouch(_:with:)), for: .allTouchEvents)
    }

    @objc private func globeTouch(_ sender: UIButton, with event: UIEvent) {
        guard let controller = hostController else { return }
        inputModeListTouch.forward(sender, with: event, to: controller)
    }
}
