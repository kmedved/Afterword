import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

// MARK: - Preferences

@Suite("Mac Dictation Preferences")
struct MacDictationPreferencesTests {
    private func decode(_ json: String) throws -> MacDictationPreferences {
        try JSONDecoder().decode(MacDictationPreferences.self, from: Data(json.utf8))
    }

    private func customized() -> MacDictationPreferences {
        var preferences = MacDictationPreferences()
        preferences.isEnabled = false
        preferences.hotkey = .rightCommand
        preferences.activation = .toggleOnly
        preferences.holdSpaceToMute = false
        preferences.engine = .appleSpeech
        preferences.parakeetVariant = "parakeet-tdt-0.6b-v3"
        preferences.localeIdentifier = "de_DE"
        preferences.style = .polished
        preferences.perAppProfiles = false
        preferences.appProfiles = DictationAppProfiles(overrides: [
            "com.example.editor": DictationAppProfile(style: .notes, endsWithPeriod: false, flattensNewlines: true),
            "com.example.chat": DictationAppProfile(style: nil, endsWithPeriod: true),
        ])
        preferences.insertion = .paste
        preferences.restoreClipboard = false
        preferences.keepMicrophoneWarm = true
        preferences.preferBuiltInMicWithBluetooth = false
        preferences.tailPaddingMs = 180
        preferences.historyEnabled = false
        preferences.historyRetentionDays = 7
        preferences.pasteLastShortcutEnabled = false
        preferences.showsHUD = false
        preferences.vocabulary = DictationVocabulary(
            terms: ["Afterword", "iPhone"],
            replacements: [DictationReplacement(from: "after word", to: "Afterword")]
        )
        preferences.pinnedProjectPaths = ["/tmp/example-project"]
        preferences.vocabularyBoostingEnabled = true
        return preferences
    }

    @Test("Every property survives an encode/decode round trip")
    func roundTrip() throws {
        let preferences = customized()
        let data = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(MacDictationPreferences.self, from: data) == preferences)
        #expect(try JSONDecoder().decode(MacDictationPreferences.self, from: JSONEncoder().encode(MacDictationPreferences()))
            == MacDictationPreferences())
    }

    @Test("Encoding writes every stored property")
    func encodesEveryKey() throws {
        let data = try JSONEncoder().encode(MacDictationPreferences())
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expected: Set<String> = [
            "isEnabled", "hotkey", "activation", "holdSpaceToMute", "engine", "parakeetVariant",
            "localeIdentifier", "style", "perAppProfiles", "appProfiles", "insertion", "restoreClipboard",
            "keepMicrophoneWarm", "preferBuiltInMicWithBluetooth", "tailPaddingMs", "historyEnabled",
            "historyRetentionDays", "pasteLastShortcutEnabled", "showsHUD", "vocabulary",
            "pinnedProjectPaths", "vocabularyBoostingEnabled",
            "cleanupTier", "cloudCleanup", "customModes", "activeCustomModeID",
            "deniedCloudBundleIDs", "editModeEnabled", "whisperMode",
        ]
        #expect(Set(object.keys) == expected)
        #expect(object["hotkey"] as? String == "rightOption")
    }

    @Test("Missing keys keep their defaults")
    func missingKeys() throws {
        #expect(try decode("{}") == MacDictationPreferences())
        var expected = MacDictationPreferences()
        expected.hotkey = .rightCommand
        expected.tailPaddingMs = 120
        #expect(try decode(#"{"hotkey":"rightCommand","tailPaddingMs":120}"#) == expected)
    }

    @Test("Unknown enum values and wrong types fall back to the default for that key only")
    func unknownValues() throws {
        let preferences = try decode("""
        {"hotkey":"fn","activation":"doubleTap","engine":"whisper","style":"pirate","insertion":"typing",
         "isEnabled":false,"tailPaddingMs":"lots","historyEnabled":"yes","parakeetVariant":7,
         "localeIdentifier":"fr_FR","futureSetting":{"nested":true}}
        """)
        var expected = MacDictationPreferences()
        expected.isEnabled = false
        expected.localeIdentifier = "fr_FR"
        #expect(preferences == expected)
    }

    @Test("Garbage nested values fall back to defaults without losing the rest")
    func nestedGarbage() throws {
        let preferences = try decode(#"{"vocabulary":5,"appProfiles":"x","showsHUD":false}"#)
        var expected = MacDictationPreferences()
        expected.showsHUD = false
        #expect(preferences == expected)
    }

    @Test("Automatic engine choice routes to the best installed model while explicit choices stay strict")
    func automaticEngineResolution() {
        let twoB = CohereModelCatalog.cohere2BID
        let nano = CohereModelCatalog.cohereNanoID
        let fsp = ParakeetModelCatalog.fluidSpeechProID
        let otherParakeet = ParakeetModelCatalog.presets.first { $0.id != fsp }?.id ?? "v3"

        #expect(MacDictationPreferences().engine == .automatic)
        #expect(MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [twoB, nano],
            installedParakeetVariants: [fsp],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        ).engine == .cohere2B)
        #expect(MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [nano],
            installedParakeetVariants: [fsp],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        ).engine == .cohereNano)
        let parakeetPick = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [],
            installedParakeetVariants: [otherParakeet],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        )
        #expect(parakeetPick.engine == .parakeet)
        #expect(parakeetPick.parakeetVariant == otherParakeet)
        #expect(MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [],
            installedParakeetVariants: [],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        ).engine == .appleSpeech)

        // Invariant #5: explicit engine choices never silently fall back.
        #expect(MacDictationEngineChoice.cohere2B.resolved(
            installedCohereVariants: [],
            installedParakeetVariants: [fsp],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        ).engine == .cohere2B)
        #expect(MacDictationEngineChoice.parakeet.resolved(
            installedCohereVariants: [twoB],
            installedParakeetVariants: [],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        ).engine == .parakeet)

        // Resolved Cohere live dictation config must use activeEngine (20 s for 2B, 15 s for Nano),
        // including when `.automatic` resolves to `.cohere2B`.
        let auto2B = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [twoB, nano],
            installedParakeetVariants: [fsp],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        )
        #expect(auto2B.engine.cohereLiveDictationConfiguration == .cohere2BDictation)
        #expect(auto2B.engine.cohereLiveDictationConfiguration?.maxSegmentSeconds == 20.0)
        #expect(auto2B.engine.cohereLiveDictationConfiguration?.emitTimingsOnFinalCommit == false)

        let autoNano = MacDictationEngineChoice.automatic.resolved(
            installedCohereVariants: [nano],
            installedParakeetVariants: [fsp],
            preferredParakeetVariant: fsp,
            supportsAppleSpeech: true
        )
        #expect(autoNano.engine.cohereLiveDictationConfiguration == .cohereNanoDictation)
        #expect(autoNano.engine.cohereLiveDictationConfiguration?.maxSegmentSeconds == 15.0)

        #expect(MacDictationEngineChoice.cohere2B.cohereLiveDictationConfiguration == .cohere2BDictation)
        #expect(MacDictationEngineChoice.cohereNano.cohereLiveDictationConfiguration == .cohereNanoDictation)
        #expect(MacDictationEngineChoice.automatic.cohereLiveDictationConfiguration == nil)
        #expect(MacDictationEngineChoice.parakeet.cohereLiveDictationConfiguration == nil)
        #expect(MacDictationEngineChoice.appleSpeech.cohereLiveDictationConfiguration == nil)
    }

    @Test("App profiles decode tolerantly: unknown style is nil, a broken override is dropped")
    func tolerantAppProfiles() throws {
        let preferences = try decode("""
        {"appProfiles":{"overrides":{
          "com.a":{"style":"pirate","endsWithPeriod":false},
          "com.b":{"style":"casual"},
          "com.c":"junk",
          "com.d":{}
        }}}
        """)
        let overrides = preferences.appProfiles.overrides
        #expect(overrides["com.a"] == DictationAppProfile(style: nil, endsWithPeriod: false, flattensNewlines: false))
        #expect(overrides["com.b"] == DictationAppProfile(style: .casual))
        #expect(overrides["com.c"] == nil)
        #expect(overrides["com.d"] == DictationAppProfile())
        #expect(overrides.count == 3)

        let profiles = try JSONDecoder().decode(DictationAppProfiles.self, from: Data("{}".utf8))
        #expect(profiles.overrides.isEmpty)
        let profile = try JSONDecoder().decode(
            DictationAppProfile.self,
            from: Data(#"{"style":"notes","endsWithPeriod":"no","flattensNewlines":true}"#.utf8)
        )
        #expect(profile == DictationAppProfile(style: .notes, endsWithPeriod: nil, flattensNewlines: true))
    }

    @Test("UserDefaults load/save: missing or corrupt data gives defaults, saved data round-trips")
    func defaultsStorage() throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(MacDictationPreferences.load(from: defaults) == MacDictationPreferences())

        defaults.set(Data("not json".utf8), forKey: MacDictationPreferences.defaultsKey)
        #expect(MacDictationPreferences.load(from: defaults) == MacDictationPreferences())

        defaults.set(Data("[1,2,3]".utf8), forKey: MacDictationPreferences.defaultsKey)
        #expect(MacDictationPreferences.load(from: defaults) == MacDictationPreferences())

        defaults.set("a string, not data", forKey: MacDictationPreferences.defaultsKey)
        #expect(MacDictationPreferences.load(from: defaults) == MacDictationPreferences())

        let preferences = customized()
        preferences.save(to: defaults)
        #expect(defaults.data(forKey: MacDictationPreferences.defaultsKey) != nil)
        #expect(MacDictationPreferences.load(from: defaults) == preferences)
    }

    @Test("Tail padding and history retention are clamped")
    func clamps() {
        var preferences = MacDictationPreferences()
        #expect(preferences.effectiveTailPaddingMs == 250)
        preferences.tailPaddingMs = -5
        #expect(preferences.effectiveTailPaddingMs == 0)
        preferences.tailPaddingMs = 900
        #expect(preferences.effectiveTailPaddingMs == 500)

        #expect(preferences.historyRetention == 30 * 86_400)
        preferences.historyRetentionDays = 0
        #expect(preferences.historyRetention == 86_400)
        preferences.historyRetentionDays = 1_000
        #expect(preferences.historyRetention == 365 * 86_400)
    }

    @Test("Locale: blank is automatic; formatter options carry the language")
    func locale() {
        var preferences = MacDictationPreferences()
        #expect(preferences.locale == nil)
        #expect(preferences.formatterOptions == DictationFormatter.Options())
        preferences.localeIdentifier = "  en_GB "
        #expect(preferences.locale?.identifier == "en_GB")
        #expect(preferences.formatterOptions.language == "en_GB")
    }

    @Test("Resolved profiles layer per-app style and options over the defaults")
    func resolvedProfiles() {
        var preferences = MacDictationPreferences()
        preferences.style = .notes

        let terminal = preferences.resolvedProfile(forBundleID: "com.apple.Terminal")
        #expect(terminal.style == .clean)
        #expect(terminal.options.endsWithPeriod == false)
        #expect(terminal.flattensNewlines)

        let slack = preferences.resolvedProfile(forBundleID: "com.tinyspeck.slackmacgap")
        #expect(slack.style == .casual)
        #expect(slack.options.endsWithPeriod)
        #expect(!slack.flattensNewlines)

        let claude = preferences.resolvedProfile(forBundleID: "com.anthropic.claudefordesktop")
        #expect(claude.style == .clean)
        #expect(claude.options.endsWithPeriod == false)
        #expect(!claude.flattensNewlines)

        for mailBundle in [
            "com.apple.mail", "com.microsoft.Outlook",
            "com.readdle.SparkDesktop", "com.superhuman.Superhuman", "com.mimestream.Mimestream",
        ] {
            #expect(preferences.resolvedProfile(forBundleID: mailBundle).style == .polished, "\(mailBundle)")
        }

        let unknown = preferences.resolvedProfile(forBundleID: "com.example.unknown")
        #expect(unknown == .init(style: .notes, options: preferences.formatterOptions, flattensNewlines: false))
        #expect(preferences.resolvedProfile(forBundleID: nil) == unknown)

        // An override wins over the built-in default; a nil style means the preferences' style.
        preferences.appProfiles.overrides["com.apple.Terminal"] = DictationAppProfile(style: nil, endsWithPeriod: true)
        let overridden = preferences.resolvedProfile(forBundleID: "com.apple.Terminal")
        #expect(overridden.style == .notes)
        #expect(overridden.options.endsWithPeriod)
        #expect(!overridden.flattensNewlines)

        // Per-app profiles off: everything gets the defaults.
        preferences.perAppProfiles = false
        for bundleID in ["com.apple.Terminal", "com.tinyspeck.slackmacgap", "com.apple.mail"] {
            #expect(preferences.resolvedProfile(forBundleID: bundleID) == unknown)
        }
    }

    @Test("Resolved options keep the configured language")
    func resolvedLanguage() {
        var preferences = MacDictationPreferences()
        preferences.localeIdentifier = "es_ES"
        #expect(preferences.resolvedProfile(forBundleID: "com.apple.Terminal").options.language == "es_ES")
    }
}

// MARK: - Pipeline

private struct FakeCleanup: DictationCleanupStage {
    let displayName = "Fake"
    let transform: @Sendable (DictationCleanupRequest) async throws -> String

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        try await transform(request)
    }
}

private struct CleanupFailure: Error {}

private final class RequestLog: Sendable {
    private let requests = Mutex<[DictationCleanupRequest]>([])
    func add(_ request: DictationCleanupRequest) { requests.withLock { $0.append(request) } }
    var all: [DictationCleanupRequest] { requests.withLock { $0 } }
}

@Suite("Dictation Pipeline")
struct DictationPipelineTests {
    private let filler = "um so i think we should uh meet tomorrow at three"

    private func input(
        _ raw: String,
        app: String? = nil,
        before: String? = nil,
        after: String? = nil,
        preferences: MacDictationPreferences = MacDictationPreferences()
    ) -> DictationPipeline.Input {
        DictationPipeline.Input(rawText: raw, appBundleID: app, textBefore: before, textAfter: after, preferences: preferences)
    }

    @Test("Without a cleanup stage: formatter output is inserted and cleanup is skipped")
    func noCleanup() async {
        let output = await DictationPipeline.process(input(filler, app: "com.example.unknown"))
        #expect(output.style == .clean)
        #expect(output.formattedText == "So I think we should meet tomorrow at three.")
        #expect(output.cleanedText == output.formattedText)
        #expect(output.insertionText == "So I think we should meet tomorrow at three.")
        #expect(output.cleanup == .skipped)
        #expect(output.cleanupMs == 0)
        #expect(output.formatMs >= 0)
    }

    @Test("Unknown apps use the preferences' default style")
    func unknownAppDefaultStyle() async {
        var preferences = MacDictationPreferences()
        preferences.style = .polished
        let output = await DictationPipeline.process(input("i'm gonna send the report", app: "com.example.unknown", preferences: preferences))
        #expect(output.style == .polished)
        #expect(output.insertionText == DictationFormatter.format("i'm gonna send the report", style: .polished))
    }

    @Test("Chat apps get Casual")
    func chatProfile() async {
        let output = await DictationPipeline.process(input(filler, app: "com.tinyspeck.slackmacgap"))
        #expect(output.style == .casual)
        #expect(output.insertionText == "so i think we should meet tomorrow at three")
    }

    @Test("Prompt boxes get Clean without a forced trailing period")
    func promptProfile() async {
        let output = await DictationPipeline.process(input("um can you refactor this function", app: "com.anthropic.claudefordesktop"))
        #expect(output.style == .clean)
        #expect(!output.insertionText.hasSuffix("."))
        #expect(output.insertionText.hasPrefix("Can you refactor this function"))
        // A question keeps its mark.
        let question = await DictationPipeline.process(input("is it ready question mark", app: "com.openai.codex"))
        #expect(question.insertionText == "Is it ready?")
    }

    @Test("Terminals get one line: every line break becomes a space, nothing trails")
    func terminalFlattening() async {
        let raw = "fix the bug new line then run the tests new paragraph and commit"
        let formatted = DictationFormatter.format(raw, style: .clean, options: .init(endsWithPeriod: false))
        #expect(formatted.contains("\n"))  // the formatter did make lines
        let output = await DictationPipeline.process(input(raw, app: "com.googlecode.iterm2"))
        #expect(output.formattedText == formatted)
        let hasLineBreak = output.insertionText.contains(where: \.isNewline)
        #expect(!hasLineBreak)
        #expect(!output.insertionText.contains("  "))
        #expect(!output.insertionText.hasSuffix(" "))
        #expect(!output.insertionText.hasSuffix("."))
        #expect(output.insertionText == formatted.split(whereSeparator: \.isNewline).joined(separator: " "))
        // Other apps keep the lines.
        let notes = await DictationPipeline.process(input(raw, app: "com.apple.Notes"))
        #expect(notes.insertionText.contains("\n"))
    }

    @Test("Flattening collapses each break run (with its spaces) to one space and keeps list markers")
    func flatteningRules() {
        #expect(DictationPipeline.flatteningNewlines("a\nb") == "a b")
        #expect(DictationPipeline.flatteningNewlines("a \n\n  b\r\nc\u{2028}d") == "a b c d")
        #expect(DictationPipeline.flatteningNewlines("\n  - milk\n- eggs\n") == "- milk - eggs")
        #expect(DictationPipeline.flatteningNewlines("1. Update the readme\n2. Run the tests") == "1. Update the readme 2. Run the tests")
        #expect(DictationPipeline.flatteningNewlines("keep  double\tspaces") == "keep  double\tspaces")
        #expect(DictationPipeline.flatteningNewlines("\n\n") == "")
    }

    @Test("The insertion joins cleanly to the text around the cursor")
    func spacingJoin() async {
        let afterWord = await DictationPipeline.process(input(filler, before: "Hi", after: "world"))
        #expect(afterWord.insertionText == " So I think we should meet tomorrow at three. ")
        let afterSpace = await DictationPipeline.process(input(filler, before: "Hi ", after: nil))
        #expect(afterSpace.insertionText == "So I think we should meet tomorrow at three.")
        let beforePunctuation = await DictationPipeline.process(input("hello", before: "(", after: ")"))
        #expect(beforePunctuation.insertionText == "Hello.")
        #expect(afterWord.insertionText == DictationFormatter.insertionText(for: afterWord.cleanedText, before: "Hi", after: "world"))
    }

    @Test("Empty or blank raw text inserts nothing and never calls cleanup")
    func emptyRaw() async {
        let log = RequestLog()
        let stage = FakeCleanup { request in
            log.add(request)
            return "should not be used"
        }
        for raw in ["", "   ", "\n\n", "um uh"] {
            let output = await DictationPipeline.process(input(raw, before: "Hi", after: "there"), cleanup: stage)
            #expect(output.insertionText == "", "raw \(raw.debugDescription)")
            #expect(output.cleanup == .skipped)
        }
        #expect(log.all.isEmpty)
    }

    @Test("Applied cleanup replaces the text; it sees the formatted text, style, app, and vocabulary")
    func appliedCleanup() async throws {
        var preferences = MacDictationPreferences()
        preferences.vocabulary = DictationVocabulary(terms: ["Afterword"])
        let log = RequestLog()
        let stage = FakeCleanup { request in
            log.add(request)
            return "  We should meet tomorrow at 3.\n"
        }
        let output = await DictationPipeline.process(
            input(filler, app: "com.apple.mail", before: "Hi", preferences: preferences),
            cleanup: stage
        )
        #expect(output.cleanup == .applied)
        #expect(output.style == .polished)
        #expect(output.formattedText == "So I think we should meet tomorrow at three.")
        #expect(output.cleanedText == "We should meet tomorrow at 3.")
        #expect(output.insertionText == " We should meet tomorrow at 3.")
        let request = try #require(log.all.first)
        #expect(request.text == output.formattedText)
        #expect(request.style == .polished)
        #expect(request.appBundleID == "com.apple.mail")
        #expect(request.vocabulary == preferences.vocabulary)
    }

    @Test("A slow cleanup times out and the formatter's text is inserted")
    func slowCleanup() async {
        let stage = FakeCleanup { _ in
            try await Task.sleep(for: .seconds(10))
            return "too late"
        }
        let start = ContinuousClock.now
        let output = await DictationPipeline.process(input(filler), cleanup: stage, cleanupDeadline: .milliseconds(50))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(output.cleanup == .timedOut)
        #expect(output.cleanedText == output.formattedText)
        #expect(output.insertionText == "So I think we should meet tomorrow at three.")
        #expect(output.cleanupMs >= 40)
    }

    @Test("A cleanup that ignores cancellation never blocks the insertion")
    func uncooperativeCleanup() async {
        let stage = FakeCleanup { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { continuation.resume() }
            }
            return "too late"
        }
        let start = ContinuousClock.now
        let output = await DictationPipeline.process(input(filler), cleanup: stage, cleanupDeadline: .milliseconds(50))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(output.cleanup == .timedOut)
        #expect(output.insertionText == output.formattedText)
    }

    @Test("A throwing cleanup fails over to the formatter's text")
    func throwingCleanup() async {
        let stage = FakeCleanup { _ in throw CleanupFailure() }
        let output = await DictationPipeline.process(input(filler, before: "Hi"), cleanup: stage)
        #expect(output.cleanup == .failed)
        #expect(output.cleanedText == output.formattedText)
        #expect(output.insertionText == " So I think we should meet tomorrow at three.")
    }

    @Test("Blank cleanup output counts as failed")
    func blankCleanup() async {
        let stage = FakeCleanup { _ in " \n " }
        let output = await DictationPipeline.process(input(filler), cleanup: stage)
        #expect(output.cleanup == .failed)
        #expect(output.insertionText == "So I think we should meet tomorrow at three.")
    }

    @Test("Terminal flattening applies to cleanup output too, and nothing ends in a newline")
    func cleanupFlattenedAndNoTrailingNewline() async {
        let multiline = FakeCleanup { _ in "First line\nSecond line\n\n" }
        let terminal = await DictationPipeline.process(input(filler, app: "com.apple.Terminal"), cleanup: multiline)
        #expect(terminal.cleanup == .applied)
        #expect(terminal.insertionText == "First line Second line")

        let notes = await DictationPipeline.process(input(filler, app: "com.apple.Notes", after: "next"), cleanup: multiline)
        #expect(notes.insertionText == "First line\nSecond line ")

        var verbatim = MacDictationPreferences()
        verbatim.style = .verbatim
        let raw = await DictationPipeline.process(input("hello there\n\n", preferences: verbatim))
        #expect(raw.insertionText == "hello there")
    }

    @Test("A cancelled caller falls back to the formatter's text")
    func cancelledCaller() async {
        let stage = FakeCleanup { _ in
            try await Task.sleep(for: .seconds(10))
            return "too late"
        }
        let task = Task { await DictationPipeline.process(input(filler), cleanup: stage, cleanupDeadline: .seconds(10)) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let start = ContinuousClock.now
        let output = await task.value
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(output.cleanup == .failed)
        #expect(output.insertionText == output.formattedText)
    }
}

// MARK: - Latency

@Suite("Dictation Latency Timings and Proof-Gate Stats")
struct DictationLatencyTests {
    private let full = DictationStageTimings(
        keyDown: 98.0,
        keyUp: 100.0,
        captureEnd: 100.2,
        asrStart: 100.2,
        asrEnd: 100.321,
        formatEnd: 100.323,
        insertEnd: 100.341
    )

    @Test("Derived durations are rounded milliseconds")
    func derived() {
        #expect(full.releaseToInsertMs == 341)
        #expect(full.asrMs == 121)
        #expect(full.heldMs == 2_000)
        #expect(full.tailMs == 200)
        #expect(full.formatMs == 2)
        #expect(full.cleanupMs == nil)
        #expect(full.insertMs == 18)
    }

    @Test("Missing or negative spans are nil")
    func nilSafe() {
        let empty = DictationStageTimings()
        #expect(empty.releaseToInsertMs == nil && empty.asrMs == nil && empty.heldMs == nil)
        #expect(DictationStageTimings(keyUp: 5).releaseToInsertMs == nil)
        #expect(DictationStageTimings(keyUp: 5, insertEnd: 4).releaseToInsertMs == nil)
        #expect(DictationStageTimings(asrStart: 2, asrEnd: 2).asrMs == 0)
        #expect(DictationStageTimings(keyDown: 1, keyUp: .nan).heldMs == nil)
    }

    @Test("Summary lists the known parts")
    func summary() {
        #expect(full.summary == "release→insert 341 ms (tail 200, asr 121, format 2, insert 18)")

        var cleaned = full
        cleaned.cleanupEnd = 100.4
        cleaned.insertEnd = 100.42
        #expect(cleaned.summary == "release→insert 420 ms (tail 200, asr 121, format 2, cleanup 77, insert 20)")

        #expect(DictationStageTimings(keyUp: 1, insertEnd: 1.182).summary == "release→insert 182 ms")
        #expect(DictationStageTimings().summary == "release→insert ? ms")
        #expect(DictationStageTimings(asrStart: 1, asrEnd: 1.05).summary == "release→insert ? ms (asr 50)")
    }

    @Test("Timings round-trip through JSON with missing stages")
    func timingsCodable() throws {
        let partial = DictationStageTimings(keyDown: 1.5, keyUp: 2.25, insertEnd: 2.5)
        let decoded = try JSONDecoder().decode(DictationStageTimings.self, from: JSONEncoder().encode(partial))
        #expect(decoded == partial)
    }

    private func sample(_ ms: Int, audio: Int = 5_000) -> DictationLatencySample {
        DictationLatencySample(date: Date(timeIntervalSince1970: 0), releaseToInsertMs: ms, asrMs: ms / 2, audioDurationMs: audio, engineID: "parakeet")
    }

    @Test("Recording keeps only the newest window")
    func window() {
        var stats = DictationLatencyStats()
        for index in 0..<(DictationLatencyStats.window + 5) {
            stats.record(sample(index))
        }
        #expect(stats.count == DictationLatencyStats.window)
        #expect(stats.samples.first?.releaseToInsertMs == 5)
        #expect(stats.samples.last?.releaseToInsertMs == DictationLatencyStats.window + 4)

        let seeded = DictationLatencyStats(samples: (0..<300).map { sample($0) })
        #expect(seeded.count == DictationLatencyStats.window)
        #expect(seeded.samples.first?.releaseToInsertMs == 100)
    }

    @Test("Nearest-rank percentiles")
    func percentiles() {
        let hundred = DictationLatencyStats(samples: (1...100).shuffled().map { sample($0) })
        #expect(hundred.p50 == 50)
        #expect(hundred.p95 == 95)
        #expect(hundred.percentile(100) == 100)
        #expect(hundred.percentile(0) == 1)
        #expect(hundred.percentile(-10) == 1)
        #expect(hundred.percentile(250) == 100)
        #expect(hundred.percentile(.nan) == nil)

        let ten = DictationLatencyStats(samples: stride(from: 100, through: 10, by: -10).map { sample($0) })
        #expect(ten.p95 == 100)
        #expect(ten.percentile(90) == 90)
        #expect(ten.p50 == 50)
        #expect(ten.percentile(51) == 60)

        #expect(DictationLatencyStats().p50 == nil)
    }

    @Test("Only utterances up to 30 s count")
    func gateEligibility() {
        let stats = DictationLatencyStats(samples: [
            sample(100, audio: 30_000),
            sample(9_000, audio: 30_001),
            sample(200, audio: 1_000),
        ])
        #expect(stats.gateEligibleCount == 2)
        #expect(stats.percentile(100) == 200)
        #expect(DictationLatencyStats(samples: [sample(100, audio: 60_000)]).p95 == nil)
    }

    @Test("The proof gate needs enough samples, then p95 under 300 ms")
    func proofGate() {
        var stats = DictationLatencyStats()
        for _ in 0..<(DictationLatencyStats.minimumGateSamples - 1) {
            stats.record(sample(100))
        }
        // Long utterances never count toward the minimum.
        for _ in 0..<10 { stats.record(sample(100, audio: 45_000)) }
        #expect(stats.meetsProofGate == nil)
        stats.record(sample(299))
        #expect(stats.meetsProofGate == true)

        let slowTail = DictationLatencyStats(samples: Array(repeating: sample(100), count: 18) + [sample(400), sample(400)])
        #expect(slowTail.p95 == 400)
        #expect(slowTail.meetsProofGate == false)

        let atGate = DictationLatencyStats(samples: Array(repeating: sample(300), count: 20))
        #expect(atGate.meetsProofGate == false)
    }
}

// MARK: - History

@Suite("Dictation History")
struct DictationHistoryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000.123)
    private let day: TimeInterval = 86_400

    private func entry(_ text: String, age: TimeInterval = 0, id: UUID = UUID()) -> DictationHistoryEntry {
        DictationHistoryEntry(
            id: id,
            createdAt: now.addingTimeInterval(-age),
            text: text,
            rawText: text.lowercased(),
            engineID: ParakeetModelCatalog.engineID,
            model: "fluid-speech-pro",
            style: .clean,
            appBundleID: "com.apple.Notes",
            appName: "Notes",
            audioDurationMs: 1_500,
            insertion: .paste,
            timings: DictationStageTimings(keyDown: 1, keyUp: 2.5, captureEnd: 2.75, asrStart: 2.75, asrEnd: 2.875, insertEnd: 3)
        )
    }

    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-history-tests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Add inserts newest first; last skips blank text")
    func addAndLast() {
        var history = DictationHistory()
        #expect(history.last == nil)
        history.add(entry("First."), now: now, retention: 30 * day)
        history.add(entry("   \n"), now: now, retention: 30 * day)
        history.add(entry(""), now: now, retention: 30 * day)
        #expect(history.entries.map(\.text) == ["", "   \n", "First."])
        #expect(history.last?.text == "First.")
        history.add(entry("Second."), now: now, retention: 30 * day)
        #expect(history.last?.text == "Second.")
    }

    @Test("Pruning drops entries past retention and beyond the maximum count")
    func pruning() {
        var history = DictationHistory(entries: [
            entry("fresh", age: 0),
            entry("at cutoff", age: day),
            entry("stale", age: day + 1),
            entry("ancient", age: 400 * day),
        ])
        history.prune(now: now, retention: day)
        #expect(history.entries.map(\.text) == ["fresh", "at cutoff"])

        var big = DictationHistory()
        for index in 0..<(DictationHistory.maxEntries + 5) {
            big.add(entry("entry \(index)"), now: now, retention: 30 * day)
        }
        #expect(big.entries.count == DictationHistory.maxEntries)
        #expect(big.entries.first?.text == "entry \(DictationHistory.maxEntries + 4)")
        #expect(big.entries.last?.text == "entry 5")

        // Adding prunes stale entries too.
        var aging = DictationHistory(entries: [entry("old", age: 3 * day)])
        aging.add(entry("new"), now: now, retention: 2 * day)
        #expect(aging.entries.map(\.text) == ["new"])
    }

    @Test("Remove by id and remove all")
    func removal() {
        let keep = UUID()
        let drop = UUID()
        var history = DictationHistory(entries: [entry("a", id: keep), entry("b", id: drop)])
        history.remove(id: drop)
        #expect(history.entries.map(\.id) == [keep])
        history.removeAll()
        #expect(history.entries.isEmpty)
    }

    @Test("A missing file loads empty without creating anything")
    func loadMissing() {
        let folder = temporaryFolder()
        let url = folder.appendingPathComponent("history.json")
        #expect(DictationHistory.load(from: url) == DictationHistory())
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("Save round-trips, creates the folder, and is owner-only and excluded from backup")
    func saveAndLoad() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Dictation/history.json")
        var history = DictationHistory()
        history.add(entry("Older.", age: 60), now: now, retention: 30 * day)
        history.add(entry("Newer."), now: now, retention: 30 * day)

        try history.save(to: url)
        #expect(DictationHistory.load(from: url) == history)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        // Overwriting keeps the permissions and leaves no temporary files behind.
        history.add(entry("Newest."), now: now, retention: 30 * day)
        try history.save(to: url)
        #expect(DictationHistory.load(from: url).entries.map(\.text) == ["Newest.", "Newer.", "Older."])
        let again = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((again[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let contents = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(contents == ["history.json"])

        // Dates are stored as millisecond ISO-8601 strings, like the rest of Afterword's state.
        let json = try String(contentsOf: url, encoding: .utf8)
        #expect(json.contains("\"2027-01-15T08:00:00.123Z\""))
        #expect(json.contains("\"version\" : 1"))
    }

    @Test("A corrupt file is moved aside and loads empty")
    func corruptFile() throws {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("history.json")
        try Data("{ not json".utf8).write(to: url)

        #expect(DictationHistory.load(from: url) == DictationHistory())
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(contents.count == 1)
        #expect(contents.first?.hasPrefix("history.corrupt-") == true)
        #expect(contents.first?.hasSuffix(".json") == true)

        // A fresh save afterwards works.
        try DictationHistory(entries: [entry("Fresh.")]).save(to: url)
        #expect(DictationHistory.load(from: url).last?.text == "Fresh.")
    }
}

// MARK: - Sample Buffer

@Suite("Dictation Sample Buffer")
struct DictationSampleBufferTests {
    @Test("Appends up to the limit, then drops the rest and flags it")
    func limit() {
        var buffer = DictationSampleBuffer(maxDuration: 0.001)  // 16 samples
        #expect(buffer.maxSamples == 16)
        buffer.append(contentsOf: [Float](repeating: 0.5, count: 10))
        #expect(buffer.samples.count == 10)
        #expect(!buffer.didHitLimit)
        buffer.append(contentsOf: [Float](repeating: 0.25, count: 10))
        #expect(buffer.samples.count == 16)
        #expect(buffer.didHitLimit)
        #expect(buffer.samples[9] == 0.5 && buffer.samples[10] == 0.25)
        buffer.append(contentsOf: [1, 1, 1])
        #expect(buffer.samples.count == 16)
        #expect(buffer.samples.last == 0.25)

        buffer.reset()
        #expect(buffer.samples.isEmpty)
        #expect(!buffer.didHitLimit)
        buffer.append(contentsOf: [Float](repeating: 0.1, count: 16))
        #expect(buffer.samples.count == 16)
        #expect(buffer.didHitLimit)  // reaching the limit exactly sets it
    }

    @Test("Empty appends and a zero-length buffer")
    func edgeCases() {
        var buffer = DictationSampleBuffer()
        buffer.append(contentsOf: [])
        #expect(buffer.samples.isEmpty && !buffer.didHitLimit)

        var none = DictationSampleBuffer(maxDuration: 0)
        #expect(none.maxSamples == 0)
        none.append(contentsOf: [0.1, 0.2])
        #expect(none.samples.isEmpty && none.didHitLimit)

        #expect(DictationSampleBuffer(maxDuration: -5).maxSamples == 0)
        #expect(DictationSampleBuffer(maxDuration: .infinity).maxSamples == 0)
    }

    @Test("Default limit is the maximum utterance; ~30 s is reserved up front")
    func capacity() {
        let buffer = DictationSampleBuffer()
        #expect(buffer.maxSamples == Int(MacDictationPreferences.maxUtteranceSeconds * 16_000))
        #expect(buffer.samples.capacity >= 30 * 16_000)
        #expect(buffer.samples.capacity < buffer.maxSamples)
    }

    @Test("Duration in milliseconds")
    func duration() {
        var buffer = DictationSampleBuffer()
        #expect(buffer.durationMs == 0)
        buffer.append(contentsOf: [Float](repeating: 0, count: 16_000))
        #expect(buffer.durationMs == 1_000)
        buffer.append(contentsOf: [Float](repeating: 0, count: 8))
        #expect(buffer.durationMs == 1_001)
    }

    @Test("Padding adds trailing silence up to the minimum duration")
    func padding() {
        var buffer = DictationSampleBuffer()
        #expect(buffer.padded(toMinimumDuration: 0.5) == [Float](repeating: 0, count: 8_000))
        buffer.append(contentsOf: [Float](repeating: 0.3, count: 4_000))
        let padded = buffer.padded(toMinimumDuration: 1.0)
        #expect(padded.count == 16_000)
        #expect(padded.prefix(4_000).allSatisfy { $0 == 0.3 })
        #expect(padded.suffix(12_000).allSatisfy { $0 == 0 })
        #expect(buffer.samples.count == 4_000)  // the buffer itself is unchanged
        #expect(buffer.padded(toMinimumDuration: 0.1) == buffer.samples)
        #expect(buffer.padded(toMinimumDuration: 0) == buffer.samples)
        #expect(buffer.padded(toMinimumDuration: -1) == buffer.samples)
        #expect(buffer.padded(toMinimumDuration: .nan) == buffer.samples)
    }

    private func level(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { DictationSampleBuffer.level(of: $0) }
    }

    @Test("Level maps RMS dBFS from -60…0 to 0…1")
    func levels() {
        #expect(level([]) == 0)
        #expect(level([0, 0, 0]) == 0)
        #expect(level([1, -1, 1, -1]) == 1)
        #expect(level([4, -4]) == 1)
        #expect(abs(level([Float](repeating: 0.1, count: 64)) - 2.0 / 3.0) < 0.0001)  // -20 dB
        #expect(abs(level([Float](repeating: 0.001, count: 64))) < 0.0001)  // -60 dB
        #expect(level([Float](repeating: 0.0001, count: 64)) == 0)  // below the floor
        let sine = (0..<1_600).map { Float(sin(Double($0) * 2 * .pi / 16)) }
        #expect(abs(level(sine) - Float((60 - 3.0103) / 60)) < 0.001)  // -3 dB
        #expect(level([.nan, 0.5]) == 0)
    }
}

// MARK: - Audit regressions

@Suite("Mac Dictation Audit Regressions")
struct MacDictationAuditRegressionTests {
    @Test("One malformed replacement drops only itself, never the whole dictionary")
    func lossyVocabulary() throws {
        let id = UUID()
        let json = """
        {"terms":["Afterword","kubectl"],"replacements":[
          {"id":"\(id.uuidString)","from":"after word","to":"Afterword"},
          {"from":"no id","to":"broken"},
          {"id":"not-a-uuid","from":"x","to":"y"}
        ]}
        """
        let vocabulary = try JSONDecoder().decode(DictationVocabulary.self, from: Data(json.utf8))
        #expect(vocabulary.terms == ["Afterword", "kubectl"])
        #expect(vocabulary.replacements == [DictationReplacement(id: id, from: "after word", to: "Afterword")])
        // Round-trips through the encoder unchanged.
        let again = try JSONDecoder().decode(DictationVocabulary.self, from: JSONEncoder().encode(vocabulary))
        #expect(again == vocabulary)
    }

    @Test("Mac preferences keep the dictionary when one replacement is unreadable")
    func preferencesKeepDictionary() throws {
        let json = """
        {"style":"clean","vocabulary":{"terms":["Parakeet"],"replacements":[{"from":"oops"}]}}
        """
        let preferences = try JSONDecoder().decode(MacDictationPreferences.self, from: Data(json.utf8))
        #expect(preferences.vocabulary.terms == ["Parakeet"])
        #expect(preferences.vocabulary.replacements.isEmpty)
    }

    @Test("Terminals get one line even with per-app styles off")
    func terminalFlatteningIsASafetyRule() {
        var preferences = MacDictationPreferences()
        preferences.perAppProfiles = false
        #expect(preferences.flattensNewlines(forBundleID: "com.apple.Terminal"))
        #expect(preferences.resolvedProfile(forBundleID: "com.apple.Terminal").flattensNewlines)
        #expect(preferences.resolvedProfile(forBundleID: "com.apple.Terminal").style == preferences.style)
        #expect(!preferences.flattensNewlines(forBundleID: "com.apple.Notes"))
        #expect(!preferences.flattensNewlines(forBundleID: nil))
    }

    @Test("Paste Last's one-line rule matches the pipeline's")
    func flattenedToOneLine() {
        #expect(DictationPipeline.flattenedToOneLine("rm -rf build\nls\n\n  echo done\n") == "rm -rf build ls echo done")
        #expect(DictationPipeline.flattenedToOneLine("one line") == "one line")
        #expect(DictationPipeline.flattenedToOneLine("tabs\tstay\nbut lines go") == "tabs\tstay but lines go")
    }
}
