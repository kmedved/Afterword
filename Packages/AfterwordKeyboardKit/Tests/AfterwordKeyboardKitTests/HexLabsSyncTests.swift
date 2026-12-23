import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// The Hex Labs Afterword's Settings › Keyboard › Labs offers from the `88f6e3bb` sync, adapted
/// from Hex's own tests: Hold space to dictate (#3775) and Punctuation on the period key (#3805).
@MainActor
final class HexLabsSyncTests: XCTestCase {
    private var keys: TestEngine!
    private var engine: FullKeyboardEngine { keys.engine }
    private var field: TestField { keys.field }

    override func setUp() async throws {
        let field = TestField()
        field.autocapitalizationType = UITextAutocapitalizationType.none
        keys = try TestEngine(field)
        keys.engine.autocorrect.isEnabled = false
    }

    /// Off by default; on, a still hold on space dictates once instead of starting the trackpad
    /// and types no space; a tap still types one.
    func testHoldSpaceDictatesInsteadOfTheTrackpadWhenTheLabIsOn() throws {
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).holdSpaceDictates)
        var dictated = 0
        engine.onHoldSpaceDictate = { dictated += 1 }
        try keys.type("helo")
        let space = try keys.centre(of: .space)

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
        try keys.tap(.space)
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
        let period = try keys.centre(of: .character("."))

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
