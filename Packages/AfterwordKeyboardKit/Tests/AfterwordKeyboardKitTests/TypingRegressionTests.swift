import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Regressions found reviewing Jex (github.com/joelhooks/jex, an MIT fork of anomalyco/hex),
/// 2026-12-09: dead-centre cross-row slips that Hex's swipe-fitted tap Gaussians left
/// uncorrected (fixed upstream in anomalyco/hex #3664), and login fields that the keys
/// auto-capitalized and autocorrected.
@MainActor
final class TypingRegressionTests: XCTestCase {
    /// A wrong key's exact centre one row off (`i`/`o` landing low on `j`/`k`) still corrects.
    /// Before #3664 six of these came out as typed ("thjs", "thjnk", "everythjnf", ...).
    func testCrossRowSlipsAtKeyCentresCorrect() throws {
        let cases: [(typed: String, want: String)] = [
            ("everythjnf", "everything"), ("versikn", "version"), ("thjnk", "think"),
            ("workjng", "working"), ("mornjng", "morning"), ("questjon", "question"),
            ("defjnitely", "definitely"), ("tomkrrow", "tomorrow"), ("yesterdsy", "yesterday"),
            ("thjs", "this"), ("goung", "going"), ("hokd", "hold"), ("plwase", "please"),
            ("whst", "what"), ("probkem", "problem"), ("somethjng", "something"),
            ("kmow", "know"), ("becausr", "because"), ("peopke", "people"),
            // Words already right stay as typed.
            ("hello", "hello"), ("version", "version"), ("thinking", "thinking"), ("js", "js"),
        ]
        var wrong: [String] = []
        for item in cases {
            let buffer = KeyboardTextBuffer()
            let dictation = KeyboardDictationModel()
            dictation.hasFullAccess = true
            let host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
            host.prepareForField()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: max(host.preferredHeight, 260)))
            host.view.frame = window.bounds
            window.addSubview(host.view)
            window.makeKeyAndVisible()
            host.keyboardDidAppear()
            host.view.layoutIfNeeded()
            let engine = host.keyboard.engine
            engine.autocorrect.typingLM = nil
            engine.autoCapitalizes = false
            var touch = 0
            func tap(_ character: Character) throws {
                let key: KeyKind = character == " " ? .space : .character(String(character))
                let frame = try XCTUnwrap(engine.layout.key(key)?.frame, "missing key \(character)")
                let point = CGPoint(x: frame.midX, y: frame.midY)
                touch += 1
                engine.touchBegan(id: touch, at: point)
                engine.touchEnded(id: touch, at: point)
            }
            for character in "i said " + item.typed + " " { try tap(character) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.isHidden = true
            let got = buffer.text.trimmingCharacters(in: .whitespaces).split(separator: " ").last.map(String.init) ?? ""
            if got != item.want { wrong.append("\(item.typed) → \(got) (want \(item.want))") }
        }
        XCTAssertEqual(wrong, [])
    }

    private final class Field: KeyboardTextTarget {
        var text = ""
        let contentType: UITextContentType?
        let secure: Bool
        let kind: UIKeyboardType
        init(contentType: UITextContentType?, secure: Bool = false, keyboardType: UIKeyboardType = .default) {
            self.contentType = contentType
            self.secure = secure
            kind = keyboardType
        }
        var documentContextBeforeInput: String? { text }
        var documentContextAfterInput: String? { "" }
        var hasText: Bool { !text.isEmpty }
        // A web login form without autocorrect="off" or autocapitalize="none".
        var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
        var autocorrectionType: UITextAutocorrectionType? { .default }
        var keyboardType: UIKeyboardType? { kind }
        var returnKeyType: UIReturnKeyType? { .default }
        var enablesReturnKeyAutomatically: Bool? { false }
        var textContentType: UITextContentType? { contentType }
        var isSecureTextEntry: Bool? { secure }
        var smartQuotesType: UITextSmartQuotesType? { .default }
        var smartDashesType: UITextSmartDashesType? { .default }
        var selectedText: String? { nil }
        var documentIdentifier: UUID? { nil }
        func insertText(_ inserted: String) { text += inserted }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func adjustTextPosition(byCharacterOffset offset: Int) {}
    }

    private func type(_ words: String, into field: Field) throws -> (text: String, suggestions: [KeyboardSuggestion]) {
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled))
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        var time = 100.0
        engine.clock = { time }
        engine.configureForField()
        var id = 0
        var suggestions: [KeyboardSuggestion] = []
        for character in words {
            let kind: KeyKind = character == " " ? .space : .character(String(character))
            let frame = try XCTUnwrap(engine.layout.key(kind)).frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            id += 1
            engine.touchBegan(id: id, at: point)
            engine.touchEnded(id: id, at: point)
            time += 0.12
            if character != " " { suggestions += engine.suggestions }
        }
        return (field.text, suggestions)
    }

    /// Username, email, URL, password and code fields type exactly what was tapped: no
    /// capitals, no corrections, no words offered, even with their traits left at Default.
    func testLoginFieldsTypeLiterally() throws {
        let literal: [(UITextContentType?, Bool)] = [
            (.username, false), (.emailAddress, false), (.URL, false), (.password, false),
            (.oneTimeCode, false), (nil, true),
        ]
        for (contentType, secure) in literal {
            let typed = try type("teh jsmith ", into: Field(contentType: contentType, secure: secure))
            XCTAssertEqual(typed.text, "teh jsmith ", "\(contentType?.rawValue ?? "secure")")
            XCTAssertEqual(typed.suggestions, [], "\(contentType?.rawValue ?? "secure")")
        }
        // A plain text field still capitalizes and corrects.
        XCTAssertEqual(try type("teh ", into: Field(contentType: nil)).text, "The ")
    }

    /// Literal fields take no swipes and keep quotes and dashes straight; a web search box keeps
    /// them straight too (search syntax), while a prose field still curls them and swipes.
    func testLiteralAndSearchFieldsKeepPunctuationStraightAndTakeNoSwipes() throws {
        func engine(for field: Field) throws -> FullKeyboardEngine {
            let corrector = AutocorrectEngine()
            corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled))
            let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
            engine.configureForField()
            return engine
        }
        for (contentType, secure) in [(UITextContentType.username, false), (.emailAddress, false), (.URL, false),
                                      (.oneTimeCode, false), (nil, true)] as [(UITextContentType?, Bool)] {
            let keys = try engine(for: Field(contentType: contentType, secure: secure))
            let name = contentType?.rawValue ?? "secure"
            XCTAssertFalse(keys.allowsSwipes, name)
            XCTAssertFalse(keys.smartQuotes, name)
            XCTAssertFalse(keys.smartDashes, name)
        }
        let search = try engine(for: Field(contentType: nil, keyboardType: .webSearch))
        XCTAssertFalse(search.smartQuotes)
        XCTAssertFalse(search.smartDashes)
        XCTAssertTrue(search.allowsSwipes)
        let prose = try engine(for: Field(contentType: nil))
        XCTAssertTrue(prose.smartQuotes)
        XCTAssertTrue(prose.smartDashes)
        XCTAssertTrue(prose.allowsSwipes)
    }

    /// Dictation cleanup is blocked everywhere the old keyboard check blocked it, and in every
    /// literal field the keys now type literally.
    func testCleanupPolicyCoversLiteralFields() {
        func blocks(_ traits: KeyboardFieldTraits) -> Bool { KeyboardFieldPolicy.blocksTextCleanup(traits) }
        for type in [UIKeyboardType.URL, .emailAddress, .webSearch, .numberPad, .phonePad, .decimalPad, .asciiCapableNumberPad] {
            XCTAssertTrue(blocks(KeyboardFieldTraits(keyboardType: type)), "keyboard \(type.rawValue)")
        }
        for content in [UITextContentType.URL, .emailAddress, .username, .oneTimeCode, .telephoneNumber, .password,
                        .newPassword, .creditCardNumber, .creditCardSecurityCode] {
            XCTAssertTrue(blocks(KeyboardFieldTraits(keyboardType: .default, textContentType: content)), content.rawValue)
            XCTAssertTrue(KeyboardFieldPolicy.keepsTextLiteral(KeyboardFieldTraits(textContentType: content)), content.rawValue)
        }
        XCTAssertTrue(blocks(KeyboardFieldTraits(isSecureTextEntry: true)))
        XCTAssertTrue(blocks(KeyboardFieldTraits(autocorrectionType: .no, autocapitalizationType: UITextAutocapitalizationType.none)))
        for key in [UIReturnKeyType.search, .google, .yahoo, .route] {
            XCTAssertTrue(blocks(KeyboardFieldTraits(returnKeyType: key)), "return key \(key.rawValue)")
        }
        XCTAssertFalse(blocks(KeyboardFieldTraits(autocorrectionType: .default, returnKeyType: .go)))
        XCTAssertTrue(blocks(KeyboardFieldTraits(autocorrectionType: .no, returnKeyType: .go)))
        // Ordinary prose fields stay open to cleanup and to the keys' corrections.
        let prose = KeyboardFieldTraits(
            keyboardType: .default, textContentType: nil, isSecureTextEntry: false,
            autocorrectionType: .default, autocapitalizationType: .sentences, returnKeyType: .default
        )
        XCTAssertFalse(blocks(prose))
        XCTAssertFalse(KeyboardFieldPolicy.keepsTextLiteral(prose))
        XCTAssertFalse(KeyboardFieldPolicy.keepsTextLiteral(KeyboardFieldTraits(textContentType: .fullStreetAddress)))
        XCTAssertFalse(KeyboardFieldPolicy.keepsTextLiteral(KeyboardFieldTraits(keyboardType: .webSearch)))
    }

    // MARK: - Hosts that lag, show a window of the text, or have a selection

    /// A field as slow web editors and long drafts show one: its reports come `lag` seconds late
    /// and hold only the last `window` characters before the cursor.
    private final class SlowField: KeyboardTextTarget {
        private(set) var text = ""
        private var history: [(at: TimeInterval, text: String)] = []
        let after: String
        let lag: TimeInterval
        let window: Int
        var selection = ""
        var now: TimeInterval = 100
        init(_ text: String = "", selected: String = "", after: String = "", lag: TimeInterval = 0, window: Int = .max) {
            self.text = text
            self.after = after
            self.lag = lag
            self.window = window
            selection = selected
            history = [(0, text)]
        }
        private var shown: String { history.last { $0.at <= now - lag }?.text ?? "" }
        var documentContextBeforeInput: String? { shown.isEmpty ? nil : String(shown.suffix(window)) }
        var documentContextAfterInput: String? { after }
        var hasText: Bool { !shown.isEmpty || !after.isEmpty }
        var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
        var keyboardType: UIKeyboardType? { .default }
        var returnKeyType: UIReturnKeyType? { .default }
        var smartQuotesType: UITextSmartQuotesType? { .no }
        var smartDashesType: UITextSmartDashesType? { .no }
        var selectedText: String? { selection }
        func insertText(_ inserted: String) {
            selection = ""
            text += inserted
            history.append((now, text))
        }
        func deleteBackward() {
            if selection.isEmpty { if !text.isEmpty { text.removeLast() } } else { selection = "" }
            history.append((now, text))
        }
    }

    /// Types `keys` at their centres, one every 0.12 s ("⌫" is delete), telling the engine whenever
    /// the field's report changes, as UIKit does.
    private func type(_ keys: String, into field: SlowField, vocabulary: [String] = []) throws -> String {
        let corrector = AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: nil))
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled))
        corrector.setVocabulary(vocabulary)
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        engine.clock = { field.now }
        engine.configureForField()
        var id = 0
        func tap(_ kind: KeyKind) throws {
            let frame = try XCTUnwrap(engine.layout.key(kind)?.frame, "\(kind)")
            id += 1
            engine.touchBegan(id: id, at: CGPoint(x: frame.midX, y: frame.midY))
            engine.touchEnded(id: id, at: CGPoint(x: frame.midX, y: frame.midY))
        }
        for character in keys {
            let kind: KeyKind = character == " " ? .space : character == "⌫" ? .delete : .character(String(character))
            if engine.layout.key(kind) == nil { try tap(.layerSwitch(.numbers)) }
            try tap(kind)
            for _ in 0..<6 {
                let before = field.documentContextBeforeInput
                field.now += 0.02
                if field.documentContextBeforeInput != before { engine.textDidChange() }
            }
        }
        return field.text
    }

    /// A field that reports two or three keys late gets the same text as one that reports at once.
    func testHostsThatLagGetTheSameCorrections() throws {
        let keys = "i saw teh fox and teh dog ran to teh barn "
        let expected = try type(keys, into: SlowField())
        XCTAssertEqual(expected, "I saw the fox and the dog ran to the barn ")
        for lag in [0.1, 0.2, 0.3] {
            XCTAssertEqual(try type(keys, into: SlowField(lag: lag)), expected, "lag \(lag)")
        }
    }

    /// Past the host's window each key still counts as the keyboard's own: a stray space is
    /// rejoined, and two spaces make a period.
    func testLongTextPastTheHostsWindowKeepsCorrecting() throws {
        let long = String(repeating: "and then we went on ", count: 3)
        XCTAssertEqual(
            try type(long + "to a beau tiful place  ", into: SlowField(window: 40)),
            "A" + long.dropFirst() + "to a beautiful place. "
        )
    }

    func testDeletingASelectionKeepsTheTextBeforeIt() throws {
        XCTAssertEqual(try type("⌫moon", into: SlowField("Hello there. ", selected: "Sun", after: " is big")), "Hello there. Moon")
        XCTAssertEqual(try type("⌫ ", into: SlowField("I saw teh ", selected: "big", after: " fox")), "I saw teh  ")
    }

    /// A misspelling in single quotes stays as typed: fixing it took the closing quote for its last letter.
    func testAWordInSingleQuotesKeepsItsQuotes() throws {
        XCTAssertEqual(try type("he typed 'teh' again ", into: SlowField()), "He typed 'teh' again ")
    }

    /// "Claude Code" in the dictionary capitalizes "claude", but not every "code".
    func testAPhrasesOrdinaryWordsStayLowercase() throws {
        XCTAssertEqual(
            try type("so claude wrote the code on my watch for github ", into: SlowField(), vocabulary: ["Claude Code", "Apple Watch", "GitHub"]),
            "So Claude wrote the code on my watch for GitHub "
        )
    }

    /// A touch iOS takes back while it is down on Shift doesn't leave Shift held.
    func testACancelledShiftTouchLetsGo() throws {
        let field = SlowField("so ")
        let engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field)
        engine.configureForField()
        let shift = try XCTUnwrap(engine.layout.key(.shift)?.frame)
        engine.touchBegan(id: 1, at: CGPoint(x: shift.midX, y: shift.midY))
        engine.touchCancelled(id: 1)
        for (id, letter) in ["h", "i"].enumerated() {
            let frame = try XCTUnwrap(engine.layout.key(.character(letter))?.frame)
            engine.touchBegan(id: id + 2, at: CGPoint(x: frame.midX, y: frame.midY))
            engine.touchEnded(id: id + 2, at: CGPoint(x: frame.midX, y: frame.midY))
        }
        XCTAssertEqual(field.text, "so Hi")
    }

    /// Two keyboards that each learn a word keep both, and past the limit the words on their way
    /// that go first are the ones seen in the fewest sessions.
    func testLearnedWordsSurviveAnotherKeyboardAndTheLimit() throws {
        let suite = "learned-words-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let one = LearnedWordsStore(defaults: defaults), two = LearnedWordsStore(defaults: defaults)
        one.learn("moonquill")
        two.learn("zephyrterm")
        XCTAssertEqual(LearnedWordsStore(defaults: defaults).words, ["moonquill", "zephyrterm"])

        let often = (0..<LearnedWordsStore.maxPending).map { "word\(1000 + $0)" }
        for _ in 0..<2 {
            LearnedWordsStore.beginSession()
            for word in often { one.recordStood(word) }
        }
        one.recordStood("aaa")
        LearnedWordsStore.beginSession()
        XCTAssertEqual(often.filter { one.recordStood($0) }, often)
    }
}
