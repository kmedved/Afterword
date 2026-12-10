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
        let field = CursorField("see you at the park tomorrow morning ")
        let model = CountingTypingLM()
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
        corrector.typingLM = model
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        var time = 100.0
        engine.clock = { time }
        engine.configureForField()
        settle()
        XCTAssertGreaterThan(model.prefetches.count, 0, "the fake model is wired in")

        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        var point = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: point)
        time += FullKeyboardEngine.trackpadHoldDelay
        engine.holdSpace(forTouch: 1)
        XCTAssertTrue(engine.isTrackpadActive)

        let beforeDrag = model.prefetches.count
        let start = field.cursor
        for _ in 0..<5 {
            point.x -= 24
            time += 0.02
            engine.touchMoved(id: 1, to: point, time: time)
            // The thumb rests past the debounce.
            time += 0.1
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
        let expected = try XCTUnwrap(engine.typingLMLeftContext(before: field.before))
        XCTAssertEqual(model.prefetches.last, expected)
    }

    /// Without the trackpad, the same cursor moves still reach the model: the guard holds only
    /// while the space bar has the cursor.
    func testTypingModelStillFollowsOrdinaryCursorMoves() throws {
        let field = CursorField("see you at the park tomorrow morning ")
        let model = CountingTypingLM()
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
        corrector.typingLM = model
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        engine.configureForField()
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
    func testPasswordsChipShowsInEmailAndLoginFields() {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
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

    /// Runs the main queue past `NeuralRepairPolicy.debounce`.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// A field with a cursor the keys can move, as a host's.
    private final class CursorField: KeyboardTextTarget {
        var text: String
        var cursor: Int
        init(_ text: String) {
            self.text = text
            cursor = text.count
        }
        var before: String { String(text.prefix(cursor)) }
        var documentContextBeforeInput: String? { before }
        var documentContextAfterInput: String? { String(text.dropFirst(cursor)) }
        var hasText: Bool { !text.isEmpty }
        var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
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
        func insertText(_ inserted: String) {
            text.insert(contentsOf: inserted, at: text.index(text.startIndex, offsetBy: cursor))
            cursor += inserted.count
        }
        func deleteBackward() {
            guard cursor > 0 else { return }
            text.remove(at: text.index(text.startIndex, offsetBy: cursor - 1))
            cursor -= 1
        }
        func adjustTextPosition(byCharacterOffset offset: Int) {
            cursor = min(max(0, cursor + offset), text.count)
        }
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
