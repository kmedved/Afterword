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

    @Test("In the Private section nothing qualifies: no capture, Edit Mode, learning or typing model")
    func privateSection() {
        let field = TestField()
        #expect(TypingJournal.allows(field: .text, target: field))
        KeyboardPrivateField.override = true
        defer { KeyboardPrivateField.override = nil }
        #expect(!KeyboardCapturePolicy.allowsCapture(prose) && !KeyboardCapturePolicy.allowsEdit(prose))
        #expect(!TypingJournal.allows(field: .text, target: field) && !AdaptiveTouch.allows(field: .text, target: field))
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

    /// Search boxes, and a terminal's field (autocorrection and capitals off).
    private var searchAndTerminals: [KeyboardFieldTraits] {
        [with { $0.keyboardType = .webSearch }]
            + [UIReturnKeyType.search, .google, .yahoo, .route].map { key in with { $0.returnKeyType = key } }
            + [
                with { $0.returnKeyType = .go; $0.autocorrectionType = .no },
                with { $0.autocorrectionType = .no; $0.autocapitalizationType = UITextAutocapitalizationType.none },
            ]
    }

    @Test("Personal builds clean up and keep search boxes and terminal-like fields (DEC-125); distribution builds don't")
    func searchAndTerminalFields() {
        #expect(KeyboardFieldPolicy.opensSearchAndTerminals)
        for field in searchAndTerminals {
            #expect(!KeyboardFieldPolicy.blocksTextCleanup(field) && KeyboardCapturePolicy.allowsCapture(field), "\(field)")
            #expect(KeyboardFieldPolicy.blocksTextCleanup(field, opensSearchAndTerminals: false), "\(field)")
            #expect(!KeyboardCapturePolicy.allowsCapture(field, opensSearchAndTerminals: false), "\(field)")
            // Voice Edit Mode stays out of them in both.
            #expect(!KeyboardCapturePolicy.allowsEdit(field), "\(field)")
        }
        let go = with { $0.returnKeyType = .go }
        #expect(KeyboardCapturePolicy.allowsCapture(go) && !KeyboardCapturePolicy.allowsCapture(go, opensSearchAndTerminals: false))
        #expect(KeyboardCapturePolicy.allowsEdit(prose))
    }

    @Test("Secure, code, card, login, address and number fields are refused in both builds, whatever else they look like", arguments: [true, false])
    func refusedFields(opens: Bool) {
        func refuses(_ change: (inout KeyboardFieldTraits) -> Void, _ comment: String) {
            for var field in searchAndTerminals + [prose] {
                change(&field)
                #expect(KeyboardFieldPolicy.blocksTextCleanup(field, opensSearchAndTerminals: opens), "cleanup: \(comment)")
                #expect(!KeyboardCapturePolicy.allowsCapture(field, opensSearchAndTerminals: opens), "capture: \(comment)")
            }
        }
        refuses({ $0.isSecureTextEntry = true }, "secure")
        for type in [UIKeyboardType.URL, .emailAddress, .numberPad, .phonePad, .decimalPad, .asciiCapableNumberPad] {
            refuses({ $0.keyboardType = type }, "keyboard \(type.rawValue)")
        }
        for content in KeyboardFieldPolicy.literalContentTypes.union(KeyboardFieldPolicy.paymentContentTypes) {
            refuses({ $0.textContentType = content }, content.rawValue)
        }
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

// MARK: - Held, retried and translated dictations (DEC-125)

@MainActor
@Suite("Training Capture: how a dictation left the keyboard")
struct KeyboardTrainingDeliveryTests {
    private let prose = KeyboardFieldTraits(keyboardType: .default, isSecureTextEntry: false, returnKeyType: .default)
    private let password = KeyboardFieldTraits(textContentType: .password, isSecureTextEntry: true)
    private let field = UUID()

    private func decide(
        started: KeyboardFieldTraits?, finished: KeyboardFieldTraits, elsewhere: Bool = false,
        inserted: String?, translates: Bool = false, isSkipped: Bool = false
    ) -> KeyboardTrainingDelivery? {
        .decide(
            started: started, startedIn: field, finished: finished, finishedIn: elsewhere ? UUID() : field,
            inserted: inserted, translates: translates, isSkipped: isSkipped
        )
    }

    @Test("Typed text is kept only from the unchanged field it was said in; a hold on 中 is marked translated")
    func typed() {
        #expect(decide(started: prose, finished: prose, inserted: "Hi.") == .typed("Hi."))
        #expect(decide(started: prose, finished: prose, inserted: "Hi.", translates: true) == .translated("Hi."))
        #expect(decide(started: prose, finished: prose, elsewhere: true, inserted: "Hi.") == nil)
        #expect(decide(started: prose, finished: password, inserted: "Hi.") == nil)
        #expect(decide(started: nil, finished: prose, inserted: "Hi.") == nil)
        #expect(decide(started: prose, finished: prose, inserted: "") == nil)
        #expect(decide(started: prose, finished: prose, inserted: "Hi.", isSkipped: true) == nil)
    }

    @Test("Held text is kept wherever the keyboard is by then, but never to or from a refused field, nor with the tray tapped")
    func held() {
        #expect(decide(started: prose, finished: prose, elsewhere: true, inserted: nil) == .held)
        #expect(decide(started: prose, finished: prose, elsewhere: true, inserted: nil, translates: true) == .held)
        #expect(decide(started: password, finished: prose, elsewhere: true, inserted: nil) == nil)
        #expect(decide(started: prose, finished: password, elsewhere: true, inserted: nil) == nil)
        #expect(decide(started: nil, finished: prose, elsewhere: true, inserted: nil) == nil)
        #expect(decide(started: prose, finished: prose, elsewhere: true, inserted: nil, isSkipped: true) == nil)
    }

    @Test("Only typed text claims it went in as it was, and only it is followed for an outcome")
    func records() {
        let deliveries: [(KeyboardTrainingDelivery, String, String?)] = [
            (.typed("Hi."), "typed", "Hi."), (.translated("Hi."), "translated", "Hi."), (.held, "held", nil), (.retried, "retried", nil),
        ]
        for (delivery, name, inserted) in deliveries {
            var record = TrainingDictationRecord(capturedAt: 1, source: .iosKeyboard, rawText: "hi")
            delivery.write(to: &record)
            #expect(record.delivery == name && record.insertedText == inserted)
            #expect(delivery.followsOutcome == (name == "typed"))
        }
    }

    @Test("A dictation goes into a terminal or a search box as one line, never pressing Return; prose keeps its lines")
    func oneLine() {
        func insert(into field: TestField, style: DictationStyle) -> String {
            let host = AfterwordKeyboardHost(model: KeyboardDictationModel(), target: field)
            #expect(host.insertDictation("git status\n\ngit diff\n", style: style) == field.text)
            return field.text
        }
        for style in [DictationStyle.clean, .verbatim] {
            let terminal = TestField()
            terminal.autocorrectionType = .no
            terminal.autocapitalizationType = UITextAutocapitalizationType.none
            #expect(insert(into: terminal, style: style) == "git status git diff")
            #expect(insert(into: TestField(keyboardType: .webSearch), style: style) == "git status git diff")
            #expect(insert(into: TestField(), style: style) == "git status\n\ngit diff")
        }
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
@Suite("Training Capture: typing filter (everything, DEC-22)")
struct TypingTrainingFilterTests {
    private func filter(random: Double = 0.99, text: String = "") -> (TypingTrainingFilter, () -> [TrainingTypingRecord]) {
        var kept: [TrainingTypingRecord] = []
        let filter = TypingTrainingFilter { kept.append($0) }
        filter.random = { random }
        filter.build = "1.0 (9)"
        filter.fieldText = { TrainingFieldText(before: text, after: "") }
        return (filter, { kept })
    }

    @Test("Each word's decision keeps its taps, the word before, the text the model read and the strip")
    func decisions() throws {
        let (filter, kept) = filter(text: "I said bepow")
        filter.wordDecision(
            typed: "bepow", previous: "said", taps: [CGPoint(x: 1.234, y: 2)],
            decision: .init(replacement: "below", readings: [.init(text: "below", cost: 1.111)], literalCost: 9),
            replacement: "below", source: "space", typingLMState: "loaded", layout: "390x260-portrait",
            strip: ["below", "bepow", "blow"], segment: "SEG"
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
        #expect(records[0].previous == "said")
        #expect(records[0].context == "I said bepow")
        #expect(records[0].strip == ["below", "bepow", "blow"])
        #expect(records[0].build == "1.0 (9)" && records[0].segment == "SEG")
    }

    @Test("Every ordinary word is kept, digits, addresses, links and passwords too")
    func everything() {
        let (filter, kept) = filter(random: 0.5)
        for word in ["hello", "4155550100", "me@example.com", "https://a.b/c", "hunter2!", "two words"] {
            filter.wordDecision(typed: word, taps: nil, decision: nil, replacement: nil, source: "space", typingLMState: "off", layout: nil)
        }
        #expect(kept().map(\.typed) == ["hello", "4155550100", "me@example.com", "https://a.b/c", "hunter2!", "two words"])
        #expect(kept().allSatisfy { $0.reason == "plain" })
        #expect(TrainingCapture.typingSampleRate == 1)
    }

    @Test("Corrections keep both words whole; undos, hand fixes and kept typed words are labelled")
    func corrections() throws {
        let (filter, kept) = filter()
        filter.edit("autocorrect", [
            TypingLogField("from", .string("teh")), TypingLogField("to", .string("the")),
            TypingLogField("lm_delta", .number(1.234, places: 2)),
            TypingLogField("posture", .string("portrait")), TypingLogField("isSplitLayout", .bool(false)),
        ], layout: nil)
        filter.edit("autocorrect_undo", [TypingLogField("deleted", .string("the")), TypingLogField("inserted", .string("teh")), TypingLogField("revertedVia", .string("retype"))], layout: nil)
        filter.edit("autocorrect_handfix", [
            TypingLogField("deleted", .string("subpart")), TypingLogField("inserted", .string("subpar")), TypingLogField("original", .string("subparr")),
        ], layout: nil)
        filter.edit("kept_typed", [TypingLogField("text", .string("Incan"))], layout: nil)
        filter.edit("suggestion", [
            TypingLogField("slot", .int(1)), TypingLogField("text", .string("their")), TypingLogField("deleted", .string("thier")),
            TypingLogField("candidates", .array([.object([TypingLogField("text", .string("their")), TypingLogField("auto", .bool(true))])])),
        ], layout: nil)
        filter.edit("delete", [TypingLogField("deleted", .string("x"))], layout: nil)
        let records = kept()
        #expect(records.map(\.op) == ["autocorrect", "autocorrect_undo", "autocorrect_handfix", "kept_typed", "suggestion"])
        #expect(records[0].from == "teh" && records[0].to == "the" && records[0].lmDelta == 1.23)
        #expect(records[1].from == "the" && records[1].to == "teh" && records[1].source == "retype")
        #expect(records[2].from == "subpart" && records[2].to == "subpar" && records[2].original == "subparr")
        #expect(records[3].from == "Incan" && records[3].to == "Incan")
        #expect(records[4].slot == 1 && records[4].candidates == ["their"])
    }

    @Test("A word erased and typed differently is a retype, naming what was typed before an autocorrection")
    func retypes() {
        let (filter, kept) = filter()
        filter.edit("autocorrect", [TypingLogField("from", .string("subparr")), TypingLogField("to", .string("subpart"))], layout: nil)
        filter.willErase(word: "subpart")
        filter.willErase(word: "subpar")
        filter.didFinish(word: "subpar", layout: nil, segment: nil)
        filter.willErase(word: "cat")
        filter.didFinish(word: "Cat", layout: nil, segment: nil)
        let retypes = kept().filter { $0.op == "retyped" }
        #expect(retypes.count == 1)
        #expect(retypes.first?.from == "subpart" && retypes.first?.to == "subpar" && retypes.first?.original == "subparr")
        // Retyped, so not still in the field when it was left.
        filter.fieldLeft(text: TrainingFieldText(before: "it is subpar", after: ""))
        #expect(!kept().contains { $0.op == "autocorrect_kept" })
        // A word being erased in one field isn't retyped in the next.
        filter.willErase(word: "cat")
        filter.fieldWillChange()
        filter.didFinish(word: "dog", layout: nil, segment: nil)
        #expect(kept().filter { $0.op == "retyped" }.count == 1)
    }

    @Test("A retroactive repair keeps the word it changed, and its undo takes that one off")
    func retroactive() {
        var text = TrainingFieldText(before: "your welcome", after: "")
        var kept: [TrainingTypingRecord] = []
        let filter = TypingTrainingFilter { kept.append($0) }
        filter.fieldText = { text }
        filter.edit("autocorrect", [
            TypingLogField("from", .string("welcome")), TypingLogField("to", .string("welcome")),
            TypingLogField("revised", .strings(["your", "you're"])),
        ], layout: nil)
        #expect(kept.map { "\($0.from ?? "")>\($0.to ?? "") \($0.source ?? "")" } == ["your>you're retroactive"])
        text = TrainingFieldText(before: "you’re welcome ", after: "")
        filter.fieldLeft(text: text)
        #expect(kept.last?.op == "autocorrect_kept" && kept.last?.to == "you're")
        // Undone: not confirmed.
        filter.edit("autocorrect", [
            TypingLogField("from", .string("ok")), TypingLogField("to", .string("ok")),
            TypingLogField("revised", .strings(["your", "you're"])),
        ], layout: nil)
        filter.edit("autocorrect_undo", [TypingLogField("deleted", .string("you're")), TypingLogField("inserted", .string("your"))], layout: nil)
        filter.fieldLeft(text: TrainingFieldText(before: "you’re welcome your ok ", after: ""))
        #expect(kept.filter { $0.op == "autocorrect_kept" }.count == 1)
    }

    @Test("Two autocorrections to one word: erasing the second for a third word leaves the first kept")
    func secondOfTwo() {
        var text = TrainingFieldText(before: "teh", after: "")
        var kept: [TrainingTypingRecord] = []
        let filter = TypingTrainingFilter { kept.append($0) }
        filter.fieldText = { text }
        filter.edit("autocorrect", [TypingLogField("from", .string("teh")), TypingLogField("to", .string("the"))], layout: nil)
        text = TrainingFieldText(before: "the cat and teh", after: "")
        filter.edit("autocorrect", [TypingLogField("from", .string("teh")), TypingLogField("to", .string("the"))], layout: nil)
        filter.willErase(word: "the")
        filter.didFinish(word: "tea", layout: nil, segment: nil)
        filter.edit("autocorrect_handfix", [
            TypingLogField("deleted", .string("the")), TypingLogField("inserted", .string("tea")), TypingLogField("original", .string("teh")),
        ], layout: nil)
        filter.fieldLeft(text: TrainingFieldText(before: "the cat and tea ", after: ""))
        #expect(kept.filter { $0.op == "autocorrect_kept" }.count == 1)
    }

    @Test("Autocorrections still in the field when it is left are confirmed kept; undone ones are not")
    func keptAtTheEnd() {
        var text = TrainingFieldText(before: "the cat sat on teh", after: "")
        var kept: [TrainingTypingRecord] = []
        let filter = TypingTrainingFilter { kept.append($0) }
        filter.fieldText = { text }
        filter.edit("autocorrect", [TypingLogField("from", .string("teh")), TypingLogField("to", .string("the"))], layout: nil)
        text = TrainingFieldText(before: "the cat sat on the mst", after: "")
        filter.edit("autocorrect", [TypingLogField("from", .string("mst")), TypingLogField("to", .string("mat"))], layout: nil)
        filter.edit("autocorrect_undo", [TypingLogField("deleted", .string("mat")), TypingLogField("inserted", .string("mst"))], layout: nil)
        filter.fieldLeft(text: TrainingFieldText(before: "the cat sat on the mst.", after: ""))
        let confirmed = kept.filter { $0.op == "autocorrect_kept" }
        #expect(confirmed.map(\.from) == ["teh"])
        #expect(confirmed.first?.to == "the")
        // Erased some other way: not there once more than before, so not confirmed.
        text = TrainingFieldText(before: "go to teh", after: "")
        filter.edit("autocorrect", [TypingLogField("from", .string("teh")), TypingLogField("to", .string("the"))], layout: nil)
        filter.fieldLeft(text: TrainingFieldText(before: "go to it", after: ""))
        #expect(kept.filter { $0.op == "autocorrect_kept" }.count == 1)
        #expect(TypingTrainingFilter.occurrences(of: "the", in: TrainingFieldText(before: "The theme, the", after: " other")) == 2)
        // The keys write a curly apostrophe for a contraction logged with a straight one.
        #expect(TypingTrainingFilter.occurrences(of: "don't", in: TrainingFieldText(before: "i don’t know", after: "")) == 1)
    }
}

// MARK: - Keystroke recorder

@MainActor
@Suite("Training Capture: keystroke recorder (DEC-22)")
struct TypingKeystrokeRecorderTests {
    private final class Clock {
        var time: TimeInterval = 1_000
        var text = TrainingFieldText(before: "", after: "")
    }

    private func recorder() -> (TypingKeystrokeRecorder, Clock, () -> [TrainingKeystrokeRecord], () -> [TrainingFieldText?]) {
        let clock = Clock()
        var kept: [TrainingKeystrokeRecord] = []
        var left: [TrainingFieldText?] = []
        let recorder = TypingKeystrokeRecorder { kept.append($0) }
        recorder.uptime = { clock.time }
        recorder.now = { Date(timeIntervalSince1970: 1_765_560_000 + clock.time) }
        recorder.fieldText = { clock.text }
        recorder.field = .init(traits: ["keyboardType": .number(0)], document: "DOC")
        recorder.onLeft = { left.append($0) }
        return (recorder, clock, { kept }, { left })
    }

    private func type(_ recorder: TypingKeystrokeRecorder, _ clock: Clock, _ text: String) {
        for character in text {
            clock.time += 0.12
            recorder.record(["kind": "touch", "phase": "began", "id": 1, "x": 10.5, "y": 20.25, "key": String(character)])
            clock.text.before = (clock.text.before ?? "") + String(character)
            recorder.record(["kind": "edit", "op": "insert", "inserted": String(character), "src": "key"])
        }
    }

    @Test("Every event goes into a stretch with the field's text; Return ends it with the text as sent")
    func returnEnds() throws {
        let (recorder, clock, kept, left) = recorder()
        recorder.record(["kind": "layout", "width": 402, "keys": [["k": "a", "f": [1, 2, 3, 4]]]])
        clock.text = TrainingFieldText(before: "Re: ", after: "")
        type(recorder, clock, "hi")
        recorder.record(["kind": "word_decision", "typed": "hi", "src": "space"])
        // Return is logged as it goes in; then the app clears the field to send it.
        recorder.record(["kind": "edit", "op": "return"])
        clock.text = TrainingFieldText(before: "", after: "")
        recorder.fieldTextDidChange()
        let record = try #require(kept().first)
        #expect(kept().count == 1)
        #expect(record.endedBy == "return")
        #expect(record.start?.before == "Re: ")
        #expect(record.end?.before == "Re: hi")
        #expect(left().last??.before == "Re: hi")
        #expect(record.field?["keyboardType"] == .number(0) && record.document == "DOC")
        #expect(record.events.first?["kind"]?.string == "layout")
        #expect(record.events.filter { $0["kind"]?.string == "touch" }.count == 2)
        #expect(record.events.first(where: { $0["kind"]?.string == "word_decision" })?["ctx"]?.string == "Re: hi")
        // The stretch began at the first tap (the key map alone starts none), 120 ms before Return.
        #expect(record.events.last?["op"]?.string == "return" && record.events.last?["dt"]?.number == 120)
        #expect(record.build == KeyboardTrainingHooks.build)
    }

    @Test("A long pause starts a new stretch, which repeats the key map; another field and hiding end one")
    func pausesFieldsAndHiding() throws {
        let (recorder, clock, kept, left) = recorder()
        recorder.record(["kind": "layout", "width": 402])
        type(recorder, clock, "ab")
        clock.time += TypingKeystrokeRecorder.idleSeconds + 1
        type(recorder, clock, "c")
        #expect(kept().map(\.endedBy) == ["idle"])
        recorder.end("field")
        #expect(kept().map(\.endedBy) == ["idle", "field"])
        #expect(kept()[1].events.first?["kind"]?.string == "layout" && kept()[1].events.first?["repeated"] == .bool(true))
        #expect(kept()[1].segment == 1 && kept()[1].session == kept()[0].session)
        #expect(left().count == 1)
        type(recorder, clock, "d")
        recorder.end("hide")
        #expect(kept().last?.endedBy == "hide")
        #expect(left().count == 2)
    }

    @Test("Showing a field, its key map or its strip starts no stretch; the first tap does")
    func onlyTypingStarts() {
        let (recorder, clock, kept, _) = recorder()
        recorder.record(["kind": "layout", "width": 402])
        recorder.record(["kind": "suggestions", "items": []])
        recorder.end("hide")
        #expect(kept().isEmpty)
        type(recorder, clock, "a")
        recorder.end("hide")
        #expect(kept().count == 1)
        #expect(kept().first?.events.map { $0["kind"]?.string } == ["layout", "touch", "edit"])
    }

    @Test("Changes the app makes to the field are noted in the stretch; the keys' own are not repeated")
    func fieldChanges() throws {
        let (recorder, clock, kept, _) = recorder()
        type(recorder, clock, "ok")
        recorder.fieldTextDidChange()
        clock.text = TrainingFieldText(before: "ok", after: " more", selected: nil)
        recorder.fieldTextDidChange()
        recorder.end("hide")
        let texts = try #require(kept().first).events.filter { $0["kind"]?.string == "text" }
        #expect(texts.count == 1)
        #expect(texts.first?["after"]?.string == " more")
    }

    @Test("A stretch ends at its event limit")
    func eventLimit() {
        let (recorder, clock, kept, _) = recorder()
        for _ in 0..<(TypingKeystrokeRecorder.maxEvents + 1) {
            clock.time += 0.01
            recorder.record(["kind": "touch", "phase": "ended", "id": 1])
        }
        #expect(kept().map(\.endedBy) == ["length"])
        #expect(kept().first?.events.count == TypingKeystrokeRecorder.maxEvents)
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

    @Test("Another field's text is never read; an ambiguous field reports unknown")
    func otherFieldsAndUnknown() {
        let document = UUID()
        let (tracker, reported) = tracker()
        tracker.track(id: "A", capturedAt: 990, inserted: "hello", before: "Hi ", after: "", document: document)
        tracker.observe(before: "something else", after: "", selected: nil, document: UUID())
        tracker.observe(before: "Hi hello", after: "", selected: "hello", document: document)
        tracker.finish(trigger: "document")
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
        tracker.noteUndo()  // takes back the one not kept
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
