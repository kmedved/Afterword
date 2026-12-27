import AfterwordCore
import Foundation
import Testing
@testable import AfterwordKeyboardKit

@Suite("iPhone Keyboard Voice Edit Mode & Pre-Edit Strip Undo")
@MainActor
struct VoiceEditModeUndoTests {
    @Test("insertEditRewrite replaces exact selection in place and Strip Undo restores the pre-edit multi-sentence selection")
    func editRewriteAndStripUndoRestoration() {
        let originalSelection = "Please check Tuesday's draft. Let me know soon."
        let fullText = "Intro. " + originalSelection + " Thanks!"
        let start = "Intro. ".count
        let field = TestField(fullText, selection: start..<(start + originalSelection.count))
        field.documentIdentifier = UUID()
        let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)

        let rewritten = "Review Thursday's draft and reply by 3pm."
        let applied = host.insertEditRewrite(rewritten, replacing: originalSelection)
        #expect(applied == rewritten)
        #expect(field.text == "Intro. " + rewritten + " Thanks!")
        #expect(host.keyboard.lastDictation?.isEdit == true)
        #expect(host.keyboard.lastDictation?.replacedSelection == originalSelection)

        // 1-tap Strip Undo restores the exact original pre-edit selection verbatim.
        host.keyboard.undoDictation()
        #expect(field.text == fullText)
        #expect(host.keyboard.lastDictation == nil)
    }

    @Test("Strip Undo restores exact pre-edit selection with outer spaces and multi-line bullets")
    func editUndoPreservesWhitespaceAndMultiLineBullets() {
        // 1. Leading and trailing spaces preserved across edit and undo.
        let originalSpaced = " verbose phrase "
        let spacedText = "Before" + originalSpaced + "after"
        let field = TestField(spacedText, selection: 6..<(6 + originalSpaced.count))
        field.documentIdentifier = UUID()
        let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)

        let preserved = DictationEditMode.preserveWhitespace(
            rewritten: "tight phrase\n",
            matching: originalSpaced,
            flattenNewlines: false
        )
        #expect(preserved == " tight phrase ")
        #expect(host.insertEditRewrite(preserved, replacing: originalSpaced) == " tight phrase ")
        #expect(field.text == "Before tight phrase after")

        host.keyboard.undoDictation()
        #expect(field.text == spacedText)

        // 2. Multi-line bullet rewrite undone cleanly back to original multi-sentence paragraph.
        let paragraph = "First we run tests. Second we check Distribution markers. Third we open the PR."
        let bulletField = TestField(paragraph, selection: 0..<paragraph.count)
        bulletField.documentIdentifier = UUID()
        let bulletHost = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: bulletField)
        let bullets = "- Run tests\n- Check Distribution markers\n- Open the PR"
        #expect(bulletHost.insertEditRewrite(bullets, replacing: paragraph) == bullets)
        #expect(bulletField.text == bullets)

        bulletHost.keyboard.undoDictation()
        #expect(bulletField.text == paragraph)
    }

    @Test("Strip Undo restores exact pre-edit selection and cursor position even after the user moves the cursor")
    func editUndoAfterCursorMove() {
        let original = "OLD"
        let field = TestField("AAA OLD BBB", selection: 4..<7)
        field.documentIdentifier = UUID()
        let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)

        #expect(host.insertEditRewrite("REWRITTEN", replacing: original) == "REWRITTEN")
        #expect(field.text == "AAA REWRITTEN BBB")

        // Move cursor before the rewritten text (between "A" and "AA").
        field.cursor = 1
        host.keyboard.undoDictation()
        #expect(field.text == "AAA OLD BBB")
        #expect(field.cursor == 1)

        // Repeat with cursor moved after the rewritten text (between " BB" and "B").
        let field2 = TestField("AAA OLD BBB", selection: 4..<7)
        field2.documentIdentifier = UUID()
        let host2 = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field2)
        #expect(host2.insertEditRewrite("REWRITTEN", replacing: original) == "REWRITTEN")
        field2.cursor = 16 // "AAA REWRITTEN BB|B"
        host2.keyboard.undoDictation()
        #expect(field2.text == "AAA OLD BBB")
        #expect(field2.cursor == 10) // "AAA OLD BB|B"
    }

    @Test("insertEditRewrite refuses to overwrite when host selection changed or cleared before rewrite arrived")
    func editRewriteRefusesChangedSelection() {
        let field = TestField("Hello world today", selection: 6..<11) // "world"
        field.documentIdentifier = UUID()
        let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)

        // User cleared selection while dictating.
        field.selection = nil
        field.cursor = field.text.count
        #expect(host.insertEditRewrite("team", replacing: "world") == nil)
        #expect(field.text == "Hello world today")
        #expect(field.selection == nil)
        #expect(host.keyboard.lastDictation == nil)

        // User selected something else.
        field.selection = 0..<5 // "Hello"
        #expect(host.insertEditRewrite("team", replacing: "world") == nil)
        #expect(field.text == "Hello world today")
        #expect(field.selection == 0..<5)
    }

    @Test("A secure field receives neither an edit replacement nor an undo")
    func secureFieldRefusesEditAndUndo() {
        let field = TestField("Hello world", selection: 6..<11)
        field.documentIdentifier = UUID()
        let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)

        field.isSecureTextEntry = true
        #expect(host.insertEditRewrite("team", replacing: "world") == nil)
        #expect(field.text == "Hello world")
        #expect(field.selection == 6..<11)

        field.isSecureTextEntry = false
        #expect(host.insertEditRewrite("team", replacing: "world") == "team")
        field.isSecureTextEntry = true
        host.keyboard.undoDictation()
        #expect(field.text == "Hello team")
        #expect(host.keyboard.lastDictation == nil)
    }

    @Test("KeyboardDictationDelivery routes warm-session edit results via insertEdit and flags changed selections")
    func deliveryRoutesEditModeResults() {
        let folder = TemporaryFolder()
        let bridge = KeyboardBridge(directory: folder.url)
        let delivery = KeyboardDictationDelivery()
        let doc = UUID()

        // 1. Selection matches: applied via insertEdit, never via plain insert.
        var editResult = KeyboardResult(
            jobID: "job-edit-1",
            text: "Firmer sentence.",
            style: .clean,
            document: doc,
            replacedSelection: "Soft sentence."
        )
        #if !AFTERWORD_DISTRIBUTION
        editResult.recentDictationDiagnostic = RecentDictationDiagnostic(winner: .hubStream, audioSeconds: 2, asrMs: 100)
        editResult.hubDictation = HubHeardDictation(id: "stream", text: "make this firmer")
        #endif
        #expect(bridge.publishResult(editResult))
        var plainInserts: [String] = []
        var editInserts: [(String, String)] = []
        let report = delivery.poll(
            bridge: bridge,
            context: .init(isShown: true, currentDocument: doc, warmJobID: "job-edit-1", warmJobDocument: doc),
            insert: { text, _ in plainInserts.append(text) },
            insertEdit: { replacement, original in
                editInserts.append((replacement, original))
                return true
            }
        )
        #expect(plainInserts.isEmpty)
        #expect(editInserts.count == 1 && editInserts.first?.0 == "Firmer sentence." && editInserts.first?.1 == "Soft sentence.")
        #expect(report.finishedJobInserted)
        #expect(!report.finishedJobEditSelectionChanged)
        #if !AFTERWORD_DISTRIBUTION
        // An edit is measured, and told to the hub, like any dictation.
        #expect(report.insertedDiagnostics[editResult.id]?.winner == .hubStream)
        #expect(report.finishedJobHubDictation?.id == "stream")
        #endif

        // 2. Selection changed: insertEdit returns false, delivery flags finishedJobEditSelectionChanged and leaves offer nil.
        let changedResult = KeyboardResult(
            jobID: "job-edit-2",
            text: "Firmer sentence.",
            style: .clean,
            document: doc,
            replacedSelection: "Soft sentence."
        )
        #expect(bridge.publishResult(changedResult))
        let changedReport = delivery.poll(
            bridge: bridge,
            context: .init(isShown: true, currentDocument: doc, warmJobID: "job-edit-2", warmJobDocument: doc),
            insert: { _, _ in Issue.record("Plain insert must not run for edit results") },
            insertEdit: { _, _ in false }
        )
        #expect(!changedReport.finishedJobInserted)
        #expect(changedReport.finishedJobEditSelectionChanged)
        #expect(delivery.offer == nil)

        let stale = KeyboardResult(jobID: "unknown", text: "Replacement", style: .clean, replacedSelection: "Original")
        #expect(bridge.publishResult(stale))
        delivery.poll(bridge: bridge, context: .init(isShown: true, currentDocument: doc)) { _, _ in
            Issue.record("An edit from an unknown job must never be inserted")
        }
        #expect(delivery.offer == nil)
        #expect(bridge.pendingResult() == nil)
    }

    @Test("KeyboardCleanupBackground forwards selectedText to cleanup request and skips hub pipelined cleanup during Edit Mode")
    func cleanupBackgroundEditModeSupport() {
        var bg = KeyboardCleanupBackground()
        bg.textBefore = "Intro "
        bg.textAfter = " outro"
        bg.selectedText = "Selected sentence."
        bg.projectSymbols = ["DictationPipeline"]

        let req = bg.request(text: "make this firmer", style: .clean, vocabulary: DictationVocabulary(terms: ["Afterword"]))
        #expect(req.selectedText == "Selected sentence.")
        #expect(req.textBefore == "Intro " && req.textAfter == " outro")
        #expect(req.projectSymbols == ["DictationPipeline"])

        #if !AFTERWORD_DISTRIBUTION
        let meta = bg.hubMetadata(style: .clean, preferences: .default, deadline: .seconds(3))
        #expect(meta.cleanup == nil)
        #endif
    }
}
