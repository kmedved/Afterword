import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// A new empty folder, deleted with this object. A Swift Testing suite keeps it in a property: each test gets a suite of its own.
final class TemporaryFolder: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("KeyboardKitTests-\(UUID().uuidString)", isDirectory: true)

    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

extension XCTestCase {
    /// A new empty folder, deleted when the test ends.
    func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("KeyboardKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Preferences of the test's own, removed when it ends.
    func temporaryDefaults() throws -> UserDefaults {
        let suite = "KeyboardKitTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }
}

/// A text field for the keys to type into: a cursor, a selection, and whatever traits a test gives it.
@MainActor
class TestField: KeyboardTextTarget {
    var text: String
    var cursor: Int
    var selection: Range<Int>?
    var textContentType: UITextContentType?
    var isSecureTextEntry: Bool? = false
    var keyboardType: UIKeyboardType? = .default
    var returnKeyType: UIReturnKeyType? = .default
    var autocapitalizationType: UITextAutocapitalizationType? = .sentences
    var autocorrectionType: UITextAutocorrectionType? = .default
    var smartQuotesType: UITextSmartQuotesType? = .default
    var smartDashesType: UITextSmartDashesType? = .default
    var documentIdentifier: UUID?

    init(_ text: String = "", cursor: Int? = nil, selection: Range<Int>? = nil,
         contentType: UITextContentType? = nil, secure: Bool = false, keyboardType: UIKeyboardType = .default) {
        self.text = text
        self.cursor = cursor ?? text.count
        self.selection = selection
        textContentType = contentType
        isSecureTextEntry = secure
        self.keyboardType = keyboardType
    }

    /// What a keystroke replaces: the selection, or nothing at the cursor.
    private var target: Range<Int> { selection ?? cursor..<cursor }

    private func index(_ offset: Int) -> String.Index { text.index(text.startIndex, offsetBy: offset) }

    private func replace(_ range: Range<Int>, with inserted: String) {
        text.replaceSubrange(index(range.lowerBound)..<index(range.upperBound), with: inserted)
        cursor = range.lowerBound + inserted.count
        selection = nil
    }

    var documentContextBeforeInput: String? { String(text[..<index(target.lowerBound)]) }
    var documentContextAfterInput: String? { String(text[index(target.upperBound)...]) }
    var hasText: Bool { !text.isEmpty }
    var selectedText: String? { selection.map { String(text[index($0.lowerBound)..<index($0.upperBound)]) } }

    func insertText(_ inserted: String) { replace(target, with: inserted) }

    func deleteBackward() {
        guard selection != nil || cursor > 0 else { return }
        replace(selection ?? (cursor - 1)..<cursor, with: "")
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        selection = nil
        cursor = min(max(0, cursor + offset), text.count)
    }
}

/// The typing engine without its views, typing into `field` on a clock of its own. The strip's words are searched for as
/// each key goes in, so nothing is waited for.
@MainActor
final class TestEngine {
    let field: TestField
    let engine: FullKeyboardEngine
    var time = 100.0
    private var touch = 0

    init(_ field: TestField = TestField(), corrector: AutocorrectEngine? = nil) throws {
        self.field = field
        let corrector = corrector ?? AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled))
        engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        engine.clock = { [unowned self] in time }
        engine.configureForField()
    }

    func centre(of kind: KeyKind) throws -> CGPoint {
        let frame = try XCTUnwrap(engine.layout.key(kind)?.frame, "missing key \(kind)")
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    func tap(_ kind: KeyKind) throws {
        tap(at: try centre(of: kind))
    }

    func tap(at point: CGPoint) {
        touch += 1
        engine.touchBegan(id: touch, at: point)
        engine.touchEnded(id: touch, at: point)
        time += 0.12
    }

    func type(_ text: String) throws {
        for character in text { try tap(KeyKind(typing: character)) }
    }
}

/// The whole keyboard in a window with Full Access, tapped through its key plane as fingers do. The typing model and
/// auto-capitals are off unless a test turns them on.
///
/// Taps need no waiting between them: what goes in, and what the space bar corrects, is decided on the main thread with each
/// key. Only the strip's words are searched for in the background, and they show once the test lets the run loop turn.
@MainActor
final class MountedKeyboard {
    let buffer = KeyboardTextBuffer()
    let model = KeyboardDictationModel()
    let host: AfterwordKeyboardHost
    let window: UIWindow
    private var touch = 0
    private var clock = 0.0

    /// `beforeShowing` sets up the keyboard before it reads its field.
    init(width: CGFloat = 402, height: CGFloat? = nil, beforeShowing: (AfterwordKeyboardHost) -> Void = { _ in }) {
        model.hasFullAccess = true
        host = AfterwordKeyboardHost(buffer: buffer, model: model)
        beforeShowing(host)
        host.prepareForField()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height ?? max(host.preferredHeight, 260)))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        window.makeKeyAndVisible()
        host.keyboardDidAppear()
        host.view.layoutIfNeeded()
        typePlainly()
    }

    var engine: FullKeyboardEngine { host.keyboard.engine }
    var text: String { buffer.text }

    /// An empty field, as if just focused.
    func reset() {
        buffer.replace(with: "")
        host.prepareForField()
        typePlainly()
    }

    private func typePlainly() {
        engine.autocorrect.typingLM = nil
        engine.autoCapitalizes = false
    }

    func close() { window.isHidden = true }

    func frame(of kind: KeyKind) throws -> CGRect {
        try XCTUnwrap(engine.layout.key(kind)?.frame, "missing key \(kind)")
    }

    func tap(_ kind: KeyKind) throws {
        let frame = try frame(of: kind)
        tap(at: CGPoint(x: frame.midX, y: frame.midY))
    }

    /// One tap, lifted at `lift` (where it came down unless said otherwise), 0.16 s after the last.
    func tap(at point: CGPoint, lift: CGPoint? = nil) {
        touch += 1
        clock += 0.16
        host.keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: clock))
        host.keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: lift ?? point, timestamp: clock + 0.05))
    }

    func type(_ text: String) throws {
        for character in text { try tap(KeyKind(typing: character)) }
    }
}

extension KeyKind {
    /// The key that types `character`.
    init(typing character: Character) {
        self = character == " " ? .space : .character(String(character))
    }
}

/// One line of Hex's independently authored typing-policy suites (CC0-1.0, `tools/typing-lm/eval-suites`), in
/// `TypingPolicySuites`: a sentence as meant and as typed, and the word a slip or a trap is in.
struct TypingPolicyItem: Decodable {
    let id: String
    let category: String
    let expected: String
    let typed: String
    let focus_index: Int
    let focus_typed: String
    let focus_expected: String

    static func suite(_ name: String) throws -> [TypingPolicyItem] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("TypingPolicySuites/\(name).jsonl")
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(TypingPolicyItem.self, from: Data($0.utf8))
        }
    }
}
