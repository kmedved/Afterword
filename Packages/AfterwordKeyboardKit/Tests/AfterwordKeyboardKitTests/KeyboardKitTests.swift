import Foundation
import AfterwordCore
@testable import AfterwordKeyboardKit
import Testing

@Suite("Keyboard Kit Resources")
struct KeyboardKitResourceTests {
    @Test("The six English resources load from Bundle.module")
    func resourcesLoad() {
        let resources: [(String, String)] = [
            ("en", "hextm"), ("en", "hxkg"), ("en", "spellings"), ("en", "valid"),
            ("emoji-index-en", "txt"), ("never-suggest", "tsv"),
        ]
        for (name, ext) in resources {
            #expect(KeyboardKitResources.url(forResource: name, withExtension: ext) != nil, "missing \(name).\(ext)")
        }
    }

    @Test("The emoji library loads its categories and search from the package bundle")
    @MainActor
    func emojiLibrary() throws {
        let library = try #require(EmojiLibrary.bundled(language: "en", bundle: KeyboardKitResources.bundle))
        #expect(!library.entries.isEmpty)
        #expect(Set(library.entries.map(\.category)).count > 3)
        #expect(!library.search("smile").isEmpty)
        #expect(!library.search("heart").isEmpty)
    }

    @Test("The third-party notices ship as a keyboard resource")
    func notices() throws {
        let url = try #require(KeyboardKitResources.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"))
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("WordNet 1.6"))
        #expect(text.contains("VarCon"))
        #expect(text.contains("anomalyco/hex"))
        // The bundled copy matches the repository's notices.
        let repositoryNotices = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("THIRD_PARTY_NOTICES.md")
        if let original = try? String(contentsOf: repositoryNotices, encoding: .utf8) {
            #expect(original == text, "Copy THIRD_PARTY_NOTICES.md into KeyboardKit's Resources")
        }
    }

    @Test("Only English resources are bundled")
    func onlyEnglish() {
        for language in ["es", "fr", "de", "pl", "ko"] {
            #expect(KeyboardKitResources.url(forResource: language, withExtension: "hextm") == nil)
        }
    }
}

@MainActor
@Suite("Keyboard Text Buffer")
struct KeyboardTextBufferTests {
    @Test("Inserts, deletes and moves the cursor like a text field")
    func editing() {
        let buffer = KeyboardTextBuffer()
        buffer.insertText("helo")
        buffer.adjustTextPosition(byCharacterOffset: -1)
        buffer.insertText("l")
        #expect(buffer.text == "hello")
        #expect(buffer.documentContextBeforeInput == "hell")
        #expect(buffer.documentContextAfterInput == "o")
        buffer.adjustTextPosition(byCharacterOffset: 10)
        buffer.deleteBackward()
        #expect(buffer.text == "hell")
        buffer.adjustTextPosition(byCharacterOffset: -10)
        buffer.deleteBackward()
        #expect(buffer.text == "hell")
        #expect(buffer.cursor == 0)
    }

    @Test("A combining mark merges graphemes without pushing the cursor past the text")
    func combiningMarks() {
        let buffer = KeyboardTextBuffer()
        buffer.insertText("cafe")
        buffer.insertText("\u{0301}")
        #expect(buffer.text == "caf\u{00E9}" || buffer.text == "cafe\u{0301}")
        #expect(buffer.text.count == 4)
        #expect(buffer.cursor == 4)
        #expect(buffer.documentContextAfterInput == "")
        buffer.insertText("s")
        #expect(buffer.text.count == 5 && buffer.cursor == 5)

        // Mid-text: a mark typed before "x" joins the "e" before it.
        let mid = KeyboardTextBuffer(text: "ex")
        mid.adjustTextPosition(byCharacterOffset: -1)
        mid.insertText("\u{0301}")
        #expect(mid.text.count == 2 && mid.cursor == 1)
        #expect(mid.documentContextAfterInput == "x")

        // A letter typed before a lone mark merges with it: the cursor lands after the result.
        let lead = KeyboardTextBuffer(text: "\u{0301}z")
        lead.adjustTextPosition(byCharacterOffset: -10)
        lead.insertText("e")
        #expect(lead.text.count == 2 && lead.cursor == 1)
        #expect(lead.documentContextAfterInput == "z")

        // Deleting never leaves the cursor past the end.
        for _ in 0..<10 { buffer.deleteBackward() }
        #expect(buffer.text.isEmpty && buffer.cursor == 0)
        let emoji = KeyboardTextBuffer(text: "👩")
        emoji.insertText("\u{200D}💻")
        #expect(emoji.text.count == 1 && emoji.cursor == 1)
        emoji.deleteBackward()
        #expect(emoji.text.isEmpty && emoji.cursor == 0)
    }

    @Test("Replacing the text moves the cursor to the end")
    func replace() {
        let buffer = KeyboardTextBuffer(text: "abc")
        buffer.replace(with: "xy")
        #expect(buffer.cursor == 2)
        #expect(buffer.documentContextAfterInput == "")
    }
}

@MainActor
@Suite("Keyboard Dictation Model")
struct KeyboardDictationModelTests {
    @Test("Dictate tap precedence: Full Access, then the warm session, then the keyboard, then the app")
    func routePrecedence() {
        let model = KeyboardDictationModel()
        model.hasFullAccess = false
        model.isWarmAvailable = true
        #expect(model.route == .setUp)
        model.hasFullAccess = true
        #expect(model.route == .warm)
        model.isWarmAvailable = false
        model.canDictateInKeyboard = true
        #expect(model.route == .inKeyboard)
        model.canDictateInKeyboard = false
        #expect(model.route == .opensApp)
    }

    @Test("A dictation block's action runs once and clears it")
    func blockAction() {
        let model = KeyboardDictationModel()
        var actions: [KeyboardDictationBlock] = []
        model.onDictationBlockAction = { actions.append($0) }
        model.dictationBlock = .memory
        model.performDictationBlockAction()
        model.performDictationBlockAction()
        #expect(actions == [.memory])
        #expect(model.dictationBlock == nil)
        #expect(KeyboardDictationBlock.memory.line == KeyboardMemoryGuard.insufficientMessage)
    }

    @Test("Dictation Undo is bound to its field: a field change or a new field clears it")
    func undoBoundToField() {
        let buffer = KeyboardTextBuffer(text: "Hello")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        host.insertDictation("World.")
        #expect(host.keyboard.hasDictationUndo)
        host.textDidChange()
        #expect(host.keyboard.hasDictationUndo)
        buffer.documentIdentifier = UUID()
        host.textDidChange()
        #expect(!host.keyboard.hasDictationUndo)

        host.insertDictation("Again.")
        #expect(host.keyboard.hasDictationUndo)
        host.prepareForField()
        #expect(!host.keyboard.hasDictationUndo)

        let undo = DictationUndo(text: "x", before: "", after: "", document: UUID())
        #expect(undo.belongs(to: undo.document) && !undo.belongs(to: UUID()) && !undo.belongs(to: nil))
    }

    @Test("The host types a dictation joined to the text around the cursor")
    func hostInsertsDictation() {
        let buffer = KeyboardTextBuffer(text: "Hello")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        let inserted = host.insertDictation("World.")
        #expect(buffer.text == "Hello" + inserted)
        #expect(inserted.hasPrefix(" "))
    }

    @Test("An undo with no field never belongs anywhere; the keyboard's buffer always names its field")
    func undoNeedsNamedField() {
        let unnamed = DictationUndo(text: "x", before: "", after: "", document: nil)
        #expect(!unnamed.belongs(to: nil))
        #expect(!unnamed.belongs(to: UUID()))
        let named = DictationUndo(text: "x", before: "", after: "", document: UUID())
        #expect(!named.belongs(to: nil))
        #expect(KeyboardTextBuffer(text: "").documentIdentifier != nil)

        // A field that reports no identifier can't be told apart from the next one: any text
        // change drops the undo rather than risk undoing in another field.
        let buffer = KeyboardTextBuffer(text: "Hello")
        buffer.documentIdentifier = nil
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        host.insertDictation("World.")
        host.textDidChange()
        #expect(!host.keyboard.hasDictationUndo)
    }

    @Test("Verbatim keeps a dictation's leading tab and indentation")
    func verbatimKeepsIndentation() {
        let buffer = KeyboardTextBuffer(text: "")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        host.insertDictation("\n\tindented line  ", style: .verbatim)
        #expect(buffer.text == "\tindented line")

        let spaces = KeyboardTextBuffer(text: "")
        AfterwordKeyboardHost(buffer: spaces, model: KeyboardDictationModel()).insertDictation("    four", style: .verbatim)
        #expect(spaces.text == "    four")

        // Other styles trim as before.
        #expect(AfterwordKeyboardHost.insertableText("\tNote.", style: .clean) == "Note.")
    }
}

@Suite("Keyboard Capture Files")
struct KeyboardCaptureFilesTests {
    @Test("A sweep deletes stale capture files but never a protected one")
    func sweepSkipsProtected() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let active = KeyboardCaptureFiles.makeURL(in: directory)
        let stale = KeyboardCaptureFiles.makeURL(in: directory)
        let other = directory.appendingPathComponent("unrelated.wav")
        for url in [active, stale, other] {
            try Data([1, 2, 3]).write(to: url)
        }
        KeyboardCaptureFiles.protect(active)
        defer { KeyboardCaptureFiles.unprotect(active) }

        // A newer controller's sweep (as in viewDidLoad) leaves the earlier one's WAV alone.
        #expect(KeyboardCaptureFiles.sweepStale(in: directory) == 1)
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: other.path))

        // Once it's done with, it goes.
        KeyboardCaptureFiles.discard(active)
        #expect(!KeyboardCaptureFiles.isProtected(active))
        #expect(!FileManager.default.fileExists(atPath: active.path))
        #expect(KeyboardCaptureFiles.sweepStale(in: directory) == 0)
    }
}
