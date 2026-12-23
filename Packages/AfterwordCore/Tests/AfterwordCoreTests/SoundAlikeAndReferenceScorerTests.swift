import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

/// A small, deterministic stand-in for a real spelling dictionary (`NSSpellChecker` /
/// `UITextChecker` lowercase lookups): ordinary English words that collide with listed names or
/// technical terms. Proper names are deliberately absent.
private let commonWordLexicon: Set<String> = [
    "commute", "curser", "sandy", "morning", "fill", "free", "less", "lie", "may", "meet", "new",
    "wait", "mark", "will", "rusty", "carol", "summer", "candy", "berry", "cherry", "commuter",
]

private let isCommonTestWord: @Sendable (String) -> Bool = { commonWordLexicon.contains($0) }

@Suite("Sound-Alike Dictionary Spelling (Hex Port + Technical Terms)")
struct SoundAlikeSpellingTests {
    private func spell(
        _ terms: [String],
        _ text: String,
        language: String = "en-US",
        allowDistinctiveLowercaseTerms: Bool = false
    ) -> String {
        SoundAlikeSpelling.apply(
            terms,
            to: text,
            language: language,
            allowDistinctiveLowercaseTerms: allowDistinctiveLowercaseTerms
        )
    }

    @Test("Rewrites proper names and possessives heard with alternate spellings")
    func rewritesProperNamesAndPossessives() {
        let names = ["Stacey", "Jon", "Katherine", "Sara", "Kris", "Aimee", "Bryan", "Rachael", "Meghan", "Phillip"]
        #expect(spell(names, "Can you send the invoice to Stacy tomorrow?") == "Can you send the invoice to Stacey tomorrow?")
        #expect(spell(names, "Stacy and John are coming over tonight.") == "Stacey and Jon are coming over tonight.")
        #expect(spell(names, "We're going to Catherine's party.") == "We're going to Katherine's party.")
        #expect(spell(names, "I borrowed Sarah’s car.") == "I borrowed Sara’s car.")
        #expect(spell(names, "Chris sent over the designs.") == "Kris sent over the designs.")
        #expect(spell(names, "Thanks, Amy, that helped.") == "Thanks, Aimee, that helped.")
        #expect(spell(names, "Brian booked it with Rachel and Megan.") == "Bryan booked it with Rachael and Meghan.")
        #expect(spell(names, "Philip is late.") == "Phillip is late.")
    }

    @Test("Phonetic SoundKey fallback only fires inside a sentence and never inside titles")
    func phoneticOnlyInsideSentence() {
        #expect(spell(["Geoff"], "Let's invite Jeff to the dinner.") == "Let's invite Geoff to the dinner.")
        #expect(spell(["Vercel"], "We deploy the site on Versal.") == "We deploy the site on Vercel.")
        #expect(spell(["Geoff"], "Jeff fixed the printer.") == "Jeff fixed the printer.")
        #expect(spell(["Geoff"], "Done. Jeff fixed it.") == "Done. Jeff fixed it.")
        #expect(spell(["Studio"], "We read A Study in Scarlet.") == "We read A Study in Scarlet.")
    }

    @Test("Leaves lowercase prose, all-caps, listed words, non-English, and ties untouched")
    func guardsAgainstFalseRewrites() {
        #expect(spell(["Marc"], "I mark the spot.") == "I mark the spot.")
        #expect(spell(["Jon"], "Join us. Jen and Jan came.") == "Join us. Jen and Jan came.")
        #expect(spell(["Aimee"], "Aim higher. Am I late?") == "Aim higher. Am I late?")
        #expect(spell(["Rune"], "Run the tests.") == "Run the tests.")
        #expect(spell(["Sara", "Sarah"], "Sarah and Sara met.") == "Sarah and Sara met.")
        #expect(spell(["kubectl", "Al"], "Ask Cubectl and Al.") == "Ask Cubectl and Al.")
        #expect(spell(["Stacey"], "STACY said hi.") == "STACY said hi.")
        #expect(spell(["Stacey"], "Stacy hat angerufen.", language: "de-DE") == "Stacy hat angerufen.")
        #expect(spell(["Stacey", "Stacie"], "Ask Stacy.") == "Ask Stacy.")
    }

    @Test("Prompt/code mode matches distinctive >=6-letter lowercase technical terms without touching prose")
    func distinctiveLowercaseTechnicalTerms() {
        let terms = ["kubectl", "bigballpy", "darkoboost", "git", "ruff", "tmux"]
        // Capitalized ASR guesses observed on Mac Studio M4 bench
        #expect(spell(terms, "Qbectl apply -f deployment.yaml", allowDistinctiveLowercaseTerms: true) == "kubectl apply -f deployment.yaml")
        #expect(spell(terms, "Ask Cubectl to apply", allowDistinctiveLowercaseTerms: true) == "Ask kubectl to apply")
        #expect(spell(terms, "Check BigBulpy ingest", allowDistinctiveLowercaseTerms: true) == "Check bigballpy ingest")
        // Short (<6 letter) lowercase terms like git/ruff/tmux stay untouched to avoid prose collisions
        #expect(spell(terms, "Check rough format and git status", allowDistinctiveLowercaseTerms: true) == "Check rough format and git status")
    }

    @Test("DictationFormatter applies SoundAlikeSpelling across both Mac prompt and iPhone polished flows")
    func integratedWithFormatter() {
        let vocab = DictationVocabulary(terms: ["Stacey", "Geoff", "Vercel", "kubectl", "bigballpy"])
        let iphoneOut = DictationFormatter.format(
            "um send the link to Stacy and Jeff on Versal",
            style: .polished,
            vocabulary: vocab,
            options: .standard
        )
        #expect(iphoneOut == "Send the link to Stacey and Geoff on Vercel.")

        let promptOptions = DictationFormatter.Options(
            endsWithPeriod: false,
            codeSymbols: true,
            preserveLowercaseTerms: true
        )
        let macPromptOut = DictationFormatter.format(
            "Qbectl apply dash f deployment dot yaml and check BigBulpy",
            style: .clean,
            vocabulary: vocab,
            options: promptOptions
        )
        #expect(macPromptOut == "kubectl apply -f deployment.yaml and check bigballpy")

        // Verbatim stays untouched by SoundAlikeSpelling
        let verbatimOut = DictationFormatter.format(
            "Stacy and Jeff on Versal",
            style: .verbatim,
            vocabulary: vocab,
            options: .standard
        )
        #expect(verbatimOut == "Stacy and Jeff on Versal")
    }

    @Test("Zero false rewrites across prose controls and realistic dev+name dictionary")
    func zeroProseFalsePositives() {
        let dictionary = [
            "Stacey", "Geoff", "Katherine", "Sara", "Jon", "Marc", "Aidan", "Vercel", "Qubit",
            "Afterword", "CloudKit", "PostgreSQL", "FastAPI", "WhisperKit", "Supabase", "DuckDB",
            "docker", "python", "kubectl", "pytest", "parquet", "sqlite", "postgres",
            "terraform", "ansible", "webpack", "esbuild", "bigballpy", "darkoboost", "xcodebuild",
        ]
        let controls = [
            "Doctor said the patient will recover by Friday.",
            "Darker clouds gathered over the harbor before dusk.",
            "Market prices shifted after the quarterly report.",
            "Server latency stayed under fifty milliseconds all week.",
            "Packet loss spiked during the regional failover test.",
            "Target revenue beat guidance by two percent.",
            "Center the modal dialog before capturing the screenshot.",
            "Faster builds save hours across the engineering team.",
            "Winter storms delayed freight across three states.",
            "Ticket sales opened at nine o'clock sharp.",
            "Qatar Airways announced a new direct flight.",
            "Quincy Jones produced some of the biggest records in history.",
            "Quick summary of the call from this morning.",
            "Mark the calendar for Tuesday afternoon.",
            "We read A Study in Scarlet last weekend.",
            "Rough estimates put the migration at three days.",
            "Check the git status before pushing to main.",
            "Please underscore the risks and slash unnecessary spend.",
        ]
        for sentence in controls {
            #expect(
                SoundAlikeSpelling.apply(dictionary, to: sentence, language: "en", allowDistinctiveLowercaseTerms: false) == sentence,
                "Standard mode altered prose control: \(sentence)"
            )
            #expect(
                SoundAlikeSpelling.apply(dictionary, to: sentence, language: "en", allowDistinctiveLowercaseTerms: true) == sentence,
                "Prompt mode altered prose control: \(sentence)"
            )
        }
        // Leading Q+consonant also fixes "Qbit" -> "Qubit", while mid-sentence "Mark" still maps to "Marc"
        #expect(SoundAlikeSpelling.apply(dictionary, to: "Measure the Qbit coherence time.") == "Measure the Qubit coherence time.")
        #expect(SoundAlikeSpelling.apply(dictionary, to: "Ask Mark to review the PR.") == "Ask Marc to review the PR.")
    }
}

@Suite("Sound-Alike Regression Guards (Literals, Short Words, Common Words)")
struct SoundAlikeRegressionGuardTests {
    private func spell(
        _ terms: [String],
        _ text: String,
        prompt: Bool = false,
        isCommonWord: (@Sendable (String) -> Bool)? = nil
    ) -> String {
        SoundAlikeSpelling.apply(
            terms,
            to: text,
            language: "en-US",
            allowDistinctiveLowercaseTerms: prompt,
            isCommonWord: isCommonWord
        )
    }

    @Test("Names inside e-mails, URLs, paths, snake_case, flags, and other literal tokens are never respelled")
    func literalTokensUntouched() {
        let names = ["Stacey", "Geoff"]
        let literals = [
            "Email Stacy@example.com today.",
            "Open /tmp/Stacy.swift now.",
            "Edit /Users/Stacy/config.json please.",
            "Set Stacy_id to five.",
            "Pass --Stacy to the script.",
            "Visit https://stacy.example.com/Stacy today.",
            "Write to ops+Stacy@example.com today.",
            "Open C:\\Users\\Stacy\\notes.txt now.",
            "Run deploy --user=Stacy now.",
            "Tag #Stacy in the post.",
            "Ping @Stacy in Slack.",
            "Echo $Stacy in the shell.",
            "Wrap `Stacy` in backticks.",
            "Use Stacy.Jones as the handle.",
            "Call Stacy-Ann later.",
            "Read ~/Jeff/notes.md first.",
            "Mail Jeff@example.com and Stacy@example.com today.",
        ]
        for text in literals {
            #expect(spell(names, text) == text, "Standard mode respelled a literal: \(text)")
            #expect(spell(names, text, prompt: true, isCommonWord: isCommonTestWord) == text, "Prompt mode respelled a literal: \(text)")
        }
        // The same names as spoken words still take the listed spelling, even next to a literal.
        #expect(spell(names, "Ask Stacy about Stacy@example.com.") == "Ask Stacey about Stacy@example.com.")
        #expect(spell(names, "Ask Jeff about /home/Jeff/notes.md.") == "Ask Geoff about /home/Jeff/notes.md.")
        #expect(spell(names, "I talked to Stacy.") == "I talked to Stacey.")
        #expect(spell(names, "I told Stacy - the new lead - today.") == "I told Stacey - the new lead - today.")
        #expect(spell(names, "Thanks (Stacy) for the help.") == "Thanks (Stacey) for the help.")

        // Prompt mode's lowercase technical terms honor the same boundaries.
        let tech = ["kubectl"]
        #expect(spell(tech, "Open /tmp/Qbectl.swift now", prompt: true) == "Open /tmp/Qbectl.swift now")
        #expect(spell(tech, "Run Qbectl_wrapper now", prompt: true) == "Run Qbectl_wrapper now")
        #expect(spell(tech, "Set --Qbectl flag", prompt: true) == "Set --Qbectl flag")
        #expect(spell(tech, "Cubectl apply now", prompt: true) == "kubectl apply now")
    }

    @Test("Short words allow one sound-alike edit, longer ones two; months and weekdays are never names")
    func shortWordsAndCalendar() {
        #expect(SoundAlikeSpelling.maxEdits("new", "neon") == 1)
        #expect(SoundAlikeSpelling.maxEdits("may", "mae") == 1)
        #expect(SoundAlikeSpelling.maxEdits("jeff", "geoff") == 2)
        #expect(SoundAlikeSpelling.maxEdits("versal", "vercel") == 2)

        #expect(spell(["Mae"], "Let's meet in May.") == "Let's meet in May.")
        #expect(spell(["Mae"], "We meet in May with Mae.") == "We meet in May with Mae.")
        #expect(spell(["Neon"], "I moved to New York last year.") == "I moved to New York last year.")
        #expect(spell(["Neon"], "The New plan ships soon.") == "The New plan ships soon.")
        #expect(spell(["Jun"], "Ship it in June.") == "Ship it in June.")
        #expect(spell(["Augustin"], "Ship it in August.") == "Ship it in August.")
        for month in ["January", "March", "April", "May", "June", "July", "August", "Monday", "Friday"] {
            #expect(SoundAlikeSpelling.calendarWords.contains(month.lowercased()))
        }

        // Near-identical short names and longer two-edit names still match.
        #expect(spell(["Anne"], "Ask Ann about it.") == "Ask Anne about it.")
        #expect(spell(["Geoff"], "Let's invite Jeff to the dinner.") == "Let's invite Geoff to the dinner.")
        #expect(spell(["Vercel"], "We deploy the site on Versal.") == "We deploy the site on Vercel.")
    }

    @Test("Common words opening a sentence are never respelled as names")
    func commonSentenceOpeners() {
        #expect(spell(["Phil"], "Fill in the form.") == "Fill in the form.")
        #expect(spell(["Frey"], "Free up disk space.") == "Free up disk space.")
        #expect(spell(["Les"], "Less than five.") == "Less than five.")
        #expect(spell(["Lee"], "Lie down.") == "Lie down.")
        #expect(spell(["Mae"], "May I come in?") == "May I come in?")
        #expect(spell(["Wil"], "Will this work?") == "Will this work?")
        // The same names said mid-sentence still take the listed spelling.
        #expect(spell(["Phil"], "Call Phill tomorrow.") == "Call Phil tomorrow.")
        #expect(spell(["Frey"], "Ask Free about it.") == "Ask Frey about it.")

        let required = [
            "fill", "free", "less", "lie", "may", "new", "meet", "need", "wait", "walk", "warn", "wash",
            "wear", "week", "west", "wide", "wild", "wind", "wire", "wise", "wish", "wood", "word",
            "work", "wrap", "mark", "will", "grace", "chase",
        ]
        for word in required {
            #expect(SoundAlikeSpelling.commonSentenceOpeners.contains(word), "Missing opener: \(word)")
        }
    }

    @Test("isCommonWord keeps dictionary words at sentence start while real names are still fixed")
    func isCommonWordAtSentenceStart() {
        #expect(spell(["Sandie"], "Sandy beaches are nice.", isCommonWord: isCommonTestWord) == "Sandy beaches are nice.")
        #expect(spell(["Rusti"], "Rusty pipes leaked.", isCommonWord: isCommonTestWord) == "Rusty pipes leaked.")
        #expect(spell(["Stacey"], "Stacy approved it.", isCommonWord: isCommonTestWord) == "Stacey approved it.")
        #expect(spell(["Kris"], "Chris sent the designs.", isCommonWord: isCommonTestWord) == "Kris sent the designs.")
        // Mid-sentence, a capitalized name that is also a word still maps to the listed spelling.
        #expect(spell(["Marc"], "Ask Mark to review the PR.", isCommonWord: isCommonTestWord) == "Ask Marc to review the PR.")
    }

    @Test("Lowercase technical terms never take over common words, but capitalized ASR guesses still map")
    func lowercaseTechnicalTermsRespectCommonWords() {
        let terms = ["commit", "cursor", "kubectl", "bigballpy"]
        #expect(spell(terms, "My morning commute is long", prompt: true, isCommonWord: isCommonTestWord) == "My morning commute is long")
        #expect(spell(terms, "Move the curser left", prompt: true, isCommonWord: isCommonTestWord) == "Move the curser left")
        #expect(spell(terms, "Commute times are long", prompt: true, isCommonWord: isCommonTestWord) == "Commute times are long")
        #expect(spell(terms, "Ask the Commuter group", prompt: true, isCommonWord: isCommonTestWord) == "Ask the Commuter group")
        #expect(spell(terms, "Qbectl apply -f deployment.yaml", prompt: true, isCommonWord: isCommonTestWord) == "kubectl apply -f deployment.yaml")
        #expect(spell(terms, "Cubectl get pods", prompt: true, isCommonWord: isCommonTestWord) == "kubectl get pods")
        #expect(spell(terms, "Ask Cubectl to apply", prompt: true, isCommonWord: isCommonTestWord) == "Ask kubectl to apply")
        #expect(spell(terms, "Check BigBulpy ingest", prompt: true, isCommonWord: isCommonTestWord) == "Check bigballpy ingest")
        // A sentence-opening common word never becomes a lowercase technical term either.
        #expect(spell(["wonderful"], "Wonderfull work today", prompt: true) == "wonderful work today")
        #expect(spell(["sampler"], "Sample the data", prompt: true) == "Sample the data")
    }

    @Test("DictationFormatter threads isCommonWord into sound-alike spelling")
    func formatterThreadsIsCommonWord() {
        let prompt = DictationFormatter.Options(endsWithPeriod: false, codeSymbols: true, preserveLowercaseTerms: true)
        #expect(DictationFormatter.format(
            "my morning commute is long",
            style: .clean,
            vocabulary: DictationVocabulary(terms: ["commit"]),
            options: prompt,
            isCommonWord: isCommonTestWord
        ) == "My morning commute is long")
        #expect(DictationFormatter.format(
            "sandy beaches are nice",
            style: .polished,
            vocabulary: DictationVocabulary(terms: ["Sandie"]),
            isCommonWord: isCommonTestWord
        ) == "Sandy beaches are nice.")
        #expect(DictationFormatter.format(
            "email Stacy@example.com and ask Stacy",
            style: .polished,
            vocabulary: DictationVocabulary(terms: ["Stacey"]),
            isCommonWord: isCommonTestWord
        ) == "Email Stacy@example.com and ask Stacey.")
    }

    @Test(
        "Real-lexicon sweep: zero sentence-start and zero lowercase false positives with isCommonWord wired",
        .enabled(if: FileManager.default.isReadableFile(atPath: "/usr/share/dict/words"))
    )
    func realLexiconSweep() throws {
        let raw = try String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8)
        let lexiconWords = raw.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let word = String(line)
            guard word.count >= 3, word.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) }) else { return nil }
            return word
        }
        #expect(lexiconWords.count > 1_000)
        let lexicon = Set(lexiconWords)
        let isCommon: @Sendable (String) -> Bool = { lexicon.contains($0) }
        let dictionary = [
            // Personal names and products
            "Stacey", "Geoff", "Katherine", "Sara", "Jon", "Marc", "Aidan", "Phil", "Frey", "Les", "Lee",
            "Mae", "Kris", "Bryan", "Meghan", "Rachael", "Aimee", "Sandie", "Priya", "Neon", "Vercel",
            "Qubit", "Afterword", "CloudKit", "Supabase", "DuckDB", "WhisperKit", "PostgreSQL", "FastAPI",
            // Lowercase developer terms
            "kubectl", "pytest", "parquet", "sqlite", "postgres", "terraform", "ansible", "webpack",
            "esbuild", "bigballpy", "darkoboost", "xcodebuild", "docker", "python", "commit", "cursor",
        ]

        // Batches run concurrently (`apply` is pure); each reports the words it changed.
        let batchSize = 400
        let batches = stride(from: 0, to: lexiconWords.count, by: batchSize).map {
            Array(lexiconWords[$0..<min($0 + batchSize, lexiconWords.count)])
        }
        let findings = Mutex<(sentenceStart: [String], lowercase: [String])>(([], []))
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            let batch = batches[index]
            var sentenceStart: [String] = []
            var lowercase: [String] = []
            // Every word opens its own sentence, capitalized as an engine writes it.
            let openers = batch.map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }
            let sentenceText = openers.joined(separator: " ")
            for prompt in [false, true] {
                let output = SoundAlikeSpelling.apply(
                    dictionary, to: sentenceText, language: "en",
                    allowDistinctiveLowercaseTerms: prompt, isCommonWord: isCommon
                )
                if output != sentenceText {
                    let changed = zip(openers, output.split(separator: " ").map(String.init)).filter { $0 != $1 }
                    sentenceStart += changed.map { "\($0) -> \($1)" }
                }
            }
            // Every word mid-sentence and lowercase, in prompt/terminal mode.
            let prose = "we saw " + batch.joined(separator: " ") + " today"
            let output = SoundAlikeSpelling.apply(
                dictionary, to: prose, language: "en",
                allowDistinctiveLowercaseTerms: true, isCommonWord: isCommon
            )
            if output != prose {
                let changed = zip(prose.split(separator: " "), output.split(separator: " ")).filter { $0 != $1 }
                lowercase += changed.map { "\($0) -> \($1)" }
            }
            findings.withLock {
                $0.sentenceStart += sentenceStart
                $0.lowercase += lowercase
            }
        }
        let (sentenceStartFalsePositives, lowercaseFalsePositives) = findings.withLock { ($0.sentenceStart, $0.lowercase) }
        #expect(sentenceStartFalsePositives.isEmpty, "Sentence-start false positives: \(sentenceStartFalsePositives.prefix(20))")
        #expect(lowercaseFalsePositives.isEmpty, "Lowercase false positives: \(lowercaseFalsePositives.prefix(20))")
    }
}

@Suite("Dictation Pipeline Edit Mode and Post-Cleanup Spelling Guards")
struct DictationPipelineSpellingGuardTests {
    /// Records every request and answers with a fixed text, or the selection uppercased in Edit Mode.
    private final class RecordingStage: DictationCleanupStage, @unchecked Sendable {
        let reply: String?
        private let lock = NSLock()
        private var stored: [DictationCleanupRequest] = []

        init(reply: String? = nil) {
            self.reply = reply
        }

        var displayName: String { "Recording" }

        var requests: [DictationCleanupRequest] {
            lock.withLock { stored }
        }

        func cleanup(_ request: DictationCleanupRequest) async throws -> String {
            lock.withLock { stored.append(request) }
            if let selected = request.selectedText { return reply ?? selected.uppercased() }
            return reply ?? request.text
        }
    }

    private func run(
        _ raw: String,
        app: String?,
        selectedText: String? = nil,
        preferences: MacDictationPreferences,
        stage: RecordingStage,
        projectSymbols: [String] = [],
        isWord: (@Sendable (String) -> Bool)? = nil
    ) async -> DictationPipeline.Output {
        await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: raw,
                appBundleID: app,
                textBefore: nil,
                textAfter: nil,
                selectedText: selectedText,
                preferences: preferences,
                projectSymbols: projectSymbols,
                isWord: isWord
            ),
            cleanup: stage
        )
    }

    @Test("Edit Mode is off by default, in a fresh install and in saved preferences without the key")
    func editModeOffByDefault() throws {
        #expect(MacDictationPreferences().editModeEnabled == false)
        let empty = try JSONDecoder().decode(MacDictationPreferences.self, from: Data("{}".utf8))
        #expect(empty.editModeEnabled == false)
        let older = try JSONDecoder().decode(
            MacDictationPreferences.self,
            from: Data(#"{"cleanupTier":"foundationModels","showsHUD":false}"#.utf8)
        )
        #expect(older.editModeEnabled == false)
        #expect(older.cleanupTier == .foundationModels)
        let optedIn = try JSONDecoder().decode(MacDictationPreferences.self, from: Data(#"{"editModeEnabled":true}"#.utf8))
        #expect(optedIn.editModeEnabled == true)
        var preferences = MacDictationPreferences()
        preferences.editModeEnabled = true
        #expect(try JSONDecoder().decode(MacDictationPreferences.self, from: JSONEncoder().encode(preferences)).editModeEnabled)
    }

    @Test("A selection never reaches cleanup unless Edit Mode is on")
    func selectionIgnoredByDefault() async {
        let stage = RecordingStage()
        let out = await run("make this shorter", app: "com.apple.TextEdit", selectedText: "a long paragraph", preferences: MacDictationPreferences(), stage: stage)
        #expect(stage.requests.count == 1)
        #expect(stage.requests.first?.selectedText == nil)
        #expect(out.cleanup == .applied)
        #expect(out.insertionText == "Make this shorter.")
    }

    @Test("Terminals never enter Edit Mode, even with Edit Mode on and per-app profiles off")
    func terminalBlocksEditMode() async {
        var preferences = MacDictationPreferences()
        preferences.editModeEnabled = true
        for app in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable"] {
            for perApp in [true, false] {
                preferences.perAppProfiles = perApp
                let stage = RecordingStage()
                let out = await run("summarize this", app: app, selectedText: "rm -rf build && make", preferences: preferences, stage: stage)
                #expect(stage.requests.first?.selectedText == nil, "\(app) perApp=\(perApp) exposed the selection")
                #expect(!out.insertionText.contains("RM -RF"), "\(app) perApp=\(perApp) rewrote the scrollback")
            }
        }
        // A user override that flattens newlines counts as a terminal too.
        preferences.perAppProfiles = true
        preferences.appProfiles = DictationAppProfiles(overrides: ["com.example.shell": DictationAppProfile(flattensNewlines: true)])
        let overrideStage = RecordingStage()
        _ = await run("summarize this", app: "com.example.shell", selectedText: "scrollback", preferences: preferences, stage: overrideStage)
        #expect(overrideStage.requests.first?.selectedText == nil)

        // The shared predicate the app uses before reading a selection says the same.
        #expect(!preferences.editModeApplies(forBundleID: "com.apple.Terminal", isSecureTarget: false))
        #expect(!preferences.editModeApplies(forBundleID: "com.example.shell", isSecureTarget: false))
        #expect(!preferences.editModeApplies(forBundleID: "com.apple.TextEdit", isSecureTarget: true))
        #expect(preferences.editModeApplies(forBundleID: "com.apple.TextEdit", isSecureTarget: false))
        #expect(preferences.editModeApplies(forBundleID: nil, isSecureTarget: false))
        #expect(!MacDictationPreferences().editModeApplies(forBundleID: "com.apple.TextEdit", isSecureTarget: false))

        // Positive control: an ordinary editor still rewrites the selection.
        let editorStage = RecordingStage()
        let edited = await run("uppercase it", app: "com.apple.TextEdit", selectedText: "keep me", preferences: preferences, stage: editorStage)
        #expect(editorStage.requests.first?.selectedText == "keep me")
        #expect(edited.insertionText == "KEEP ME")
    }

    @Test("A rewrite keeps the selection's outer line breaks, and one that fails or can't run leaves it alone")
    func rewriteKeepsSelection() async {
        var preferences = MacDictationPreferences()
        preferences.editModeEnabled = true
        func rewrite(_ selected: String, _ stage: RecordingStage) async -> DictationPipeline.Output {
            await run("uppercase it", app: "com.apple.TextEdit", selectedText: selected, preferences: preferences, stage: stage)
        }
        let paragraph = await rewrite(" one line\n", RecordingStage())
        #expect(paragraph.insertionText == " ONE LINE\n")
        #expect(!paragraph.selectionRewriteFailed)

        let long = RecordingStage()
        for failed in [await rewrite("keep me", RecordingStage(reply: " ")), await rewrite(String(repeating: "a", count: 4_001), long)] {
            #expect(failed.selectionRewriteFailed)
            #expect(failed.insertionText.isEmpty)
        }
        #expect(long.requests.isEmpty)

        // Only the beginning of a longer selection is read, so spaces at its ends don't make it fit.
        let text = String(repeating: "a", count: 3_990)
        for selected in ["\n    " + text + "bcdefgh", text + "bcdefghijk\n\n", String(repeating: " ", count: 4_002)] {
            let stage = RecordingStage()
            let out = await rewrite(selected, stage)
            #expect(out.selectionRewriteFailed)
            #expect(out.insertionText.isEmpty)
            #expect(stage.requests.isEmpty)
        }
        #expect(await rewrite(text + "\n", RecordingStage()).insertionText == text.uppercased() + "\n")
    }

    @Test("A selection the app calls too long is refused, whatever was read of it; one of a few spaces is just replaced")
    func longSelectionIsMeasuredNotRead() async {
        var preferences = MacDictationPreferences()
        preferences.editModeEnabled = true
        func input(_ selected: String?, length: Int, editMode: Bool = true) -> DictationPipeline.Input {
            var preferences = preferences
            preferences.editModeEnabled = editMode
            return .init(
                rawText: "make this shorter", appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil,
                selectedText: selected, selectionLength: length, preferences: preferences
            )
        }
        // 4,002 spaces before a paragraph: only the spaces are read. Or the app gives a length and no text at all.
        for selected in [String(repeating: " ", count: 4_002), "", nil] {
            #expect(DictationPipeline.isSelectionToRewrite(selected, length: 4_022))
            let stage = RecordingStage()
            let out = await DictationPipeline.process(input(selected, length: 4_022), cleanup: stage)
            #expect(out.selectionRewriteFailed && out.insertionText.isEmpty)
            #expect(stage.requests.isEmpty)
        }
        #expect(!DictationPipeline.isSelectionToRewrite("   ", length: 3))
        for replaced in [input("   ", length: 3), input(nil, length: 4_022, editMode: false)] {
            let out = await DictationPipeline.process(replaced)
            #expect(!out.selectionRewriteFailed && out.insertionText == "Make this shorter.")
        }
    }

    @Test("Cleanup output gets the personal dictionary's spellings back")
    func cleanupRestoresDictionarySpellings() async {
        var preferences = MacDictationPreferences()
        preferences.vocabulary = DictationVocabulary(terms: ["Stacey", "CloudKit", "kubectl", "Geoff"])

        let mail = RecordingStage(reply: "Ask Stacy about Cloudkit sync and loop in Jeff.")
        let mailOut = await run("ask stacey about cloudkit sync and loop in geoff", app: "com.apple.TextEdit", preferences: preferences, stage: mail)
        #expect(mailOut.cleanup == .applied)
        #expect(mailOut.cleanedText == "Ask Stacey about CloudKit sync and loop in Geoff.")
        #expect(mailOut.insertionText == "Ask Stacey about CloudKit sync and loop in Geoff.")

        // Prompt profile: keep-lowercase terms stay lowercase even where the model capitalized them.
        let prompt = RecordingStage(reply: "Kubectl apply the cloudkit config for Stacy")
        let promptOut = await run("kubectl apply the cloudkit config for stacey", app: "com.t3tools.t3code", preferences: preferences, stage: prompt)
        #expect(promptOut.cleanedText == "kubectl apply the CloudKit config for Stacey")

        // Project symbols are restored too.
        let symbols = RecordingStage(reply: "Update the dictationpipeline tests")
        let symbolsOut = await run(
            "update the dictation pipeline tests",
            app: "com.t3tools.t3code",
            preferences: preferences,
            stage: symbols,
            projectSymbols: ["DictationPipeline"]
        )
        #expect(symbolsOut.cleanedText == "Update the DictationPipeline tests")

        // isWord reaches the post-cleanup pass: a common word is never turned into a term.
        var techPreferences = MacDictationPreferences()
        techPreferences.vocabulary = DictationVocabulary(terms: ["commit"])
        let commute = RecordingStage(reply: "My morning commute is long")
        let commuteOut = await run("my morning commute is long", app: "com.t3tools.t3code", preferences: techPreferences, stage: commute, isWord: isCommonTestWord)
        #expect(commuteOut.formattedText == "My morning commute is long")
        #expect(commuteOut.cleanedText == "My morning commute is long")

        // Edit Mode rewrites the user's own selection; its output is inserted as returned.
        preferences.editModeEnabled = true
        let edit = RecordingStage(reply: "notes for stacy about cloudkit")
        let editOut = await run("lowercase it", app: "com.apple.TextEdit", selectedText: "Notes for Stacy", preferences: preferences, stage: edit)
        #expect(editOut.insertionText == "notes for stacy about cloudkit")
    }

    @Test("The pipeline passes isWord to the formatter's sound-alike pass")
    func pipelinePassesIsWordToFormatter() async {
        var preferences = MacDictationPreferences()
        preferences.vocabulary = DictationVocabulary(terms: ["Sandie"])
        let out = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "sandy beaches are nice",
                appBundleID: "com.apple.mail",
                textBefore: nil,
                textAfter: nil,
                preferences: preferences,
                isWord: isCommonTestWord
            )
        )
        #expect(out.formattedText == "Sandy beaches are nice.")
    }
}

@Suite("Dictation Reference Quality Scorer (Names, Amounts, Code Tokens, Lists, Literals, Prose Controls)")
struct DictationReferenceScorerTests {
    private struct ReferenceCase {
        let id: String
        let category: String
        let input: String
        let expected: String
        let style: DictationStyle
        let options: DictationFormatter.Options
    }

    private let vocab = DictationVocabulary(
        terms: [
            "Stacey", "Geoff", "Katherine", "Sara", "Vercel", "Kris", "Bryan", "Rachael", "Aimee", "Anne",
            "Marc", "Phil", "Frey", "Les", "Lee", "Mae", "Neon", "Sandie",
            "Afterword", "AfterwordCore", "CloudKit", "PostgreSQL", "FastAPI", "WhisperKit",
            "DARKO", "kubectl", "bigballpy", "swift", "DictationPipeline", "commit", "cursor",
        ],
        replacements: [
            DictationReplacement(from: "post gress", to: "PostgreSQL"),
            DictationReplacement(from: "fast api", to: "FastAPI"),
            DictationReplacement(from: "whisper kit", to: "WhisperKit"),
            DictationReplacement(from: "after word", to: "Afterword"),
        ]
    )

    private static let prompt = DictationFormatter.Options(endsWithPeriod: false, codeSymbols: true, preserveLowercaseTerms: true)

    private static func names(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "names", input: input, expected: expected, style: .polished, options: .standard)
    }

    private static func amounts(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "amounts", input: input, expected: expected, style: .polished, options: .standard)
    }

    private static func code(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "code", input: input, expected: expected, style: .clean, options: prompt)
    }

    private static func lists(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "lists", input: input, expected: expected, style: .polished, options: .standard)
    }

    private static func fillers(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "fillers", input: input, expected: expected, style: .polished, options: .standard)
    }

    private static func literal(_ id: String, _ input: String, _ expected: String) -> ReferenceCase {
        ReferenceCase(id: id, category: "literals", input: input, expected: expected, style: .polished, options: .standard)
    }

    private static func prose(_ id: String, _ input: String, _ expected: String, options: DictationFormatter.Options = .standard) -> ReferenceCase {
        ReferenceCase(
            id: id, category: "prose", input: input, expected: expected,
            style: options == .standard ? .polished : .clean, options: options
        )
    }

    private static let cases: [ReferenceCase] = [
        // Names & possessives (sound-alike)
        names("name_stacey_geoff", "um send the memo to Stacy and Jeff before Friday", "Send the memo to Stacey and Geoff before Friday."),
        names("name_possessive", "I borrowed Sarah’s notes from Catherine's folder", "I borrowed Sara’s notes from Katherine's folder."),
        names("name_product", "we deployed the preview on Versal yesterday", "We deployed the preview on Vercel yesterday."),
        names("name_phonetic_mid", "wait for Jeff to finish the review", "Wait for Geoff to finish the review."),
        names("name_sentence_start_folded", "Stacy approved the budget", "Stacey approved the budget."),
        names("name_chr_and_y", "Chris and Brian reviewed it", "Kris and Bryan reviewed it."),
        names("name_short_one_edit", "ask Ann about the offsite", "Ask Anne about the offsite."),
        names("name_folded_ai", "thanks Amy that helped", "Thanks Aimee that helped."),
        names("name_rachel", "ask Rachel to loop in Katherine", "Ask Rachael to loop in Katherine."),
        names("name_mark_mid", "ask Mark to review the PR", "Ask Marc to review the PR."),
        // Amounts, dates & times
        amounts("amount_dollars", "ask Priya to send one hundred and twenty five dollars before Thursday", "Ask Priya to send $125 before Thursday."),
        amounts("amount_percent_decimal", "the spread widened by twenty percent to five point five", "The spread widened by 20% to 5.5."),
        amounts("date_ordinal", "we meet on November twenty second at seven fifteen pm", "We meet on November 22nd at 7:15 pm."),
        amounts("amount_cents", "the invoice is two thousand four hundred dollars and fifty cents", "The invoice is $2400.50."),
        amounts("amount_million", "we raised two point five million dollars", "We raised $2.5 million."),
        amounts("amount_percent", "it is fifty percent done", "It is 50% done."),
        amounts("amount_negative", "the temperature dropped to minus five degrees", "The temperature dropped to -5 degrees."),
        amounts("count_plural", "buy three apples and twenty two oranges", "Buy 3 apples and 22 oranges."),
        amounts("time_am", "pick me up at six forty five am", "Pick me up at 6:45 am."),
        amounts("date_july", "her birthday is on July fourth", "Her birthday is on July 4th."),
        amounts("date_year", "the deadline is December thirty first twenty twenty six", "The deadline is December 31st 2026."),
        amounts("date_may_month", "let's meet in May with Mae", "Let's meet in May with Mae."),
        // Spoken code symbols, casing commands & technical terms (prompt profile)
        code("code_cli_flags", "run swift test dash dash verbose and check docs slash decisions dot md", "Run swift test --verbose and check docs/decisions.md"),
        code("code_phonetic_kubectl", "Qbectl apply dash f deployment dot yaml and edit dot gitignore", "kubectl apply -f deployment.yaml and edit .gitignore"),
        code("code_phonetic_bigballpy", "refactor dictation pipeline in after word and check BigBulpy", "Refactor DictationPipeline in Afterword and check bigballpy"),
        code("code_replacements", "migrate post gress queries for after word using fast api and whisper kit", "Migrate PostgreSQL queries for Afterword using FastAPI and WhisperKit"),
        code("code_double_dash", "run git status dash dash short", "Run git status --short"),
        code("code_path", "open source slash main dot swift", "Open source/main.swift"),
        code("code_camel", "camel case user name", "userName"),
        code("code_snake", "snake case user id", "user_id"),
        code("code_pascal", "pascal case dictation pipeline", "DictationPipeline"),
        code("code_pip", "pip install dash r requirements dot txt", "Pip install -r requirements.txt"),
        code("code_swift_build", "run swift build dash c release", "Run swift build -c release"),
        code("code_underscore", "run pytest dash k test underscore foo", "Run pytest -k test_foo"),
        code("code_cubectl_mid", "check Cubectl get pods", "Check kubectl get pods"),
        code("code_joined_identifier", "the dictation pipeline is fast", "The DictationPipeline is fast"),
        code("code_replacement_product", "deploy to Versal with fast api", "Deploy to Vercel with FastAPI"),
        // Lists
        lists("list_bullets", "bullet eggs bullet milk bullet bread", "- Eggs.\n- Milk.\n- Bread."),
        lists("list_new_line", "hello new line world", "Hello.\nWorld."),
        // Fillers
        fillers("filler_scattered", "um I think uh we should er ship it", "I think we should ship it."),
        fillers("filler_leading", "uh so um the build is green", "So the build is green."),
        fillers("filler_trailing", "the build is uh green um", "The build is green."),
        fillers("punct_comma_period", "send it comma then call me period", "Send it, then call me."),
        // Literal tokens next to listed names stay exactly as written
        literal("literal_email", "contact Stacy at Stacy@example.com", "Contact Stacey at Stacy@example.com."),
        literal("literal_path", "the file is at /Users/Stacy/config.json", "The file is at /Users/Stacy/config.json."),
        literal("literal_snake", "use the Stacy_id column", "Use the Stacy_id column."),
        literal("literal_flag", "pass --Stacy to the script", "Pass --Stacy to the script."),
        literal("literal_url", "visit https://stacy.example.com/Stacy today", "Visit https://stacy.example.com/Stacy today."),
        ReferenceCase(id: "literal_prompt_path", category: "literals", input: "open /tmp/Qbectl.swift now", expected: "Open /tmp/Qbectl.swift now", style: .clean, options: prompt),
        // Prose controls: zero false rewrites
        prose("prose_camel", "we should use camel case for variable names when writing documentation", "We should use camel case for variable names when writing documentation", options: prompt),
        prose("prose_dot_dash", "there is a dot on the map near the trail and a dash of salt in the soup", "There is a dot on the map near the trail and a dash of salt in the soup", options: prompt),
        prose("prose_underscore_slash", "we need to underscore the importance of fixing the slash in the tire", "We need to underscore the importance of fixing the slash in the tire", options: prompt),
        prose("prose_title_guard", "We read A Study in Scarlet last weekend.", "We read A Study in Scarlet last weekend."),
        prose("prose_common_words", "I mark the spot and run the tests before lunch.", "I mark the spot and run the tests before lunch."),
        prose("prose_opener_fill", "fill in the form and send it to Phil", "Fill in the form and send it to Phil."),
        prose("prose_opener_free", "free up disk space before Friday", "Free up disk space before Friday."),
        prose("prose_opener_less", "less than five people came", "Less than 5 people came."),
        prose("prose_opener_lie", "lie down for ten minutes", "Lie down for 10 minutes."),
        prose("prose_opener_mark", "Mark the calendar for Tuesday afternoon", "Mark the calendar for Tuesday afternoon."),
        prose("prose_short_new", "I moved to New York last year", "I moved to New York last year."),
        prose("prose_common_sandy", "sandy beaches are nice", "Sandy beaches are nice."),
        prose("prose_commute", "my morning commute is long", "My morning commute is long", options: prompt),
        prose("prose_curser", "move the curser left", "Move the curser left", options: prompt),
        prose("prose_doctor", "the doctor said the patient will recover by Friday", "The doctor said the patient will recover by Friday."),
    ]

    @Test("Fixed reference suite scores 100% across names, amounts, code tokens, lists, fillers, literals, and prose controls")
    func fixedReferenceSuite() {
        let cases = Self.cases
        #expect(cases.count >= 45 && cases.count <= 70)
        #expect(Set(cases.map(\.id)).count == cases.count, "Duplicate reference case ids")
        var passed = 0
        var perCategory: [String: (passed: Int, total: Int)] = [:]
        for item in cases {
            let actual = DictationFormatter.format(
                item.input,
                style: item.style,
                vocabulary: vocab,
                options: item.options,
                isCommonWord: isCommonTestWord
            )
            let ok = actual == item.expected
            if ok { passed += 1 }
            perCategory[item.category, default: (0, 0)].total += 1
            if ok { perCategory[item.category, default: (0, 0)].passed += 1 }
            #expect(ok, "[\(item.category)/\(item.id)] got \(actual.debugDescription)")
        }
        #expect(passed == cases.count, "Per-category: \(perCategory.sorted { $0.key < $1.key })")
        for category in ["names", "amounts", "code", "lists", "fillers", "literals", "prose"] {
            #expect((perCategory[category]?.total ?? 0) > 0, "No reference cases for \(category)")
        }
    }
}
