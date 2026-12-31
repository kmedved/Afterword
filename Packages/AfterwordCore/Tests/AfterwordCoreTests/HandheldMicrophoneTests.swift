#if !AFTERWORD_DISTRIBUTION
import Foundation
import Testing
@testable import AfterwordCore

@Suite("Handheld microphone")
struct HandheldMicrophoneTests {
    private static let id = UUID()

    private static func opening(kind: String = "dictation", v: Int = 1) -> Data {
        Data(#"{"v":\#(v),"token":"secret","id":"\#(id.uuidString)","kind":"\#(kind)","startedAt":1766900000000,"ageMs":300.5}"#.utf8) + [0x0A]
    }

    private static func block(_ pcm: Data) -> Data {
        withUnsafeBytes(of: UInt32(pcm.count).bigEndian) { Data($0) } + pcm
    }

    /// The same events come out whether the bytes arrive together or one at a time.
    @Test func parsesARecordingHoweverItArrives() throws {
        let pcm = Data([0x00, 0x80, 0xFF, 0x7F, 0x0A, 0x7B])
        let wire = Self.opening() + Self.block(pcm) + Self.block(pcm.prefix(2)) + Self.block(Data())
            + Data(#"{"bytes":8,"sha256":"ab","afterReadyMs":-40}"#.utf8) + [0x0A]
        let whole = try { var parser = HandheldStreamParser(); return try parser.feed(wire) }()
        var parser = HandheldStreamParser()
        let trickled = try wire.flatMap { try parser.feed(Data([$0])) }
        #expect(whole == trickled)
        #expect(whole.count == 4)
        guard case .begin(let recording) = whole[0] else { Issue.record("no opening line"); return }
        #expect(recording.id == Self.id)
        #expect(recording.kind == .dictation)
        #expect(recording.ageMs == 300.5)
        #expect(recording.live == nil)
        #expect(recording.sendToT3 == nil)
        #expect(whole[1] == .audio(pcm))
        #expect(whole[3] == .end(HandheldEnd(bytes: 8, sha256: "ab", afterReadyMs: -40)))
    }

    @Test func recognizesFinishedOfflineRecordings() throws {
        var parser = HandheldStreamParser()
        let opening = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"dictation","startedAt":1,"ageMs":500,"live":false}"#.utf8)
        guard case .begin(let recording)? = try parser.feed(opening + [0x0A]).first else {
            Issue.record("no recording")
            return
        }
        #expect(recording.live == false)
    }

    @Test func photoBlocksCanHaveOddLengthsAndCannotSubmit() throws {
        var parser = HandheldStreamParser()
        let bytes = Data([0xff, 0xd8, 0xff])
        let events = try parser.feed(Self.opening(kind: "photo") + Self.block(bytes))
        guard case .begin(let header)? = events.first else { Issue.record("missing photo"); return }
        #expect(header.kind == .photo)
        #expect(events.last == .audio(bytes))
        #expect(HandheldReply.photo(.attached).failureCode(hold: false) == nil)
        #expect(HandheldReply.photo(.unconfirmed).failureCode(hold: false) == "photo-unconfirmed")
        let receipt = try #require(JSONSerialization.jsonObject(with: HandheldReply.photo(.attached).encodeLine()) as? [String: String])
        #expect(receipt == ["result": "photo", "state": "attached"])
    }

    @Test func copyingIsDistinctFromTyping() throws {
        var parser = HandheldStreamParser()
        guard case .begin(let recording)? = try parser.feed(Self.opening(kind: "copy")).first else {
            Issue.record("no recording")
            return
        }
        #expect(recording.kind == .copy)
        #expect(String(decoding: HandheldReply.result(.copied).encodeLine(), as: UTF8.self) == "{\"result\":\"copied\"}\n")
    }

    @Test func pmReviewAndConfirmationAreDistinctFromCursorSubmission() throws {
        for kind in ["pm", "pmList", "pmSend", "pmStatus"] {
            var parser = HandheldStreamParser()
            let request = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"\#(kind)","pmKey":"project","startedAt":1,"ageMs":0}"#.utf8)
            guard case .begin(let recording)? = try parser.feed(request + [10]).first else {
                Issue.record("Missing PM request")
                return
            }
            #expect(recording.kind.rawValue == kind)
            #expect(recording.pmKey == "project")
            #expect(recording.sendToT3 == nil)
        }
        let text = "First line\nThen \"send\""
        let encoded = HandheldReply.result(.pmDraft(text)).encodeLine()
        let decoded = try JSONDecoder().decode([String: String].self, from: encoded)
        #expect(decoded == ["result": "pmDraft", "detail": text])
        let receipt = HandheldReply.pm(state: "accepted", targets: []).encodeLine()
        #expect(String(decoding: receipt, as: UTF8.self).contains("pmReceipt"))
    }

    @Test func aDraftOfferAndItsButtonConfirmationAreSeparate() throws {
        var parser = HandheldStreamParser()
        let start = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"dictation","startedAt":1,"ageMs":160,"live":true,"offerSend":true}"#.utf8)
        guard case .begin(let request)? = try parser.feed(start + [0x0A]).first else {
            Issue.record("no request")
            return
        }
        #expect(request.offerSend == true)
        #expect(request.sendToT3 != true)
        #expect(String(decoding: HandheldReply.typedDraft(app: "T3 Tabs").encodeLine(), as: UTF8.self).contains(#""canSend":true"#))
        for kind in ["sendDraft", "pmBack", "pmHidden", "pmTimeout"] {
            var command = HandheldStreamParser()
            guard case .begin(let receipt)? = try command.feed(Self.opening(kind: kind)).first else {
                Issue.record("no control request")
                return
            }
            #expect(receipt.kind.rawValue == kind && receipt.id == request.id)
        }
    }

    #if os(macOS)
    @Test func nativeChatOptsIntoSeparateRecordingAndRecognizesDraftOnly() throws {
        func answer(_ fields: String) throws -> HandheldPMBridge.Answer {
            let json = #"{"id":"\#(Self.id.uuidString)",\#(fields)}"#
            return try JSONDecoder().decode(HandheldPMBridge.Answer.self, from: Data(json.utf8))
        }
        let old = try answer(#""state":"ready","before":"","after":"""#)
        let current = try answer(#""state":"ready","before":"","after":"","separateSpeech":true"#)
        let receipt = try answer(#""state":"inserted","reason":"recording""#)
        #expect(old.separateSpeech == nil)
        #expect(current.separateSpeech == true)
        #expect(receipt.state == "inserted" && receipt.reason == "recording")
    }
    #endif

    @Test func earlyRefusalOnlyAppliesToCapableLiveCursorDictation() throws {
        var parser = HandheldStreamParser()
        let line = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"dictation","startedAt":1,"ageMs":350,"live":true,"earlyBlock":true}"#.utf8)
        guard case .begin(var recording)? = try parser.feed(line + [10]).first else {
            Issue.record("missing live request")
            return
        }
        #expect(recording.canRefuseLiveInput)
        recording.earlyBlock = nil
        #expect(!recording.canRefuseLiveInput)
        recording.earlyBlock = true
        recording.live = false
        #expect(!recording.canRefuseLiveInput)
        recording.live = true
        recording.ageMs = 1_501
        #expect(!recording.canRefuseLiveInput)
        recording.ageMs = 350
        for kind in [HandheldRecording.Kind.copy, .note, .pm] {
            recording.kind = kind
            #expect(!recording.canRefuseLiveInput)
        }
        #expect(String(decoding: HandheldReply.result(.blocked).encodeLine(), as: UTF8.self) == "{\"result\":\"blocked\"}\n")
    }

    @Test func t3SubmissionIsExplicitAndHasADistinctReceipt() throws {
        var parser = HandheldStreamParser()
        let opening = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"dictation","startedAt":1,"ageMs":350,"live":true,"sendToT3":true}"#.utf8)
        guard case .begin(let recording)? = try parser.feed(opening + [0x0A]).first else {
            Issue.record("no recording")
            return
        }
        #expect(recording.sendToT3 == true)
        var end = HandheldEnd(bytes: 12_160, sha256: "ab", afterReadyMs: -22, releaseToEndMs: 207, readyWaitMs: 22)
        #expect(end.acceptsRelease(of: recording, paired: true, elapsed: 0.227))
        #expect(!end.acceptsRelease(of: recording, paired: false, elapsed: 0.227))
        #expect(!end.acceptsRelease(of: recording, paired: true, elapsed: 1.1))
        var other = recording
        other.live = false
        #expect(!end.acceptsRelease(of: other, paired: true, elapsed: 0.227))
        other.live = true
        other.sendToT3 = false
        #expect(!end.acceptsRelease(of: other, paired: true, elapsed: 0.227))
        end.afterReadyMs = -3_600_000
        #expect(!end.acceptsRelease(of: recording, paired: true, elapsed: 0.227))
        #expect(String(decoding: HandheldReply.result(.submitted(confirmed: true)).encodeLine(), as: UTF8.self)
            == "{\"result\":\"sent\"}\n")
        #expect(String(decoding: HandheldReply.result(.submitted(confirmed: false)).encodeLine(), as: UTF8.self)
            == "{\"result\":\"unconfirmed\"}\n")
    }

    @Test func refusesWhatIsNotTheProtocol() {
        for wire in [
            Self.opening(v: 2), Self.opening(kind: "video"), Data("GET / HTTP/1.1\r\n".utf8),
            Data(repeating: 0x41, count: HandheldProtocol.maxLineBytes + 1),
            Self.opening() + [0, 0, 0, 3], Self.opening() + [0x7F, 0, 0, 0],
        ] {
            var parser = HandheldStreamParser()
            #expect(throws: HandheldStreamParser.Failure.self) { try parser.feed(wire) }
        }
    }

    @Test func failedReceiptsNeverReportContentOrSuccessfulDrafts() throws {
        #expect(HandheldReply.typedDraft(app: "private").failureCode(hold: false) == nil)
        #expect(HandheldReply.typedDraft(app: "private").failureCode(hold: true) == "draftOnly")
        #expect(HandheldReply.result(.inserted(app: "T3 Tabs")).failureCode(hold: true) == "draftOnly")
        let atCursor = HandheldReply.result(.cursorInserted(app: "TextEdit"))
        #expect(atCursor.failureCode(hold: true) == nil)
        #expect(String(decoding: atCursor.encodeLine(), as: UTF8.self)
            == #"{"cursorOnly":true,"detail":"TextEdit","result":"inserted"}"# + "\n")
        #expect(HandheldReply.result(.pmDraft("private")).failureCode(hold: true) == nil)
        #expect(HandheldReply.result(.submitted(confirmed: true)).failureCode(hold: true) == nil)
        #expect(HandheldReply.result(.submitted(confirmed: false)).failureCode(hold: true) == "unconfirmed")
        #expect(HandheldReply.result(.failed(why: "private")).failureCode(hold: false) == "processingFailed")
        #expect(HandheldReply.result(.kept(why: "private")).failureCode(hold: true) == "notInserted")
        #expect(HandheldReply.result(.kept(why: "Another control is open in T3 — private")).failureCode(hold: true) == "otherControl")
        var parser = HandheldStreamParser()
        let wire = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"incident","startedAt":1,"ageMs":0,"deviceFault":"connection"}"#.utf8)
        guard case .begin(let report)? = try parser.feed(wire + [10]).first else {
            Issue.record("no incident")
            return
        }
        #expect(report.kind == .incident && report.deviceFault == .connection)
    }

    @Test func pocketReadsAndPicksReferToTheDisplayedCard() throws {
        let wire = Data(#"{"v":1,"token":"paired","id":"\#(Self.id.uuidString)","kind":"pmSend","startedAt":1,"ageMs":0,"pmKey":"k","pageID":"\#(Self.id.uuidString)","option":0}"#.utf8)
        var parser = HandheldStreamParser()
        guard case .begin(let selection)? = try parser.feed(wire + [10]).first else {
            Issue.record("No selection")
            return
        }
        #expect(selection.option == 0 && selection.pageID == Self.id && selection.pmKey == "k")
        let line = #"{"key":"k","title":"Desk","mac":"Studio","state":"ready","label":"DEC-4","text":"Which color?","options":["Red","Orange"],"pick":"Orange"}"#
        let card = try JSONDecoder().decode(HandheldPMCard.self, from: Data(line.utf8))
        let answer = HandheldReply.pocket(state: "ready", cards: [card], next: nil, partial: false)
        let reply = try #require(JSONSerialization.jsonObject(with: answer.encodeLine()) as? [String: Any])
        #expect(reply["result"] as? String == "pmReceipt")
        #expect((reply["cards"] as? [[String: Any]])?.first?["options"] as? [String] == ["Red", "Orange"])
        #expect(answer.failureCode(hold: false) == nil)
        #expect(card.spokenParts.joined().contains("Recommended. Orange"))
        #expect(HandheldReply.speech(bytes: 100, more: false).failureCode(hold: false) == nil)
    }

    @Test func grokReadsOnlyTheReplyToTheTaggedR1Question() {
        let id = Self.id
        let old = ["You", "Old question", "2:15 PM", "Grok Bot", "Earlier answer", "2:16 PM"]
        let pending = old + ["You", HandheldGrok.tag(id) + " Same question?", "2:17 PM"]
        #expect(HandheldGrok.main.reply(id, in: old).state == "checking")
        #expect(HandheldGrok.main.reply(id, in: pending).state == "waiting")
        #expect(!HandheldGrok.main.reply(id, in: pending + old).text.contains("Earlier answer"))
        let answered = pending + ["Grok Bot", "Rabbit", "connected.", "2:18 PM"] + old
        let card = HandheldGrok.main.reply(id, in: answered)
        #expect(card.state == "ready" && card.text == "Rabbit connected.")
        #expect(card.spokenParts == ["Rabbit connected."])
    }

    @Test func grokUsesTheChosenBotsNameForBothDeliveryAndReadBack() throws {
        let bot = try #require(HandheldGrok(sidebarLabel: "Tutor, Unread activity"))
        #expect(bot == HandheldGrok(sidebarLabel: "Tutor"))
        #expect(bot != HandheldGrok.main)
        #expect(HandheldGrok(sidebarLabel: "Grok Bot, Main Bot, Unread activity") == .main)
        let turn = ["You", HandheldGrok.tag(Self.id) + " Question", "2:15 PM"]
        let lines = turn + ["Tutor", "One answer.", "2:16 PM", "Tutor", "Another part.", "2:16 PM"]
        let reply = bot.reply(Self.id, in: lines)
        #expect(reply.key == bot.invitation.key && reply.title == "Tutor")
        #expect(reply.text == "One answer.\n\nAnother part.")
        #expect(HandheldGrok.main.reply(Self.id, in: lines).state == "waiting")
        #expect(bot.reply(Self.id, in: turn + ["Grok Bot", "Other chat.", "2:16 PM"]).state == "waiting")
    }

    @Test func grokKeepsAdjacentPartsOfTheAnswerAndDropsALaterUpdate() {
        let id = Self.id
        let lines = ["You", HandheldGrok.tag(id) + " Question", "2:41 PM",
                     "Grok Bot", "First.", "2:42 PM", "Grok Bot", "Second.", "2:42 PM",
                     "Grok Bot", "Unrelated update", "4:10 PM"]
        #expect(HandheldGrok.main.reply(id, in: lines).text == "First.\n\nSecond.")
    }

    @Test func skydiveReportsAnUnsentDraftButNotAnIntentionalStop() {
        let skydive = HandheldPanel.skydive.rawValue
        let stopped = HandheldReply.pm(state: "stopped", targets: [])
        #expect(stopped.failureCode(hold: false, pmKey: skydive) == nil)
        #expect(stopped.failureCode(hold: false, pmKey: "project") == "pm-stopped")
        let draft = HandheldReply.pm(state: "drafted", targets: [])
        #expect(draft.failureCode(hold: false, pmKey: skydive) == "pm-drafted")
    }

    @Test func onlyAnExplicitSkydiveTabReadRequestsOpening() throws {
        var request = try JSONDecoder().decode(HandheldRecording.self, from: Self.opening(kind: "pmReply"))
        request.pmKey = HandheldPanel.skydive.rawValue
        #expect(!request.requestsSkydiveOpen)
        request.openSkydive = true
        #expect(request.requestsSkydiveOpen)
        request.pageID = Self.id
        #expect(!request.requestsSkydiveOpen)
        request.pageID = nil
        request.replyTo = Self.id
        #expect(!request.requestsSkydiveOpen)
        request.replyTo = nil
        request.kind = .pmSend
        #expect(!request.requestsSkydiveOpen)
        request.kind = .pmReply
        request.pmKey = HandheldPanel.dot.rawValue
        #expect(!request.requestsSkydiveOpen)
    }

    @Test func skydiveReservesStopForAnActiveTaskAndHoldsForAnEmptyEditor() {
        typealias State = HandheldPanel.SkydiveState
        #expect(HandheldPanel.delivery("skydive:studio") == "skydive")
        #expect(HandheldPanel.delivery("skydive:other") == nil)
        for state in [State.closed, .typing, .controls, .draft, .active] {
            #expect(state.card.state != "ready")
        }
        for state in [State.closed, .typing, .controls, .draft, .ready] {
            #expect(state.card.options == nil)
        }
        #expect(State.ready.card.state == "ready")
        #expect(State.active.card.options == ["Stop Skydive"])
    }

    @Test func dotReadsOnlyItsOwnQuestionAndWaitsForTheFinishedAnswer() {
        let question = HandheldPanel.Bubble.question(HandheldGrok.tag(Self.id) + " Ask Dot")
        #expect(HandheldPanel.delivery("dot:primary") == "chatgpt-dot")
        #expect(HandheldPanel.delivery("grok:main") == "grok-bot")
        #expect(HandheldPanel.delivery("other") == nil)
        #expect(HandheldPanel.dotReply(Self.id, in: [[.answer("Unrelated")]]).state == "checking")
        #expect(HandheldPanel.dotReply(Self.id, in: [[question, .answer("Partial"), .typing]]).state == "waiting")
        #expect(HandheldPanel.dotReply(Self.id, in: [[question], [.answer("Other")]]).state == "waiting")
        let card = HandheldPanel.dotReply(Self.id, in: [
            [.answer("Earlier"), question, .answer("One"), .answer("Two"), .question("Later"), .answer("Other")]
        ])
        #expect(card.key == "dot:primary" && card.text == "One\n\nTwo")
    }

    @Test func oneNoticeForThreeDifferentFailedPressesUntilFiveQuietMinutes() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var prior: [(UUID, Date, HandheldFailureNotice)] = []
        func add(_ seconds: Double, id: UUID = UUID(), age: Double = 0) -> HandheldFailureNotice? {
            let now = start.addingTimeInterval(seconds)
            let at = now.addingTimeInterval(-age)
            let result = HandheldFailureNotice.classify(recording: id, at: at, now: now, previous: prior)
            if let result { prior.append((id, at, result)) }
            return result
        }
        let first = UUID()
        #expect(add(0, id: first) == .local)
        #expect(add(20, id: first) == .local)
        #expect(add(30) == .local)
        #expect(add(50, age: 360) == nil)
        #expect(add(60) == .alert)
        #expect(add(200) == .grouped)
        #expect(add(400) == .grouped)
        #expect(add(700) == .local)
        #expect(add(800) == .local)
        #expect(add(999) == .alert)
    }

    @Test func samplesAreTheMicrophonesOwn() {
        #expect(HandheldAudio.samples(Data([0x00, 0x80, 0x00, 0x00, 0x00, 0x40])) == [-1, 0, 0.5])
        #expect(HandheldAudio.level([0, 0, 0]) == 0)
        #expect(HandheldAudio.level([1, -1]) == 1)
    }

    @Test func aLateDictationIsTypedOnlyWhileNobodyTouchedTheMac() {
        func delivery(
            _ released: TimeInterval, appSwitch: TimeInterval, input: TimeInterval, launched: TimeInterval = 9_000, locked: Bool = false
        ) -> HandheldDelivery {
            HandheldDelivery(released: released, lastAppSwitch: appSwitch, lastInput: input, launched: launched, isLocked: locked)
        }
        // On time: typing meanwhile doesn't matter, as with the hotkey. Switching apps does.
        #expect(delivery(0.25, appSwitch: 60, input: 0.1) == .insert)
        #expect(delivery(0.25, appSwitch: 0.1, input: 60) == .late)
        // A few seconds late: a click or key could have moved the cursor inside the same app.
        #expect(delivery(3, appSwitch: 60, input: 60) == .insert)
        #expect(delivery(3, appSwitch: 60, input: 2) == .late)
        #expect(delivery(3, appSwitch: 2, input: 60) == .late)
        // Nothing on the screen now was its target.
        #expect(delivery(3_600, appSwitch: 9_000, input: 9_000) == .detached)
        #expect(delivery(0.25, appSwitch: 60, input: 60, locked: true) == .detached)
        // Afterword restarted since: the one before may have typed it already.
        #expect(delivery(6, appSwitch: 60, input: 60, launched: 4) == .detached)
    }

    /// Something spoken before the newest dictation but delivered after it is in the history without becoming Paste Last.
    @Test func aLateDictationGoesBehindNewerOnesInTheHistory() {
        func entry(_ text: String, minutesAgo: Double) -> DictationHistoryEntry {
            DictationHistoryEntry(
                createdAt: Date(timeIntervalSinceNow: -minutesAgo * 60), text: text, rawText: text, engineID: "test", model: nil,
                style: .clean, appBundleID: nil, appName: nil, audioDurationMs: 1_000, insertion: .notInserted, timings: DictationStageTimings()
            )
        }
        var history = DictationHistory(entries: [entry("newest", minutesAgo: 1), entry("oldest", minutesAgo: 60)])
        history.add(entry("late", minutesAgo: 30), now: Date(), retention: 86_400, isNewest: false)
        #expect(history.entries.map(\.text) == ["newest", "late", "oldest"])
        #expect(history.last?.text == "newest")
    }

    @Test func aHoldKeepsTheExistingDraftAndInsertsOnlyAtTheOriginalCaret() throws {
        let empty = try #require(HandheldDraft(text: "", selection: nil))
        #expect(empty.inserting("Hello") == "Hello")
        let plus = try #require(HandheldDraft(text: "+", selection: NSRange(location: 1, length: 0)))
        #expect(plus.inserting(" One more") == "+ One more")

        let pasted = "Notes 🐇\nhttps://example.org/1+2\n"
        let original = pasted + "Keep this ending"
        let caret = NSRange(location: pasted.utf16.count, length: 0)
        let draft = try #require(HandheldDraft(text: original, selection: caret))
        #expect(draft.inserting("Check this. ") == pasted + "Check this. Keep this ending")
        let words = "Check this. "
        let after = NSRange(location: caret.location + words.utf16.count, length: 0)
        let typed = draft.inserting(words)
        #expect(draft.matchesInsertion(words, current: HandheldDraft(text: typed, selection: after)))
        #expect(!draft.matchesInsertion(words, current: HandheldDraft(text: typed, selection: caret)))
        #expect(!draft.matchesInsertion(words, current: HandheldDraft(text: typed + "!", selection: after)))
        #expect(!draft.matchesInsertion(words, current: nil))
        #expect(draft != HandheldDraft(text: original + "!", selection: caret))
        #expect(draft != HandheldDraft(text: original, selection: NSRange(location: 0, length: 0)))
        #expect(HandheldDraft(text: original, selection: NSRange(location: 0, length: 5)) == nil)
        #expect(HandheldDraft(text: original, selection: nil) == nil)
    }

    @Test func aFirstPasteReplacesAnEmptyEditorLineButNeverOtherText() throws {
        let words = "Testing the double click, does this come through?"
        let end = NSRange(location: words.utf16.count, length: 0)
        let actual = try #require(HandheldDraft(text: words, selection: end))
        let start = NSRange(location: 0, length: 0)
        for blank in ["", "\n", "\r\n"] {
            let draft = try #require(HandheldDraft(text: blank, selection: start))
            #expect(draft.matchesInsertion(words, current: actual))
            #expect(!draft.matchesInsertion(words, current: HandheldDraft(text: words, selection: start)))
            #expect(!draft.matchesInsertion(words, current: HandheldDraft(text: words + "!", selection: end)))
        }
        for prefix in [" ", "\n\n", "+", "Pasted text\n"] {
            let draft = try #require(HandheldDraft(text: prefix, selection: start))
            #expect(!draft.matchesInsertion(words, current: actual))
        }
    }

    @Test func aHoldDistinguishesIdleComposerActionsFromRealSendButtons() throws {
        let empty = try #require(HandheldDraft(text: "", selection: nil))
        let typed = try #require(HandheldDraft(text: "+", selection: NSRange(location: 1, length: 0)))
        for idle in ["Stop generation", "Resume thread"] {
            #expect(empty.canStartSend(controls: [("Start voice input", true), (idle, true)]))
            #expect(!HandheldDraft.sendActions.contains(idle))
        }
        for send in ["Submit message", "Queue message", "Steer message", "Compact and send"] {
            #expect(empty.canStartSend(controls: [(send, false)]))
            #expect(!empty.canStartSend(controls: [(send, true)]))
            #expect(typed.canStartSend(controls: [(send, true)]))
        }
        #expect(!typed.canStartSend(controls: [("Submit message", true), ("Queue message", true)]))
        #expect(!typed.canStartSend(controls: [("Resume thread", true)]))
        #expect(!empty.canStartSend(controls: [("Update queued message", false)]))
        #expect(!empty.canStartSend(controls: [("Submit answers", false)]))
    }

    @Test func aT3HoldUsesOneCaretForSpacingAndForSendVerification() throws {
        let words = "Test does this work now?"
        for prefix in ["+", "+ "] {
            let end = NSRange(location: prefix.utf16.count, length: 0)
            let draft = try #require(HandheldDraft(text: prefix, selection: end))
            let context = draft.context
            let insertion = DictationFormatter.insertionText(for: words, before: context.before, after: context.after)
            #expect(draft.inserting(insertion) == "+ Test does this work now?")
            #expect(!insertion.hasSuffix(" "))
        }

        let prefix = "🐇\nRead"
        let middle = try #require(HandheldDraft(
            text: prefix + "today", selection: NSRange(location: prefix.utf16.count, length: 0)
        ))
        let context = middle.context
        let insertion = DictationFormatter.insertionText(for: "this", before: context.before, after: context.after)
        #expect(middle.inserting(insertion) == "🐇\nRead this today")
    }

    @Test func onlyThePairedTokenGetsIn() throws {
        // printf secret | shasum -a 256
        let hash = "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("handheld-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"devices":[{"name":"Rabbit R1","tokenSHA256":"\#(hash)"},{"name":"Blank","tokenSHA256":""}]}"#.utf8).write(to: url)
        let devices = HandheldDevices.load(from: url)
        #expect(devices.device(token: "secret")?.name == "Rabbit R1")
        #expect(devices.device(token: "") == nil)
        #expect(devices.device(token: hash) == nil)
        #expect(HandheldDevices.load(from: url.appendingPathExtension("missing")).devices.isEmpty)
    }

    @Test func onlyTheTailnetGetsAsFarAsTheToken() {
        #expect(HandheldPeer.isAllowed(ipv4: [100, 64, 0, 1]))
        #expect(HandheldPeer.isAllowed(ipv4: [100, 127, 255, 254]))
        #expect(HandheldPeer.isAllowed(ipv4: [127, 0, 0, 1]))
        #expect(!HandheldPeer.isAllowed(ipv4: [100, 128, 0, 1]))
        #expect(!HandheldPeer.isAllowed(ipv4: [192, 168, 50, 9]))
        let mapped = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF]
        #expect(HandheldPeer.isAllowed(ipv4: [100, 64, 0, 1], allowLoopback: false))
        #expect(!HandheldPeer.isAllowed(ipv4: [127, 0, 0, 1], allowLoopback: false))
        #expect(!HandheldPeer.isAllowed(ipv6: mapped + [127, 0, 0, 1], allowLoopback: false))
        #expect(!HandheldPeer.isAllowed(ipv6: [UInt8](repeating: 0, count: 15) + [1], allowLoopback: false))
        #expect(HandheldPeer.isAllowed(ipv6: mapped + [100, 100, 1, 1]))
        #expect(!HandheldPeer.isAllowed(ipv6: mapped + [10, 0, 0, 1]))
        #expect(HandheldPeer.isAllowed(ipv6: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] + [UInt8](repeating: 1, count: 10)))
        #expect(!HandheldPeer.isAllowed(ipv6: [0xFE, 0x80] + [UInt8](repeating: 0, count: 14)))
    }

    @Test func repliesAreOneLineOfJSON() {
        #expect(String(decoding: HandheldReply.ready(received: 640).encodeLine(), as: UTF8.self) == "{\"ready\":640}\n")
        #expect(String(decoding: HandheldReply.result(.inserted(app: "T3 Code")).encodeLine(), as: UTF8.self)
            == "{\"detail\":\"T3 Code\",\"result\":\"inserted\"}\n")
        #expect(String(decoding: HandheldReply.busy.encodeLine(), as: UTF8.self) == "{\"busy\":true}\n")
    }
}
#endif
