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
            let keyboard = MountedKeyboard()
            defer { keyboard.close() }
            try keyboard.type("i said " + item.typed + " ")
            let got = keyboard.text.trimmingCharacters(in: .whitespaces).split(separator: " ").last.map(String.init) ?? ""
            if got != item.want { wrong.append("\(item.typed) → \(got) (want \(item.want))") }
        }
        XCTAssertEqual(wrong, [])
    }

    /// What `words` leaves in `field`, whose traits are a web login form's without autocorrect="off" or
    /// autocapitalize="none", and every word the strip offered on the way.
    private func type(_ words: String, into field: TestField) throws -> (text: String, suggestions: [KeyboardSuggestion]) {
        let keys = try TestEngine(field)
        var suggestions: [KeyboardSuggestion] = []
        for character in words {
            try keys.tap(KeyKind(typing: character))
            if character != " " { suggestions += keys.engine.suggestions }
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
            let typed = try type("teh jsmith ", into: TestField(contentType: contentType, secure: secure))
            XCTAssertEqual(typed.text, "teh jsmith ", "\(contentType?.rawValue ?? "secure")")
            XCTAssertEqual(typed.suggestions, [], "\(contentType?.rawValue ?? "secure")")
        }
        // A plain text field still capitalizes and corrects.
        XCTAssertEqual(try type("teh ", into: TestField()).text, "The ")
    }

    /// Literal fields take no swipes and keep quotes and dashes straight; a web search box keeps
    /// them straight too (search syntax), while a prose field still curls them and swipes.
    func testLiteralAndSearchFieldsKeepPunctuationStraightAndTakeNoSwipes() throws {
        for (contentType, secure) in [(UITextContentType.username, false), (.emailAddress, false), (.URL, false),
                                      (.oneTimeCode, false), (nil, true)] as [(UITextContentType?, Bool)] {
            let keys = try TestEngine(TestField(contentType: contentType, secure: secure))
            let name = contentType?.rawValue ?? "secure"
            XCTAssertFalse(keys.engine.allowsSwipes, name)
            XCTAssertFalse(keys.engine.smartQuotes, name)
            XCTAssertFalse(keys.engine.smartDashes, name)
        }
        let search = try TestEngine(TestField(keyboardType: .webSearch))
        XCTAssertFalse(search.engine.smartQuotes)
        XCTAssertFalse(search.engine.smartDashes)
        XCTAssertTrue(search.engine.allowsSwipes)
        let prose = try TestEngine()
        XCTAssertTrue(prose.engine.smartQuotes)
        XCTAssertTrue(prose.engine.smartDashes)
        XCTAssertTrue(prose.engine.allowsSwipes)
    }

    /// In distribution builds, dictation cleanup is blocked everywhere the old keyboard check blocked
    /// it, and in every literal field the keys now type literally.
    func testCleanupPolicyCoversLiteralFields() {
        func blocks(_ traits: KeyboardFieldTraits) -> Bool {
            KeyboardFieldPolicy.blocksTextCleanup(traits, opensSearchAndTerminals: false)
        }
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
    private final class SlowField: TestField {
        private var history: [(at: TimeInterval, text: String)]
        let after: String
        let lag: TimeInterval
        var window: Int
        var selected: String
        var now: TimeInterval = 100
        init(_ text: String = "", selected: String = "", after: String = "", lag: TimeInterval = 0, window: Int = .max) {
            self.after = after
            self.lag = lag
            self.window = window
            self.selected = selected
            history = [(0, text)]
            super.init(text)
            smartQuotesType = .no
            smartDashesType = .no
        }
        private var shown: String { history.last { $0.at <= now - lag }?.text ?? "" }
        override var documentContextBeforeInput: String? { shown.isEmpty ? nil : String(shown.suffix(window)) }
        override var documentContextAfterInput: String? { after }
        override var hasText: Bool { !shown.isEmpty || !after.isEmpty }
        override var selectedText: String? { selected }
        override func insertText(_ inserted: String) {
            selected = ""
            super.insertText(inserted)
            history.append((now, text))
        }
        override func deleteBackward() {
            if selected.isEmpty { super.deleteBackward() } else { selected = "" }
            history.append((now, text))
        }
    }

    /// Types `text` at the keys' centres, one every 0.12 s ("⌫" is delete), telling the engine whenever
    /// the field's report changes, as UIKit does.
    private func type(_ text: String, host field: SlowField, vocabulary: [String] = [], model: (any TypingLMScoring)? = nil) throws -> String {
        let corrector = AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: nil))
        corrector.setVocabulary(vocabulary)
        corrector.typingLM = model
        let keys = try TestEngine(field, corrector: corrector)
        keys.engine.clock = { field.now }
        for character in text {
            let kind: KeyKind = character == "⌫" ? .delete : KeyKind(typing: character)
            if keys.engine.layout.key(kind) == nil { try keys.tap(.layerSwitch(.numbers)) }
            try keys.tap(kind)
            for _ in 0..<6 {
                let before = field.documentContextBeforeInput
                field.now += 0.02
                if field.documentContextBeforeInput != before { keys.engine.textDidChange() }
            }
        }
        return field.text
    }

    private let longDraft = String(repeating: "and then we went on ", count: 20)

    /// A field that reports two or three keys late gets the same text as one that reports at once.
    func testHostsThatLagGetTheSameCorrections() throws {
        let keys = "i saw teh fox and teh dog ran to teh barn "
        let expected = try type(keys, host: SlowField())
        XCTAssertEqual(expected, "I saw the fox and the dog ran to the barn ")
        for lag in [0.1, 0.2, 0.3] {
            XCTAssertEqual(try type(keys, host: SlowField(lag: lag)), expected, "lag \(lag)")
            let field = SlowField(longDraft, lag: lag, window: 300)
            XCTAssertEqual(try type(keys, host: field).dropFirst(longDraft.count), expected[...], "lag \(lag), window 300")
        }
    }

    /// Past the host's window each key still counts as the keyboard's own: a stray space is
    /// rejoined, and two spaces make a period.
    func testLongTextPastTheHostsWindowKeepsCorrecting() throws {
        let long = String(repeating: "and then we went on ", count: 3)
        XCTAssertEqual(
            try type(long + "to a beau tiful place  ", host: SlowField(window: 40)),
            "A" + long.dropFirst() + "to a beautiful place. "
        )
    }

    /// Past the host's window the next word still fixes the one before it, with the keys' own reading or the typing
    /// model's, and delete or the strip takes that back.
    func testLongTextPastTheHostsWindowStillFixesTheWordBefore() throws {
        for (keys, expected) in [
            ("i went to there house ", "I went to their house "), ("i went to there house ⌫", "I went to there house "),
            ("it was my moms birthday ", "it was my mom's birthday "), ("it was my moms birthday ⌫", "it was my moms birthday "),
        ] {
            let field = SlowField(longDraft, window: 300)
            XCTAssertEqual(try type(keys, host: field, model: ApostropheLM()).dropFirst(longDraft.count), expected[...])
        }
        let field = SlowField(longDraft, window: 300)
        let keys = try TestEngine(field)
        for character in "i went to there house " {
            try keys.tap(KeyKind(typing: character))
            // Told twice, the window trimmed in between.
            for window in [301, 300] {
                field.window = window
                keys.engine.textDidChange()
            }
        }
        XCTAssertEqual(keys.engine.suggestions.first?.replacement, "there house")
    }

    /// A typing model that always finds the word with an apostrophe likelier.
    private final class ApostropheLM: TypingLMScoring {
        func prefetchBoundary(leftContext: String) {}
        func snapshot(leftContext: String) -> TypingLMSnapshot? { nil }
        func scoreClause(
            left: String, candidates: [String], right: String,
            completion: @escaping @MainActor @Sendable ([String: Double]?) -> Void
        ) {
            MainActor.assumeIsolated { completion(Dictionary(uniqueKeysWithValues: candidates.map { ($0, $0.contains("'") ? 0 : -20) })) }
        }
        func clearPrefetch() {}
    }

    /// The app taking away the front of the text (a name made a chip) is its own edit, though the end it leaves is what
    /// the keys typed: the space left starts a sentence.
    func testTextTheAppTakesAwayIsItsOwnEdit() throws {
        let keys = try TestEngine()
        try keys.type("hello ")
        keys.engine.textDidChange()
        keys.field.text = " "
        keys.field.cursor = 1
        keys.engine.textDidChange()
        try keys.type("teh ")
        XCTAssertEqual(keys.field.text, " The ")
    }

    func testDeletingASelectionKeepsTheTextBeforeIt() throws {
        XCTAssertEqual(try type("⌫moon", host: SlowField("Hello there. ", selected: "Sun", after: " is big")), "Hello there. Moon")
        XCTAssertEqual(try type("⌫ ", host: SlowField("I saw teh ", selected: "big", after: " fox")), "I saw teh  ")
    }

    /// A misspelling in single quotes stays as typed: fixing it took the closing quote for its last letter.
    func testAWordInSingleQuotesKeepsItsQuotes() throws {
        XCTAssertEqual(try type("he typed 'teh' again ", host: SlowField()), "He typed 'teh' again ")
    }

    /// "Claude Code" in the dictionary capitalizes "claude", but not every "code".
    func testAPhrasesOrdinaryWordsStayLowercase() throws {
        XCTAssertEqual(
            try type("so claude wrote the code on my watch for github ", host: SlowField(), vocabulary: ["Claude Code", "Apple Watch", "GitHub"]),
            "So Claude wrote the code on my watch for GitHub "
        )
    }

    /// A touch iOS takes back while it is down on Shift doesn't leave Shift held.
    func testACancelledShiftTouchLetsGo() throws {
        let keys = try TestEngine(TestField("so "))
        keys.engine.touchBegan(id: 1, at: try keys.centre(of: .shift))
        keys.engine.touchCancelled(id: 1)
        try keys.type("hi")
        XCTAssertEqual(keys.field.text, "so Hi")
    }

    /// Two keyboards that each learn a word keep both, and past the limit the words on their way
    /// that go first are the ones seen in the fewest sessions.
    func testLearnedWordsSurviveAnotherKeyboardAndTheLimit() throws {
        let defaults = try temporaryDefaults()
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

    // MARK: - DEC-140: Don't re-apply just-backspaced phone autocorrections

    /// Partial backspace into a wrong autocorrection ("rapm" -> "ramp", erase "mp ", retype "pm")
    /// keeps the user's word instead of re-applying the correction.
    func testPartialBackspaceAndRetypeKeepsOriginalWord() throws {
        let keys = try TestEngine(TestField("check "))
        // Simulate an applied autocorrection where the user only backspaces the wrong suffix.
        keys.field.text = "check ramp "
        keys.field.cursor = keys.field.text.count
        keys.engine.textDidChange()
        keys.engine.autocorrect.recordAppliedCorrection(
            original: "rapm",
            corrected: "ramp",
            anchor: "check ramp",
            changes: [.init(from: "rapm", to: "ramp")]
        )
        // User typed two letters of the next word, noticed, and backspaced through "es", " ", "p", "m".
        try keys.type("es")
        for _ in 0..<5 { try keys.tap(.delete) }
        XCTAssertEqual(keys.field.text, "check ra")
        try keys.type("pm ")
        XCTAssertEqual(keys.field.text, "check rapm ")
        XCTAssertTrue(keys.engine.autocorrect.suppressedInSession.contains("rapm"))
    }

    /// Deleting only the trailing space after a truncated correction ("Mehr" -> "Meh ") and
    /// appending the missing letter keeps "Mehr" instead of re-correcting it to "Meh".
    func testTrailingSpaceDeleteAndAppendRestoresOriginal() throws {
        let keys = try TestEngine(TestField("ask "))
        keys.field.text = "ask Meh "
        keys.field.cursor = keys.field.text.count
        keys.engine.textDidChange()
        keys.engine.autocorrect.recordAppliedCorrection(
            original: "Mehr",
            corrected: "Meh",
            anchor: "ask Meh",
            changes: [.init(from: "Mehr", to: "Meh")]
        )
        try keys.tap(.delete)
        XCTAssertEqual(keys.field.text, "ask Meh")
        try keys.type("r ")
        XCTAssertEqual(keys.field.text, "ask Mehr ")
        XCTAssertTrue(keys.engine.autocorrect.suppressedInSession.contains("mehr"))
    }

    /// Partial backspace into a split correction ending in punctuation ("Tillis" -> "Till is,")
    /// keeps the rejoined word when closed with punctuation again.
    func testPartialBackspaceAcrossSplitCorrectionAndPunctuation() throws {
        let keys = try TestEngine(TestField("senator "))
        keys.field.text = "senator Till is,"
        keys.field.cursor = keys.field.text.count
        keys.engine.textDidChange()
        keys.engine.autocorrect.recordAppliedCorrection(
            original: "Tillis",
            corrected: "Till is",
            anchor: "senator Till is",
            changes: [.init(from: "Tillis", to: "Till is")]
        )
        // Erase ",", "s", "i", " " -> "senator Till", then type "is,"
        for _ in 0..<4 { try keys.tap(.delete) }
        XCTAssertEqual(keys.field.text, "senator Till")
        try keys.type("is")
        try keys.tap(.layerSwitch(.numbers))
        try keys.tap(.character(","))
        XCTAssertEqual(keys.field.text, "senator Tillis,")
        XCTAssertTrue(keys.engine.autocorrect.suppressedInSession.contains("tillis"))
    }

    /// Full backspace all the way to empty + one extra space overshoot still preserves suppression
    /// when the user puts the space back and retypes the original word.
    func testFullBackspaceWithOneSpaceOvershootKeepsOriginal() throws {
        let keys = try TestEngine(TestField("set "))
        keys.field.text = "set high "
        keys.field.cursor = keys.field.text.count
        keys.engine.textDidChange()
        keys.engine.autocorrect.recordAppliedCorrection(
            original: "xhigh",
            corrected: "high",
            anchor: "set high",
            changes: [.init(from: "xhigh", to: "high")]
        )
        // Erase "high " (5) plus 1 overshoot space -> "set", then retype " xhigh ".
        for _ in 0..<6 { try keys.tap(.delete) }
        XCTAssertEqual(keys.field.text, "set")
        try keys.type(" xhigh ")
        XCTAssertEqual(keys.field.text, "set xhigh ")
        XCTAssertTrue(keys.engine.autocorrect.suppressedInSession.contains("xhigh"))
    }

    /// Erasing letters of a correction ("teh" -> "the") and typing a different typo ("hte") does
    /// not immediately re-apply the exact erased word ("the"), while typing a different valid fix
    /// ("whats" after "Whata" -> "What") still autocorrects normally.
    func testErasedCorrectionTargetIsNotReappliedWhileDifferentValidFixesStillApply() throws {
        let keys = try TestEngine(TestField("i said "))
        try keys.type("teh ")
        XCTAssertEqual(keys.field.text, "i said the ")
        // Erase "the " completely and type a variant typo ("hte") that would otherwise map to "the".
        for _ in 0..<4 { try keys.tap(.delete) }
        XCTAssertEqual(keys.field.text, "i said ")
        try keys.type("hte ")
        XCTAssertEqual(keys.field.text, "i said hte ")

        // Valid edit after trailing-space delete ("Whata" -> "What " -> delete " " -> type "s " -> "What's ").
        let valid = try TestEngine(TestField("so "))
        valid.field.text = "so What "
        valid.field.cursor = valid.field.text.count
        valid.engine.textDidChange()
        valid.engine.autocorrect.recordAppliedCorrection(
            original: "Whata",
            corrected: "What",
            anchor: "so What",
            changes: [.init(from: "Whata", to: "What")]
        )
        try valid.tap(.delete)
        try valid.type("s ")
        XCTAssertEqual(SmartPunctuation.plain(valid.field.text), "so What's ")
    }
}
