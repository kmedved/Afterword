import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// The Hex Labs Afterword's Settings › Keyboard › Labs offers from the `88f6e3bb` sync, adapted
/// from Hex's own tests: Hold space to dictate (#3775) and Punctuation on the period key (#3805).
@MainActor
final class HexLabsSyncTests: XCTestCase {
    private final class Field: KeyboardTextTarget {
        var text = ""
        var documentContextBeforeInput: String? { text }
        var documentContextAfterInput: String? { "" }
        var hasText: Bool { !text.isEmpty }
        var autocapitalizationType: UITextAutocapitalizationType? { UITextAutocapitalizationType.none }
        var autocorrectionType: UITextAutocorrectionType? { .default }
        var keyboardType: UIKeyboardType? { .default }
        var returnKeyType: UIReturnKeyType? { .default }
        var enablesReturnKeyAutomatically: Bool? { false }
        var keyboardAppearance: UIKeyboardAppearance? { .default }
        var textContentType: UITextContentType? { nil }
        var isSecureTextEntry: Bool? { false }
        var smartQuotesType: UITextSmartQuotesType? { .default }
        var smartDashesType: UITextSmartDashesType? { .default }
        var selectedText: String? { nil }
        var documentIdentifier: UUID? { nil }
        func insertText(_ inserted: String) { text += inserted }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func adjustTextPosition(byCharacterOffset offset: Int) {}
    }

    private var field = Field()
    private var engine: FullKeyboardEngine!
    private var time = 100.0

    override func setUp() async throws {
        try await super.setUp()
        field = Field()
        engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: AutocorrectEngine())
        engine.clock = { [unowned self] in self.time }
        engine.autocorrect.isEnabled = false
        engine.configureForField()
    }

    private func point(_ kind: KeyKind) throws -> CGPoint {
        let frame = try XCTUnwrap(engine.layout.key(kind), "missing \(kind)").frame
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func tap(_ kind: KeyKind, id: Int) throws {
        let at = try point(kind)
        engine.touchBegan(id: id, at: at)
        engine.touchEnded(id: id, at: at)
        time += 0.12
    }

    /// Off by default; on, a still hold on space dictates once instead of starting the trackpad
    /// and types no space; a tap still types one.
    func testHoldSpaceDictatesInsteadOfTheTrackpadWhenTheLabIsOn() throws {
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).holdSpaceDictates)
        var dictated = 0
        engine.onHoldSpaceDictate = { dictated += 1 }
        for (id, letter) in "helo".enumerated() { try tap(.character(String(letter)), id: id + 10) }
        let space = try point(.space)

        engine.holdSpaceDictates = true
        engine.touchBegan(id: 1, at: space)
        engine.holdSpace(forTouch: 1)
        engine.holdSpace(forTouch: 1)
        XCTAssertEqual(dictated, 1, "the hold dictates, once")
        XCTAssertFalse(engine.isTrackpadActive)
        engine.touchEnded(id: 1, at: space)
        XCTAssertEqual(field.text, "helo", "the hold typed no space")

        engine.holdSpaceDictates = false
        engine.touchBegan(id: 2, at: space)
        engine.holdSpace(forTouch: 2)
        XCTAssertEqual(dictated, 1, "off: the trackpad takes the hold")
        XCTAssertTrue(engine.isTrackpadActive)
        engine.touchEnded(id: 2, at: space)

        engine.holdSpaceDictates = true
        try tap(.space, id: 3)
        XCTAssertEqual(field.text, "helo ", "a tap still types a space")

        // A dictation already under way: the hold is the trackpad, not a second dictation.
        engine.mayHoldSpaceDictate = { false }
        engine.touchBegan(id: 4, at: space)
        engine.holdSpace(forTouch: 4)
        XCTAssertEqual(dictated, 1, "no second dictation over the one under way")
        XCTAssertTrue(engine.isTrackpadActive)
        engine.touchEnded(id: 4, at: space)
    }

    /// With Comma and period keys on, the letters page's held period offers `?` and `!` only
    /// with the Lab on; the callout opens on the period itself.
    func testHeldPeriodOffersQuestionAndExclamationWithTheLab() throws {
        engine.commaPeriodKeys = true
        XCTAssertFalse(engine.periodPunctuation, "off by default")
        let period = try point(.character("."))

        engine.touchBegan(id: 1, at: period)
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1))
        XCTAssertEqual(Set(engine.activeAccentMenu?.options ?? []), [".", "…"])
        engine.touchEnded(id: 1, at: period)

        engine.periodPunctuation = true
        engine.touchBegan(id: 2, at: period)
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 2))
        let menu = try XCTUnwrap(engine.activeAccentMenu)
        XCTAssertEqual(Set(menu.options), [".", "…", "!", "?"])
        XCTAssertEqual(menu.selectedOption, ".", "the period stays under the finger")
        engine.touchEnded(id: 2, at: period)
        XCTAssertEqual(field.text, "..")
    }
}
