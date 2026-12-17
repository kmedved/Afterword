import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Jex (github.com/joelhooks/jex, an MIT fork of anomalyco/hex) adopted 2026-12-12:
/// `9a614b3b` (the vocabulary index, and forward autocorrections that leave learning alone) and
/// `c91ba9d3` (Settings › Labs › Pull down to undo autocorrect, off by default, never over
/// Afterword's dictation strip states).
@MainActor
final class JexPortTests: XCTestCase {
    // MARK: - 9a614b3b: vocabulary index

    func testVocabularyIndexExpandsPhrasesOnceAndFollowsEachEdit() {
        let engine = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
        engine.setVocabulary(["North Wind", "WIND", "kubectl"])
        XCTAssertEqual(engine.vocabularyIndex.words, ["North Wind", "North", "Wind", "WIND", "kubectl"])
        XCTAssertTrue(engine.isVocabularySpelling("WIND"))
        XCTAssertTrue(engine.isVocabularySpelling("North"))
        XCTAssertFalse(engine.isVocabularySpelling("north"), "exact spellings only")
        XCTAssertEqual(engine.vocabularyTerm(for: "wind"), "Wind", "the first case-insensitive match, in input order")
        XCTAssertTrue(engine.lexiconTerms.contains("North"))

        engine.setVocabulary(["South Star"])
        XCTAssertFalse(engine.isVocabularySpelling("WIND"), "a replaced vocabulary drops its old spellings")
        XCTAssertNil(engine.vocabularyTerm(for: "wind"))
        XCTAssertEqual(engine.vocabularyTerm(for: "star"), "Star")
        XCTAssertFalse(engine.lexiconTerms.contains("North"))

        engine.setVocabulary([])
        XCTAssertFalse(engine.isVocabularySpelling("Star"))
        XCTAssertEqual(engine.vocabularyIndex.words, [])
    }

    // MARK: - 9a614b3b: forward autocorrections never relearn

    func testForwardAutocorrectionsLeaveLearningAloneUntilTheyEvictAFix() throws {
        let suite = "JexPortTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = TypingJournal(directory: nil, settings: TypingJournalSettings(defaults: defaults))
        for _ in 0..<2 { journal.record(.retyped, typed: "wrod", final: "word") }
        XCTAssertEqual(journal.typingLearning.typos["wrod"], "word")
        let revision = journal.revision

        for _ in 2..<TypingJournalSnapshot.correctionLimit {
            journal.record(.autocorrected, typed: "teh", final: "the")
        }
        XCTAssertEqual(journal.revision, revision, "forward autocorrections teach nothing, so the cache stays")
        XCTAssertEqual(journal.typingLearning.typos["wrod"], "word")

        // The journal is full: the next one evicts the first "wrod" fix, which changes learning.
        journal.record(.autocorrected, typed: "teh", final: "the")
        XCTAssertNotEqual(journal.revision, revision)
        XCTAssertNil(journal.typingLearning.typos["wrod"])
    }

    func testApostropheLeansStillCountWithoutTheEditDistanceCheck() {
        let corrections = [
            TypingJournalCorrection(kind: .retyped, typed: "its", final: "it's", at: 0),
            TypingJournalCorrection(kind: .picked, typed: "its", final: "it's", at: 1),
            TypingJournalCorrection(kind: .autocorrected, typed: "its", final: "it's", at: 2),
            // An unrelated retype that isn't a slip still teaches no lean.
            TypingJournalCorrection(kind: .retyped, typed: "cat", final: "elephant", at: 3),
        ]
        let learning = TypingLearning.derive(from: corrections)
        XCTAssertEqual(learning.apostropheLeans["its"] ?? 0, log(3.0), accuracy: 1e-9)
        XCTAssertNil(learning.apostropheLeans["cat"])
    }

    // MARK: - c91ba9d3: what counts as a pull

    func testOnlyALongSteepDownwardPullCounts() {
        XCTAssertTrue(StripPullUndo.isPull(translation: CGPoint(x: 0, y: 40)))
        XCTAssertTrue(StripPullUndo.isPull(translation: CGPoint(x: -15, y: 60)))
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 0, y: 30)), "too short: a brush")
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 0, y: -60)), "upward")
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 40, y: 50)), "too sideways")
        XCTAssertFalse(StripPullUndo.isPull(translation: .zero), "a tap")
        XCTAssertTrue(StripPullUndo.mayBegin(translation: CGPoint(x: 2, y: 10)))
        XCTAssertFalse(StripPullUndo.mayBegin(translation: CGPoint(x: 10, y: 2)), "a sideways slide over the words")
        XCTAssertFalse(StripPullUndo.mayBegin(translation: .zero))
    }

    func testTheLabIsOffByDefaultAndPersists() throws {
        let suite = "JexPortTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.pullDownToUndoAutocorrect)
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).pullDownToUndoAutocorrect, "without the App Group")
        settings.pullDownToUndoAutocorrect = true
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).pullDownToUndoAutocorrect)
        XCTAssertEqual(defaults.object(forKey: "experiments.pullDownToUndoAutocorrect") as? Bool, true)
    }

    // MARK: - c91ba9d3: the strip never takes a pull over Afterword's dictation states

    private let words = [KeyboardSuggestion(displayText: "the", replacement: "the", kind: .secondary)]

    func testTheStripRecognizerIsOffUntilTheLabTurnsItOn() throws {
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        let pan = try XCTUnwrap(strip.gestureRecognizers?.first { $0 is UIPanGestureRecognizer })
        strip.update(suggestions: words, showsUndo: false, statusText: nil)
        XCTAssertFalse(pan.isEnabled)
        XCTAssertFalse(strip.canPullUndo, "off by default")
        strip.pullUndoEnabled = true
        XCTAssertTrue(pan.isEnabled)
        XCTAssertTrue(strip.canPullUndo, "on, over plain words")
        strip.pullUndoEnabled = false
        XCTAssertFalse(pan.isEnabled)
        XCTAssertFalse(strip.canPullUndo)
    }

    func testNoPullOverDictationRetryPasteStatusOrRecording() {
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        strip.pullUndoEnabled = true
        func allowed(_ configure: (KeyboardStripView) -> Void) -> Bool {
            strip.holdsStill = false
            strip.update(suggestions: words, showsUndo: false, statusText: nil)
            configure(strip)
            return strip.canPullUndo
        }
        XCTAssertTrue(allowed { _ in })
        // Dictation's Retry (a saved recording) and Paste dictation are notices.
        let retry = KeyboardStripNotice(title: "Dictation saved", detail: "Couldn't transcribe yet · 4 s recording", button: "Retry", dismissible: true)
        XCTAssertFalse(allowed { $0.update(suggestions: self.words, showsUndo: false, statusText: nil, notice: retry) })
        let ready = KeyboardStripNotice(title: "Dictation ready", detail: "hello", button: "Paste", dismissible: true)
        XCTAssertFalse(allowed { $0.update(suggestions: self.words, showsUndo: false, statusText: nil, notice: ready) })
        // Paste dictation as the strip's chip, with no words.
        XCTAssertFalse(allowed { $0.update(suggestions: [], showsUndo: false, statusText: nil, clipboard: .dictation) })
        // Undo dictation, a dictation's failure line, and the Full Access hint.
        XCTAssertFalse(allowed { $0.update(suggestions: self.words, showsUndo: true, statusText: nil) })
        XCTAssertFalse(allowed { $0.update(suggestions: self.words, showsUndo: false, statusText: "No speech heard") })
        XCTAssertFalse(allowed { $0.update(suggestions: self.words, showsUndo: false, statusText: nil, fullAccessHint: true) })
        // The recording panel (with its Live Word Preview) covering the strip or handing it back.
        XCTAssertFalse(allowed { $0.holdsStill = true })
        XCTAssertFalse(allowed { $0.isHidden = true })
        strip.isHidden = false
        XCTAssertTrue(allowed { _ in })
    }

    // MARK: - c91ba9d3: the engine's pull

    private final class Field: KeyboardTextTarget {
        var text = ""
        var secure = false
        var contentType: UITextContentType?
        var documentContextBeforeInput: String? { text }
        var documentContextAfterInput: String? { "" }
        var hasText: Bool { !text.isEmpty }
        var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
        var autocorrectionType: UITextAutocorrectionType? { .default }
        var keyboardType: UIKeyboardType? { .default }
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

    private var field = Field()
    private var engine: FullKeyboardEngine!
    private var time = 100.0
    private var touch = 0

    override func setUp() async throws {
        try await super.setUp()
        field = Field()
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled("en")))
        engine = FullKeyboardEngine(suggestionExecution: .immediate, target: field, autocorrect: corrector)
        engine.clock = { [unowned self] in self.time }
        engine.autoCapitalizes = false
        engine.configureForField()
    }

    private func tap(_ kind: KeyKind) throws {
        let frame = try XCTUnwrap(engine.layout.key(kind)).frame
        let point = CGPoint(x: frame.midX, y: frame.midY)
        touch += 1
        engine.touchBegan(id: touch, at: point)
        engine.touchEnded(id: touch, at: point)
        time += 0.12
    }

    private func type(_ text: String) throws {
        for character in text { try tap(character == " " ? .space : .character(String(character))) }
    }

    func testImmediatePullRestoresTheWordAndKeepsTheSpace() throws {
        try type("teh ")
        XCTAssertEqual(field.text, "the ")
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(field.text, "teh ")
        XCTAssertFalse(engine.undoCorrectionFromPull(), "nothing left to undo")
        try type("cat ")
        XCTAssertEqual(field.text, "teh cat ", "the word stays as typed")
    }

    func testAPullTakesTheStripsRevertAfterDelete() throws {
        try type("teh ")
        try tap(.delete)
        XCTAssertEqual(field.text, "the")
        XCTAssertEqual(engine.suggestions.first?.kind, .revert)
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(field.text, "teh", "what was typed, as a tap on the revert puts back")
    }

    func testAPullRejectsAnUnrelatedWordOrChangedHostText() throws {
        try type("cat ")
        XCTAssertFalse(engine.undoCorrectionFromPull())
        try type("teh ")
        field.insertText("x")
        XCTAssertFalse(engine.undoCorrectionFromPull())
        XCTAssertEqual(field.text, "cat the x")
    }

    /// CBT-57: the next-letter odds reach 12 pt into a key; a literal field (here a username with
    /// the default autocorrection trait) still types the key the finger came down on.
    func testALiteralFieldTypesTheKeyUnderTheFingerWhateverTheLetterOdds() throws {
        engine.letterOdds = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let x = try XCTUnwrap(engine.layout.key(.character("x")))
        let point = CGPoint(x: x.hitFrame.maxX - 8, y: x.frame.midY)
        field.contentType = .username
        touch += 1
        engine.touchBegan(id: touch, at: point)
        engine.touchEnded(id: touch, at: point)
        XCTAssertEqual(field.text, "x")
    }

    func testAPullDoesNothingInALiteralFieldOrMidSwipe() throws {
        try type("teh ")
        field.secure = true
        XCTAssertFalse(engine.undoCorrectionFromPull(), "needsLiteralText")
        XCTAssertEqual(field.text, "the ")
        field.secure = false
        field.contentType = .username
        XCTAssertFalse(engine.undoCorrectionFromPull(), "a login field takes text as typed")
        field.contentType = nil
        engine.isSwiping = true
        XCTAssertFalse(engine.undoCorrectionFromPull())
        engine.isSwiping = false
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(field.text, "teh ")
    }
}
