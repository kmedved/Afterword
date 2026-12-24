import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Two keyboard fixes from the 2026-12-09 review: the typing model waits while the space bar's
/// trackpad moves the cursor, and the Passwords chip shows in email fields (from Jex,
/// github.com/joelhooks/jex, MIT).
@MainActor
final class TrackpadAndPasswordsTests: XCTestCase {
    /// A thumb resting mid-drag (longer than `syncTypingLM`'s 40 ms debounce) runs no typing-model
    /// inference for a boundary the cursor is about to leave. The lift asks once, where the cursor
    /// stopped.
    func testTypingModelWaitsWhileTheTrackpadMovesTheCursor() throws {
        let (keys, model) = try keysWithModel()
        let (engine, field) = (keys.engine, keys.field)
        settle()
        XCTAssertGreaterThan(model.prefetches.count, 0, "the fake model is wired in")

        var point = try keys.centre(of: .space)
        engine.touchBegan(id: 1, at: point)
        keys.time += FullKeyboardEngine.trackpadHoldDelay
        engine.holdSpace(forTouch: 1)
        XCTAssertTrue(engine.isTrackpadActive)

        let beforeDrag = model.prefetches.count
        let start = field.cursor
        for _ in 0..<5 {
            point.x -= 24
            keys.time += 0.02
            engine.touchMoved(id: 1, to: point, time: keys.time)
            // The thumb rests past the debounce.
            keys.time += 0.1
            settle()
        }
        XCTAssertLessThan(field.cursor, start, "the drag moved the host's cursor")
        XCTAssertEqual(model.prefetches.count, beforeDrag, "no typing-model work mid-drag")
        XCTAssertTrue(engine.neuralTyping.heldForTrackpad)

        engine.touchEnded(id: 1, at: point)
        settle()
        XCTAssertFalse(engine.isTrackpadActive)
        XCTAssertFalse(engine.neuralTyping.heldForTrackpad)
        XCTAssertGreaterThan(model.prefetches.count, beforeDrag, "the lift reads where the cursor stopped")
        let expected = try XCTUnwrap(engine.typingLMLeftContext(before: String(field.text.prefix(field.cursor))))
        XCTAssertEqual(model.prefetches.last, expected)
    }

    /// Without the trackpad, the same cursor moves still reach the model: the guard holds only
    /// while the space bar has the cursor.
    func testTypingModelStillFollowsOrdinaryCursorMoves() throws {
        let (keys, model) = try keysWithModel()
        let (engine, field) = (keys.engine, keys.field)
        settle()
        let before = model.prefetches.count
        field.cursor -= 8
        engine.textDidChange()
        settle()
        XCTAssertGreaterThan(model.prefetches.count, before)
        XCTAssertFalse(engine.neuralTyping.heldForTrackpad)
    }

    /// Email fields (by content type or Safari's `type="email"` keyboard) offer Passwords, as
    /// Apple's keyboard offers AutoFill there, and the chip stays once an address is typed. It
    /// only offers: nothing switches keyboards by itself.
    func testPasswordsChipShowsInEmailAndLoginFields() throws {
        let defaults = try temporaryDefaults()
        let tracker = KeyboardClipboardTracker(defaults: defaults)
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        func offer(
            _ contentType: UITextContentType?,
            _ keyboardType: UIKeyboardType = .default,
            empty: Bool = true,
            route: KeyboardInputModes.Route? = .next
        ) -> KeyboardClipboardOffer? {
            tracker.offer(
                textContentType: contentType, keyboardType: keyboardType, autocorrectionType: .default,
                fieldIsEmpty: empty, hasFullAccess: false, appleKeyboardRoute: { _ in route }, pasteboard: pasteboard
            )
        }
        let passwords = KeyboardClipboardOffer.passwords(canPaste: false)
        XCTAssertEqual(offer(.emailAddress), passwords)
        XCTAssertEqual(offer(nil, .emailAddress), passwords, "Safari's type=\"email\"")
        XCTAssertEqual(offer(.emailAddress, .emailAddress, empty: false), passwords, "still there with an address typed")
        XCTAssertEqual(offer(.username, empty: false), passwords, "or a remembered username")
        XCTAssertEqual(offer(.username), passwords)
        XCTAssertEqual(offer(.emailAddress, route: .list), .passwords(canPaste: false, opensList: true))
        XCTAssertNil(offer(.emailAddress, route: nil), "no Apple keyboard to go to")
        XCTAssertNil(offer(nil))
        XCTAssertNil(offer(nil, .URL))
        XCTAssertNil(offer(.URL, .emailAddress))
        XCTAssertNil(offer(.name, .emailAddress))
    }

    /// The keys in a field with text, its cursor at the end, and a typing model that only counts.
    private func keysWithModel() throws -> (TestEngine, CountingTypingLM) {
        let model = CountingTypingLM()
        let corrector = AutocorrectEngine()
        corrector.typingLM = model
        return (try TestEngine(TestField("see you at the park tomorrow morning "), corrector: corrector), model)
    }

    /// Runs the main queue past `NeuralRepairPolicy.debounce`.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// Counts the boundaries the keys hand the typing model, in order.
    private final class CountingTypingLM: TypingLMScoring, @unchecked Sendable {
        private(set) var prefetches: [String] = []
        func prefetchBoundary(leftContext: String) { prefetches.append(leftContext) }
        func snapshot(leftContext: String) -> TypingLMSnapshot? { nil }
        func scoreClause(
            left: String, candidates: [String], right: String,
            completion: @escaping @MainActor @Sendable ([String: Double]?) -> Void
        ) {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(nil) } }
        }
        func clearPrefetch() {}
    }
}
