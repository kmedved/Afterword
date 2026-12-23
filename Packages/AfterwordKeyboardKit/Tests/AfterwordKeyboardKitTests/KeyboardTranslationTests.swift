import AfterwordCore
@testable import AfterwordKeyboardKit
import Foundation
import Testing
import UIKit

/// A field with a selection and, like some hosts, a limited window of text before the cursor.
@MainActor
private final class Field: KeyboardTextTarget {
    var text: String
    var cursor: Int
    var selection: Range<Int>?
    /// Characters before the cursor the "host" shows (nil: all of them).
    var visibleBefore: Int?
    var contentType: UITextContentType?
    var document: UUID? = UUID()
    /// Shows only the cursor's paragraph before it, as some hosts do.
    var paragraphOnly = false
    /// Takes deletions but refuses anything that isn't ASCII.
    var rejectsNonASCII = false
    /// Ignores a cursor move that would go past the text's ends (instead of stopping at the edge).
    var ignoresMovesPastEnds = false
    /// Every `insertText` call, in order (an empty one made Messages restore deleted text).
    private(set) var insertions: [String] = []

    init(_ text: String, cursor: Int? = nil, selection: Range<Int>? = nil) {
        self.text = text
        self.cursor = cursor ?? text.count
        self.selection = selection
    }

    private func index(_ offset: Int) -> String.Index { text.index(text.startIndex, offsetBy: offset) }

    var documentContextBeforeInput: String? {
        let start = selection?.lowerBound ?? cursor
        var before = String(text[..<index(start)])
        if paragraphOnly, let newline = before.lastIndex(of: "\n") { before = String(before[before.index(after: newline)...]) }
        guard let visibleBefore else { return before }
        return String(before.suffix(visibleBefore))
    }
    var documentContextAfterInput: String? { String(text[index(selection?.upperBound ?? cursor)...]) }
    var hasText: Bool { !text.isEmpty }
    var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
    var keyboardType: UIKeyboardType? { .default }
    var returnKeyType: UIReturnKeyType? { .default }
    var smartQuotesType: UITextSmartQuotesType? { .default }
    var smartDashesType: UITextSmartDashesType? { .default }
    var textContentType: UITextContentType? { contentType }
    var selectedText: String? { selection.map { String(text[index($0.lowerBound)..<index($0.upperBound)]) } }
    var documentIdentifier: UUID? { document }

    func insertText(_ inserted: String) {
        insertions.append(inserted)
        if rejectsNonASCII, !inserted.allSatisfy(\.isASCII) { return }
        if let selection {
            text.replaceSubrange(index(selection.lowerBound)..<index(selection.upperBound), with: inserted)
            cursor = selection.lowerBound + inserted.count
            self.selection = nil
            return
        }
        text.insert(contentsOf: inserted, at: index(cursor))
        cursor += inserted.count
    }

    func deleteBackward() {
        if let selection {
            text.removeSubrange(index(selection.lowerBound)..<index(selection.upperBound))
            cursor = selection.lowerBound
            self.selection = nil
            return
        }
        guard cursor > 0 else { return }
        text.remove(at: index(cursor - 1))
        cursor -= 1
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        if ignoresMovesPastEnds, cursor + offset < 0 || cursor + offset > text.count { return }
        selection = nil
        cursor = min(max(0, cursor + offset), text.count)
    }
}

/// A translator that answers at once, and counts what it was asked.
@MainActor
private final class StubTranslator: KeyboardTranslating {
    var outcome: (String) -> TranslationOutcome
    var readBackText: String?
    /// How long a translation takes (zero: at once).
    var delay: Duration = .zero
    private(set) var asked: [String] = []

    init(_ outcome: @escaping (String) -> TranslationOutcome) {
        self.outcome = outcome
    }

    convenience init(chinese: String, engine: TranslationEngine = .cloud(.sonnet55)) {
        self.init { _ in .translated(chinese, engine: engine, milliseconds: 10) }
    }

    func translate(_ text: String, settings: KeyboardTranslationSettings) async -> TranslationOutcome {
        asked.append(text)
        if delay > .zero { try? await Task.sleep(for: delay) }
        return outcome(text)
    }

    func readBack(_ chinese: String, settings: KeyboardTranslationSettings) async -> String? { readBackText }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(2)) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

private var enabled: KeyboardTranslationSettings {
    var settings = KeyboardTranslationSettings.default
    settings.enabled = true
    return settings
}

@MainActor
@Suite("Keyboard translation: what a tap reads")
struct TranslationPlanTests {
    @Test("A selection is translated on its own")
    func selection() {
        let snapshot = TranslationFieldSnapshot(before: "Hi ", after: " there", selected: "Lily", document: UUID())
        #expect(KeyboardTranslationEdit.plan(snapshot) == .selection("Lily"))
    }

    @Test("Otherwise the whole draft, cursor anywhere in it")
    func draft() {
        let snapshot = TranslationFieldSnapshot(before: "Running 10 min", after: " late", document: UUID())
        #expect(KeyboardTranslationEdit.plan(snapshot) == .draft("Running 10 min late"))
    }

    @Test("An empty field opens the compose bar; several lines or a long draft go there too")
    func composeFallbacks() {
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "  ", after: "", document: UUID())) == .empty)
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "Hi\nthere", after: "", document: UUID())) == .compose(.multiLine))
        let long = String(repeating: "word ", count: 130)
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: long, after: "", document: UUID())) == .compose(.long))
    }

    @Test("A draft showing 280 characters or more may be a window of a longer one: compose bar; shorter goes in place")
    func windowLimit() {
        let window = String(repeating: "a", count: 280)
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: window, after: "", document: UUID())) == .compose(.long))
        let shorter = String(repeating: "a", count: 279)
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: shorter, after: "", document: UUID())) == .draft(shorter))
    }
}

@MainActor
@Suite("Keyboard translation: guarded replace and Undo")
struct TranslationEditTests {
    @Test("The draft is replaced whole, and Undo puts the exact English back with the cursor where it was")
    func draftMidCursorRoundTrip() {
        let field = Field("Running late, save me a seat", cursor: 12)
        let snapshot = TranslationFieldSnapshot(field)
        let plan = KeyboardTranslationEdit.plan(snapshot)
        let result = KeyboardTranslationEdit.apply("我晚点到，帮我占个座", plan: plan, snapshot: snapshot, engine: .cloud(.sonnet55), target: field)
        guard case .applied(let applied) = result else { Issue.record("\(result)"); return }
        #expect(field.text == "我晚点到，帮我占个座")
        #expect(KeyboardTranslationEdit.undo(applied, target: field))
        #expect(field.text == "Running late, save me a seat")
        #expect(field.cursor == 12)
    }

    @Test("A field that changed while the translation was on its way is never touched")
    func fieldChanged() {
        let field = Field("On my way")
        let snapshot = TranslationFieldSnapshot(field)
        field.insertText("!")
        let result = KeyboardTranslationEdit.apply("在路上了", plan: .draft("On my way"), snapshot: snapshot, engine: .cloud(.sonnet55), target: field)
        #expect(result == .fieldChanged)
        #expect(field.text == "On my way!")
    }

    @Test("A host that showed only part of the draft gets the English back exactly, and nothing is half-translated")
    func truncatedContext() {
        let field = Field("I wrote a long first sentence here. Then a short one")
        field.visibleBefore = 14
        let snapshot = TranslationFieldSnapshot(field)
        #expect(snapshot.before == "Then a short one".suffix(14).description)
        let plan = KeyboardTranslationEdit.plan(snapshot)
        let result = KeyboardTranslationEdit.apply("然后一个短的", plan: plan, snapshot: snapshot, engine: .cloud(.sonnet55), target: field)
        #expect(result == .partial)
        #expect(field.text == "I wrote a long first sentence here. Then a short one")
        #expect(field.cursor == field.text.count)
    }

    @Test("A selection is replaced in place and Undo restores it")
    func selectionRoundTrip() {
        let field = Field("Tell Grandma hi", selection: 5..<12)
        let snapshot = TranslationFieldSnapshot(field)
        let result = KeyboardTranslationEdit.apply("奶奶", plan: .selection("Grandma"), snapshot: snapshot, engine: .onDevice, target: field)
        guard case .applied(let applied) = result else { Issue.record("\(result)"); return }
        #expect(field.text == "Tell 奶奶 hi")
        #expect(applied.engine.isOnDevice)
        #expect(KeyboardTranslationEdit.undo(applied, target: field))
        #expect(field.text == "Tell Grandma hi")
    }

    @Test("A selection of several sentences or lines is never typed over: compose bar (hosts can report it with parts missing)")
    func severalSentenceSelection() {
        let three = "I'm running late tonight. Please save some dinner for me and put the kettle on. See you at nine."
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: three, document: UUID())) == .compose(.severalSentences))
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: "Running late! Save me a seat", document: UUID())) == .compose(.severalSentences))
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: "Hi\nYes", document: UUID())) == .compose(.severalSentences))
        // One sentence, however long, and decimals, times and initials inside it stay in place.
        let one = "Can you pick up Lily at 3:15 and grab 2.5 lbs of rice from the store on the way home"
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: one, document: UUID())) == .selection(one))
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: "On my way.", document: UUID())) == .selection("On my way."))
        #expect(KeyboardTranslationEdit.plan(TranslationFieldSnapshot(before: "", after: "", selected: "See you at 6 p.m.", document: UUID())) == .selection("See you at 6 p.m."))
    }

    @Test("A selection of only spaces is the source (nothing to translate), never the draft around it")
    func whitespaceSelection() {
        let snapshot = TranslationFieldSnapshot(before: "Hello", after: "", selected: " ", document: UUID())
        #expect(KeyboardTranslationEdit.plan(snapshot) == .selection(" "))
    }

    @Test("A host showing only the cursor's paragraph can't get half a message translated")
    func paragraphOnlyHost() {
        let field = Field("Line one\nLine two")
        field.paragraphOnly = true
        let snapshot = TranslationFieldSnapshot(field)
        #expect(snapshot.before == "Line two")
        let result = KeyboardTranslationEdit.apply("第二行", plan: KeyboardTranslationEdit.plan(snapshot), snapshot: snapshot, engine: .cloud(.sonnet55), target: field)
        #expect(result == .partial)
        #expect(field.text == "Line one\nLine two")
    }

    @Test("A field that refuses Chinese gets its English back")
    func rejectingField() {
        let field = Field("On my way")
        field.rejectsNonASCII = true
        let snapshot = TranslationFieldSnapshot(field)
        let result = KeyboardTranslationEdit.apply("在路上了", plan: .draft("On my way"), snapshot: snapshot, engine: .cloud(.sonnet55), target: field)
        #expect(result == .rejected)
        #expect(field.text == "On my way")
    }

    @Test("A dictation in a field that refuses Chinese gets its English back, for the Insert offer")
    func rejectingFieldDictation() {
        let field = Field("Earlier. On my way ")
        field.rejectsNonASCII = true
        let applied = KeyboardTranslationEdit.applyToDictation(
            "在路上了", inserted: "On my way ", before: "Earlier. ", after: "", document: field.document,
            engine: .cloud(.sonnet55), target: field
        )
        #expect(applied == nil)
        #expect(field.text == "Earlier. On my way ")
    }

    @Test("Undo refuses once the field moved on or is another field")
    func undoGuards() {
        let field = Field("On my way")
        let snapshot = TranslationFieldSnapshot(field)
        guard case .applied(let applied) = KeyboardTranslationEdit.apply("在路上了", plan: .draft("On my way"), snapshot: snapshot, engine: .cloud(.sonnet55), target: field) else {
            Issue.record("not applied"); return
        }
        field.insertText("！")
        #expect(!KeyboardTranslationEdit.canUndo(applied, target: field))
        field.deleteBackward()
        field.document = UUID()
        #expect(!KeyboardTranslationEdit.undo(applied, target: field))
        #expect(field.text == "在路上了")
    }
}

@MainActor
@Suite("Keyboard translation: the 中 key")
struct TranslateKeyTests {
    private func keyboard(_ text: String, translator: StubTranslator, settings: KeyboardTranslationSettings = enabled) -> (FullKeyboardView, KeyboardTextBuffer) {
        let buffer = KeyboardTextBuffer(text: text)
        let model = KeyboardDictationModel()
        let keyboard = FullKeyboardView(model: model, target: buffer)
        keyboard.translation.translator = translator
        keyboard.translation.settingsOverride = settings
        keyboard.syncTranslationSettings()
        return (keyboard, buffer)
    }

    @Test("Tap 中 translates what's typed; Undo puts the English back")
    func tapAndUndo() async {
        let translator = StubTranslator(chinese: "我晚到10分钟，帮我占个座！")
        let (keyboard, buffer) = keyboard("Running 10 min late, save me a seat!", translator: translator)
        #expect(keyboard.showsTranslateKey)
        keyboard.translateKeyTapped()
        // The draft goes, the field reports in, then the Chinese goes in.
        await waitUntil({ buffer.text == "我晚到10分钟，帮我占个座！" }, timeout: .seconds(3))
        #expect(buffer.text == "我晚到10分钟，帮我占个座！")
        #expect(translator.asked == ["Running 10 min late, save me a seat!"])
        #expect(keyboard.translationStripState?.onDevice == false)
        keyboard.undoTranslation()
        #expect(buffer.text == "Running 10 min late, save me a seat!")
        #expect(keyboard.translationStripState == nil)
    }

    @Test("Turning Translation off while one is on its way drops it and clears the busy state")
    func turnedOffMidFlight() async {
        let translator = StubTranslator(chinese: "在路上了")
        translator.delay = .milliseconds(150)
        let (keyboard, buffer) = keyboard("On my way", translator: translator)
        keyboard.translateKeyTapped()
        #expect(keyboard.translation.isBusy)
        keyboard.translation.settingsOverride = .default
        keyboard.syncTranslationSettings()
        #expect(!keyboard.translation.isBusy)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(buffer.text == "On my way")
    }

    @Test("Apple Foundation Models' translation is marked On-device beside Undo")
    func onDeviceBadge() async {
        let (keyboard, buffer) = keyboard("On my way", translator: StubTranslator(chinese: "在路上了", engine: .onDevice))
        keyboard.translateKeyTapped()
        await waitUntil({ buffer.text == "在路上了" }, timeout: .seconds(3))
        #expect(keyboard.translationStripState?.onDevice == true)
    }

    @Test("Both engines failing keeps the English and says so")
    func failureKeepsEnglish() async {
        let translator = StubTranslator { _ in .failed(cloud: "offline", onDevice: "apple_intelligence_off") }
        let (keyboard, buffer) = keyboard("On my way", translator: translator)
        keyboard.translateKeyTapped()
        await waitUntil({ keyboard.translationNotice != nil }, timeout: .seconds(3))
        #expect(buffer.text == "On my way")
        #expect(keyboard.translationNotice?.title.contains("kept your English") == true)
        #expect(keyboard.translationNotice?.button == "Retry")
    }

    @Test("Without a key or Apple Intelligence, the notice points to Afterword")
    func failureNoKey() {
        let (detail, action) = FullKeyboardView.failureDetail(cloud: "missing_key_anthropic", onDevice: "apple_intelligence_off")
        #expect(action == .openApp)
        #expect(detail.contains("API key"))
    }

    @Test("Literal fields never show 中, and a tap there does nothing")
    func literalFieldsBlocked() async {
        let field = Field("hunter2")
        field.contentType = .password
        let translator = StubTranslator(chinese: "不行")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = translator
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        #expect(!keyboard.showsTranslateKey)
        keyboard.translateKeyTapped()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(translator.asked.isEmpty)
        #expect(field.text == "hunter2")
    }

    @Test("Off in Settings (the default), 中 doesn't show")
    func offByDefault() {
        let (keyboard, _) = keyboard("Hi", translator: StubTranslator(chinese: "嗨"), settings: .default)
        #expect(!keyboard.showsTranslateKey)
    }

    @Test("A multi-line draft opens the compose bar; its translation goes in at the cursor, and Undo puts the English there")
    func composeFallback() async {
        let translator = StubTranslator(chinese: "到家了跟我说一声")
        let (keyboard, buffer) = keyboard("Hi!\nSee you", translator: translator)
        keyboard.translateKeyTapped()
        #expect(keyboard.routedTarget.isComposing)
        #expect(translator.asked.isEmpty)
        // The keys type into the compose bar, not the field.
        keyboard.engine.target.insertText("Let me know when you're home safe")
        #expect(buffer.text == "Hi!\nSee you")
        keyboard.translateComposeText()
        await waitUntil { keyboard.translation.previewRow?.translation != nil }
        #expect(keyboard.translation.previewRow?.translation == "到家了跟我说一声")
        keyboard.translation.previewRow?.onInsert?()
        #expect(!keyboard.routedTarget.isComposing)
        #expect(buffer.text == "Hi!\nSee you到家了跟我说一声")
        keyboard.undoTranslation()
        #expect(buffer.text == "Hi!\nSee youLet me know when you're home safe")
    }

    @Test("Insert never types over a selection made while the translation was on its way")
    func insertRefusesSelection() async {
        let field = Field("On my way")
        let translator = StubTranslator(chinese: "在路上了")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = translator
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        field.insertText("!")
        field.selection = 0..<2
        await waitUntil({ keyboard.translationNotice != nil }, timeout: .seconds(3))
        #expect(keyboard.translationNotice?.button == "Insert")
        keyboard.performTranslationNoticeAction()
        #expect(field.text == "On my way!")
        #expect(keyboard.translationNotice != nil)
    }

    @Test("A field showing only the cursor's paragraph: the rest shows up after the delete, the English goes back, the compose bar opens")
    func hiddenParagraphRestored() async {
        let field = Field("Hi\nYes")
        field.paragraphOnly = true
        let translator = StubTranslator(chinese: "是的")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = translator
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        #expect(TranslationFieldSnapshot(field).before == "Yes")
        keyboard.translateKeyTapped()
        await waitUntil({ keyboard.routedTarget.isComposing }, timeout: .seconds(3))
        #expect(keyboard.routedTarget.isComposing)
        #expect(field.text == "Hi\nYes")
        #expect(field.cursor == field.text.count)
    }

    @Test("A field showing a window of a long draft: the English goes back whole and the compose bar opens")
    func hiddenWindowRestored() async {
        let draft = String(repeating: "Lots of words here. ", count: 20)
        let field = Field(draft)
        field.visibleBefore = 300
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "很多字")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        await waitUntil({ keyboard.routedTarget.isComposing }, timeout: .seconds(3))
        #expect(keyboard.routedTarget.isComposing)
        #expect(field.text == draft)
    }

    @Test("A whole draft, cursor mid-text, is replaced; the cursor comes back on Undo")
    func wholeDraftReplaced() async {
        let field = Field("Running late, save me a seat", cursor: 12)
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "我晚点到，帮我占个座")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        await waitUntil({ field.text == "我晚点到，帮我占个座" }, timeout: .seconds(3))
        #expect(field.text == "我晚点到，帮我占个座")
        keyboard.undoTranslation()
        #expect(field.text == "Running late, save me a seat")
        #expect(field.cursor == 12)
    }

    @Test("A field showing only the last sentence: the check finds the rest and the compose bar opens, nothing replaced")
    func hiddenSentenceRestored() async {
        let field = Field("Hi there. Running late. Save me a seat")
        field.visibleBefore = 14
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "帮我占个座")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        await waitUntil({ keyboard.routedTarget.isComposing }, timeout: .seconds(3))
        #expect(keyboard.routedTarget.isComposing)
        #expect(field.text == "Hi there. Running late. Save me a seat")
        #expect(field.cursor == field.text.count)
    }

    @Test("A host that ignores moves past the text (as Messages does): a short whole draft still translates in place")
    func ignoredEdgeMoves() async {
        let field = Field("Hi", cursor: 1)
        field.ignoresMovesPastEnds = true
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "嗨")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        await waitUntil({ field.text == "嗨" }, timeout: .seconds(3))
        #expect(field.text == "嗨")
        #expect(!keyboard.routedTarget.isComposing)
        keyboard.undoTranslation()
        #expect(field.text == "Hi")
        #expect(field.cursor == 1)
    }

    @Test("The keyboard going away while the translation is on its way leaves the text untouched")
    func hideDuringTranslation() async {
        let field = Field("Running late, save me a seat")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        let translator = StubTranslator(chinese: "我晚点到，帮我占个座")
        translator.delay = .milliseconds(300)
        keyboard.translation.translator = translator
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        try? await Task.sleep(for: .milliseconds(50))
        keyboard.translationKeyboardWillDisappear()
        try? await Task.sleep(for: .milliseconds(600))
        #expect(field.text == "Running late, save me a seat")
        #expect(!keyboard.translation.isBusy)
    }

    @Test("After an Insert offer, Undo takes back only the Chinese: the English already in the field stays once")
    func undoAfterInsertOffer() async {
        let field = Field("Dinner at seven")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "七点吃晚饭")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        field.insertText(" ")
        await waitUntil({ keyboard.translationNotice != nil }, timeout: .seconds(3))
        keyboard.performTranslationNoticeAction()
        #expect(field.text == "Dinner at seven 七点吃晚饭")
        let insertsBeforeUndo = field.insertions.count
        keyboard.undoTranslation()
        #expect(field.text == "Dinner at seven ")
        // Deletions only, as Undo dictation: never an empty insertText (Messages then restored
        // the deleted Chinese when the conversation reopened).
        #expect(field.insertions.count == insertsBeforeUndo)
        #expect(!field.insertions.contains(""))
    }

    @Test("Typing in the compose bar while it translates clears the stale \"Translating…\"")
    func composeStaleProgress() async {
        let (keyboard, _) = keyboard("", translator: StubTranslator(chinese: "你好"))
        keyboard.translateKeyTapped()
        keyboard.engine.target.insertText("Hello")
        keyboard.translateComposeText()
        keyboard.engine.target.insertText("!")
        await waitUntil { !keyboard.translation.isBusy }
        #expect(keyboard.translation.previewRow?.translation == nil)
        #expect(keyboard.translation.previewRow?.message == FullKeyboardView.composeMessage(nil))
    }

    @Test("Compose from a multi-sentence selection: Insert says to place the cursor, then inserts once the selection is gone")
    func composeInsertWithSelection() async {
        let field = Field("Hi there. See you soon.", selection: 0..<23)
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "你好")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        #expect(keyboard.routedTarget.isComposing)
        keyboard.engine.target.insertText("Hello")
        keyboard.translateComposeText()
        await waitUntil { keyboard.translation.previewRow?.translation != nil }
        keyboard.translation.previewRow?.onInsert?()
        #expect(keyboard.translation.previewRow?.notice != nil)
        #expect(keyboard.routedTarget.isComposing)
        #expect(field.text == "Hi there. See you soon.")
        // She taps at the end of her message: the selection goes, and so does the notice.
        field.selection = nil
        field.cursor = field.text.count
        keyboard.textDidChange()
        #expect(keyboard.translation.previewRow?.notice == nil)
        keyboard.translation.previewRow?.onInsert?()
        #expect(!keyboard.routedTarget.isComposing)
        #expect(field.text == "Hi there. See you soon.你好")
    }

    @Test("The emoji panel and hiding the keyboard keep the compose bar's English; ✕ drops it")
    func composeKeepsItsEnglish() throws {
        let field = Field("")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "嗨")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        keyboard.engine.target.insertText("Party tonight ")
        keyboard.openEmojiPanel()
        keyboard.insertEmoji("🎉", entry: 0, source: "grid")
        keyboard.beginEmojiSearch()
        keyboard.engine.target.insertText("cake")
        keyboard.insertEmoji("🎂", entry: 0, source: "search")
        keyboard.closeEmojiPanel()
        #expect(keyboard.routedTarget.compose == "Party tonight 🎉🎂")
        #expect(keyboard.translation.composeBar?.isHidden == false)
        #expect(field.text.isEmpty)

        keyboard.translationKeyboardWillDisappear()
        #expect(!keyboard.routedTarget.isComposing)
        keyboard.translateKeyTapped()
        #expect(keyboard.routedTarget.compose == "Party tonight 🎉🎂")
        keyboard.translation.composeBar?.onClose?()
        keyboard.translateKeyTapped()
        #expect(keyboard.routedTarget.compose?.isEmpty == true)
    }

    @Test("Moving to another field closes the compose bar")
    func composeClosesOnFieldSwitch() {
        let field = Field("")
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: field)
        keyboard.translation.translator = StubTranslator(chinese: "嗨")
        keyboard.translation.settingsOverride = enabled
        keyboard.syncTranslationSettings()
        keyboard.translateKeyTapped()
        #expect(keyboard.routedTarget.isComposing)
        field.document = UUID()
        keyboard.textDidChange()
        #expect(!keyboard.routedTarget.isComposing)
    }

    @Test("Chinese already in the field isn't sent")
    func alreadyChinese() async {
        let translator = StubTranslator { _ in .alreadyChinese }
        let (keyboard, buffer) = keyboard("在路上了", translator: translator)
        keyboard.translateKeyTapped()
        await waitUntil({ keyboard.translationStatus == "Already in Chinese" }, timeout: .seconds(3))
        #expect(buffer.text == "在路上了")
    }
}

@MainActor
@Suite("Keyboard translation: hold 中 to speak")
struct TranslateHoldTests {
    private func host(_ text: String = "", translator: StubTranslator) -> (AfterwordKeyboardHost, KeyboardTextBuffer, KeyboardDictationModel) {
        let buffer = KeyboardTextBuffer(text: text)
        let model = KeyboardDictationModel()
        model.isWarmAvailable = true
        model.onDictateTap = {}
        let host = AfterwordKeyboardHost(buffer: buffer, model: model)
        host.translator = translator
        host.keyboard.translation.settingsOverride = enabled
        host.keyboard.syncTranslationSettings()
        return (host, buffer, model)
    }

    @Test("Spoken English goes in, turns into Mandarin, and Undo restores what was said")
    func spokenRoundTrip() async {
        let translator = StubTranslator(chinese: "能帮我3:15去学校接Lily吗？")
        let (host, buffer, model) = host(translator: translator)
        host.keyboard.translateKeyHeld()
        #expect(model.translatesNextDictation)
        model.stagePhase = .recording
        host.keyboard.syncTranslationHold()
        host.insertDictation("Can you pick up Lily from school at 3:15?")
        await waitUntil { buffer.text.contains("Lily吗") }
        #expect(buffer.text == "能帮我3:15去学校接Lily吗？")
        #expect(!model.translatesNextDictation)
        host.keyboard.undoTranslation()
        #expect(buffer.text == "Can you pick up Lily from school at 3:15?")
    }

    @Test("A hold whose dictation ended without text lapses: the next plain dictation stays English")
    func holdLapses() async {
        let translator = StubTranslator(chinese: "不该翻译")
        let (host, buffer, model) = host(translator: translator)
        host.keyboard.translateKeyHeld()
        model.stagePhase = .recording
        host.keyboard.syncTranslationHold()
        model.stagePhase = .idle
        host.keyboard.syncTranslationHold()
        #expect(!model.translatesNextDictation)
        host.insertDictation("Plain English dictation.")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(translator.asked.isEmpty)
        #expect(buffer.text == "Plain English dictation.")
    }

    @Test("A hold that couldn't start a dictation lapses on release: the next plain dictation stays English")
    func blockedHoldLapses() async {
        let translator = StubTranslator(chinese: "不该翻译")
        let (host, buffer, model) = host(translator: translator)
        host.keyboard.translateKeyHeld()
        // Short of memory: nothing records, the phase stays idle, the strip says why.
        model.dictationBlock = .memory
        host.keyboard.translateKeyReleased()
        #expect(!model.translatesNextDictation)
        model.dismissDictationBlock()
        host.keyboard.dictateKeyHeld()
        host.insertDictation("Plain English.")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(translator.asked.isEmpty)
        #expect(buffer.text == "Plain English.")
    }

    @Test("Typing after the dictation turns the translation into an offer, never a replacement by position")
    func typedAfterDictation() async {
        let translator = StubTranslator(chinese: "是的")
        let (host, buffer, model) = host(translator: translator)
        host.keyboard.translateKeyHeld()
        model.stagePhase = .recording
        host.keyboard.syncTranslationHold()
        host.insertDictation("Yes")
        buffer.insertText(" Yes")
        host.keyboard.translationDidEdit()
        await waitUntil { host.keyboard.translationNotice != nil }
        #expect(buffer.text == "Yes Yes")
        #expect(host.keyboard.translationNotice?.button == "Insert")
    }

    @Test("Retry after a failed hold translates that dictation again, not the whole field")
    func holdRetryScope() async {
        var failing = true
        let translator = StubTranslator { _ in failing ? .failed(cloud: "timeout", onDevice: "timeout") : .translated("在路上了", engine: .cloud(.sonnet55), milliseconds: 5) }
        let (host, buffer, model) = host("Private earlier text.", translator: translator)
        host.keyboard.translateKeyHeld()
        model.stagePhase = .recording
        host.keyboard.syncTranslationHold()
        host.insertDictation("On my way")
        await waitUntil { host.keyboard.translationNotice != nil }
        failing = false
        host.keyboard.performTranslationNoticeAction()
        await waitUntil { buffer.text.hasSuffix("在路上了") }
        #expect(translator.asked == ["On my way", "On my way"])
        #expect(buffer.text == "Private earlier text. 在路上了")
    }

    @Test("A second hold while the first translation is on its way is translated after it")
    func secondHoldWaits() async {
        let translator = StubTranslator { $0 == "Yes." ? .translated("是的", engine: .cloud(.sonnet55), milliseconds: 5) : .translated("待会见", engine: .cloud(.sonnet55), milliseconds: 5) }
        translator.delay = .milliseconds(100)
        let (host, buffer, model) = host(translator: translator)
        for words in ["Yes.", "See you soon"] {
            host.keyboard.translateKeyHeld()
            model.stagePhase = .recording
            host.keyboard.syncTranslationHold()
            host.insertDictation(words)
            model.stagePhase = .idle
        }
        await waitUntil { buffer.text.hasSuffix("待会见") }
        #expect(translator.asked == ["Yes.", "See you soon"])
        #expect(buffer.text == "Yes. 待会见")
    }

    @Test("A dictation that types itself in leaves the emoji search and the compose bar first")
    func dictationLeavesTheKeyboardsOwnFields() {
        for composing in [false, true] {
            let (host, buffer, _) = host(translator: StubTranslator(chinese: "嗨"))
            if composing {
                host.keyboard.translateKeyTapped()
            } else {
                host.keyboard.openEmojiPanel()
                host.keyboard.beginEmojiSearch()
            }
            #expect(host.keyboard.routedTarget.isRouted)
            host.insertDictation("Kept.")
            #expect(buffer.text == "Kept.")
        }
    }

    @Test("The normal Dictate key never translates")
    func dictateKeyStaysEnglish() async {
        let translator = StubTranslator(chinese: "不该翻译")
        let (host, buffer, _) = host(translator: translator)
        host.keyboard.dictateKeyHeld()
        host.insertDictation("Just English.")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(translator.asked.isEmpty)
        #expect(buffer.text == "Just English.")
    }

    @Test("A failed translation keeps what was said, with a notice")
    func spokenFailure() async {
        let translator = StubTranslator { _ in .failed(cloud: "timeout", onDevice: "timeout") }
        let (host, buffer, model) = host(translator: translator)
        host.keyboard.translateKeyHeld()
        model.stagePhase = .transcribing
        host.keyboard.syncTranslationHold()
        host.insertDictation("On my way")
        await waitUntil { host.keyboard.translationNotice != nil }
        #expect(buffer.text == "On my way")
        #expect(host.keyboard.translationNotice?.title.contains("kept what you said") == true)
    }
}

@MainActor
@Suite("Keyboard translation: the keyboard's translator")
struct KeyboardTranslatorTests {
    @Test("The keyboard's translator sends the message to the chosen model with the saved key")
    func cloudPath() async {
        let client = CloudTranslationClient { request in
            #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
            let data = try JSONSerialization.data(withJSONObject: ["stop_reason": "end_turn", "content": [["type": "text", "text": "在路上了。"]]])
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let translator = KeyboardTranslator(client: client, loadKey: { $0 == .anthropic ? "sk-ant-test" : nil }, registry: .init())
        var settings = enabled
        settings.onDeviceFallback = false
        let outcome = await translator.translate("On my way", settings: settings)
        guard case .translated(let text, let engine, _) = outcome else { Issue.record("\(outcome)"); return }
        #expect(text == "在路上了")
        #expect(engine == .cloud(.sonnet55))
    }

    @Test("Offline with the fallback off, the English stays and nothing else is tried")
    func offline() async {
        let client = CloudTranslationClient { _ in throw URLError(.notConnectedToInternet) }
        let translator = KeyboardTranslator(client: client, loadKey: { _ in "key" }, registry: .init())
        var settings = enabled
        settings.onDeviceFallback = false
        #expect(await translator.translate("On my way", settings: settings) == .failed(cloud: "offline", onDevice: nil))
    }

    @Test("No key for the chosen provider is said plainly")
    func noKey() async {
        let translator = KeyboardTranslator(loadKey: { _ in nil }, registry: .init())
        var settings = enabled
        settings.onDeviceFallback = false
        #expect(await translator.translate("On my way", settings: settings) == .failed(cloud: "missing_key_anthropic", onDevice: nil))
    }
}
