import AfterwordCore
@testable import AfterwordKeyboardKit
import Foundation
import Testing
import UIKit

// MARK: - The one privacy check

@MainActor
@Suite("Training Capture: privacy check")
struct KeyboardCapturePolicyTests {
    private let prose = KeyboardFieldTraits(
        keyboardType: .default, textContentType: nil, isSecureTextEntry: false,
        autocorrectionType: .default, autocapitalizationType: .sentences, returnKeyType: .default
    )

    private func with(_ change: (inout KeyboardFieldTraits) -> Void) -> KeyboardFieldTraits {
        var traits = prose
        change(&traits)
        return traits
    }

    @Test("Ordinary prose fields qualify; unknown fields never do")
    func proseFields() {
        #expect(KeyboardCapturePolicy.allowsCapture(prose))
        #expect(KeyboardCapturePolicy.allowsCapture(with { $0.returnKeyType = .send }))
        #expect(!KeyboardCapturePolicy.allowsCapture(nil))
    }

    @Test("Secure, credential, contact, address and every card field are refused", arguments: [
        UITextContentType.password, .newPassword, .oneTimeCode, .username, .emailAddress, .URL, .telephoneNumber,
        .fullStreetAddress, .streetAddressLine1, .addressCity, .postalCode, .location,
        .creditCardNumber, .creditCardSecurityCode, .creditCardName, .creditCardGivenName,
        .creditCardFamilyName, .creditCardExpiration, .creditCardExpirationMonth, .creditCardExpirationYear, .creditCardType,
    ])
    func refusedContentTypes(_ content: UITextContentType) {
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.textContentType = content }))
    }

    @Test("Secure entry, search boxes, address bars, number pads and terminal-like fields are refused")
    func refusedFields() {
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.isSecureTextEntry = true }))
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.keyboardType = .webSearch }))
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.keyboardType = .URL }))
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.keyboardType = .emailAddress }))
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.keyboardType = .numberPad }))
        #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.keyboardType = .phonePad }))
        for key in [UIReturnKeyType.search, .google, .yahoo, .go, .route] {
            #expect(!KeyboardCapturePolicy.allowsCapture(with { $0.returnKeyType = key }))
        }
        #expect(!KeyboardCapturePolicy.allowsCapture(with {
            $0.autocorrectionType = .no
            $0.autocapitalizationType = UITextAutocapitalizationType.none
        }))
    }

    @Test("A finished dictation is kept only in the same known field it started in")
    func finishedCapture() {
        let document = UUID()
        #expect(KeyboardCapturePolicy.allowsFinishedCapture(started: prose, startedIn: document, finished: prose, finishedIn: document))
        #expect(!KeyboardCapturePolicy.allowsFinishedCapture(started: prose, startedIn: document, finished: prose, finishedIn: UUID()))
        #expect(!KeyboardCapturePolicy.allowsFinishedCapture(started: prose, startedIn: nil, finished: prose, finishedIn: nil))
        #expect(!KeyboardCapturePolicy.allowsFinishedCapture(
            started: prose, startedIn: document, finished: with { $0.textContentType = .password }, finishedIn: document
        ))
        #expect(!KeyboardCapturePolicy.allowsFinishedCapture(
            started: prose, startedIn: document, finished: with { $0.returnKeyType = .send }, finishedIn: document
        ))
        #expect(!KeyboardCapturePolicy.allowsFinishedCapture(started: nil, startedIn: document, finished: prose, finishedIn: document))
    }

    @Test("Typing diagnostics and training stay out of search fields (Phase 0)")
    func typingCaptureFields() {
        let buffer = KeyboardTextBuffer()
        #expect(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: buffer))
        #expect(!KeyboardDiagnosticCapture.allowsTypingCapture(field: .webSearch, target: buffer))
        #expect(!KeyboardDiagnosticCapture.allowsTypingCapture(field: .email, target: buffer))
        #expect(!KeyboardDiagnosticCapture.allowsTypingCapture(field: .url, target: buffer))
    }
}

// MARK: - Diagnostics expiry (Phase 0)

@Suite("Diagnostics expiry deletes what was kept")
struct DiagnosticsExpiryTests {
    @Test("Past its 7 days, capture turns off and its files are deleted, even if it was already off")
    func expiryDeletes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID().uuidString)", isDirectory: true)
        let suite = "diag-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let capture = KeyboardDiagnosticCapture(rootDirectory: root, defaults: defaults)
        let started = Date().addingTimeInterval(-8 * 86_400)
        capture.setEnabled(true, now: started)
        try Data("{}\n".utf8).write(to: root.appendingPathComponent("typing-0.jsonl"))
        #expect(!capture.isActive)
        capture.flushSync()
        #expect(!FileManager.default.fileExists(atPath: root.path))

        // Turned off by hand before it expired: still deleted once the 7 days are up.
        capture.setEnabled(true, now: Date().addingTimeInterval(-6 * 86_400))
        try Data("{}\n".utf8).write(to: root.appendingPathComponent("typing-0.jsonl"))
        capture.setEnabled(false)
        #expect(!capture.enforceExpiry(now: Date()))
        #expect(FileManager.default.fileExists(atPath: root.path))
        #expect(capture.enforceExpiry(now: Date().addingTimeInterval(2 * 86_400)))
        capture.flushSync()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

// MARK: - Typing filter

@MainActor
@Suite("Training Capture: typing filter")
struct TypingTrainingFilterTests {
    private func filter(random: Double = 0.99) -> (TypingTrainingFilter, () -> [TrainingTypingRecord]) {
        var kept: [TrainingTypingRecord] = []
        let filter = TypingTrainingFilter { kept.append($0) }
        filter.random = { random }
        return (filter, { kept })
    }

    @Test("Autocorrections, close calls and near misses are kept with the word's own taps, never the word before")
    func decisions() throws {
        let (filter, kept) = filter()
        filter.wordDecision(
            typed: "bepow", taps: [CGPoint(x: 1.234, y: 2)], decision: .init(replacement: "below", readings: [.init(text: "below", cost: 1.111)], literalCost: 9),
            replacement: "below", source: "space", typingLMState: "loaded", layout: "390x260-portrait"
        )
        filter.wordDecision(typed: "tho", taps: nil, decision: .init(replacement: nil, readings: [.init(text: "though", cost: 2)], literalCost: 3),
                            replacement: nil, source: "space", typingLMState: "off", layout: nil)
        filter.wordDecision(typed: "zorp", taps: nil, decision: .init(replacement: nil, readings: [], literalCost: 3, nearMisses: [.init(text: "zorb", cost: 4)]),
                            replacement: nil, source: "space", typingLMState: "off", layout: nil)
        let records = kept()
        #expect(records.map(\.reason) == ["autocorrect", "close", "nearMiss"])
        #expect(records[0].typed == "bepow" && records[0].replacement == "below")
        #expect(records[0].taps == [[1.23, 2]])
        #expect(records[0].layout == "390x260-portrait")
        let json = String(decoding: try JSONEncoder().encode(records[0]), as: UTF8.self)
        #expect(!json.contains("prev"))
    }

    @Test("Ordinary words are a 5% sample; words with digits, @ or slashes are never kept")
    func sampling() {
        let (filter, kept) = filter(random: 0.5)
        filter.wordDecision(typed: "hello", taps: nil, decision: nil, replacement: nil, source: "space", typingLMState: "off", layout: nil)
        #expect(kept().isEmpty)
        filter.random = { 0.01 }
        filter.wordDecision(typed: "hello", taps: nil, decision: nil, replacement: nil, source: "space", typingLMState: "off", layout: nil)
        #expect(kept().map(\.reason) == ["sample"])
        for word in ["4155550100", "me@example", "a/b", "two words"] {
            filter.wordDecision(typed: word, taps: nil, decision: nil, replacement: "x", source: "space", typingLMState: "off", layout: nil)
        }
        #expect(kept().count == 1)
        #expect(TrainingCapture.typingSampleRate == 0.05)
    }

    @Test("Corrections keep only whitelisted fields; other edits (keystrokes, deletes) are dropped")
    func corrections() throws {
        let (filter, kept) = filter()
        filter.edit("autocorrect", [
            TypingLogField("from", .string("teh")), TypingLogField("to", .string("the")),
            TypingLogField("deleted", .string("said teh")), TypingLogField("inserted", .string("said the ")),
            TypingLogField("revised", .strings(["said", "the"])), TypingLogField("lm_delta", .number(1.234, places: 2)),
            TypingLogField("posture", .string("portrait")), TypingLogField("isSplitLayout", .bool(false)),
        ], layout: nil)
        filter.edit("autocorrect_undo", [TypingLogField("deleted", .string("the")), TypingLogField("inserted", .string("teh")), TypingLogField("src", .string("strip"))], layout: nil)
        filter.edit("suggestion", [
            TypingLogField("slot", .int(1)), TypingLogField("text", .string("their")), TypingLogField("deleted", .string("thier")),
            TypingLogField("candidates", .array([.object([TypingLogField("text", .string("their")), TypingLogField("auto", .bool(true))])])),
        ], layout: nil)
        filter.edit("delete", [TypingLogField("deleted", .string("x"))], layout: nil)
        filter.edit("insert", [TypingLogField("inserted", .string("secret"))], layout: nil)
        let records = kept()
        #expect(records.map(\.op) == ["autocorrect", "autocorrect_undo", "suggestion"])
        #expect(records[0].from == "teh" && records[0].to == "the" && records[0].lmDelta == 1.23)
        #expect(records[1].from == "the" && records[1].to == "teh" && records[1].source == "strip")
        #expect(records[2].slot == 1 && records[2].candidates == ["their"])
        let json = String(decoding: try JSONEncoder().encode(records[0]), as: UTF8.self)
        #expect(!json.contains("said"))
    }
}

// MARK: - Dictation outcomes

@Suite("Training Capture: outcome classifier")
struct DictationOutcomeClassifierTests {
    private let anchors = DictationOutcomeClassifier.Anchors(before: "Lunch plan: ", after: " See you.")

    private func read(_ before: String, _ after: String, selected: String? = nil, edited: Bool = true) -> DictationOutcomeReading {
        DictationOutcomeClassifier.read(inserted: "meet at noon", anchors: anchors, before: before, after: after, selected: selected, sawKeyboardEdit: edited)
    }

    @Test("Still in place reads unchanged, even with more typed next to it")
    func unchanged() {
        #expect(read("Lunch plan: meet at noon", " See you.") == .unchanged)
        #expect(read("Lunch plan: meet", " at noon See you.") == .unchanged)
        #expect(read("Lunch plan: meet at noon today", " See you.") == .unchanged)
    }

    @Test("A changed span reads edited only after the keys edited the field, and only when close in size")
    func edited() {
        #expect(read("Lunch plan: meet at one", " See you.") == .edited("meet at one"))
        #expect(read("Lunch plan: meet at one", " See you.", edited: false) == .ambiguous)
        #expect(read("Lunch plan: " + String(repeating: "x", count: 60), " See you.") == .ambiguous)
    }

    @Test("An erased span reads deleted; a selection or a lost or repeated bracket reads ambiguous")
    func deletedAndAmbiguous() {
        #expect(read("Lunch plan: ", " See you.") == .deleted)
        #expect(read("Lunch plan: meet at noon", " See you.", selected: "noon") == .ambiguous)
        #expect(read("Dinner: meet at noon", " See you.") == .ambiguous)
        #expect(read("Lunch plan: Lunch plan: meet at noon", " See you.") == .ambiguous)
        #expect(DictationOutcomeClassifier.Anchors(before: String(repeating: "a", count: 40), after: "").before.count == 24)
    }
}

@MainActor
@Suite("Training Capture: outcome tracker")
struct DictationOutcomeTrackerTests {
    private func tracker() -> (DictationOutcomeTracker, () -> [TrainingOutcomeRecord]) {
        var reported: [TrainingOutcomeRecord] = []
        let tracker = DictationOutcomeTracker { reported.append($0) }
        tracker.now = { Date(timeIntervalSince1970: 1_000) }
        return (tracker, { reported })
    }

    @Test("Untouched until Return: unchanged; edited by the keys: edited with only the dictation's span")
    func unchangedAndEdited() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "see you soon", before: "Ok ", after: "", document: document)
        tracker.observe(before: "Ok see you soon", after: "", selected: nil, document: document)
        tracker.finish(trigger: "return")
        tracker.track(id: "B", capturedAt: 995, inserted: "see you soon", before: "Ok ", after: "", document: document)
        tracker.noteKeyboardEdit(before: "Ok see you son", after: "", selected: nil, document: document)
        tracker.finish(trigger: "hide")
        #expect(reported().map(\.outcome) == [.unchanged, .edited])
        #expect(reported()[1].finalText == "see you son")
        #expect(reported()[1].keyboardEdits == 1 && reported()[1].trigger == "hide")
        #expect(reported()[0].finalText == nil)
    }

    @Test("Undo chip: undone; then a new dictation in the same field: re-dictated")
    func undoneAndRedictated() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "wreck a nice beach", before: "", after: "", document: document)
        tracker.noteUndo()
        tracker.track(id: "B", capturedAt: 999, inserted: "recognize speech", before: "", after: "", document: document)
        tracker.observe(before: "recognize speech", after: "", selected: nil, document: document)
        tracker.finish(trigger: "return")
        #expect(reported().map(\.outcome) == [.redictated, .unchanged])
        #expect(reported()[0].method == "undo" && reported()[0].redictatedBy == "B")
    }

    @Test("Erased by the keys: undone (deleted); the app emptying the field keeps the last reading")
    func deletedAndCleared() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.noteKeyboardEdit(before: "", after: "", selected: nil, document: document)
        tracker.finish(trigger: "hide")
        tracker.track(id: "B", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.observe(before: "hello", after: "", selected: nil, document: document)
        tracker.observe(before: "", after: "", selected: nil, document: document)
        #expect(reported().map(\.outcome) == [.undone, .unchanged])
        #expect(reported()[0].method == "deleted")
        #expect(reported()[1].trigger == "cleared")
    }

    @Test("Another field's text is never read; an ambiguous field reports unknown; a skipped dictation reports nothing")
    func otherFieldsAndUnknown() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "hello", before: "Hi ", after: "", document: document)
        tracker.observe(before: "something else", after: "", selected: nil, document: UUID())
        tracker.observe(before: "Hi hello", after: "", selected: "hello", document: document)
        tracker.finish(trigger: "document")
        tracker.track(id: "B", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.stopTracking(id: "B")
        tracker.finish(trigger: "hide")
        #expect(reported().map(\.outcome) == [.unknown])
    }

    @Test("Never read (a host that shows no text): unknown, not unchanged")
    func neverRead() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.observe(before: "", after: "", selected: nil, document: document)
        tracker.track(id: "B", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.finish(trigger: "hide")
        #expect(reported().map(\.outcome) == [.unknown, .unknown])
    }

    @Test("A later dictation, even one not kept, never shows up in an earlier one's outcome")
    func laterDictationStaysOut() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "Hello.", before: "", after: "", document: document)
        tracker.noteKeyboardEdit(before: "Hello", after: "", selected: nil, document: document)
        tracker.freeze()  // the next dictation (its tray tapped: not kept) goes in
        tracker.noteKeyboardEdit(before: "Hello secret", after: "", selected: nil, document: document)
        tracker.observe(before: "Hello secret", after: "", selected: nil, document: document)
        tracker.finish(trigger: "hide")
        #expect(reported().map(\.outcome) == [.edited])
        #expect(reported()[0].finalText == "Hello")
        #expect(reported()[0].keyboardEdits == 1)
    }

    @Test("The field's traits changing: unknown, with nothing read")
    func abandoned() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "hello", before: "", after: "", document: document)
        tracker.noteKeyboardEdit(before: "hello 123456", after: "", selected: nil, document: document)
        tracker.abandon(trigger: "field-changed")
        #expect(reported().map(\.outcome) == [.unknown])
        #expect(reported()[0].finalText == nil && reported()[0].trigger == "field-changed")
    }
}
