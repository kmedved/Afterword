import Foundation
import Testing
@testable import AfterwordCore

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

@Suite("Dictation Reference Quality Scorer (Names, Amounts, Code Tokens, Prose Controls)")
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
            "Stacey", "Geoff", "Katherine", "Sara", "Vercel",
            "Afterword", "AfterwordCore", "CloudKit", "PostgreSQL", "FastAPI", "WhisperKit",
            "DARKO", "kubectl", "bigballpy", "swift", "DictationPipeline",
        ],
        replacements: [
            DictationReplacement(from: "post gress", to: "PostgreSQL"),
            DictationReplacement(from: "fast api", to: "FastAPI"),
            DictationReplacement(from: "whisper kit", to: "WhisperKit"),
            DictationReplacement(from: "after word", to: "Afterword"),
        ]
    )

    private var promptOptions: DictationFormatter.Options {
        DictationFormatter.Options(endsWithPeriod: false, codeSymbols: true, preserveLowercaseTerms: true)
    }

    @Test("Fixed reference suite scores 100% across names, amounts, code tokens, and prose controls")
    func fixedReferenceSuite() {
        let cases: [ReferenceCase] = [
            // Names & possessives (sound-alike)
            ReferenceCase(
                id: "name_stacey_geoff",
                category: "names",
                input: "um send the memo to Stacy and Jeff before Friday",
                expected: "Send the memo to Stacey and Geoff before Friday.",
                style: .polished,
                options: .standard
            ),
            ReferenceCase(
                id: "name_possessive",
                category: "names",
                input: "I borrowed Sarah’s notes from Catherine's folder",
                expected: "I borrowed Sara’s notes from Katherine's folder.",
                style: .polished,
                options: .standard
            ),
            ReferenceCase(
                id: "name_product",
                category: "names",
                input: "we deployed the preview on Versal yesterday",
                expected: "We deployed the preview on Vercel yesterday.",
                style: .polished,
                options: .standard
            ),
            // Amounts & numbers
            ReferenceCase(
                id: "amount_dollars",
                category: "amounts",
                input: "ask Priya to send one hundred and twenty five dollars before Thursday",
                expected: "Ask Priya to send $125 before Thursday.",
                style: .polished,
                options: .standard
            ),
            ReferenceCase(
                id: "amount_percent_decimal",
                category: "amounts",
                input: "the spread widened by twenty percent to five point five",
                expected: "The spread widened by 20% to 5.5.",
                style: .polished,
                options: .standard
            ),
            ReferenceCase(
                id: "date_ordinal",
                category: "amounts",
                input: "we meet on November twenty second at seven fifteen pm",
                expected: "We meet on November 22nd at 7:15 pm.",
                style: .polished,
                options: .standard
            ),
            // Code tokens & spoken symbols + phonetic technical terms
            ReferenceCase(
                id: "code_cli_flags",
                category: "code",
                input: "run swift test dash dash verbose and check docs slash decisions dot md",
                expected: "Run swift test --verbose and check docs/decisions.md",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "code_phonetic_kubectl",
                category: "code",
                input: "Qbectl apply dash f deployment dot yaml and edit dot gitignore",
                expected: "kubectl apply -f deployment.yaml and edit .gitignore",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "code_phonetic_bigballpy",
                category: "code",
                input: "refactor dictation pipeline in after word and check BigBulpy",
                expected: "Refactor DictationPipeline in Afterword and check bigballpy",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "code_replacements",
                category: "code",
                input: "migrate post gress queries for after word using fast api and whisper kit",
                expected: "Migrate PostgreSQL queries for Afterword using FastAPI and WhisperKit",
                style: .clean,
                options: promptOptions
            ),
            // Prose controls — zero false rewrites in either standard or prompt mode
            ReferenceCase(
                id: "prose_camel",
                category: "prose",
                input: "we should use camel case for variable names when writing documentation",
                expected: "We should use camel case for variable names when writing documentation",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "prose_dot_dash",
                category: "prose",
                input: "there is a dot on the map near the trail and a dash of salt in the soup",
                expected: "There is a dot on the map near the trail and a dash of salt in the soup",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "prose_underscore_slash",
                category: "prose",
                input: "we need to underscore the importance of fixing the slash in the tire",
                expected: "We need to underscore the importance of fixing the slash in the tire",
                style: .clean,
                options: promptOptions
            ),
            ReferenceCase(
                id: "prose_title_guard",
                category: "prose",
                input: "We read A Study in Scarlet last weekend.",
                expected: "We read A Study in Scarlet last weekend.",
                style: .polished,
                options: .standard
            ),
            ReferenceCase(
                id: "prose_common_words",
                category: "prose",
                input: "I mark the spot and run the tests before lunch.",
                expected: "I mark the spot and run the tests before lunch.",
                style: .polished,
                options: .standard
            ),
        ]

        var passed = 0
        for item in cases {
            let actual = DictationFormatter.format(
                item.input,
                style: item.style,
                vocabulary: vocab,
                options: item.options
            )
            if actual == item.expected {
                passed += 1
            }
            #expect(actual == item.expected, "[\(item.category)/\(item.id)] got \(actual.debugDescription)")
        }
        #expect(passed == cases.count)
    }
}
