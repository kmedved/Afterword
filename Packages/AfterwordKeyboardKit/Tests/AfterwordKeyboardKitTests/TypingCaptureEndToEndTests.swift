import AfterwordCore
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Owner-build Training Capture of typing (DEC-22), through the real keyboard: taps on the key
/// plane go in, and what comes out is every touch in a stretch of keystrokes with the field's
/// text, each word's decision, and the corrections with what became of them.
@MainActor
final class TypingCaptureEndToEndTests: XCTestCase {
    private var typing: [TrainingTypingRecord] = []
    private var keystrokes: [TrainingKeystrokeRecord] = []
    private var host: AfterwordKeyboardHost!
    private var buffer: KeyboardTextBuffer!
    private var window: UIWindow!
    private var touchID = 0
    private var clock: TimeInterval = 0

    override func setUp() async throws {
        typing = []
        keystrokes = []
        KeyboardTrainingHooks.isTypingCaptureOn = { true }
        KeyboardTrainingHooks.keepTyping = { [weak self] in self?.typing.append($0) }
        KeyboardTrainingHooks.keepKeystrokes = { [weak self] in self?.keystrokes.append($0) }
        buffer = KeyboardTextBuffer()
        let dictation = KeyboardDictationModel()
        dictation.hasFullAccess = true
        host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
        host.prepareForField()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: max(host.preferredHeight, 260)))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        window.makeKeyAndVisible()
        host.keyboardDidAppear()
        host.view.layoutIfNeeded()
        host.keyboard.engine.autocorrect.typingLM = nil
        host.keyboard.engine.autoCapitalizes = false
    }

    override func tearDown() async throws {
        KeyboardTrainingHooks.keyboardWillHide()
        TypingLogger.shared.keystrokes?.uptime = { ProcessInfo.processInfo.systemUptime }
        KeyboardTrainingHooks.isTypingCaptureOn = { false }
        KeyboardTrainingHooks.keepTyping = nil
        KeyboardTrainingHooks.keepKeystrokes = nil
        _ = TypingLogger.shared.configured(forAllowedField: false)
        window.isHidden = true
        host = nil
    }

    private func tap(_ kind: KeyKind) throws {
        let engine = host.keyboard.engine
        let frame = try XCTUnwrap(engine.layout.key(kind)?.frame, "missing key \(kind)")
        let point = CGPoint(x: frame.midX, y: frame.midY)
        touchID += 1
        clock += 0.15
        host.keyboard.plane.began(id: touchID, sample: KeyTouchSample(point: point, timestamp: clock))
        host.keyboard.plane.ended(id: touchID, sample: KeyTouchSample(point: point, timestamp: clock + 0.06))
        if kind == .space { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func type(_ text: String) throws {
        for character in text {
            try tap(character == " " ? .space : .character(String(character)))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testEveryTapAndTheFieldTextAreKeptAndAutocorrectionsAreConfirmedKept() throws {
        try type("i said teh ")
        XCTAssertEqual(buffer.text, "i said the ")
        KeyboardTrainingHooks.keyboardWillHide()

        let stretch = try XCTUnwrap(keystrokes.last)
        XCTAssertEqual(stretch.endedBy, "hide")
        let began = stretch.events.filter { $0["kind"]?.string == "touch" && $0["phase"]?.string == "began" }
        XCTAssertEqual(began.count, "i said teh ".count, "every tap, the space bar's too")
        XCTAssertEqual(began.first?["key"]?.string, "i")
        XCTAssertNotNil(began.first?["x"]?.number)
        XCTAssertEqual(stretch.end?.before, "i said the ")
        XCTAssertTrue(stretch.events.contains { $0["kind"]?.string == "layout" }, "the key map, for replay")
        let decisions = stretch.events.filter { $0["kind"]?.string == "word_decision" }
        XCTAssertEqual(decisions.compactMap { $0["typed"]?.string }, ["i", "said", "teh"])
        XCTAssertEqual(decisions.last?["ctx"]?.string, "i said teh")

        let words = typing.filter { $0.kind == "decision" }
        XCTAssertEqual(words.compactMap(\.typed), ["i", "said", "teh"], "every word, not a sample")
        XCTAssertEqual(words.last?.previous, "said")
        XCTAssertEqual(words.last?.context, "i said teh")
        XCTAssertEqual(words.last?.segment, stretch.id)
        let corrections = typing.filter { $0.kind == "correction" }
        XCTAssertEqual(corrections.map { "\($0.op ?? "") \($0.from ?? "")>\($0.to ?? "")" },
                       ["autocorrect teh>the", "autocorrect_kept teh>the"])
    }

    func testReturnEndsTheStretchWithTheTextAsSentAndConfirmsItsAutocorrection() throws {
        try type("hi teh")
        try tap(.returnKey)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(buffer.text, "hi the\n")
        let stretch = try XCTUnwrap(keystrokes.last)
        XCTAssertEqual(stretch.endedBy, "return")
        XCTAssertEqual(stretch.end?.before, "hi the")
        XCTAssertTrue(corrections.contains("autocorrect_kept teh>the"), "\(corrections)")
    }

    func testAContractionKeptWithItsCurlyApostropheIsConfirmedKept() throws {
        try type("i dont ")
        XCTAssertEqual(buffer.text, "i don\u{2019}t ")
        KeyboardTrainingHooks.keyboardWillHide()
        XCTAssertTrue(corrections.contains("autocorrect_kept dont>don't"), "\(corrections)")
    }

    func testAFieldLeftRightAfterABackspaceEndsWithTheTextAsLeft() throws {
        try type("cat")
        try tap(.delete)
        host.keyboard.engine.typingLog = nil
        host.prepareForField()
        XCTAssertEqual(keystrokes.last?.endedBy, "field")
        XCTAssertEqual(keystrokes.last?.end?.before, "ca")
    }

    func testAWordAfterALongPauseNamesTheNewStretch() throws {
        try type("hello ")
        TypingLogger.shared.keystrokes?.uptime = { ProcessInfo.processInfo.systemUptime + 100 }
        try type("there ")
        KeyboardTrainingHooks.keyboardWillHide()
        XCTAssertEqual(keystrokes.map(\.endedBy), ["idle", "hide"])
        let there = try XCTUnwrap(typing.first { $0.typed == "there" })
        XCTAssertEqual(there.segment, keystrokes.last?.id)
        XCTAssertTrue(keystrokes.last?.events.contains { $0["typed"]?.string == "there" } == true)
    }

    private func eraseLastWordAndSpace() throws {
        for _ in 0..<4 { try tap(.delete) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private var corrections: [String] {
        typing.filter { $0.kind == "correction" }.map { "\($0.op ?? "") \($0.from ?? "")>\($0.to ?? "")" }
    }

    func testAnAutocorrectionErasedAndRetypedIsAnUndoWithItsWordsAndNotKept() throws {
        try type("i said teh ")
        XCTAssertEqual(buffer.text, "i said the ")
        try eraseLastWordAndSpace()
        XCTAssertEqual(buffer.text, "i said ")
        try type("teh ")
        XCTAssertEqual(buffer.text, "i said teh ")
        KeyboardTrainingHooks.keyboardWillHide()

        XCTAssertTrue(corrections.contains("autocorrect_undo the>teh"), "\(corrections)")
        XCTAssertEqual(typing.first { $0.op == "autocorrect_undo" }?.source, "retype")
        XCTAssertTrue(corrections.contains("retyped the>teh"), "\(corrections)")
        XCTAssertFalse(corrections.contains { $0.hasPrefix("autocorrect_kept") }, "\(corrections)")
        XCTAssertTrue(keystrokes.contains { $0.events.contains { $0["kind"]?.string == "touch" && $0["key"]?.string == "delete" } })
    }

    func testAnAutocorrectionErasedForAThirdWordIsAHandFix() throws {
        try type("i said teh ")
        XCTAssertEqual(buffer.text, "i said the ")
        try eraseLastWordAndSpace()
        try type("tea ")
        XCTAssertEqual(buffer.text, "i said tea ")
        KeyboardTrainingHooks.keyboardWillHide()

        let fix = try XCTUnwrap(typing.first { $0.op == "autocorrect_handfix" }, "\(corrections)")
        XCTAssertEqual([fix.from, fix.to, fix.original], ["the", "tea", "teh"])
        XCTAssertFalse(corrections.contains { $0.hasPrefix("autocorrect_kept teh") }, "\(corrections)")
    }

    func testCaptureCoversFieldsTheDiagnosticsSkip() throws {
        final class EmailField: KeyboardTextTarget {
            var documentContextBeforeInput: String? { "me@example" }
            var documentContextAfterInput: String? { "" }
            var hasText: Bool { true }
            var autocapitalizationType: UITextAutocapitalizationType? { UITextAutocapitalizationType.none }
            var autocorrectionType: UITextAutocorrectionType? { .no }
            var keyboardType: UIKeyboardType? { .emailAddress }
            var returnKeyType: UIReturnKeyType? { .default }
            var keyboardAppearance: UIKeyboardAppearance? { .default }
            var smartQuotesType: UITextSmartQuotesType? { .no }
            var smartDashesType: UITextSmartDashesType? { .no }
            var textContentType: UITextContentType? { .emailAddress }
            func insertText(_ text: String) {}
            func deleteBackward() {}
        }
        let field = EmailField()
        XCTAssertFalse(KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(target: field)))
        let logger = try XCTUnwrap(TypingLogger.shared.configured(forAllowedField: false, target: field, field: .text, newField: true))
        XCTAssertFalse(logger.writesDiagnostics)
        logger.edit("insert", [TypingLogField("inserted", .string("m")), TypingLogField("src", .string("key"))])
        KeyboardTrainingHooks.keyboardWillHide()
        let stretch = try XCTUnwrap(keystrokes.last)
        XCTAssertEqual(stretch.field?["keyboardType"], .number(Double(UIKeyboardType.emailAddress.rawValue)))
        XCTAssertEqual(stretch.field?["contentType"]?.string, UITextContentType.emailAddress.rawValue)
        XCTAssertEqual(stretch.end?.before, "me@example")
    }
}
