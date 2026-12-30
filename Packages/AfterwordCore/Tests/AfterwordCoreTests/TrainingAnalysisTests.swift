import Foundation
import Testing
@testable import AfterwordCore

private let day: TimeInterval = 86_400
private let now = Date(timeIntervalSince1970: 1_765_560_000) // 2025-12-12T17:20:00Z
private let common: @Sendable (String) -> Bool = { word in
    ["ask", "about", "it", "the", "send", "to", "meet", "at", "cafe", "party", "was", "great", "a", "we", "met", "below", "is",
     "please", "call", "me", "later", "five", "dollars", "costs", "use", "tool", "there", "their", "tomorrow"].contains(word)
}

private func record(
    _ raw: String,
    formatted: String? = nil,
    cleaned: String? = nil,
    inserted: String? = nil,
    engine: String = "cohere-nano",
    cleanupEngine: String? = nil,
    at time: TimeInterval = now.timeIntervalSince1970 - 3_600,
    source: TrainingSource = .iosKeyboard
) -> TrainingDictationRecord {
    var record = TrainingDictationRecord(capturedAt: time, source: source, rawText: raw)
    record.formattedText = formatted
    record.cleanedText = cleaned
    record.insertedText = inserted ?? cleaned ?? formatted ?? raw
    record.actualEngine = engine
    record.cleanupEngine = cleanupEngine
    record.generation = 1
    return record
}

private func outcome(_ record: TrainingDictationRecord, _ kind: TrainingOutcome, final: String? = nil) -> TrainingOutcomeRecord {
    var outcome = TrainingOutcomeRecord(id: record.id, capturedAt: record.capturedAt, observedAt: record.capturedAt + 30, outcome: kind)
    outcome.finalText = final
    return outcome
}

private func refs(_ record: TrainingDictationRecord, _ texts: [String: String]) -> TrainingReferenceTranscripts {
    TrainingReferenceTranscripts(
        id: record.id, capturedAt: record.capturedAt, generation: record.generation, at: record.capturedAt + 60,
        transcripts: texts.sorted { $0.key < $1.key }.map { .init(engine: $0.key, text: $0.value) }
    )
}

private func analyzed(
    _ record: TrainingDictationRecord,
    _ kind: TrainingOutcome?,
    final: String? = nil,
    references: [String: String] = [:],
    device: String = "11111111-2222-3333-4444-555555555555"
) -> TrainingAnalyzedDictation {
    let outcome = kind.map { outcome(record, $0, final: final) }
    let references = references.isEmpty ? nil : refs(record, references)
    return TrainingAnalyzedDictation(
        deviceID: device, record: record, outcome: outcome, references: references,
        attribution: TrainingAttributor.attribute(record, deviceID: device, outcome: outcome, references: references, isCommonWord: common)
    )
}

@Suite("Training Analysis: attribution")
struct TrainingAttributionTests {
    @Test("Tokens keep case and inner punctuation; words are lowercase; hunks carry their context")
    func text() {
        #expect(TrainingText.tokens("Hello, world. Open models.py (now)") == ["Hello", ",", "world", ".", "Open", "models.py", "(", "now", ")"])
        #expect(TrainingText.words("Don’t stop-now, OK?") == ["don't", "stop", "now", "ok"])
        #expect(TrainingText.join(["Hello", ",", "world", "(", "now", ")", "."]) == "Hello, world (now).")
        #expect(TrainingText.distance(["a", "b", "c"], ["a", "x", "c", "d"]) == 2)
        let hunks = TrainingText.hunks(["send", "it", "to", "Bob", "now"], ["send", "it", "to", "Rob", "now"])
        #expect(hunks == [TrainingText.Hunk(before: ["it", "to"], removed: ["Bob"], added: ["Rob"], after: ["now"])])
        #expect(TrainingText.errorRate("meet at the kafe", reference: "meet at the cafe") == 0.25)
    }

    @Test("A case or punctuation edit is formatting; a deleted hesitation or stutter is a cleanup under-edit")
    func formattingAndFillers() {
        let cased = analyzed(record("call me later"), .edited, final: "Call me later.")
        #expect(cased.attribution.spans.map(\.bucket) == [.formatting, .formatting])
        let filler = analyzed(record("um please call me later"), .edited, final: "please call me later")
        #expect(filler.attribution.spans.map(\.bucket) == [.cleanupUnderEdit])
        let stutter = analyzed(record("please call the the tool"), .edited, final: "please call the tool")
        #expect(stutter.attribution.spans.map(\.bucket) == [.cleanupUnderEdit])
    }

    @Test("Words cleanup removed and the user put back are a cleanup over-edit; words formatting changed are formatting")
    func pipelineStages() {
        let over = analyzed(
            record("send it to Bob tomorrow", formatted: "send it to Bob tomorrow", cleaned: "send it tomorrow", cleanupEngine: "fast-local"),
            .edited, final: "send it to Bob tomorrow"
        )
        #expect(over.attribution.spans.map(\.bucket) == [.cleanupOverEdit])
        let formatting = analyzed(record("it costs five dollars", formatted: "it costs $5"), .edited, final: "it costs five dollars")
        #expect(formatting.attribution.spans.map(\.bucket) == [.formatting])
        #expect(formatting.attribution.spans.first?.evidence == "raw")
    }

    @Test("A word the Studio's engine heard right is an ASR miss; a name heard as its sound-alike is a dictionary miss")
    func asrAndSoundAlike() {
        let asr = analyzed(record("meet at the kafe"), .edited, final: "meet at the cafe", references: ["parakeet": "Meet at the cafe."])
        #expect(asr.attribution.spans.map(\.bucket) == [.asrMiss])
        #expect(asr.attribution.spans.first?.evidence == "reference:parakeet")
        #expect(asr.attribution.referenceErrorRates["parakeet"] == 0.25)
        let name = analyzed(record("the after word party was great"), .edited, final: "the Afterword party was great")
        #expect(name.attribution.spans.map(\.bucket) == [.soundAlike])
        let homophone = analyzed(record("we met their tomorrow"), .edited, final: "we met there tomorrow")
        #expect(homophone.attribution.spans.map(\.bucket) == [.asrMiss])
    }

    @Test("Rewording is kept apart and isn't counted as a mistake or toward the words reviewed")
    func rewording() {
        let item = analyzed(record("please call me later"), .edited, final: "please send the quarterly numbers before lunch")
        #expect(item.attribution.spans.map(\.bucket) == [.rewording])
        #expect(item.attribution.errorWords == 0)
        var group = TrainingReportGroup()
        group.add(item)
        group.add(analyzed(record("meet at the kafe"), .edited, final: "meet at the cafe"))
        #expect(group.errorWords == 1 && group.reviewedWords == 5)
    }

    @Test("Cutting the end (or start) of a dictation is rewording, not formatting")
    func cutEnds() {
        let end = analyzed(record("please call me after the meeting"), .edited, final: "please call me")
        #expect(end.attribution.spans.map(\.bucket) == [.rewording])
        #expect(end.attribution.errorWords == 0)
        let endWithPeriod = analyzed(record("please call me after the meeting", formatted: "Please call me after the meeting."), .edited, final: "Please call me.")
        #expect(endWithPeriod.attribution.spans.map(\.bucket) == [.rewording])
        let start = analyzed(record("so anyway as I said please call me"), .edited, final: "please call me")
        #expect(start.attribution.spans.map(\.bucket) == [.rewording])
        #expect(TrainingText.contains(["a", "b", "c"], ["b", "c"], atEnd: true))
        #expect(!TrainingText.contains(["a", "b", "c"], ["a", "b"], atEnd: true))
        #expect(TrainingText.contains(["a", "b", "a"], ["a"]))
        #expect(TrainingText.contains(["a", "b", "a"], ["a"], atEnd: true))
        #expect(!TrainingText.contains(["b", "a"], ["a"], atStart: true))
    }

    @Test("Without an edit, a miss is inferred only when the Studio's independent engines agree with each other and not with it")
    func inferred() {
        let kept = analyzed(record("meet at the kafe"), .unchanged, references: ["parakeet": "meet at the cafe"])
        #expect(kept.attribution.spans.isEmpty)
        let agree = analyzed(record("meat at the calf a"), nil, references: ["cohere-2b": "meet at the cafe", "parakeet": "Meet at the cafe."])
        #expect(agree.attribution.outcome == .unknown)
        #expect(agree.attribution.inferred)
        #expect(agree.attribution.spans.first?.evidence == "references-agree")
        // The engine that made the text isn't independent of itself.
        for engine in [TrainingDictationRecord.macActualEngine(engineID: CohereModelCatalog.engineID, model: CohereModelCatalog.cohere2BID),
                       HubTranscriptionClient.hubCohere2BEngineID] {
            let same = analyzed(record("meat at the calf a", engine: engine, source: .macPushToTalk), nil,
                                references: ["cohere-2b": "meat at the calf a", "parakeet": "meet at the cafe"])
            #expect(same.attribution.inferred, "\(engine)")
            #expect(same.attribution.spans.first?.evidence == "reference:parakeet")
        }
        // Nano is another engine than the Studio's 2B, and so is a bare `cohere` (Mac records made
        // before the model was stored: either one).
        for engine in [TrainingDictationRecord.macActualEngine(engineID: CohereModelCatalog.engineID, model: CohereModelCatalog.cohereNanoID),
                       TrainingDictationRecord.macActualEngine(engineID: CohereModelCatalog.engineID, model: nil)] {
            let other = analyzed(record("meat at the calf a", engine: engine, source: .macPushToTalk), nil,
                                 references: ["cohere-2b": "meet at the cafe", "parakeet": "meet at the cafe"])
            #expect(other.attribution.spans.first?.evidence == "references-agree", "\(engine)")
        }
        #expect(TrainingDictationRecord.macActualEngine(engineID: CohereModelCatalog.engineID, model: nil) == "cohere")
        #expect(TrainingDictationRecord.macActualEngine(engineID: ParakeetModelCatalog.engineID, model: "fluid-speech-pro") == "parakeet")
        let weak = analyzed(record("meet at the cafe now"), .undone, references: ["parakeet": "meet at the cafe"])
        #expect(!weak.attribution.inferred && weak.attribution.spans.isEmpty)
        // A hesitation one engine writes and the other drops is no miss.
        let um = analyzed(record("um hello"), .unchanged, references: ["parakeet": "hello"])
        #expect(um.attribution.spans.isEmpty)
        // A slip the dictionary put right before it was typed never reached the owner.
        let fixed = analyzed(record("meet at the kafe", formatted: "Meet at the cafe."), .unchanged,
                             references: ["cohere-2b": "meet at the cafe", "parakeet": "Meet at the cafe."])
        #expect(fixed.attribution.spans.isEmpty)
        let span = analyzed(record("so meat at the cafe and then the long walk home", formatted: "So meat at the cafe and then the long walk home."), nil,
                            references: ["cohere-2b": "so meet at the cafe and then the long walk home", "parakeet": "so meet at the cafe and then the long walk home"])
        #expect(span.attribution.spans.map(\.expected) == ["meet"])
        // The typed text's own "meet" earlier on doesn't vouch for the one it got wrong.
        let twice = analyzed(record("we meet on friday and meat again on sunday after the long weekend away"), .unchanged,
                             references: ["cohere-2b": "we meet on friday and meet again on sunday after the long weekend away",
                                          "parakeet": "we meet on friday and meet again on sunday after the long weekend away"])
        #expect(twice.attribution.spans.map(\.expected) == ["meet"])
    }
}

@Suite("Training Analysis: HFP telemetry")
struct TrainingHFPTelemetryTests {
    private func hfp(_ raw: String, floor: Double, active: Double, cliff: Double? = -32.4, voice: Bool? = nil) -> TrainingDictationRecord {
        var kept = record(raw)
        kept.levels = TrainingAudioLevels(peakDBFS: -3, rmsDBFS: -25, activeP90DBFS: active, noiseFloorDBFS: floor)
        kept.callBandDropDB = cliff
        kept.micReason = voice == true ? "noisy-headset" : "headset"
        kept.voiceProcessingRequested = voice
        return kept
    }

    @Test("Older records read as before; the telemetry round-trips")
    func records() throws {
        let old = #"{"schema":"afterword.training.dictation","v":1,"id":"a","capturedAt":1,"generation":1,"source":"ios-keyboard","rawText":"hi"}"#
        let decoded = try JSONDecoder().decode(TrainingDictationRecord.self, from: Data(old.utf8))
        #expect(decoded.callBandDropDB == nil && decoded.micReason == nil && decoded.voiceProcessingRequested == nil && decoded.voiceProcessingApplied == nil)
        var kept = hfp("hi", floor: -40, active: -19, voice: true)
        kept.voiceProcessingApplied = false
        #expect(try JSONDecoder().decode(TrainingDictationRecord.self, from: JSONEncoder().encode(kept)) == kept)
        #expect(kept.levels?.snrDB == 21)
        #expect(TrainingAudioLevels(peakDBFS: -3, rmsDBFS: -25).snrDB == nil)
    }

    @Test("Suspected non-zero HFP garble: a call link, no audio lost, a loud floor at 22 dB SNR or less")
    func predicate() {
        #expect(TrainingClipHealth.isSuspectedHFPGarble(analyzed(hfp("walk", floor: -40, active: -18.5), nil)))
        #expect(TrainingClipHealth.isSuspectedHFPGarble(analyzed(hfp("walk", floor: -40, active: -18), nil)))
        #expect(!TrainingClipHealth.isSuspectedHFPGarble(analyzed(hfp("walk", floor: -40, active: -17.5), nil)))
        #expect(!TrainingClipHealth.isSuspectedHFPGarble(analyzed(hfp("walk", floor: -55, active: -40), nil)))
        #expect(!TrainingClipHealth.isSuspectedHFPGarble(analyzed(hfp("walk", floor: -40, active: -25, cliff: -3), nil)))
        var heard = analyzed(hfp("walk", floor: -40, active: -25, cliff: nil), nil)
        heard.microphone = "bluetooth"
        #expect(TrainingClipHealth.isSuspectedHFPGarble(heard))
        var gap = analyzed(hfp("walk", floor: -40, active: -25), nil)
        gap.gapSeconds = 0.4
        #expect(!TrainingClipHealth.isSuspectedHFPGarble(gap))
        var lost = hfp("walk", floor: -40, active: -25)
        lost.zeroSeconds = 0.3
        #expect(!TrainingClipHealth.isSuspectedHFPGarble(analyzed(lost, nil)))
    }

    @Test("Counts and the report score PR #39's on/off alternation, with cliff, SNR and processing tags on listened clips")
    func report() throws {
        var items = [
            analyzed(hfp("send it now", floor: -40, active: -20, voice: true), .undone),
            analyzed(hfp("send it now", floor: -40, active: -20, voice: false), .redictated),
            analyzed(hfp("send it now", floor: -40, active: -10, voice: true), .unchanged),
            analyzed(hfp("send it now", floor: -60, active: -20, cliff: -2), .unchanged),
        ]
        items[0].listening = TrainingListening(
            id: items[0].record.id, capturedAt: items[0].record.capturedAt, generation: 1, at: items[0].record.capturedAt + 60,
            listener: "test", transcript: "send it now", defects: []
        )
        items[3].listening = TrainingListening(
            id: items[3].record.id, capturedAt: items[3].record.capturedAt, generation: 1, at: items[3].record.capturedAt + 60,
            listener: "test", transcript: "send it now", defects: [], selection: "unflagged"
        )
        var group = TrainingReportGroup()
        for item in items { group.add(item) }
        #expect(group.hfpClips == 3 && group.hfpLowSNR == 2 && group.hfpLowSNRRejected == 2)
        #expect(group.voiceProcessing == ["on": 2, "off": 1] && group.voiceProcessingRejected == ["on": 1, "off": 1])
        let report = TrainingReportBuilder.build(
            kind: "daily", now: now, period: (now.timeIntervalSince1970 - day)...now.timeIntervalSince1970,
            dictations: items, typing: [], candidates: [], trend: [], expiry: { _ in nil }, notes: []
        )
        let markdown = TrainingReportBuilder.markdown(report)
        #expect(markdown.contains("3 on a headset call link (10.7 kHz cliff) with no audio lost; 2 of them at low SNR"))
        #expect(markdown.contains("2 of those undone or re-dictated; voice processing requested on those call-link clips: on ×2 (1 undone or re-dictated), off ×1 (1 undone or re-dictated)"))
        #expect(markdown.contains("### Flagged clips (1)"))
        #expect(markdown.contains("### Unflagged clips (1)"))
        #expect(markdown.contains("| Engine | Errors / audible words | Verbatim WER | Wrong+Extra (Sub+Ins) | No-filler WER |"))
        #expect(markdown.contains("· unflagged"))
        #expect(markdown.contains("· cliff -32.4 dB · SNR 20.0 dB · voiceProcessing on"))
        let trend = try JSONDecoder().decode(TrainingReportGroup.self, from: JSONEncoder().encode(group))
        #expect(trend == group)
    }

    @Test("TrainingAudible separates substitutions+insertions and filler-stripped WER from clean-mode omissions")
    func audibleSubInsAndNoFillerBreakdown() {
        let heard = TrainingAudible.words("um send it uh now")
        // Clean-mode engine drops fillers ("um", "uh") with zero wrong words.
        let cohere = TrainingAudible.score("send it now", heard: heard)
        #expect(cohere.words == 5 && cohere.errors == 2)
        #expect(cohere.substitutions == 0 && cohere.deletions == 2 && cohere.insertions == 0)
        #expect(cohere.subInsRate == 0.0)
        #expect(cohere.cleanWords == 3 && cohere.cleanErrors == 0 && cohere.cleanRate == 0.0)

        // Verbatim engine keeps fillers but mishears one word.
        let parakeet = TrainingAudible.score("um sent it uh now", heard: heard)
        #expect(parakeet.words == 5 && parakeet.errors == 1)
        #expect(parakeet.substitutions == 1 && parakeet.deletions == 0 && parakeet.insertions == 0)
        #expect(parakeet.subInsRate == 0.2)
        #expect(parakeet.cleanWords == 3 && parakeet.cleanErrors == 1)
    }
}

@Suite("Training Analysis: proposals")
struct TrainingProposalTests {
    private let g2 = ["Please forward the draft to Siobhan Okafor before Friday.", "There is a dot on the map near the trail and a dash of salt in the soup."]

    @Test("A recurring sound-alike becomes a replacement and a term, scored fixes N / breaks M across every suite")
    func replacementScoring() {
        let one = analyzed(record("the after word party was great"), .edited, final: "the Afterword party was great")
        let two = analyzed(record("ask about after word", at: now.timeIntervalSince1970 - 7_200), .edited, final: "ask about Afterword")
        let kept = analyzed(record("the after word of the book"), .unchanged)
        let dictations = [one, two, kept]
        let fixture = TrainingFixture(approvedAt: 1, source: "ios-keyboard", rawText: "open after word", producedText: "open after word", expectedText: "open Afterword")
        let corpus = TrainingCandidates.corpus(dictations: dictations, fixtures: [fixture], benchReferences: g2)
        #expect(corpus.filter { $0.suite == TrainingCandidates.g2Suite }.count == 2)
        let candidates = TrainingCandidates.propose(dictations: dictations, typing: [], corpus: corpus, isCommonWord: common)
        let replacement = try! #require(candidates.first { $0.kind == .replacement })
        #expect(replacement.from == "after word" && replacement.to == "Afterword")
        #expect(replacement.seen == 2)
        #expect(replacement.suites[TrainingCandidates.editsSuite] == TrainingScore(cases: 2, fixes: 2, breaks: 0))
        #expect(replacement.suites[TrainingCandidates.acceptedSuite] == TrainingScore(cases: 1, fixes: 0, breaks: 1))
        #expect(replacement.suites[TrainingCandidates.fixturesSuite]?.fixes == 1)
        #expect(replacement.suites[TrainingCandidates.g2Suite] == TrainingScore(cases: 2, fixes: 0, breaks: 0))
        #expect(replacement.fixes == 3 && replacement.breaks == 1)
        #expect(Set(replacement.sources.map(\.id)) == [one.record.id, two.record.id])
        #expect(candidates.contains { $0.kind == .dictionaryTerm && $0.to == "Afterword" })
    }

    @Test("A replacement that rewrites a G2 reference sentence counts as a break")
    func benchBreaks() {
        let item = analyzed(record("open the dot file"), .edited, final: "open the ditto file")
        let corpus = TrainingCandidates.corpus(dictations: [item], fixtures: [], benchReferences: g2)
            + [TrainingScoringCase(suite: TrainingCandidates.g2Suite, input: "There is a dot on the map", expected: "There is a dot on the map")]
        let dot = TrainingCandidates.propose(dictations: [item], typing: [], corpus: corpus, isCommonWord: common)
            .first { $0.kind == .replacement && $0.from == "dot" }
        #expect(dot?.suites[TrainingCandidates.editsSuite]?.fixes == 1)
        #expect(dot?.suites[TrainingCandidates.g2Suite] == TrainingScore(cases: 3, fixes: 0, breaks: 2))
        #expect(dot?.net == -1)
    }

    @Test("Hesitations, cleanup over-edits, undone autocorrections and engines each make a scored proposal")
    func otherKinds() {
        let filler = analyzed(record("um please call me later"), .edited, final: "please call me later")
        let over = analyzed(
            record("send it to Bob tomorrow", cleaned: "send it tomorrow", cleanupEngine: "fast-local"),
            .edited, final: "send it to Bob tomorrow", references: ["parakeet": "send it to bob tomorrow"]
        )
        let misheard = analyzed(record("meet at the kafe"), .edited, final: "meet at the cafe", references: ["parakeet": "meet at the cafe"])
        let corpus = TrainingCandidates.corpus(dictations: [filler, over, misheard], fixtures: [], benchReferences: [])
        func typing(_ op: String, from: String, to: String) -> TrainingAnalyzedTyping {
            var record = TrainingTypingRecord(capturedAt: now.timeIntervalSince1970 - 100, kind: "correction")
            record.op = op
            record.from = from
            record.to = to
            return TrainingAnalyzedTyping(deviceID: "11111111-2222-3333-4444-555555555555", record: record)
        }
        let typed = [
            typing("autocorrect", from: "bepow", to: "below"), typing("autocorrect", from: "bepow", to: "below"),
            typing("autocorrect", from: "bepow", to: "below"), typing("autocorrect_undo", from: "below", to: "bepow"),
            typing("autocorrect_undo", from: "below", to: "bepow"),
        ]
        let candidates = TrainingCandidates.propose(dictations: [filler, over, misheard], typing: typed, corpus: corpus, isCommonWord: common, limit: 50)
        let removeUm = candidates.first { $0.kind == .removeFiller && $0.from == "um" }
        #expect(removeUm?.suites[TrainingCandidates.editsSuite]?.fixes == 1)
        let skip = candidates.first { $0.kind == .skipCleanup && $0.from == "fast-local" }
        #expect(skip?.fixes == 1 && skip?.breaks == 0)
        #expect(skip?.sources.isEmpty == true)
        let keep = candidates.first { $0.kind == .keepTypedWord }
        #expect(keep?.from == "bepow" && keep?.to == "below")
        #expect(keep?.fixes == 2 && keep?.breaks == 1)
        #expect(keep?.sources.allSatisfy { $0.kind == .typing } == true)
        let engine = candidates.first { $0.kind == .engine && $0.from == "parakeet" }
        #expect(engine?.suites[TrainingCandidates.dictationsSuite] == TrainingScore(cases: 2, fixes: 1, breaks: 0))
        #expect(TrainingCandidates.removingFiller("um", from: "Um, please call") == "Please call")
    }

    @Test("Stop-correcting proposals count only confirmed keeps from builds that confirm them (DEC-22)")
    func keepTypedWordUsesConfirmedKeeps() {
        func typing(_ op: String, from: String, to: String, build: String? = "1.0 (7)") -> TrainingAnalyzedTyping {
            var record = TrainingTypingRecord(capturedAt: now.timeIntervalSince1970 - 100, kind: "correction")
            record.op = op
            record.from = from
            record.to = to
            record.build = build
            return TrainingAnalyzedTyping(deviceID: "11111111-2222-3333-4444-555555555555", record: record)
        }
        // New builds: 4 autocorrections, 2 undone (one by retyping), 1 kept, 1 erased for a third word.
        let typed = [
            typing("autocorrect", from: "ct", to: "act"), typing("autocorrect", from: "ct", to: "act"),
            typing("autocorrect", from: "ct", to: "act"), typing("autocorrect", from: "ct", to: "act"),
            typing("autocorrect_undo", from: "act", to: "ct"), typing("autocorrect_undo", from: "act", to: "ct"),
            typing("autocorrect_kept", from: "ct", to: "act"),
            typing("autocorrect_handfix", from: "act", to: "cat"),
            // An older build's record: one autocorrection, never undone, still counts as kept.
            typing("autocorrect", from: "ct", to: "act", build: nil),
        ]
        let candidates = TrainingCandidates.propose(dictations: [], typing: typed, corpus: [], isCommonWord: nil, limit: 50)
        let keep = candidates.first { $0.kind == .keepTypedWord && $0.from == "ct" }
        #expect(keep?.suites[TrainingCandidates.typingSuite] == TrainingScore(cases: 4, fixes: 2, breaks: 2))
    }

    @Test("The G2 corpus parser reads column 6 and skips short or comment rows")
    func g2Corpus() {
        let tsv = "# header\nnames_01\tcode\tnames\tSamantha\tspoken\tReference one.\tA|B\nbad\trow\ncode_01\tcode\tsym\tDaniel\tspoken\tReference two.\tx"
        #expect(TrainingBenchCorpus.g2References(tsv: tsv) == ["Reference one.", "Reference two."])
    }
}

@Suite("Training nightly: expiry and reports", .serialized)
struct TrainingNightlyTests {
    private let folder = TemporaryFolder()
    private var root: URL { folder.url.appendingPathComponent("Training", isDirectory: true) }
    private let deviceID = "11111111-2222-3333-4444-555555555555"

    private func vault() -> TrainingVault {
        let vault = TrainingVault(root: root)
        vault.updateSettings(now: now) { $0.retentionDays = 21 }
        let store = vault.store(deviceID: deviceID)
        store.updateDevice(creating: TrainingDeviceInfo(deviceID: deviceID, platform: "ios", name: "iPhone"), {
            $0.enrolled = true
            $0.retentionDays = 21
        }, now: now)
        return vault
    }

    private func keep(_ vault: TrainingVault, _ record: TrainingDictationRecord, outcome kind: TrainingOutcome? = nil, final: String? = nil, audio: Bool = true) throws -> TrainingDictationRecord {
        let store = vault.store(deviceID: deviceID)
        var wav: URL?
        if audio {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
            try Data(repeating: 1, count: 64).write(to: url)
            wav = url
        }
        let kept = try #require(store.appendDictation(record, audio: wav))
        if let kind {
            #expect(store.appendOutcome(outcome(kept, kind, final: final), now: now))
        }
        return kept
    }

    private func derived(_ record: TrainingDictationRecord) -> [String] {
        let dir = root.appendingPathComponent("devices/\(deviceID)/\(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: record.capturedAt)))/derived")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(record.id) }.sorted()
    }

    private actor Calls {
        var list: [String] = []
        func add(_ value: String) { list.append(value) }
    }

    @Test("A nightly run transcribes kept clips, writes derived files beside them, a report and trends; nothing for expired clips")
    func run() async throws {
        let vault = vault()
        let edited = try keep(vault, record("meet at the kafe", engine: "cohere-nano"), outcome: .edited, final: "meet at the cafe")
        let fresh = try keep(vault, record("please call me later", at: now.timeIntervalSince1970 - 600))
        let calls = Calls()
        let result = await TrainingNightly.run(
            vault: vault,
            options: TrainingNightly.Options(weekly: true, benchReferences: ["Meet at the cafe."]),
            clock: { now },
            transcribe: { engine, audio in
                await calls.add("\(engine) \(audio.lastPathComponent)")
                return audio.lastPathComponent.hasPrefix(edited.id) ? "meet at the cafe" : "please call me later"
            }
        )
        #expect(result.transcribed == 4 && result.failed == 0 && result.skipped == 0)
        #expect(result.attributed == 2)
        // Nightly proposal generation is off by default (DEC-139); Hub autoDomainTerms handles vocabulary learning.
        #expect(result.candidates == 0)
        #expect(await calls.list.count == 4)
        #expect(derived(edited) == ["\(edited.id).asr.json", "\(edited.id).attr.json"])
        #expect(derived(fresh) == ["\(fresh.id).asr.json", "\(fresh.id).attr.json"])
        let attribution = vault.store(deviceID: deviceID).readDerived(
            TrainingAttribution.self, id: edited.id, capturedAt: edited.capturedAt, suffix: TrainingAttribution.fileSuffix
        )
        #expect(attribution?.spans.map(\.bucket) == [.asrMiss])
        #expect(result.reports.count == 2)
        let reports = vault.reports(now: now)
        #expect(Set(reports.map(\.kind)) == ["daily", "weekly"])
        let daily = try #require(reports.first { $0.kind == "daily" })
        #expect(daily.candidates.isEmpty)
        #expect(daily.misses.first?.ref.id == edited.id)
        #expect(daily.expiresAt == edited.capturedAt + 21 * day)
        let markdown = try String(contentsOfFile: try #require(result.reports.first), encoding: .utf8)
        #expect(markdown.contains("should have been “cafe”"))
        #expect(!markdown.contains("## Proposals"))
        // Opting in explicitly still scores proposals.
        let optedIn = await TrainingNightly.run(
            vault: vault,
            options: TrainingNightly.Options(retranscribe: false, daily: true, weekly: false, propose: true, benchReferences: ["Meet at the cafe."]),
            clock: { now },
            transcribe: nil
        )
        #expect(optedIn.candidates > 0)
        // Trends hold counts, never words.
        let trends = try String(contentsOf: root.appendingPathComponent("reports/trends.jsonl"), encoding: .utf8)
        #expect(!trends.contains("cafe") && !trends.contains("kafe"))
        #expect(vault.trends().last?.sources["ios-keyboard"]?.dictations == 2)

        // A second run asks no engine again.
        let again = await TrainingNightly.run(vault: vault, options: .init(), clock: { now }, transcribe: { _, _ in
            Issue.record("transcribed again")
            return ""
        })
        #expect(again.transcribed == 0)

        // Past the window nothing is processed, and everything derived (and the report quoting it) is gone.
        let later = now.addingTimeInterval(22 * day)
        let expired = await TrainingNightly.run(vault: vault, options: .init(), clock: { later }, transcribe: { _, _ in
            Issue.record("transcribed an expired clip")
            return ""
        })
        #expect(expired.dictations == 0 && expired.transcribed == 0)
        #expect(derived(edited).isEmpty)
        #expect(vault.reports(now: later).allSatisfy { $0.sources.isEmpty })
        #expect(vault.trends().contains { $0.sources["ios-keyboard"]?.dictations == 2 })
    }

    @Test("The latest report is the last one written, also when a day has a daily and a weekly one")
    func latestReport() async throws {
        let vault = vault()
        for at in [now, now.addingTimeInterval(-day)] {
            _ = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false, weekly: true), clock: { at }, transcribe: nil)
        }
        #expect(vault.reports(now: now).count == 4)
        for (kind, later) in [("daily", 60.0), ("weekly", 120), ("daily", 180)] {
            var report = try #require(vault.reports(now: now).first { $0.kind == kind })
            report.generatedAt = now.timeIntervalSince1970 + later
            #expect(vault.writeReport(report, markdown: "", now: now) != nil)
            #expect(vault.latestReport(now: now) == report)
            #expect(vault.reports(now: now).first == report)
        }
    }

    @Test("A clip forgotten during its transcription gets no derived file; an unavailable engine is asked once")
    func forgottenAndUnavailable() async throws {
        let vault = vault()
        let first = try keep(vault, record("one two three", at: now.timeIntervalSince1970 - 900))
        let second = try keep(vault, record("four five six", at: now.timeIntervalSince1970 - 600))
        let store = vault.store(deviceID: deviceID)
        let calls = Calls()
        let result = await TrainingNightly.run(vault: vault, options: .init(), clock: { now }, transcribe: { engine, audio in
            await calls.add(engine)
            if engine == "cohere-2b" { throw TrainingEngineUnavailable("not installed") }
            if audio.lastPathComponent.hasPrefix(second.id) { store.forget(id: second.id, now: now) }
            return "text"
        })
        #expect(await calls.list.filter { $0 == "cohere-2b" }.count == 1)
        #expect(result.notes.contains { $0.contains("cohere-2b") && $0.contains("not installed") })
        #expect(result.skipped == 1)
        #expect(derived(second).isEmpty)
        #expect(derived(first).contains("\(first.id).asr.json"))
        let refs = store.readDerived(TrainingReferenceTranscripts.self, id: first.id, capturedAt: first.capturedAt, suffix: TrainingReferenceTranscripts.fileSuffix)
        #expect(refs?.transcripts.map(\.engine) == ["parakeet"])
    }

    @Test("At most maxClips clips are transcribed per run, newest first; the rest wait")
    func maxClips() async throws {
        let vault = vault()
        _ = try keep(vault, record("old one", at: now.timeIntervalSince1970 - 900))
        let newest = try keep(vault, record("new one", at: now.timeIntervalSince1970 - 60))
        let result = await TrainingNightly.run(
            vault: vault, options: .init(engines: ["parakeet"], maxClips: 1), clock: { now },
            transcribe: { _, audio in
                #expect(audio.lastPathComponent.hasPrefix(newest.id))
                return "new one"
            }
        )
        #expect(result.transcribed == 1 && result.waiting == 1)
    }

    @Test("A report is deleted once anything it quotes is forgotten or expires; one with no manifest is deleted; derived files go with their dictation")
    func reportSweep() async throws {
        let vault = vault()
        let kept = try keep(vault, record("meet at the kafe"), outcome: .edited, final: "meet at the cafe")
        _ = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false), clock: { now }, transcribe: nil)
        #expect(vault.reports(now: now).count == 1)
        let reports = root.appendingPathComponent("reports")
        try Data("stray quote".utf8).write(to: reports.appendingPathComponent("stray.md"))
        // A derived file with no dictation is removed by the sweep.
        let orphan = root.appendingPathComponent("devices/\(deviceID)/\(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: kept.capturedAt)))/derived/\(UUID().uuidString).asr.json")
        try Data("{}".utf8).write(to: orphan)
        vault.sweep(now: now)
        #expect(!FileManager.default.fileExists(atPath: reports.appendingPathComponent("stray.md").path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(vault.reports(now: now).count == 1)

        #expect(vault.store(deviceID: deviceID).forget(id: kept.id, now: now))
        #expect(derived(kept).isEmpty)
        // Unreadable at once, before any sweep deletes it.
        #expect(vault.reports(now: now).isEmpty)
        vault.sweep(now: now)
        #expect(vault.reports(now: now).isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: reports.path)) ?? []) == [TrainingVault.trendsFileName])
    }

    @Test("A report is written only while everything it quotes is still kept")
    func writeChecksSources() throws {
        let vault = vault()
        let kept = try keep(vault, record("hello there"))
        let ref = TrainingSourceRef(deviceID: deviceID, id: kept.id, capturedAt: kept.capturedAt)
        let gone = TrainingSourceRef(deviceID: deviceID, id: UUID().uuidString, capturedAt: kept.capturedAt)
        func report(_ sources: [TrainingSourceRef]) -> TrainingReport {
            TrainingReportBuilder.build(
                kind: "daily", now: now, period: (now.timeIntervalSince1970 - day)...now.timeIntervalSince1970,
                dictations: [], typing: [], candidates: [
                    TrainingCandidate(id: "x", kind: .replacement, title: "t", from: "a", to: "b", source: nil, seen: 1, fixes: 1, breaks: 0,
                                      suites: [:], commonWords: false, sources: sources),
                ],
                trend: [], expiry: { vault.expiry(of: $0) }, notes: []
            )
        }
        #expect(vault.writeReport(report([ref]), markdown: "ok", now: now) != nil)
        #expect(vault.writeReport(report([ref, gone]), markdown: "no", now: now) == nil)
        #expect(report([ref]).expiresAt == kept.capturedAt + 21 * day)
        // Never written once it has expired.
        #expect(vault.writeReport(report([]), markdown: "late", now: now) != nil)
        var expired = report([])
        expired.expiresAt = now.timeIntervalSince1970 - 1
        #expect(vault.writeReport(expired, markdown: "late", now: now) == nil)
    }

    @Test("Approved test cases keep what the pipeline produced, and Delete Everything removes reports and trends")
    func fixturesAndDelete() async throws {
        let vault = vault()
        let fixture = TrainingFixture(id: "f1", approvedAt: 5, source: "ios-keyboard", rawText: "open after word", producedText: "Open after word.", expectedText: "Open Afterword.")
        #expect(vault.addFixture(fixture))
        #expect(vault.fixtures().first?.producedText == "Open after word.")
        _ = try keep(vault, record("meet at the kafe"), outcome: .edited, final: "meet at the cafe")
        _ = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false), clock: { now }, transcribe: nil)
        #expect(!vault.trends().isEmpty)
        vault.deleteEverything(now: now)
        #expect(vault.trends().isEmpty && vault.reports(now: now).isEmpty && vault.fixtures().isEmpty)
    }

    @Test("maxClips picks the newest clip across every device, not per device")
    func newestAcrossDevices() async throws {
        let vault = vault()
        let newest = try keep(vault, record("new one", at: now.timeIntervalSince1970 - 60))
        let otherID = "22222222-3333-4444-5555-666666666666"
        let other = vault.store(deviceID: otherID)
        other.updateDevice(creating: TrainingDeviceInfo(deviceID: otherID, platform: "ios", name: "iPhone 2"), { $0.enrolled = true }, now: now)
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data(repeating: 1, count: 64).write(to: wav)
        _ = try #require(other.appendDictation(record("old one", at: now.timeIntervalSince1970 - 7_200), audio: wav))
        let result = await TrainingNightly.run(
            vault: vault, options: .init(engines: ["parakeet"], maxClips: 1), clock: { now },
            transcribe: { _, audio in
                #expect(audio.lastPathComponent.hasPrefix(newest.id))
                return "new one"
            }
        )
        #expect(result.transcribed == 1 && result.waiting == 1)
    }

    @Test("A day's trend counts outlive its dictations when a device's window is shorter than the vault's")
    func trendsOutliveSources() async throws {
        let vault = vault()
        vault.store(deviceID: deviceID).updateDevice(creating: TrainingDeviceInfo(deviceID: deviceID, platform: "ios", name: "iPhone"), {
            $0.retentionDays = 7
        }, now: now)
        let old = try keep(vault, record("meet at the kafe", at: now.timeIntervalSince1970 - 3 * day), outcome: .edited, final: "meet at the cafe")
        _ = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false), clock: { now }, transcribe: nil)
        let dayName = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: old.capturedAt))
        #expect(vault.trends().first { $0.day == dayName }?.sources["ios-keyboard"]?.dictations == 1)
        let later = now.addingTimeInterval(5 * day)
        let result = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false), clock: { later }, transcribe: nil)
        #expect(result.dictations == 0)
        #expect(vault.trends().first { $0.day == dayName }?.sources["ios-keyboard"]?.dictations == 1)
    }

    @Test("A report that can't be written makes the run fail")
    func reportWriteFailure() async throws {
        let vault = vault()
        _ = try keep(vault, record("meet at the kafe"), outcome: .edited, final: "meet at the cafe")
        try Data("not a folder".utf8).write(to: root.appendingPathComponent(TrainingVault.reportsFolderName))
        let result = await TrainingNightly.run(vault: vault, options: .init(retranscribe: false), clock: { now }, transcribe: nil)
        #expect(result.reports.isEmpty)
        #expect(result.errors == ["Couldn't write the daily report."])
    }
}
