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
    private var keyboard: MountedKeyboard!

    override func setUp() async throws {
        typing = []
        keystrokes = []
        KeyboardTrainingHooks.isTypingCaptureOn = { true }
        KeyboardTrainingHooks.keepTyping = { [weak self] in self?.typing.append($0) }
        KeyboardTrainingHooks.keepKeystrokes = { [weak self] in self?.keystrokes.append($0) }
        keyboard = MountedKeyboard()
    }

    override func tearDown() async throws {
        KeyboardTrainingHooks.keyboardWillHide()
        TypingLogger.shared.keystrokes?.uptime = { ProcessInfo.processInfo.systemUptime }
        KeyboardTrainingHooks.isTypingCaptureOn = { false }
        KeyboardTrainingHooks.keepTyping = nil
        KeyboardTrainingHooks.keepKeystrokes = nil
        _ = TypingLogger.shared.configured(forAllowedField: false)
        keyboard.close()
        keyboard = nil
    }

    func testEveryTapAndTheFieldTextAreKeptAndAutocorrectionsAreConfirmedKept() throws {
        try keyboard.type("i said teh ")
        XCTAssertEqual(keyboard.text, "i said the ")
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
        guard case .array(let candidates)? = decisions.last?["candidates"] else { return XCTFail("no deeper candidates") }
        XCTAssertGreaterThan(candidates.count, 5, "past the three readings and two near misses")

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
        try keyboard.type("hi teh")
        try keyboard.tap(.returnKey)
        XCTAssertEqual(keyboard.text, "hi the\n")
        let stretch = try XCTUnwrap(keystrokes.last)
        XCTAssertEqual(stretch.endedBy, "return")
        XCTAssertEqual(stretch.end?.before, "hi the")
        XCTAssertTrue(corrections.contains("autocorrect_kept teh>the"), "\(corrections)")
    }

    func testAContractionKeptWithItsCurlyApostropheIsConfirmedKept() throws {
        try keyboard.type("i dont ")
        XCTAssertEqual(keyboard.text, "i don\u{2019}t ")
        KeyboardTrainingHooks.keyboardWillHide()
        XCTAssertTrue(corrections.contains("autocorrect_kept dont>don't"), "\(corrections)")
    }

    func testAFieldLeftRightAfterABackspaceEndsWithTheTextAsLeft() throws {
        try keyboard.type("cat")
        try keyboard.tap(.delete)
        keyboard.engine.typingLog = nil
        keyboard.host.prepareForField()
        XCTAssertEqual(keystrokes.last?.endedBy, "field")
        XCTAssertEqual(keystrokes.last?.end?.before, "ca")
    }

    func testAWordAfterALongPauseNamesTheNewStretch() throws {
        try keyboard.type("hello ")
        TypingLogger.shared.keystrokes?.uptime = { ProcessInfo.processInfo.systemUptime + 100 }
        try keyboard.type("there ")
        KeyboardTrainingHooks.keyboardWillHide()
        XCTAssertEqual(keystrokes.map(\.endedBy), ["idle", "hide"])
        let there = try XCTUnwrap(typing.first { $0.typed == "there" })
        XCTAssertEqual(there.segment, keystrokes.last?.id)
        XCTAssertTrue(keystrokes.last?.events.contains { $0["typed"]?.string == "there" } == true)
    }

    private func eraseLastWordAndSpace() throws {
        for _ in 0..<4 { try keyboard.tap(.delete) }
    }

    private var corrections: [String] {
        typing.filter { $0.kind == "correction" }.map { "\($0.op ?? "") \($0.from ?? "")>\($0.to ?? "")" }
    }

    func testAnAutocorrectionErasedAndRetypedIsAnUndoWithItsWordsAndNotKept() throws {
        try keyboard.type("i said teh ")
        XCTAssertEqual(keyboard.text, "i said the ")
        try eraseLastWordAndSpace()
        XCTAssertEqual(keyboard.text, "i said ")
        try keyboard.type("teh ")
        XCTAssertEqual(keyboard.text, "i said teh ")
        KeyboardTrainingHooks.keyboardWillHide()

        XCTAssertTrue(corrections.contains("autocorrect_undo the>teh"), "\(corrections)")
        XCTAssertEqual(typing.first { $0.op == "autocorrect_undo" }?.source, "retype")
        XCTAssertTrue(corrections.contains("retyped the>teh"), "\(corrections)")
        XCTAssertFalse(corrections.contains { $0.hasPrefix("autocorrect_kept") }, "\(corrections)")
        XCTAssertTrue(keystrokes.contains { $0.events.contains { $0["kind"]?.string == "touch" && $0["key"]?.string == "delete" } })
    }

    func testAnAutocorrectionErasedForAThirdWordIsAHandFix() throws {
        try keyboard.type("i said teh ")
        XCTAssertEqual(keyboard.text, "i said the ")
        try eraseLastWordAndSpace()
        try keyboard.type("tea ")
        XCTAssertEqual(keyboard.text, "i said tea ")
        KeyboardTrainingHooks.keyboardWillHide()

        let fix = try XCTUnwrap(typing.first { $0.op == "autocorrect_handfix" }, "\(corrections)")
        XCTAssertEqual([fix.from, fix.to, fix.original], ["the", "tea", "teh"])
        XCTAssertFalse(corrections.contains { $0.hasPrefix("autocorrect_kept teh") }, "\(corrections)")
    }

    func testNothingTypedInThePrivateSectionIsCaptured() throws {
        let field = TestField("Private words")
        XCTAssertNotNil(TypingLogger.shared.configured(forAllowedField: false, target: field, field: .text))
        KeyboardPrivateField.override = true
        defer { KeyboardPrivateField.override = nil }
        XCTAssertNil(TypingLogger.shared.configured(forAllowedField: false, target: field, field: .text, newField: false))
        XCTAssertFalse(keystrokes.contains { $0.end?.before == "Private words" })
    }

    func testCaptureCoversFieldsTheDiagnosticsSkip() throws {
        let field = TestField("me@example", contentType: .emailAddress, keyboardType: .emailAddress)
        field.autocapitalizationType = UITextAutocapitalizationType.none
        field.autocorrectionType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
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
