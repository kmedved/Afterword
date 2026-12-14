import AfterwordCore
import os
import SwiftUI
import UIKit

/// The one entry point to Afterword's full keyboard (QWERTY keys, suggestion strip, Dictate key,
/// recording strip, style menu and Undo chip). The keyboard extension's controller builds one
/// for its text document proxy; the iPhone app's Keyboard Sandbox builds one for a
/// `KeyboardTextBuffer`. The host owns the dictation itself: it drives `model` and inserts
/// finished dictations with `insertDictation(_:)`.
@MainActor
public final class AfterwordKeyboardHost {
    public let model: KeyboardDictationModel
    let keyboard: FullKeyboardView
    private lazy var wordChecker = SystemTextChecker(language: "en_US")

    /// The keyboard's view, to mount edge to edge in the host's view.
    public var view: UIView { keyboard }

    /// The height the keys want (strip, keys, and the emoji search row while it's open).
    public var preferredHeight: CGFloat { keyboard.preferredHeight }

    /// The keyboard wants another height (`preferredHeight`), as the emoji search opens or closes.
    public var onPreferredHeightChange: (() -> Void)? {
        get { keyboard.onPreferredHeightChange }
        set { keyboard.onPreferredHeightChange = newValue }
    }

    /// Whether key haptics may play (they need Full Access in an extension, and the Haptics setting).
    public var allowsHaptics: () -> Bool {
        get { keyboard.allowsHaptics }
        set { keyboard.allowsHaptics = newValue }
    }

    /// The keys typed, deleted, or pasted something.
    public var onTextEdit: (() -> Void)?

    /// What the 中 key translates with (Settings › Keyboard › Translation). Without one, 中
    /// says translation isn't available here.
    public var translator: KeyboardTranslating? {
        get { keyboard.translation.translator }
        set { keyboard.translation.translator = newValue }
    }

    /// The keyboard extension's keys, typing into `controller.textDocumentProxy`. The globe key
    /// follows `controller.needsInputModeSwitchKey` and lists input modes through
    /// `handleInputModeList(from:with:)`.
    public convenience init(inputViewController controller: UIInputViewController, model: KeyboardDictationModel) {
        let target = DocumentProxyTextTarget { [weak controller] in controller?.textDocumentProxy }
        self.init(model: model, target: target)
        keyboard.hostController = controller
    }

    /// Keys typing into `buffer` (the app's Keyboard Sandbox): no globe key, and a backdrop of
    /// their own, since no system keyboard panel is behind them.
    public convenience init(buffer: KeyboardTextBuffer, model: KeyboardDictationModel) {
        self.init(model: model, target: buffer)
        model.needsGlobeKey = false
        keyboard.drawsBackdrop = true
        buffer.onExternalChange = { [weak self] in self?.textDidChange() }
    }

    init(model: KeyboardDictationModel, target: KeyboardTextTarget) {
        self.model = model
        KeyboardKitPreferences.applyTypingSettings()
        keyboard = FullKeyboardView(model: model, target: target)
        keyboard.onTextEdit = { [weak self] in
            guard let self else { return }
            #if !AFTERWORD_DISTRIBUTION
            noteOutcomeEdit()
            #endif
            onTextEdit?()
        }
        #if !AFTERWORD_DISTRIBUTION
        keyboard.onUndoDictation = { [weak self] in self?.outcomeTracker.noteUndo() }
        keyboard.onReturnKey = { [weak self] in self?.finishDictationOutcome(trigger: "return") }
        #endif
    }

    // MARK: - Lifecycle

    /// The keyboard is about to show for a (possibly new) field.
    public func prepareForField() {
        KeyboardKitPreferences.applyTypingSettings()
        #if !AFTERWORD_DISTRIBUTION
        if let tracked = outcomeTracker.current, tracked.document != keyboard.engine.target.documentIdentifier {
            outcomeTracker.finish(trigger: "document")
        } else {
            _ = outcomeFieldStillQualifies()
        }
        #endif
        keyboard.prepareForField()
    }

    /// The keyboard is on screen.
    public func keyboardDidAppear() {
        keyboard.keyboardDidAppear()
        keyboard.warmUpTextCheckerAsync()
    }

    /// The keyboard is going away: what it learned is saved, and key haptics stop.
    public func keyboardWillDisappear() {
        #if !AFTERWORD_DISTRIBUTION
        finishDictationOutcome(trigger: "hide")
        #endif
        model.dismissDictationBlock()
        keyboard.translationKeyboardWillDisappear()
        keyboard.engine.commitHangulComposition()
        keyboard.tearDownKeyHaptics()
        TypingJournal.sharedIfEnabled()?.save()
        AdaptiveTouch.current?.save()
        KeyboardNeuralLM.shared.clearPrefetch()
        KeyboardDiagnosticCapture.shared.flushAsync()
    }

    /// The keyboard is off screen: panels, menus, touches, a lingering callout and an idle
    /// recording panel's Metal drawables go (the next `prepareForField` starts clean).
    public func keyboardDidDisappear() {
        keyboard.keyboardDidDisappear()
    }

    /// The field's text, selection, or traits changed outside the keys.
    public func textDidChange() {
        keyboard.textDidChange()
        #if !AFTERWORD_DISTRIBUTION
        if outcomeTracker.current != nil, outcomeFieldStillQualifies() {
            let field = outcomeField()
            outcomeTracker.observe(before: field.before, after: field.after, selected: field.selected, document: field.document)
        }
        #endif
    }

    /// Re-reads Afterword's keyboard settings (typing switches and the personal dictionary).
    public func syncSettings() {
        KeyboardKitPreferences.applyTypingSettings()
        keyboard.syncSettings()
        keyboard.syncTranslationSettings()
    }

    /// Frees optional memory (emoji index, haptics, an idle recording panel).
    public func handleMemoryWarning() {
        // First: the typing model is the cheapest of the keyboard's models to load again.
        KeyboardNeuralLM.shared.handleMemoryWarning()
        keyboard.handleMemoryWarning()
    }

    // MARK: - Smart context autocorrect (the neural typing model)

    /// Loads the neural typing model (`KeyboardNeuralLM`, adapted from Hex) when Settings ›
    /// Keyboard › Smart context autocorrect is on, on an iPhone that runs it, with Full Access
    /// (the model lives in the App Group, where the Afterword app installs it; the keyboard
    /// never downloads or compiles anything). Call it about once a second while the keyboard
    /// shows and isn't dictating. A loaded model, a missing one, or one this process set aside
    /// after a memory warning or a load it didn't survive makes it a no-op.
    private var lastRecordedTypingModelState: String?
    private var lastRecordedTypingModelAt: TimeInterval = 0

    public func syncTypingModel(hasFullAccess: Bool, memoryWarned: Bool) {
        guard hasFullAccess, TypingLMHardwareGate.isEligible(),
              FullKeyboardSettings().smartContextAutocorrect else {
            recordTypingModelStateIfChanged("off")
            return
        }
        KeyboardNeuralLM.shared.warmUp(memoryWarned: memoryWarned)
        recordTypingModelStateIfChanged(KeyboardNeuralLM.shared.status.logName)
    }

    private func recordTypingModelStateIfChanged(_ state: String) {
        let now = Date().timeIntervalSince1970
        guard state != lastRecordedTypingModelState || (now - lastRecordedTypingModelAt) >= 60 else { return }
        lastRecordedTypingModelState = state
        lastRecordedTypingModelAt = now
        let footprintMB: Int? = state == "loaded" ? Self.currentFootprintMB() : nil
        TypingModelRuntimeTelemetry.record(state: state, footprintMB: footprintMB)
    }

    private static func currentFootprintMB() -> Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Int((Double(info.phys_footprint) / 1_048_576.0).rounded())
    }

    /// In-keyboard dictation is about to record: where the keyboard's memory limit is tight
    /// (`TypingLMBudget.yieldsForDictation`), the typing model makes room for it. Call it
    /// before the dictation's memory check: a model that steps aside is released on its own
    /// queue, and this waits briefly (at most 50 ms, behind a prediction under way) so the
    /// check sees the room.
    public func typingModelYieldsForDictation() {
        guard KeyboardNeuralLM.shared.yieldForDictation() else { return }
        _ = KeyboardNeuralLM.shared.waitForQueuedWork(timeout: 0.05)
    }

    /// The keyboard's own dictation is over: a typing model set aside for it loads again.
    public func typingModelResumesAfterDictation(memoryWarned: Bool) {
        KeyboardNeuralLM.shared.resumeAfterDictation(memoryWarned: memoryWarned)
    }

    /// The typing model's state for the keyboard's diagnostics log: "off" where Smart context
    /// autocorrect can't run (no Full Access, the switch off, or an ineligible iPhone), else
    /// "loaded", "loading", "yielded", "unloaded", or why it isn't loaded.
    public func typingModelState(hasFullAccess: Bool) -> String {
        guard hasFullAccess, TypingLMHardwareGate.isEligible(), FullKeyboardSettings().smartContextAutocorrect else { return "off" }
        return KeyboardNeuralLM.shared.status.logName
    }

    /// The typing model is loading (or compiling for the Neural Engine) now: the keyboard's
    /// speech model waits, so two Core ML loads never run in the keyboard at once.
    public var typingModelIsLoading: Bool {
        KeyboardNeuralLM.shared.status == .loading
    }

    /// Where the typing model notes its loads and releases (states, memory, and times, never
    /// typed text): the keyboard's diagnostics log.
    public func setTypingModelLog(_ log: (@Sendable (String) -> Void)?) {
        KeyboardNeuralLM.shared.setLog(log)
    }

    /// Supplies the user's lexicon (contacts' names, text replacements) to autocorrect.
    public func loadLexicon(_ lexicon: UILexicon) {
        keyboard.loadLexicon(lexicon)
    }

    /// Supplies extracted lexicon entries (`userInput`, `documentText`) to autocorrect.
    public func loadLexiconEntries(_ entries: [(userInput: String, documentText: String)]) {
        keyboard.loadLexiconEntries(entries)
    }

    /// The text around the cursor, as the field reports it.
    public var textAroundCursor: (before: String, after: String) {
        (keyboard.engine.target.documentContextBeforeInput ?? "", keyboard.engine.target.documentContextAfterInput ?? "")
    }

    // MARK: - Dictation

    /// The personal dictionary's terms, which a dictation going in mid-sentence never
    /// lowercases ("Let's file it in" + "Linear" stays "Linear", though "linear" is a word).
    public var dictationProtectedTerms: () -> [String] = {
        KeyboardKitPreferences.current.vocabulary.cleanedTerms
    }

    /// Whether a lowercase word is a dictionary word, for a dictation going in mid-sentence
    /// (the system's checker; tests set their own).
    var dictationWordCheck: ((String) -> Bool)?

    /// Types a finished, formatted dictation at the cursor: a two-thumb Dictate's range is
    /// replaced first, the words are joined to the text around them
    /// (`DictationFormatter.insertionText`, keeping personal dictionary terms as written), and
    /// the strip offers Undo. Returns what went in. Verbatim (`style == .verbatim`) keeps the
    /// dictation's leading tabs and indentation and goes in exactly as written.
    @discardableResult
    public func insertDictation(_ formatted: String, style: DictationStyle? = nil) -> String {
        let trimmed = Self.insertableText(formatted, style: style)
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        #if !AFTERWORD_DISTRIBUTION
        // The dictation followed until now is read once more and then left alone, so nothing of
        // this one (kept or not) shows up in its outcome.
        if outcomeTracker.current != nil, outcomeFieldStillQualifies() {
            let field = outcomeField()
            outcomeTracker.observe(before: field.before, after: field.after, selected: field.selected, document: field.document)
        }
        outcomeTracker.freeze()
        #endif
        keyboard.engine.commitHangulComposition()
        keyboard.applyPendingSelectionDictation()
        let before = keyboard.engine.target.documentContextBeforeInput ?? ""
        let after = keyboard.engine.target.documentContextAfterInput ?? ""
        let isWord: (String) -> Bool
        if let check = dictationWordCheck {
            isWord = check
        } else {
            let checker = wordChecker
            isWord = { checker.isWordValid($0) }
        }
        let indented = trimmed.first == " " || trimmed.first == "\t"
        let insertion = indented ? trimmed : DictationFormatter.insertionText(
            for: trimmed,
            before: before,
            after: after,
            isWord: isWord,
            protectedTerms: dictationProtectedTerms()
        )
        #if !AFTERWORD_DISTRIBUTION
        lastInsertion = (insertion, before, after, keyboard.engine.target.documentIdentifier, KeyboardFieldTraits(target: keyboard.engine.target))
        #endif
        keyboard.engine.target.insertText(insertion)
        keyboard.didInsertDictation(insertion, before: before, after: after)
        return insertion
    }

    /// The text that goes in: trimmed, except that Verbatim keeps its leading indentation
    /// (only blank lines and trailing spaces go).
    static func insertableText(_ formatted: String, style: DictationStyle?) -> String {
        guard style == .verbatim else { return formatted.trimmingCharacters(in: .whitespacesAndNewlines) }
        var text = Substring(formatted)
        while let first = text.first, first.isNewline { text = text.dropFirst() }
        while let last = text.last, last.isWhitespace { text = text.dropLast() }
        return String(text)
    }

    /// The keyboard couldn't type here without Full Access: shows the strip's setup hint.
    public func showFullAccessHint() {
        keyboard.showFullAccessHint()
    }

    #if !AFTERWORD_DISTRIBUTION
    // MARK: - Training Capture (personal builds)

    /// What became of a kept dictation (`trackDictationOutcome`), once the next dictation,
    /// Return, another field or the keyboard hiding ends it.
    public var onDictationOutcome: ((TrainingOutcomeRecord) -> Void)?

    private var lastInsertion: (text: String, before: String, after: String, document: UUID?, traits: KeyboardFieldTraits)?
    /// The traits of the field the followed dictation went into.
    private var trackedTraits: KeyboardFieldTraits?
    private lazy var outcomeTracker = DictationOutcomeTracker { [weak self] record in
        self?.onDictationOutcome?(record)
    }

    /// Follows the dictation `insertDictation` just typed, kept for training as `id`. The text
    /// around it is held in memory only, to find it again; the field is read right away.
    public func trackDictationOutcome(id: String, capturedAt: Double) {
        guard let last = lastInsertion else { return }
        lastInsertion = nil
        outcomeTracker.track(
            id: id, capturedAt: capturedAt, inserted: last.text,
            before: last.before, after: last.after, document: last.document
        )
        trackedTraits = last.traits
        if outcomeFieldStillQualifies() {
            let field = outcomeField()
            outcomeTracker.observe(before: field.before, after: field.after, selected: field.selected, document: field.document)
        }
    }

    /// Stops following a dictation that is no longer kept; nothing is reported for it.
    public func stopTrackingDictationOutcome(id: String) {
        outcomeTracker.stopTracking(id: id)
    }

    /// Reports the dictation followed now, after reading the field once more.
    public func finishDictationOutcome(trigger: String) {
        guard outcomeTracker.current != nil, outcomeFieldStillQualifies() else { return }
        let field = outcomeField()
        outcomeTracker.observe(before: field.before, after: field.after, selected: field.selected, document: field.document)
        outcomeTracker.finish(trigger: trigger)
    }

    private func noteOutcomeEdit() {
        guard outcomeTracker.current != nil, outcomeFieldStillQualifies() else { return }
        let field = outcomeField()
        outcomeTracker.noteKeyboardEdit(before: field.before, after: field.after, selected: field.selected, document: field.document)
    }

    /// Whether the followed dictation's field still has the traits it went in with, and they still
    /// pass `KeyboardCapturePolicy`. If not (a host turning it into a code or card field), the
    /// dictation is reported `unknown` with nothing read, and no longer followed.
    private func outcomeFieldStillQualifies() -> Bool {
        guard let tracked = outcomeTracker.current else { return false }
        let traits = KeyboardFieldTraits(target: keyboard.engine.target)
        // Another field's traits don't matter: its text is never read (`observe` checks the document).
        guard keyboard.engine.target.documentIdentifier == tracked.document else { return true }
        if traits == trackedTraits, KeyboardCapturePolicy.allowsCapture(traits) { return true }
        outcomeTracker.abandon(trigger: "field-changed")
        return false
    }

    private func outcomeField() -> (before: String, after: String, selected: String?, document: UUID?) {
        let target = keyboard.engine.target
        return (target.documentContextBeforeInput ?? "", target.documentContextAfterInput ?? "",
                target.selectedText, target.documentIdentifier)
    }
    #endif
}

/// Thread-safe, cached English common-word check for `SoundAlikeSpelling` on iOS.
/// Returns `true` only for ordinary lowercase English words — never proper names (checked via Hex's
/// bundled `en.names` capitalization share) — so sentence openers ("Fill", "Free", "Less") and
/// lowercase technical collisions ("commute" vs "commit") are protected without affecting real names.
public enum KeyboardCommonWordChecker {
    private static let cache = OSAllocatedUnfairLock(initialState: [String: Bool]())
    private static let maxCachedWords = 4_096
    private static let namesList: BundledWordList? = KeyboardKitResources
        .url(forResource: "en", withExtension: "names")
        .flatMap(BundledWordList.init(url:))
    private static let validList: BundledWordList? = KeyboardKitResources
        .url(forResource: "en", withExtension: "valid")
        .flatMap(BundledWordList.init(url:))

    public static func isCommonEnglishWord(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        guard lower.count >= 2, lower.utf8.count <= 64,
              lower.unicodeScalars.allSatisfy({ $0.isASCII && ($0.value >= 97 && $0.value <= 122) }) else {
            return false
        }
        if let hit = cache.withLock({ $0[lower] }) {
            return hit
        }
        let result = compute(lower)
        cache.withLock { map in
            if map.count >= maxCachedWords { map.removeAll(keepingCapacity: true) }
            map[lower] = result
        }
        return result
    }

    private static func compute(_ lower: String) -> Bool {
        // High capitalization share in Google Books Ngram data means it's predominantly a proper name.
        if let nameShare = namesList?.value(of: lower), nameShare >= 90 {
            return false
        }
        if validList?.contains(lower) == true {
            return true
        }
        let checker = UITextChecker()
        let range = NSRange(location: 0, length: lower.utf16.count)
        return checker.rangeOfMisspelledWord(
            in: lower,
            range: range,
            startingAt: 0,
            wrap: false,
            language: "en_US"
        ).location == NSNotFound
    }
}

/// The live keyboard in SwiftUI, typing into a `KeyboardTextBuffer` (the app's Keyboard Sandbox).
public struct AfterwordKeyboardSandboxView: UIViewRepresentable {
    private let host: AfterwordKeyboardHost

    public init(host: AfterwordKeyboardHost) {
        self.host = host
    }

    public func makeUIView(context: Context) -> UIView {
        let container = SandboxContainer(host: host)
        host.prepareForField()
        return container
    }

    public func updateUIView(_ uiView: UIView, context: Context) {}

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.bounds.width, height: host.preferredHeight)
    }

    private final class SandboxContainer: UIView {
        private let host: AfterwordKeyboardHost

        init(host: AfterwordKeyboardHost) {
            self.host = host
            super.init(frame: .zero)
            let keys = host.view
            keys.translatesAutoresizingMaskIntoConstraints = false
            addSubview(keys)
            NSLayoutConstraint.activate([
                keys.leadingAnchor.constraint(equalTo: leadingAnchor),
                keys.trailingAnchor.constraint(equalTo: trailingAnchor),
                keys.topAnchor.constraint(equalTo: topAnchor),
                keys.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            host.onPreferredHeightChange = { [weak self] in self?.invalidateIntrinsicContentSize() }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: host.preferredHeight)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { host.keyboardDidAppear() }
        }
    }
}
