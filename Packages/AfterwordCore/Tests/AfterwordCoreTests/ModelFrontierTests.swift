import Foundation
import Testing
@testable import AfterwordCore

@Suite("Model benchmark table")
struct ModelBenchmarkTableTests {
    let table = ModelBenchmarks.bundled

    @Test func everyShippedModelHasAccuracyAndCopy() {
        #expect(table.schema == ModelBenchmarks.currentSchema)
        for ref in ASRModelRef.allShipped {
            #expect(table.accuracy.wer[ref.key] != nil, "no accuracy for \(ref)")
            #expect(!ModelGuide.useWhen(ref).isEmpty, "no Use when copy for \(ref)")
        }
        #expect(ASRModelRef.allShipped.count == 14)
    }

    @Test func macRecordingsSpeedCoversEveryModel() throws {
        let mac = try #require(table.device(platform: "macOS"))
        let recordings = try #require(mac.job(.recordings))
        for ref in ASRModelRef.allShipped {
            #expect(recordings.speed[ref.key] != nil, "no recordings speed for \(ref)")
        }
        #expect(mac.label == "MacBook Air (M4, 32 GB)")
    }

    @Test func keyboardCoversEveryKeyboardEngine() throws {
        let phone = try #require(table.device(platform: "iOS"))
        let keyboard = try #require(phone.job(.keyboard))
        let engines = [ASRModelRef.appleSpeech, .cohere(CohereModelCatalog.cohereNanoID)]
            + ParakeetModelCatalog.presets.map { .parakeet($0.id) }
        for ref in engines {
            #expect(keyboard.speed[ref.key] != nil && keyboard.wer?[ref.key] != nil, "keyboard missing \(ref)")
        }
    }

    /// The Swift data is generated from scripts/asr-frontier/benchmarks.json; a stale copy fails here.
    @Test func generatedSwiftMatchesJSONSource() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = repo.appendingPathComponent("scripts/asr-frontier/benchmarks.json")
        let decoded = try JSONDecoder().decode(ModelBenchmarks.self, from: Data(contentsOf: source))
        #expect(decoded == table)
    }

    @Test func refKeysRoundTrip() {
        for ref in ASRModelRef.allShipped {
            #expect(ASRModelRef(key: ref.key) == ref)
        }
        #expect(ASRModelRef.megabytes(fromSizeLabel: "~2.1 GB") == 2.1 * 1024)
        #expect(ASRModelRef.megabytes(fromSizeLabel: "~460 MB") == 460)
    }
}

@Suite("Pareto evaluator")
struct ParetoEvaluatorTests {
    let table = ModelBenchmarks.bundled
    var mac: ModelBenchmarks.Device { table.device(platform: "macOS")! }
    var phone: ModelBenchmarks.Device { table.device(platform: "iOS")! }

    func list(
        _ job: ASRJob, _ device: ModelBenchmarks.Device, models: [ASRModelRef] = ASRModelRef.allShipped,
        locale: Locale? = nil, pinned: Set<ASRModelRef> = [], showAll: Bool = false,
        ineligible: @escaping (ASRModelRef) -> ModelIneligibility? = { _ in nil }
    ) -> ModelChoiceList {
        ModelChoiceBuilder.build(job: job, models: models, benchmarks: table, device: device, locale: locale,
                                 pinned: pinned, showAll: showAll, ineligible: ineligible)
    }

    func points(_ job: ASRJob, _ device: ModelBenchmarks.Device, _ models: [ASRModelRef]) -> [FrontierPoint] {
        models.compactMap { ref in
            guard let speed = device.job(job)?.speed[ref.key], let wer = table.wer(for: ref, job: job, on: device) else { return nil }
            return FrontierPoint(ref: ref, wer: wer, speed: speed, tieBreakMB: ref.downloadMB)
        }
    }

    @Test func strictRecordingsFrontierOnTheAirIncludesParakeetV2() {
        let verdicts = ParetoEvaluator.evaluate(points(.recordings, mac, ASRModelRef.allShipped), policy: .strict)
        let frontier = Set(verdicts.filter { $0.value.isFrontier }.keys)
        #expect(frontier == [.cohere(CohereModelCatalog.cohere2BID), .cohere(CohereModelCatalog.cohereNanoID), .parakeet("parakeet-tdt-v2")])
    }

    /// 12 vs 26 s per hour of audio is a difference nobody waits on, so Nano's fewer errors win.
    @Test func instantSpeedsTieAndLeaveTheCoherePair() {
        let result = list(.recordings, mac)
        #expect(Set(result.recommended.map(\.ref)) == [.cohere(CohereModelCatalog.cohere2BID), .cohere(CohereModelCatalog.cohereNanoID)])
        let v2 = result.all.first { $0.ref == .parakeet("parakeet-tdt-v2") }!
        #expect(v2.verdict == .beaten(by: .cohere(CohereModelCatalog.cohereNanoID), reason: .fewerErrorsAsFast))
        let twoB = result.all.first { $0.ref == .cohere(CohereModelCatalog.cohere2BID) }!
        #expect(twoB.verdict == .frontier(.fewestErrors))
    }

    @Test func noiseWithinToleranceIsATieBrokenBySize() {
        let a = FrontierPoint(ref: .parakeet("parakeet-ultra"), wer: 4.10, speed: 76, tieBreakMB: 50)
        let b = FrontierPoint(ref: .parakeet(ParakeetModelCatalog.fluidSpeechProID), wer: 4.10, speed: 81, tieBreakMB: 72)
        let verdicts = ParetoEvaluator.evaluate([a, b], policy: .init(instantThreshold: 100))
        #expect(verdicts[a.ref] == .frontier(.fewestErrorsAndFastest))
        #expect(verdicts[b.ref] == .beaten(by: a.ref, reason: .smallerSameResults))
        // Without the instant threshold 76 vs 81 ms is outside the 5% noise band: Ultra is faster.
        let strictish = ParetoEvaluator.evaluate([a, b], policy: .init(instantThreshold: 0))
        #expect(strictish[b.ref] == .beaten(by: a.ref, reason: .fasterAsAccurate))
    }

    @Test func keyboardRecommendsNanoOn8GBAndParakeetV2On6GB() {
        let engines = [ASRModelRef.appleSpeech, .cohere(CohereModelCatalog.cohereNanoID)] + ParakeetModelCatalog.presets.map { .parakeet($0.id) }
        let eightGB = list(.keyboard, phone, models: engines, locale: Locale(identifier: "en_US"))
        #expect(eightGB.recommended.map(\.ref) == [.cohere(CohereModelCatalog.cohereNanoID)])

        let sixGB = list(.keyboard, phone, models: engines, locale: Locale(identifier: "en_US")) {
            $0 == .cohere(CohereModelCatalog.cohereNanoID) ? .needsMoreMemory : nil
        }
        // v2 (4.05) and Ultra (4.10) tie within noise and are both instant; neither is >10% smaller,
        // so both stay recommended, v2 first for the fewest errors.
        #expect(sixGB.recommended.map(\.ref) == [.parakeet("parakeet-tdt-v2"), .parakeet("parakeet-ultra")])
        #expect(sixGB.recommended.first?.verdict == .frontier(.fewestErrors))
        let nano = sixGB.all.first { $0.ref == .cohere(CohereModelCatalog.cohereNanoID) }!
        #expect(nano.verdict == .ineligible(.needsMoreMemory))

        // Swedish on a 6 GB iPhone: English-only v2 drops out; Ultra ties Fluid Speech Pro with less memory.
        let swedish = list(.keyboard, phone, models: engines, locale: Locale(identifier: "sv_SE")) {
            $0 == .cohere(CohereModelCatalog.cohereNanoID) ? .needsMoreMemory : nil
        }
        #expect(swedish.recommended.map(\.ref) == [.parakeet("parakeet-ultra")])
        #expect(swedish.accuracyIsEnglishOnly)
    }

    @Test func languageEligibilityRunsBeforeDominance() {
        let swedish = list(.recordings, mac, locale: Locale(identifier: "sv_SE"))
        #expect(swedish.recommended.map(\.ref).contains(.parakeet(ParakeetModelCatalog.fluidSpeechProID)))
        let twoB = swedish.all.first { $0.ref == .cohere(CohereModelCatalog.cohere2BID) }!
        if case .ineligible(.unsupportedLanguage) = twoB.verdict {} else { Issue.record("2B should not support Swedish: \(twoB.verdict)") }
        let theWhisper = swedish.all.first { $0.ref == .whisper(WhisperModelCatalog.theWhisperTurboID) }!
        if case .ineligible(.tunedForEnglish) = theWhisper.verdict {} else { Issue.record("TheWhisper is English-tuned: \(theWhisper.verdict)") }

        let hindi = list(.recordings, mac, locale: Locale(identifier: "hi_IN"))
        let recommended = Set(hindi.recommended.map(\.ref))
        #expect(recommended.contains(.whisper("large-v3-v20240930_turbo_632MB")))
        #expect(!recommended.contains(where: { $0.engine == ParakeetModelCatalog.engineID || $0.engine == CohereModelCatalog.engineID }))
    }

    @Test func pinnedInstalledAndAppleSpeechStayVisible() {
        let whisperSmall = ASRModelRef.whisper("small")
        let hidden = list(.recordings, mac)
        #expect(!hidden.visible.contains { $0.ref == whisperSmall })
        #expect(hidden.visible.contains { $0.ref == .appleSpeech })

        let pinned = list(.recordings, mac, pinned: [whisperSmall])
        #expect(pinned.visible.contains { $0.ref == whisperSmall })

        let all = list(.recordings, mac, showAll: true)
        #expect(all.visible.count == ASRModelRef.allShipped.count)
        #expect(hidden.hiddenCount == ASRModelRef.allShipped.count - hidden.visible.count)
        // Recommended rows come first, then Apple Speech.
        #expect(hidden.visible.first?.verdict.isFrontier == true)
    }

    @Test func pushToTalkNeverOffersWhisper() {
        let ptt = list(.pushToTalk, mac) { $0.engine == WhisperModelCatalog.engineID ? .notOffered : nil }
        for choice in ptt.all where choice.ref.engine == WhisperModelCatalog.engineID {
            #expect(choice.verdict == .ineligible(.notOffered))
        }
        // Real key-up → paste on the Air: Nano (94 ms) is faster than every Parakeet (107–112 ms) and
        // more accurate; 2B is the most accurate but the slowest.
        #expect(Set(ptt.recommended.map(\.ref)) == [.cohere(CohereModelCatalog.cohere2BID), .cohere(CohereModelCatalog.cohereNanoID)])
        let v2 = ptt.all.first { $0.ref == .parakeet("parakeet-tdt-v2") }!
        #expect(v2.verdict == .beaten(by: .cohere(CohereModelCatalog.cohereNanoID), reason: .fasterAndFewerErrors))
    }

    @Test func everyVerdictHasAnExplanation() {
        let verdicts: [ModelVerdict] = [
            .frontier(.fewestErrors), .frontier(.fastest), .frontier(.between), .frontier(.fewestErrorsAndFastest),
            .beaten(by: .appleSpeech, reason: .fasterAndFewerErrors), .beaten(by: .appleSpeech, reason: .fewerErrorsAsFast),
            .beaten(by: .appleSpeech, reason: .fasterAsAccurate), .beaten(by: .appleSpeech, reason: .smallerSameResults),
            .notMeasured, .ineligible(.notOffered), .ineligible(.needsMoreMemory),
            .ineligible(.unsupportedLanguage("Swedish")), .ineligible(.tunedForEnglish("Swedish")),
        ]
        for verdict in verdicts {
            #expect(!ModelGuide.explanation(for: verdict, job: .pushToTalk, deviceLabel: "MacBook Air (M4, 32 GB)").isEmpty)
        }
        #expect(ASRSpeedUnit.secondsPerHour.format(104.1) == "1.7 min per hour")
        #expect(ASRSpeedUnit.milliseconds.format(56.4) == "56 ms")
    }
}

@Suite("Automatic push-to-talk on base chips")
struct MacChipDictationTests {
    @Test func chipClassFromMetalName() {
        #expect(MacChipClass(metalDeviceName: "Apple M4") == .base)
        #expect(MacChipClass(metalDeviceName: "Apple M1") == .base)
        #expect(MacChipClass(metalDeviceName: "Apple M4 Pro") == .pro)
        #expect(MacChipClass(metalDeviceName: "Apple M5 Max") == .max)
        #expect(MacChipClass(metalDeviceName: "Apple M2 Ultra") == .ultra)
        #expect(MacChipClass(metalDeviceName: "AMD Radeon Pro 5500M") == .unknown)
    }

    @Test func baseChipsPreferNanoOverTwoB() {
        let both: Set<String> = [CohereModelCatalog.cohere2BID, CohereModelCatalog.cohereNanoID]
        let base = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: both, installedParakeetVariants: [], preferredParakeetVariant: ParakeetModelCatalog.fluidSpeechProID,
            supportsAppleSpeech: true, chip: .base)
        #expect(base.engine == .cohereNano)
        let max = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: both, installedParakeetVariants: [], preferredParakeetVariant: ParakeetModelCatalog.fluidSpeechProID,
            supportsAppleSpeech: true, chip: .max)
        #expect(max.engine == .cohere2B)
        // Only 2B installed: a base chip still uses it (Settings offers the Nano download).
        let onlyTwoB = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [CohereModelCatalog.cohere2BID], installedParakeetVariants: [],
            preferredParakeetVariant: ParakeetModelCatalog.fluidSpeechProID, supportsAppleSpeech: true, chip: .base)
        #expect(onlyTwoB.engine == .cohere2B)
    }

    @Test func explicitChoicesAreNeverRerouted() {
        let explicit = MacDictationEngineChoice.cohere2B.resolved(
            installedCohereVariants: [CohereModelCatalog.cohereNanoID], installedParakeetVariants: [],
            preferredParakeetVariant: ParakeetModelCatalog.fluidSpeechProID, supportsAppleSpeech: true, chip: .base)
        #expect(explicit.engine == .cohere2B)
    }
}

@Suite("iPhone recordings default")
struct CompactParakeetDefaultTests {
    @Test func newInstallsGetUltraExistingReduxInstallsKeepIt() {
        #expect(ParakeetModelCatalog.recommendedCompactDefault == "parakeet-ultra")
        #expect(ParakeetModelCatalog.compactVariantToPin(persisted: nil, installed: ["parakeet-redux"]) == "parakeet-redux")
        #expect(ParakeetModelCatalog.compactVariantToPin(persisted: nil, installed: []) == nil)
        #expect(ParakeetModelCatalog.compactVariantToPin(persisted: "parakeet-tdt-v2", installed: ["parakeet-redux"]) == nil)
    }
}

@Suite("Live session last batch")
struct LiveSessionLastBatchTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// 2 s of loud audio: one batch emits one rolling partial; the key-up batch emits none, and
    /// `finish()` then decodes once.
    @Test func keyUpBatchSkipsThePartialDecode() async throws {
        var generator = SystemRandomNumberGenerator()
        let speech = (0..<32_000).map { _ in Float.random(in: -0.2...0.2, using: &generator) }
        for emitPartial in [true, false] {
            let calls = Counter()
            let session = LiveTranscriptionSession(configuration: .cohere2BDictation, decoder: { _, _ in
                calls.bump()
                return LiveTranscriptionDecodeResult(text: "hello", words: [])
            }, onEvent: { _ in })
            try await session.append(samples: speech, emitPartial: emitPartial)
            #expect(calls.count == (emitPartial ? 1 : 0))
            _ = try await session.finish()
            #expect(calls.count == (emitPartial ? 2 : 1))
        }
    }
}
