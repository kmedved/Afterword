import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// CBT-36 (DEC-21 Options 2 and 3), through the real keyboard: a space the thumb landed on the
/// bottom row's letter with a slip beside it, a space tapped inside a word, and the leftover
/// letters after a word the keyboard couldn't read.
@MainActor
final class AutocorrectSplitSlipTests: XCTestCase {
    private var keyboard: TypingMissBenchTests.Keyboard!
    private var touch = 0

    override func setUp() async throws {
        keyboard = TypingMissBenchTests.Keyboard()
    }

    override func tearDown() async throws {
        keyboard.window.isHidden = true
        keyboard = nil
    }

    /// Types `text` at key centres; `low` letters (by index) land low on their key, toward the
    /// space bar, as a thumb heading for the bar does.
    private func type(_ text: String, low: Set<Int> = [], spacesAtTopEdge: Bool = false) throws -> String {
        keyboard.reset()
        let layout = keyboard.host.keyboard.engine.layout
        for (i, character) in text.enumerated() {
            let kind: KeyKind = character == " " ? .space : .character(String(character))
            let frame = try XCTUnwrap(layout.key(kind)?.frame, "missing key \(character)")
            var point = CGPoint(x: frame.midX, y: frame.midY)
            if low.contains(i) { point.y = frame.midY + frame.height * 0.3 }
            if character == " ", spacesAtTopEdge { point.y = frame.minY + 2 }
            touch += 1
            keyboard.host.keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: Double(touch) * 0.2))
            keyboard.host.keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: point, timestamp: Double(touch) * 0.2 + 0.05))
            if character == " " { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        return keyboard.buffer.text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Option 2: a missed space on the bottom row, with a slip

    func testBottomRowSpaceWithADroppedOrSwappedLetterSplits() throws {
        // "the" + n (for the space) + "keyboard" with a letter dropped, or two swapped.
        XCTAssertEqual(try type("i think thenkeybord is fine ", low: [11]), "i think the keyboard is fine")
        XCTAssertEqual(try type("i think thenkeybaord is fine ", low: [11]), "i think the keyboard is fine")
        XCTAssertEqual(try type("see thenautocorect now ", low: [7]), "see the autocorrect now")
        // A low tap is evidence, not a requirement: at the key's centre too.
        XCTAssertEqual(try type("i think thenkeybord is fine "), "i think the keyboard is fine")
    }

    func testBottomRowSpaceWithBothWordsSpelledRightSplitsWhenTheTapWasLow() throws {
        // A rare second word: the flat unknown-word cap used to keep it as typed.
        XCTAssertEqual(try type("on the woodenctrivet now ", low: [13]), "on the wooden trivet now")
    }

    func testTwoWordsSpelledExactlyStillBeatASlipAroundTheirLetter() throws {
        // The "n" of "notes" is a letter, not the space ("meeting toes").
        XCTAssertEqual(try type("send the meetingnotes today "), "send the meeting notes today")
    }

    // MARK: Option 3: stray spaces and leftovers

    func testAStraySpaceInsideAWordRejoins() throws {
        XCTAssertEqual(try type("it was beauti ful today "), "it was beautiful today")
        XCTAssertEqual(try type("congratul ations on shipping "), "congratulations on shipping")
        XCTAssertEqual(try type("deterministic fa ilures here "), "deterministic failures here")
    }

    func testAFragmentAutocorrectChangedStillRejoins() throws {
        // "wor" is first corrected to "work"; "ker" after it joins them back.
        XCTAssertEqual(try type("each wor ker pins its memory "), "each worker pins its memory")
    }

    func testTwoRealWordsAreNeverJoined() throws {
        XCTAssertEqual(try type("take a screen shot now "), "take a screen shot now")
        XCTAssertEqual(try type("we sat on the wood en bench "), "we sat on the wood en bench")
        // Even with each space tapped at the bar's top edge, where it can read as a letter.
        XCTAssertEqual(try type("tell some one now ", spacesAtTopEdge: true), "tell some one now")
        XCTAssertEqual(try type("take a screen shot now ", spacesAtTopEdge: true), "take a screen shot now")
    }

    func testAFirstWordAutocorrectMadeAWordNeverJoinsTheNext() throws {
        // "im" becomes "I'm"; "proving" after it is a word: never "Improving" (Neon review).
        // (Auto-capitals are off here, and smart punctuation curls the apostrophe.)
        XCTAssertEqual(try type("im proving it "), "i\u{2019}m proving it")
        XCTAssertEqual(try type("im possible to reach "), "i\u{2019}m possible to reach")
    }

    func testFixesThatKeepTheLettersStillGoInAfterAnUnreadWord() throws {
        // An unknown brand or name before them doesn't stop a plain typo fix (Neon review).
        XCTAssertEqual(try type("use cloudkit teh best "), "use cloudkit the best")
        XCTAssertEqual(try type("kmedved im here "), "kmedved i\u{2019}m here")
    }

    func testARejoinThatMissesItsMarginDoesNotHideALetterMerge() throws {
        // "ba bing" with the space at the bar's top edge under "c": the space is a letter
        // ("batching"), though reading it away ("babing") alone is no word to take.
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let layout = KeyboardLayout(width: 402)
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: layout))
        let bar = try XCTUnwrap(layout.key(.space)?.frame)
        let c = try XCTUnwrap(layout.key(.character("c"))?.frame)
        let space = CGPoint(x: c.midX, y: bar.minY + 1)
        let decoder = TypingDecoder(model: model)
        let merged = decoder.merge(
            first: "ba", firstTaps: "ba".compactMap { keys.centres[$0] }, space: space,
            second: "bing", secondTaps: "bing".compactMap { keys.centres[$0] }, previous: nil,
            firstIsValid: false, secondIsValid: false, keys: keys
        )
        XCTAssertEqual(merged, "batching")
    }

    func testAShortLeftoverAfterAnUnreadWordIsNotCompleted() throws {
        // The owner's real slip: "thenautocror" then "ct". "ct" used to become "act".
        let got = try type("it seems thenautocror ct is subpar ", low: [12])
        XCTAssertFalse(got.split(separator: " ").contains("act"), got)
        XCTAssertTrue(got.hasSuffix("ct is subpar"), got)
    }
}
