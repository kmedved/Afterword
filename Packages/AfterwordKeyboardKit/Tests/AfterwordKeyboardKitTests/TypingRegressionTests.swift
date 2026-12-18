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
        var keyboardAppearance: UIKeyboardAppearance? { .default }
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
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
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
            corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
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
}
