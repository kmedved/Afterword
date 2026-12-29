import UIKit
import AfterwordCore

/// The 中 key's state, kept by `FullKeyboardView` (`translation`).
@MainActor
final class KeyboardTranslationState {
    /// Settings › Keyboard › Translation, read as the keyboard shows and when settings change.
    var settings: KeyboardTranslationSettings = .default
    /// Tests and fixtures set settings without the App Group.
    var settingsOverride: KeyboardTranslationSettings?
    /// A notice or the Full Access hint holds the strip (its chip sits where 中 would).
    var stripShowsNotice = false
    var translator: KeyboardTranslating?
    /// The translation on its way, if any; `generation` tells a stale reply from the current one.
    var task: Task<Void, Never>?
    var generation = 0
    var isBusy = false
    /// The last translation that went in, while Undo can take it back.
    var applied: TranslationApplied?
    /// The strip's muted line beside Undo (read-back, Pinyin or the one-time tip).
    var detail: String?
    var resultHideWork: DispatchWorkItem?
    /// A short status in the strip ("Translating…", "Already in Chinese").
    var status: String?
    var statusClear: DispatchWorkItem?
    var notice: KeyboardStripNotice?
    var noticeAction: NoticeAction = .none
    var noticeHideWork: DispatchWorkItem?
    /// A hold on 中 started a dictation that goes in as Mandarin (`PendingHold`).
    var pendingHold: PendingHold? {
        didSet { onPendingHoldChange?(pendingHold != nil) }
    }
    /// A dictation that went in while another translation was on its way, translated after it,
    /// with the keys' edit count (`keyEdits`) when it did.
    var queuedDictation: (span: DictationSpan, edits: Int)?
    /// Mirrors `pendingHold` into the dictation model (`translatesNextDictation`).
    var onPendingHoldChange: ((Bool) -> Void)?
    var composeBar: TranslationComposeBar?
    var previewRow: TranslationPreviewRow?
    var composeLift: CGFloat = 0
    var composeResult: (english: String, chinese: String, engine: TranslationEngine)?
    /// The field the compose bar opened over; another field closes it.
    var composeDocument: UUID?
    /// The compose bar's English (and its translation, if made) when something other than ✕ or
    /// Insert closed it: it comes back the next time the bar opens in that field.
    var composeDraft: (text: String, result: (english: String, chinese: String, engine: TranslationEngine)?, document: UUID?)?

    enum NoticeAction: Equatable {
        case none
        case retry
        /// A hold's translation failed: Retry translates that dictation again, nothing else.
        case retryDictation(DictationSpan)
        case openApp
        /// The translation came back after the field changed: Insert types it at the cursor.
        case insert(english: String, chinese: String, engine: TranslationEngine)
    }

    /// A dictation as it went in: its text, the field's text either side, and the field.
    struct DictationSpan: Equatable {
        let inserted: String
        let before: String
        let after: String
        let document: UUID?
    }

    /// Counts the keys' own edits in the field, so a hold's translation coming back after more
    /// typing never replaces text by where it happens to sit.
    var keyEdits = 0

    /// The dictation a hold on 中 started, for the field it started in. It translates only the
    /// next dictation that goes in there, and lapses once that dictation ends without one.
    struct PendingHold: Equatable {
        let document: UUID?
        let armedAt: Date
        var sawDictation = false
    }

    /// The tip "Hold 中 to speak English" shows once, after the first tap translation.
    static var holdHintShown: Bool {
        get { KeyboardKitStorage.defaults?.bool(forKey: holdHintKey) ?? localHoldHintShown }
        set {
            localHoldHintShown = newValue
            KeyboardKitStorage.defaults?.set(newValue, forKey: holdHintKey)
        }
    }
    private static let holdHintKey = "translation.holdHintShown"
    private static var localHoldHintShown = false
}

/// The 中 key (Settings › Keyboard › Translation; DEC-17, DEC-19, DEC-20): a tap translates the
/// English typed in the field and puts the Mandarin in its place, guarded so a field that changed
/// meanwhile is never touched; a hold dictates English and it goes in as Mandarin. Undo puts the
/// exact English back. A draft the field may not show whole (several lines, very long) goes to
/// the compose bar instead. Not in literal fields (logins, URLs, search, numbers, codes).
@MainActor
extension FullKeyboardView {
    static let translationResultDuration: TimeInterval = 15
    static let translationNoticeDuration: TimeInterval = 8
    /// A hold whose dictation never ended (the keyboard went away) lapses after this.
    static let translationHoldLifetime: TimeInterval = 30

    // MARK: - Settings and visibility

    /// Re-reads Settings › Keyboard › Translation (as the keyboard shows, and when settings change).
    func syncTranslationSettings() {
        let settings = translation.settingsOverride ?? KeyboardKitPreferences.current.translation
        guard settings != translation.settings else { return }
        translation.settings = settings
        if !settings.enabled {
            // A translation on its way when 中 was turned off never goes in.
            translation.generation += 1
            translation.task?.cancel()
            translation.task = nil
            if translation.isBusy { setTranslationBusy(false) }
            endTranslationCompose(keepingDraft: false)
            hideTranslationResult()
            translation.pendingHold = nil
            translation.queuedDictation = nil
        }
        setNeedsLayout()
        refreshStrip()
    }

    /// Literal fields (passwords, logins, email, URLs, search, number pads, codes) never offer 中.
    var fieldBlocksTranslation: Bool {
        let field = routedTarget.document
        // An ASCII-only field can't take the Chinese.
        return KeyboardFieldPolicy.blocksTextCleanup(KeyboardFieldTraits(target: field), opensSearchAndTerminals: false)
            || field.keyboardType == .asciiCapable
    }

    /// Whether 中 shows: on in Settings, in a field that allows it, with the strip showing.
    var showsTranslateKey: Bool {
        guard translation.settings.enabled, !fieldBlocksTranslation else { return false }
        guard !stripView.isHidden, !showsRecording, recordingPanel == nil, emojiPanel == nil,
              !routedTarget.isRouted, !translation.stripShowsNotice else { return false }
        return true
    }

    /// The 中 key's width at the strip's end.
    private var translateKeyWidth: CGFloat { engine.layout.metrics.appleBar ? 46 : 40 }

    /// The strip's slots (in its coordinates) with 中's room taken from the slot beside it.
    func translationTrimmed(slots: [CGRect]) -> [CGRect] {
        guard showsTranslateKey, slots.count == 3 else { return slots }
        var slots = slots
        let width = translateKeyWidth
        if translateKeyLeads {
            slots[0] = CGRect(x: slots[0].minX + width, y: slots[0].minY, width: max(0, slots[0].width - width), height: slots[0].height)
        } else {
            slots[2] = CGRect(x: slots[2].minX, y: slots[2].minY, width: max(0, slots[2].width - width), height: slots[2].height)
        }
        return slots
    }

    /// The bar's touch area (in the strip's coordinates) without 中, so a tap on it never pastes.
    func translationTrimmed(bar: CGRect) -> CGRect {
        guard showsTranslateKey else { return bar }
        let width = translateKeyWidth
        if translateKeyLeads {
            let cut = max(bar.minX, width)
            return CGRect(x: cut, y: bar.minY, width: max(0, bar.maxX - cut), height: bar.height)
        }
        let end = engine.layout.stripFrame.width - width
        return CGRect(x: bar.minX, y: bar.minY, width: max(0, min(bar.maxX, end) - bar.minX), height: bar.height)
    }

    /// The 中 key at the strip's end away from the Dictate key, and the compose bar and its row.
    func layoutTranslation() {
        let layout = engine.layout
        let m = layout.metrics
        let lift = appliedLift
        let shows = showsTranslateKey
        // A key held for push to talk stays in the window so lifting the finger finishes it.
        translateKey.isHidden = !shows && !translateKey.isHolding
        translateKey.palette = palette
        translateKey.isBusy = translation.isBusy
        if shows || translateKey.isHolding {
            let strip = layout.stripFrame.offsetBy(dx: 0, dy: lift)
            let width = translateKeyWidth
            translateKey.frame = CGRect(x: translateKeyLeads ? strip.minX : strip.maxX - width, y: strip.minY, width: width, height: strip.height)
            translateKey.markCenterY = m.stripTextCenter
        }
        let width = translateKeyWidth
        stripView.translationKeyInsets = !shows ? .zero
            : (translateKeyLeads ? UIEdgeInsets(top: 0, left: width, bottom: 0, right: 0) : UIEdgeInsets(top: 0, left: 0, bottom: 0, right: width))
        let inset = layout.horizontalInset
        let band = m.stripLineBand
        // The strip's own room: the Dictate key keeps its cell beside the bar, never under it.
        let strip = layout.stripFrame
        translation.composeBar?.frame = CGRect(x: max(inset, strip.minX), y: m.stripTop + lift + band.top,
                                               width: min(bounds.width - inset, strip.maxX) - max(inset, strip.minX), height: band.height)
        translation.previewRow?.frame = CGRect(x: inset + m.side, y: 0, width: bounds.width - 2 * (inset + m.side), height: lift)
    }

    /// 中 sits at the strip's leading end when the Dictate key holds its trailing end (the
    /// default), and trailing otherwise.
    private var translateKeyLeads: Bool {
        engine.layout.key(.dictate).map { $0.row < 0 } ?? false
    }

    // MARK: - The strip

    /// What the strip shows after a translation went in, while Undo can take it back.
    var translationStripState: KeyboardStripTranslation? {
        guard let applied = translation.applied else { return nil }
        return KeyboardStripTranslation(onDevice: applied.engine.isOnDevice, detail: translation.detail)
    }

    var translationStatus: String? { translation.status }

    /// A translation that couldn't go in, or one waiting for Insert (Hex's hook, now real).
    var translationNotice: KeyboardStripNotice? {
        guard translation.settings.enabled else { return nil }
        return translation.notice
    }

    func performTranslationNoticeAction() {
        keyFeedback()
        let action = translation.noticeAction
        if case .insert(_, let chinese, _) = action, routedTarget.document.selectedText?.isEmpty == false {
            // Insert would type over a selection made meanwhile: it waits for a plain cursor.
            return showTranslationNotice(
                KeyboardStripNotice(title: String(localized: "Tap where it goes, then Insert"), detail: chinese, button: String(localized: "Insert"), dismissible: true),
                action: action
            )
        }
        hideTranslationNotice()
        switch action {
        case .none:
            break
        case .retry:
            translateKeyTapped()
        case .retryDictation(let span):
            translateDictation(span, edits: translation.keyEdits)
        case .openApp:
            model.onOpenURL?(KeyboardLaunchRequest.home.url)
        case .insert(_, let chinese, let engine):
            // The English is still in the field: Undo takes only the inserted Chinese back.
            insertTranslationAtCursor(chinese, english: "", engine: engine)
        }
    }

    func hideTranslationNotice() {
        translation.noticeHideWork?.cancel()
        translation.noticeHideWork = nil
        guard translation.notice != nil else { return }
        translation.notice = nil
        translation.noticeAction = .none
        refreshStrip()
    }

    private func showTranslationNotice(_ notice: KeyboardStripNotice, action: KeyboardTranslationState.NoticeAction) {
        translation.notice = notice
        translation.noticeAction = action
        translation.noticeHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideTranslationNotice() }
        translation.noticeHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.translationNoticeDuration, execute: work)
        UIAccessibility.post(notification: .announcement, argument: notice.title)
        refreshStrip()
    }

    /// A translation may go to a cloud model, and a dictionary word to every device: in the Private section the strip
    /// says so and nothing happens.
    func refusesInPrivate() -> Bool {
        guard KeyboardPrivateField.isOn else { return false }
        showTranslationStatus(String(localized: "Not available in Private"), clearAfter: 3)
        return true
    }

    private func showTranslationStatus(_ text: String?, clearAfter seconds: TimeInterval? = nil) {
        translation.statusClear?.cancel()
        translation.statusClear = nil
        translation.status = text
        if let seconds, text != nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.translation.status = nil
                self.refreshStrip()
            }
            translation.statusClear = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
        if let text { UIAccessibility.post(notification: .announcement, argument: text) }
        refreshStrip()
    }

    /// The translation's Undo goes (the next edit, another field, or after a while).
    func hideTranslationResult() {
        translation.resultHideWork?.cancel()
        translation.resultHideWork = nil
        guard translation.applied != nil else { return }
        translation.applied = nil
        translation.detail = nil
        refreshStrip()
    }

    /// The field changed outside the keys: Undo stays only while it can still take it back.
    func translationTextDidChange() {
        if let applied = translation.applied, !KeyboardTranslationEdit.canUndo(applied, target: routedTarget.document) {
            hideTranslationResult()
        }
        if routedTarget.isComposing,
           routedTarget.document.documentIdentifier != translation.composeDocument || fieldBlocksTranslation {
            endTranslationCompose()
        }
        // The cursor was placed (no selection now): Insert can go.
        if translation.previewRow?.notice != nil, routedTarget.document.selectedText?.isEmpty ?? true {
            translation.previewRow?.notice = nil
        }
    }

    /// The keys typed or deleted: a finished translation's Undo and its notices step aside.
    func translationDidEdit() {
        translation.keyEdits &+= 1
        hideTranslationResult()
        if case .insert = translation.noticeAction {} else { hideTranslationNotice() }
    }

    // MARK: - Tap: translate what's typed

    func translateKeyTapped() {
        guard translation.settings.enabled else { return }
        keyFeedback()
        guard model.hasFullAccess else { return showFullAccessHint() }
        guard !translation.isBusy, !fieldBlocksTranslation, !refusesInPrivate() else { return }
        hideTranslationNotice()
        hideUndo()
        hideTranslationResult()
        let snapshot = TranslationFieldSnapshot(routedTarget.document)
        let plan = KeyboardTranslationEdit.plan(snapshot)
        switch plan {
        case .empty:
            beginTranslationCompose(reason: nil)
        case .compose(let reason):
            beginTranslationCompose(reason: reason)
        case .selection(let text), .draft(let text):
            runTranslation(text) { [weak self] outcome in
                self?.finishTapTranslation(outcome, english: text, plan: plan, snapshot: snapshot)
            }
        }
    }

    /// Runs `text` through the translator, with the busy state, and hands the outcome on unless
    /// a newer translation (or the keyboard going away) made it stale.
    private func runTranslation(_ text: String, then finish: @escaping @MainActor (TranslationOutcome) -> Void) {
        guard !refusesInPrivate() else { return }
        guard let translator = translation.translator else {
            finish(.failed(cloud: "no_translator", onDevice: nil))
            return
        }
        translation.generation += 1
        let generation = translation.generation
        let settings = translation.settings
        setTranslationBusy(true)
        translation.task = Task { @MainActor [weak self] in
            let outcome = await translator.translate(text, settings: settings)
            guard let self, self.translation.generation == generation else { return }
            self.translation.task = nil
            self.setTranslationBusy(false)
            finish(outcome)
            if let queued = self.translation.queuedDictation {
                self.translation.queuedDictation = nil
                self.translateDictation(queued.span, edits: queued.edits)
            }
        }
    }

    private func setTranslationBusy(_ busy: Bool) {
        translation.isBusy = busy
        translateKey.isBusy = busy
        translation.composeBar?.isBusy = busy
        if busy {
            if routedTarget.isComposing {
                translation.previewRow?.translation = nil
                translation.previewRow?.message = String(localized: "Translating…")
            } else {
                showTranslationStatus(String(localized: "Translating…"))
            }
        } else if translation.status == String(localized: "Translating…") {
            showTranslationStatus(nil)
        }
    }

    private func finishTapTranslation(
        _ outcome: TranslationOutcome, english: String, plan: TranslationSourcePlan, snapshot: TranslationFieldSnapshot
    ) {
        guard case .translated(let chinese, let engine, _) = outcome else {
            return showTranslationProblem(outcome, kept: String(localized: "kept your English"))
        }
        // The field turned literal meanwhile (a host can change its traits in place).
        guard !fieldBlocksTranslation else { return }
        handleApply(KeyboardTranslationEdit.apply(chinese, plan: plan, snapshot: snapshot, engine: engine, target: routedTarget.document),
                    chinese: chinese, english: english, engine: engine)
    }

    private func handleApply(_ result: KeyboardTranslationEdit.ApplyResult, chinese: String, english: String, engine: TranslationEngine) {
        switch result {
        case .applied(let applied):
            didApplyTranslation(applied, tipEligible: true)
        case .fieldChanged:
            // Typed meanwhile, or another field: nothing was touched; offer it instead.
            showTranslationNotice(
                KeyboardStripNotice(title: String(localized: "Translation ready"), detail: chinese, button: String(localized: "Insert"), dismissible: true),
                action: .insert(english: english, chinese: chinese, engine: engine)
            )
        case .partial:
            // The field held more than it showed: the English is back as it was; the compose
            // bar translates it without touching the draft.
            beginTranslationCompose(reason: .partial)
        case .rejected:
            showTranslationNotice(
                KeyboardStripNotice(title: String(localized: "This field doesn't take Chinese"), detail: String(localized: "Your English is back as it was"), button: "", dismissible: true),
                action: .none
            )
        }
    }

    private func didApplyTranslation(_ applied: TranslationApplied, tipEligible: Bool) {
        engine.forgetTextAroundKeys()
        engine.textDidChange()
        refreshReturnKey()
        translation.applied = applied
        let settings = translation.settings
        var detail: String?
        // The iPhone translated because the provider takes no key: why, every ten minutes at most.
        let accountProblem = applied.engine.isOnDevice ? translation.translator?.accountProblem(settings: settings) : nil
        let saysWhy = accountProblem != nil && CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults)
            .isNoticeDue("translation.accountProblemNotice.v1", isFresh: false)
        if saysWhy {
            detail = accountProblem?.shortMessage
        } else if settings.showPinyin {
            detail = TranslationText.pinyin(applied.translation)
        } else if tipEligible, !KeyboardTranslationState.holdHintShown, !settings.showReadBack {
            detail = String(localized: "Tip: hold 中 to speak English")
            KeyboardTranslationState.holdHintShown = true
        }
        translation.detail = detail
        translation.resultHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideTranslationResult() }
        translation.resultHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.translationResultDuration, execute: work)
        refreshStrip()
        onTextEdit?()
        if settings.showReadBack, !saysWhy, let translator = translation.translator {
            Task { @MainActor [weak self] in
                let english = await translator.readBack(applied.translation, settings: settings)
                guard let self, let english, self.translation.applied == applied else { return }
                self.translation.detail = "“\(english)”"
                self.refreshStrip()
            }
        }
    }

    private func showTranslationProblem(_ outcome: TranslationOutcome, kept: String, retry: KeyboardTranslationState.NoticeAction = .retry) {
        switch outcome {
        case .translated:
            return
        case .alreadyChinese:
            showTranslationStatus(String(localized: "Already in Chinese"), clearAfter: 2)
        case .nothingToTranslate:
            showTranslationStatus(String(localized: "Nothing to translate"), clearAfter: 2)
        case .tooLong:
            showTranslationNotice(
                KeyboardStripNotice(title: String(localized: "Too long to translate at once"), detail: String(localized: "Select part of it, then tap 中"), button: "", dismissible: true),
                action: .none
            )
        case .failed(let cloud, let onDevice):
            var (detail, action) = failureDetail(cloud: cloud, onDevice: onDevice)
            if action == .retry { action = retry }
            showTranslationNotice(
                KeyboardStripNotice(
                    title: String(localized: "Couldn't translate · ") + kept,
                    detail: detail,
                    button: action == .openApp ? String(localized: "Open Afterword") : (action == .none ? "" : String(localized: "Retry")),
                    dismissible: true
                ),
                action: action
            )
        }
    }

    private func failureDetail(cloud: String?, onDevice: String?) -> (String, KeyboardTranslationState.NoticeAction) {
        let settings = translation.settings
        return Self.failureDetail(
            cloud: cloud, onDevice: onDevice, provider: settings.model.provider,
            accountProblem: translation.translator?.accountProblem(settings: settings)
        )
    }

    /// The notice's second line and its button, from why each engine failed. `accountProblem`: why `provider` takes none
    /// of its keys, once it has refused them all.
    static func failureDetail(
        cloud: String?, onDevice: String?, provider: DictationCloudProvider, accountProblem: CloudFailure? = nil
    ) -> (String, KeyboardTranslationState.NoticeAction) {
        let noKey = cloud?.hasPrefix("missing_key") == true
        let offline = cloud == "offline"
        let onDeviceOff = onDevice == nil || onDevice == "off" || onDevice == "apple_intelligence_off"
            || onDevice == "device_not_eligible" || onDevice == "requires_ios26" || onDevice == "no_framework"
        if cloud == "no_translator" { return (String(localized: "Translation isn't available here"), .none) }
        let failure = CloudFailure(label: cloud, provider: provider)
        if noKey { return (failure?.message ?? "", .openApp) }
        if offline, onDeviceOff { return (String(localized: "No connection, and on-device translation is off"), .retry) }
        if offline { return (String(localized: "No connection, and on-device translation didn't answer"), .retry) }
        if let failure, failure.isAccountProblem { return ((accountProblem ?? failure).shortMessage, .openApp) }
        return (failure?.message ?? String(localized: "\(provider.companyName)'s reply wasn't a translation"), .retry)
    }

    // MARK: - Undo

    func undoTranslation() {
        keyFeedback()
        guard let applied = translation.applied else { return }
        if KeyboardTranslationEdit.undo(applied, target: routedTarget.document) {
            engine.forgetTextAroundKeys()
            engine.textDidChange()
            refreshReturnKey()
            onTextEdit?()
        }
        hideTranslationResult()
    }

    // MARK: - Hold: speak English, get Mandarin

    /// A hold on 中: the Dictate key's own path (its press arms the microphone, then its hold),
    /// with the next dictation in this field marked to go in as Mandarin.
    func translateKeyHeld() {
        guard translation.settings.enabled else { return }
        guard model.hasFullAccess else { return showFullAccessHint() }
        guard !fieldBlocksTranslation, model.stagePhase == .idle || model.stagePhase == .failed, !refusesInPrivate() else { return }
        guard model.route == .inKeyboard || model.route == .warmSession else {
            // Before iOS 26 the dictation records in Afterword, and its text comes back later.
            showTranslationNotice(
                KeyboardStripNotice(title: String(localized: "Hold 中 needs dictation in the keyboard"), detail: String(localized: "Dictate, then tap 中 to translate"), button: "", dismissible: true),
                action: .none
            )
            return
        }
        hideTranslationNotice()
        hideTranslationResult()
        translation.pendingHold = KeyboardTranslationState.PendingHold(document: routedTarget.document.documentIdentifier, armedAt: Date())
        model.onDictateKeyPress?(Date().timeIntervalSince1970)
        dictateKeyHeld(from: "translate_hold")
    }

    func translateKeyReleased() {
        // A hold that started no dictation (short of memory, blocked) lapses as the finger lifts,
        // so the next plain dictation stays English.
        if var pending = translation.pendingHold {
            switch model.stagePhase {
            case .starting, .recording, .transcribing:
                pending.sawDictation = true
                translation.pendingHold = pending
            case .idle, .failed:
                if !pending.sawDictation { translation.pendingHold = nil }
            }
        }
        dictateKeyReleased(from: "translate_release")
        setNeedsLayout()
    }

    /// Follows the dictation a hold started: once it has run and ended without text going in
    /// (cancelled, nothing heard, failed), the hold lapses, so the next plain dictation stays
    /// English.
    func syncTranslationHold() {
        guard var pending = translation.pendingHold else { return }
        switch model.stagePhase {
        case .starting, .recording, .transcribing:
            if !pending.sawDictation {
                pending.sawDictation = true
                translation.pendingHold = pending
            }
        case .idle, .failed:
            if pending.sawDictation || model.dictationBlock != nil
                || Date().timeIntervalSince(pending.armedAt) > Self.translationHoldLifetime {
                translation.pendingHold = nil
            }
        }
    }

    /// A dictation went in (`didInsertDictation`): if a hold on 中 started it, it's translated
    /// where it is. The English is in the field first, so nothing is lost if the keyboard goes
    /// away; the Mandarin replaces it only while it's still right before the cursor.
    func translateDictationIfHeld(_ inserted: String, before: String, after: String) {
        guard let pending = translation.pendingHold else { return }
        translation.pendingHold = nil
        let document = routedTarget.document.documentIdentifier
        guard pending.document == document else { return }
        hideUndo()
        translateDictation(
            KeyboardTranslationState.DictationSpan(inserted: inserted, before: before, after: after, document: document),
            edits: translation.keyEdits
        )
    }

    /// Translates a dictation where it went in (`span`); its Retry does the same, never more.
    /// `edits`: the keys' edit count as it went in.
    private func translateDictation(_ span: KeyboardTranslationState.DictationSpan, edits: Int) {
        guard translation.settings.enabled, !fieldBlocksTranslation else { return }
        guard !translation.isBusy else {
            translation.queuedDictation = (span, edits)
            return
        }
        let english = span.inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !english.isEmpty else { return }
        runTranslation(english) { [weak self] outcome in
            guard let self else { return }
            guard case .translated(let chinese, let engine, _) = outcome else {
                return self.showTranslationProblem(outcome, kept: String(localized: "kept what you said"), retry: .retryDictation(span))
            }
            guard !self.fieldBlocksTranslation else { return }
            // Typed meanwhile: the same words could now sit before the cursor by chance.
            if self.translation.keyEdits == edits, let applied = KeyboardTranslationEdit.applyToDictation(
                chinese, inserted: span.inserted, before: span.before, after: span.after, document: span.document,
                engine: engine, target: self.routedTarget.document
            ) {
                self.didApplyTranslation(applied, tipEligible: false)
            } else {
                self.showTranslationNotice(
                    KeyboardStripNotice(title: String(localized: "Translation ready"), detail: chinese, button: String(localized: "Insert"), dismissible: true),
                    action: .insert(english: english, chinese: chinese, engine: engine)
                )
            }
        }
    }

    // MARK: - Compose bar

    func beginTranslationCompose(reason: TranslationComposeReason?) {
        guard !routedTarget.isRouted else { return }
        closeEmojiPanel()
        hideTranslationNotice()
        let document = routedTarget.document.documentIdentifier
        let draft = translation.composeDraft.flatMap { $0.document == document ? $0 : nil }
        translation.composeDraft = nil
        routedTarget.compose = draft?.text ?? ""
        translation.composeDocument = document
        translation.composeResult = draft?.result
        routedTarget.onComposeReturn = { [weak self] in self?.translateComposeText() }

        let bar = TranslationComposeBar()
        bar.palette = palette
        bar.onClose = { [weak self] in
            self?.keyFeedback()
            self?.endTranslationCompose(keepingDraft: false)
        }
        bar.onTranslate = { [weak self] in self?.translateComposeText() }
        bar.text = routedTarget.compose ?? ""
        addSubview(bar)
        translation.composeBar = bar
        let row = TranslationPreviewRow()
        row.palette = palette
        row.message = Self.composeMessage(reason)
        if let result = draft?.result {
            row.onDevice = result.engine.isOnDevice
            row.translation = result.chinese
        }
        row.onInsert = { [weak self] in self?.insertComposeResult() }
        addSubview(row)
        translation.previewRow = row

        stripView.isHidden = true
        translation.composeLift = engine.layout.metrics.stripHeight
        onPreferredHeightChange?()
        engine.configureForField()
        refreshReturnKey()
        setNeedsLayout()
        layoutIfNeeded()
    }

    static func composeMessage(_ reason: TranslationComposeReason?) -> String {
        switch reason {
        case .multiLine: String(localized: "Several lines: close this, then select one sentence at a time and tap 中, or type it here")
        case .severalSentences: String(localized: "Several sentences: close this, then select one at a time and tap 中, or type it here")
        case .long, .partial: String(localized: "Long message: close this, then select one sentence at a time and tap 中, or type it here")
        case nil: String(localized: "Type in English, then tap Translate")
        }
    }

    /// The keys typed or deleted in the compose bar.
    func refreshTranslationCompose() {
        guard let text = routedTarget.compose else { return }
        translation.composeBar?.text = text
        if let result = translation.composeResult, result.english != text {
            translation.composeResult = nil
            translation.previewRow?.translation = nil
            translation.previewRow?.message = Self.composeMessage(nil)
        }
        refreshReturnKey()
    }

    func translateComposeText() {
        guard let text = routedTarget.compose, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !translation.isBusy else { return }
        keyFeedback()
        guard model.hasFullAccess else { return showFullAccessHint() }
        guard !fieldBlocksTranslation else { return endTranslationCompose() }
        runTranslation(text) { [weak self] outcome in
            guard let self, self.routedTarget.isComposing else { return }
            guard self.routedTarget.compose == text else {
                // Typed meanwhile: this result is for older text.
                self.translation.previewRow?.translation = nil
                self.translation.previewRow?.message = Self.composeMessage(nil)
                return
            }
            switch outcome {
            case .translated(let chinese, let engine, _):
                self.translation.composeResult = (text, chinese, engine)
                self.translation.previewRow?.onDevice = engine.isOnDevice
                self.translation.previewRow?.translation = chinese
                UIAccessibility.post(notification: .announcement, argument: chinese)
            case .alreadyChinese:
                self.translation.previewRow?.message = String(localized: "Already in Chinese")
            case .nothingToTranslate:
                self.translation.previewRow?.message = String(localized: "Nothing to translate")
            case .tooLong:
                self.translation.previewRow?.message = String(localized: "Too long to translate at once")
            case .failed(let cloud, let onDevice):
                self.translation.previewRow?.message = String(localized: "Couldn't translate · ") + self.failureDetail(cloud: cloud, onDevice: onDevice).0
            }
        }
    }

    private func insertComposeResult() {
        guard let result = translation.composeResult else { return }
        keyFeedback()
        // Never typed over a selection in the field: the row says to place the cursor first, and
        // the translation waits beside Insert.
        guard routedTarget.document.selectedText?.isEmpty ?? true else {
            let notice = String(localized: "Tap in your message where it goes, then Insert")
            translation.previewRow?.notice = notice
            UIAccessibility.post(notification: .announcement, argument: notice)
            return
        }
        endTranslationCompose(keepingDraft: false)
        insertTranslationAtCursor(result.chinese, english: result.english, engine: result.engine)
    }

    /// Types `chinese` at the cursor (the compose bar's Insert, or a translation offered after
    /// the field changed), with Undo putting the English there instead.
    private func insertTranslationAtCursor(_ chinese: String, english: String, engine: TranslationEngine) {
        let field = routedTarget.document
        guard !fieldBlocksTranslation else { return }
        field.insertText(chinese)
        let applied = TranslationApplied(
            original: english, translation: chinese, trailing: "",
            document: field.documentIdentifier, after: field.documentContextAfterInput ?? "", cursorBack: 0, engine: engine
        )
        didApplyTranslation(applied, tipEligible: false)
    }

    /// `keepingDraft`: false where the person is done with the English (✕, Insert, 中 turned off).
    func endTranslationCompose(keepingDraft: Bool = true) {
        guard routedTarget.isComposing || translation.composeBar != nil else { return }
        if keepingDraft, let text = routedTarget.compose, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            translation.composeDraft = (text, translation.composeResult, translation.composeDocument)
        }
        if translation.isBusy {
            translation.generation += 1
            translation.task?.cancel()
            translation.task = nil
            setTranslationBusy(false)
        }
        routedTarget.compose = nil
        routedTarget.onComposeReturn = nil
        translation.composeDocument = nil
        translation.composeResult = nil
        translation.composeBar?.removeFromSuperview()
        translation.composeBar = nil
        translation.previewRow?.removeFromSuperview()
        translation.previewRow = nil
        plane.cancelAllTouches()
        stripView.isHidden = showsRecording || emojiPanel != nil
        translation.composeLift = 0
        onPreferredHeightChange?()
        engine.configureForField()
        refreshReturnKey()
        refreshStrip()
        setNeedsLayout()
    }

    /// The emoji panel covers the compose bar, or uncovers it: its English waits, and takes the
    /// emoji picked.
    func setTranslationComposeCovered(_ covered: Bool) {
        guard routedTarget.isComposing else { return }
        translation.composeBar?.isHidden = covered
        translation.previewRow?.isHidden = covered
        translation.composeLift = covered ? 0 : engine.layout.metrics.stripHeight
        stripView.isHidden = true
        onPreferredHeightChange?()
        setNeedsLayout()
    }

    // MARK: - Lifecycle

    /// The keyboard is going away: a translation on its way can't go in, and the compose bar closes.
    func translationKeyboardWillDisappear() {
        translation.generation += 1
        translation.task?.cancel()
        translation.task = nil
        TranslationPipeline.abortAll()
        if translation.isBusy { setTranslationBusy(false) }
        endTranslationCompose()
        translation.pendingHold = nil
        translation.queuedDictation = nil
    }

    /// A (possibly new) field: nothing of the last one's translation carries over.
    func translationPrepareForField() {
        syncTranslationSettings()
        endTranslationCompose()
        translation.queuedDictation = nil
        hideTranslationResult()
        hideTranslationNotice()
        if translation.status != nil { showTranslationStatus(nil) }
    }
}
