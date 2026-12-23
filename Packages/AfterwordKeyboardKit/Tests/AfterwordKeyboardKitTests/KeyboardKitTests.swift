import Foundation
import ObjectiveC.runtime
import AfterwordCore
@testable import AfterwordKeyboardKit
import Testing
import UIKit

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
        #expect(model.route == .needsFullAccess)
        model.hasFullAccess = true
        #expect(model.route == .warmSession)
        model.isWarmAvailable = false
        model.canDictateInKeyboard = true
        #expect(model.route == .inKeyboard)
        model.canDictateInKeyboard = false
        #expect(model.route == .openAppForWarmSession)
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
        #expect(host.keyboard.lastDictation != nil)
        host.textDidChange()
        #expect(host.keyboard.lastDictation != nil)
        buffer.documentIdentifier = UUID()
        host.textDidChange()
        #expect(host.keyboard.lastDictation == nil)

        host.insertDictation("Again.")
        #expect(host.keyboard.lastDictation != nil)
        host.prepareForField()
        #expect(host.keyboard.lastDictation == nil)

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

    @Test("A held dictation goes into the field, not into the emoji search or the translation bar the keys type in")
    func dictationLeavesRoutedKeys() {
        for open in [{ (keyboard: FullKeyboardView) in keyboard.openEmojiPanel(); keyboard.beginEmojiSearch() },
                     { (keyboard: FullKeyboardView) in keyboard.beginTranslationCompose(reason: nil) }] {
            let buffer = KeyboardTextBuffer(text: "Hello")
            let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
            open(host.keyboard)
            #expect(host.keyboard.routedTarget.isRouted)
            let inserted = host.insertDictation("World.")
            #expect(buffer.text == "Hello" + inserted && !inserted.isEmpty)
            #expect(!host.keyboard.routedTarget.isRouted)
        }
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
        #expect(host.keyboard.lastDictation == nil)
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

@MainActor
@Suite("Keyboard Live Simulator Flows")
struct KeyboardSimulatorFlowTests {
    private func makeMountedHost(
        style: UIUserInterfaceStyle = .light,
        width: CGFloat = 440
    ) -> (window: UIWindow, buffer: KeyboardTextBuffer, model: KeyboardDictationModel, host: AfterwordKeyboardHost) {
        let buffer = KeyboardTextBuffer()
        let model = KeyboardDictationModel()
        model.hasFullAccess = true
        model.canDictateInKeyboard = true
        let host = AfterwordKeyboardHost(buffer: buffer, model: model)
        host.keyboard.orientationOverride = .portrait
        host.prepareForField()

        let height = max(host.preferredHeight, 260)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        window.overrideUserInterfaceStyle = style
        host.view.overrideUserInterfaceStyle = style
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(host.view)
        window.makeKeyAndVisible()
        host.keyboardDidAppear()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        // Re-apply measured height once width is known.
        let measured = host.preferredHeight
        window.frame = CGRect(x: 0, y: 0, width: width, height: measured)
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        return (window, buffer, model, host)
    }

    private func layout(_ host: AfterwordKeyboardHost, in window: UIWindow) {
        let height = host.preferredHeight
        if window.frame.height != height {
            window.frame = CGRect(x: 0, y: 0, width: window.frame.width, height: height)
            host.view.frame = window.bounds
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func tap(_ key: KeyKind, on host: AfterwordKeyboardHost, id: Int = 1) throws {
        let frame = try #require(host.keyboard.engine.layout.key(key)?.frame, "key \(key) missing from current plane")
        let point = CGPoint(x: frame.midX, y: frame.midY)
        host.keyboard.engine.touchBegan(id: id, at: point)
        host.keyboard.engine.touchEnded(id: id, at: point)
    }

    private func saveSnapshot(_ name: String, view: UIView) {
        guard let dir = ProcessInfo.processInfo.environment["AFTERWORD_KEYBOARD_SNAPSHOT_DIR"], !dir.isEmpty else {
            return
        }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds, format: format)
        let image = renderer.image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
        if let png = image.pngData() {
            try? png.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        }
    }

    @Test("Live Simulator typing, autocorrect, accents, numbers, emoji panel, and dictation states")
    func fullInteractiveFlows() throws {
        let (window, buffer, model, host) = makeMountedHost(style: .light)
        host.keyboard.loadLexiconEntries([(userInput: "omw", documentText: "On my way!")])
        layout(host, in: window)
        #expect(host.preferredHeight > 200)
        saveSnapshot("01-qwerty-light", view: host.view)

        // 1. Type "teh " via real touch coordinates -> autocorrect produces "The " (or "the ").
        try tap(.character("t"), on: host, id: 1)
        try tap(.character("e"), on: host, id: 2)
        try tap(.character("h"), on: host, id: 3)
        layout(host, in: window)
        #expect(buffer.text.lowercased() == "teh")
        try tap(.space, on: host, id: 4)
        layout(host, in: window)
        #expect(buffer.text == "The " || buffer.text == "the ", "Expected autocorrect for 'teh ', got '\(buffer.text)'")

        // 2. Long-press accent picker on "e" selecting "é".
        let eFrame = try #require(host.keyboard.engine.layout.key(.character("e"))?.frame)
        host.keyboard.engine.touchBegan(id: -2, at: CGPoint(x: eFrame.midX, y: eFrame.midY))
        #expect(host.keyboard.engine.openAccentMenuIfEligible(forTouch: -2))
        layout(host, in: window)
        saveSnapshot("02-accent-picker", view: host.view)
        #expect(host.keyboard.engine.activeAccentMenu?.options.contains("é") == true)
        host.keyboard.engine.touchEnded(id: -2, at: CGPoint(x: eFrame.midX, y: eFrame.midY))
        layout(host, in: window)

        // 3. Switch to Numbers (123) plane and type "26".
        try tap(.layerSwitch(.numbers), on: host, id: 5)
        layout(host, in: window)
        saveSnapshot("03-numbers-plane", view: host.view)
        try tap(.character("2"), on: host, id: 6)
        try tap(.character("6"), on: host, id: 7)
        layout(host, in: window)
        #expect(buffer.text.hasSuffix("26"))
        try tap(.layerSwitch(.letters), on: host, id: 8)
        layout(host, in: window)

        // 4. Open Emoji panel, search "coffee", and verify Emoji panel renders cleanly.
        host.keyboard.openEmojiPanel()
        host.keyboard.beginEmojiSearch()
        for character in "coffee" { host.keyboard.routedTarget.insertText(String(character)) }
        host.keyboard.refreshEmojiSearch()
        layout(host, in: window)
        #expect(host.keyboard.emojiPanel != nil)
        saveSnapshot("04-emoji-search", view: host.view)
        host.keyboard.closeEmojiPanel()
        layout(host, in: window)
        #expect(host.keyboard.emojiPanel == nil)

        // 5. Dictation recording waveform state, memory block banner, Full Access banner, and Undo chip.
        model.stagePhase = .recording
        model.liveLoudnessDB = -14
        layout(host, in: window)
        saveSnapshot("05-dictation-recording", view: host.view)

        model.stagePhase = .idle
        model.dictationBlock = .memory
        layout(host, in: window)
        saveSnapshot("06-memory-block", view: host.view)
        model.dismissDictationBlock()

        host.insertDictation("Meet at noon.")
        layout(host, in: window)
        #expect(host.keyboard.lastDictation != nil)
        #expect(buffer.text.localizedCaseInsensitiveContains("meet at noon."))
        saveSnapshot("07-dictation-undo", view: host.view)

        // 6. Dark mode QWERTY render check.
        let (darkWindow, _, _, darkHost) = makeMountedHost(style: .dark)
        layout(darkHost, in: darkWindow)
        saveSnapshot("08-qwerty-dark", view: darkHost.view)
    }

    @Test("Nil Objective-C UITextDocumentProxy.documentIdentifier does not trap in viewDidLoad / configureForField")
    func nilObjCDocumentIdentifierDoesNotTrap() {
        let proxy = NilReturningDocumentProxy()
        proxy.rawDocumentIdentifier = nil

        // Exact path from physical iOS 27.3 crash logs: FullKeyboardView.init -> configureForField()
        // -> DocumentProxyTextTarget.documentIdentifier.
        #expect(proxy.safeDocumentIdentifier == nil)
        let target = DocumentProxyTextTarget { proxy }
        #expect(target.documentIdentifier == nil)
        let keyboard = FullKeyboardView(model: KeyboardDictationModel(), target: target)
        #expect(keyboard.engine.activeDocumentIdentifier == nil)

        // Once UIKit attaches a real document UUID, safeDocumentIdentifier returns it cleanly.
        let attached = UUID()
        proxy.rawDocumentIdentifier = attached as NSUUID
        #expect(proxy.safeDocumentIdentifier == attached)
        #expect(target.documentIdentifier == attached)
        keyboard.textDidChange()
        #expect(keyboard.engine.activeDocumentIdentifier == attached)
    }

    @Test("iPhone Duo postures lay out DictateRecordingPanel with split column and metrics on first reveal")
    func duoRecordingPanelFirstFrameLayout() throws {
        let cases: [(posture: KeyboardPosture, width: CGFloat, windowInset: CGFloat, expectsSplit: Bool)] = [
            (.cover, 450, 8, false),
            (.unfoldedWide, 801, 75, true),
            (.unfoldedTall, 653, 8, false),
        ]

        for entry in cases {
            let buffer = KeyboardTextBuffer()
            let model = KeyboardDictationModel()
            model.hasFullAccess = true
            model.canDictateInKeyboard = true
            let keyboard = FullKeyboardView(model: model, target: buffer)
            keyboard.orientationOverride = .portrait
            keyboard.engine.performBatchUpdates {
                keyboard.engine.posture = entry.posture
                keyboard.engine.windowInset = entry.windowInset
                keyboard.engine.width = entry.width
            }
            let height = keyboard.preferredHeight
            keyboard.frame = CGRect(x: 0, y: 0, width: entry.width, height: height)
            keyboard.setNeedsLayout()
            keyboard.layoutIfNeeded()

            let dictate = try #require(keyboard.engine.layout.key(.dictate), "Dictate key missing for \(entry.posture)")
            #expect(dictate.row < 0)
            #expect(dictate.frame.width > 0 && dictate.frame.height > 0)
            #expect(keyboard.engine.layout.isSplit == entry.expectsSplit)

            // Trigger recording WITHOUT an extra layoutSubviews pass on FullKeyboardView:
            // panel must already have the posture's metrics and split column on frame 1.
            keyboard.setRecording(true)
            let panel = try #require(keyboard.recordingPanel, "recordingPanel missing for \(entry.posture)")
            #expect(!panel.isHidden)
            #expect(panel.metrics == keyboard.engine.layout.metrics)
            #expect(panel.column == (entry.expectsSplit ? keyboard.engine.layout.liveColumn : nil))
            #expect(panel.wellFrame.width > 100 && panel.wellFrame.height >= 24)
            #expect(panel.wellFrame.minY >= 0 && panel.wellFrame.maxY <= panel.bounds.height + 0.5)
            if entry.expectsSplit {
                let col = keyboard.engine.layout.liveColumn
                #expect(panel.wellFrame.minX >= col.lowerBound - 0.5)
                #expect(panel.wellFrame.maxX <= col.upperBound + 0.5)
            }
        }
    }
}

/// Test double whose Objective-C `-[UITextDocumentProxy documentIdentifier]` getter returns `nil`
/// when `rawDocumentIdentifier` is `nil`, reproducing iOS 27.3's pre-attachment proxy behavior.
@MainActor
private final class NilReturningDocumentProxy: NSObject, UITextDocumentProxy {
    private static let installedObjCGetter: Void = {
        let block: @convention(block) (AnyObject) -> NSUUID? = { obj in
            (obj as? NilReturningDocumentProxy)?.rawDocumentIdentifier
        }
        let imp = imp_implementationWithBlock(block)
        class_replaceMethod(
            NilReturningDocumentProxy.self,
            #selector(getter: UITextDocumentProxy.documentIdentifier),
            imp,
            "@@:"
        )
    }()

    nonisolated(unsafe) var rawDocumentIdentifier: NSUUID?

    override init() {
        _ = Self.installedObjCGetter
        super.init()
    }

    var documentContextBeforeInput: String? { nil }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier: UUID { UUID() }
    var hasText: Bool { false }

    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) {}
    func deleteBackward() {}
}
