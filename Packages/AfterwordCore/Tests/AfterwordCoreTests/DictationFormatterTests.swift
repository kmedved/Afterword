import Foundation
import Testing
@testable import AfterwordCore

@Suite("Dictation Formatter Styles, Spoken Formatting, and Guardrails")
struct DictationFormatterTests {
    private let filler = "um so i think we should uh meet tomorrow at three"

    @Test("Polished trims fillers, capitalizes, expands informal contractions, and ends sentences")
    func polished() {
        #expect(DictationFormatter.format(filler, style: .polished) == "So I think we should meet tomorrow at three.")
        #expect(
            DictationFormatter.format("i'm gonna send the report and then we can talk", style: .polished)
                == "I'm going to send the report and then we can talk."
        )
    }

    @Test("Clean trims fillers and fixes case but keeps the speaker's own words")
    func clean() {
        #expect(DictationFormatter.format(filler, style: .clean) == "So I think we should meet tomorrow at three.")
        #expect(
            DictationFormatter.format("i'm gonna send the report and then we can talk", style: .clean)
                == "I'm gonna send the report and then we can talk."
        )
    }

    @Test("Casual keeps a lowercase start and drops the final period")
    func casual() {
        #expect(DictationFormatter.format(filler, style: .casual) == "so i think we should meet tomorrow at three")
    }

    @Test("Notes turns several short sentences into a list without final periods")
    func notes() {
        #expect(
            DictationFormatter.format("so yeah we need milk. eggs. and bread", style: .notes)
                == "- So yeah we need milk\n- Eggs\n- Bread"
        )
    }

    @Test("Verbatim keeps the model's exact words, including fillers and spoken punctuation names")
    func verbatim() {
        #expect(DictationFormatter.format("  \(filler)  ", style: .verbatim) == filler)
        #expect(
            DictationFormatter.format("hey sarah comma can you call me question mark", style: .verbatim)
                == "hey sarah comma can you call me question mark"
        )
    }

    @Test("Spoken punctuation names become marks in every style but Verbatim")
    func spokenPunctuation() {
        #expect(
            DictationFormatter.format("hey sarah comma can you call me question mark", style: .polished)
                == "Hey sarah, can you call me?"
        )
        let off = DictationFormatter.Options(spokenPunctuation: false)
        #expect(
            DictationFormatter.format("hey sarah comma can you call me", style: .casual, options: off)
                == "hey sarah comma can you call me"
        )
    }

    @Test("Spoken line and paragraph breaks become line breaks")
    func spokenLines() {
        #expect(DictationFormatter.format("new line hello there new paragraph goodbye", style: .notes) == "Hello there\n\nGoodbye")
        #expect(DictationFormatter.format("hello there new paragraph goodbye", style: .polished) == "Hello there.\n\nGoodbye.")
    }

    @Test("Numbers said in words become digits; the option turns it off")
    func spokenNumbers() {
        #expect(DictationFormatter.format("the ratio is five point five percent", style: .polished) == "The ratio is 5.5%.")
        let off = DictationFormatter.Options(numbersAsDigits: false)
        #expect(
            DictationFormatter.format("the ratio is five point five percent", style: .polished, options: off)
                == "The ratio is five point five percent."
        )
    }

    @Test("Technical text and existing digits survive every style untouched")
    func technicalGuardrails() {
        let technical = "Version 2.4.1 costs $4.99 at 7:15 on example.com"
        for style in DictationStyle.allCases where style != .casual {
            #expect(DictationFormatter.format(technical, style: style).hasPrefix(technical))
        }
        #expect(DictationFormatter.format(technical, style: .casual) == "version 2.4.1 costs $4.99 at 7:15 on example.com")
    }

    @Test("Fillers go in every style; ER, UM, UH, AH, ERM and the verb err stay")
    func fillersAndWords() {
        for style in DictationStyle.allCases where style != .verbatim {
            for text in ["um so uh we er ship erm it ah now", "Um, so we ship, uh, it now", "Umm so we uhh ship errr it errm now"] {
                let output = DictationFormatter.format(text, style: style)
                #expect(output.lowercased().filter { $0.isLetter || $0 == " " } == "so we ship it now", "\(style): \(output)")
            }
            for text in ["Take her to the ER now", "ER visits are up", "To err is human", "Err on the side of caution",
                         "He left UM for UH", "The year 556 AH", "The ERM collapsed"] {
                let output = DictationFormatter.format(text, style: style)
                #expect(output.lowercased().hasPrefix(text.lowercased()), "\(style): \(output)")
            }
        }
    }

    @Test("Ending without a period drops only the final full stop")
    func endsWithoutPeriod() {
        let options = DictationFormatter.Options(endsWithPeriod: false)
        #expect(DictationFormatter.format("is it ready question mark", style: .polished, options: options) == "Is it ready?")
        #expect(DictationFormatter.format("it is ready", style: .polished, options: options) == "It is ready")
    }

    @Test("Blank input formats to an empty string in every style")
    func blank() {
        for style in DictationStyle.allCases {
            #expect(DictationFormatter.format(" \n ", style: style).isEmpty)
        }
    }

    @Test("Insertion text adds spaces around the cursor and never doubles them")
    func insertion() {
        #expect(DictationFormatter.insertionText(for: "Hello.", before: "Hi", after: nil) == " Hello.")
        #expect(DictationFormatter.insertionText(for: "Hello.", before: "Hi ", after: nil) == "Hello.")
        #expect(DictationFormatter.insertionText(for: "Hello", before: nil, after: "world") == "Hello ")
        #expect(DictationFormatter.insertionText(for: "Hello", before: "(", after: ")") == "Hello")
        #expect(DictationFormatter.startsSentence(after: "Done. "))
        #expect(!DictationFormatter.startsSentence(after: "and then"))
    }

    @Test("Every style has a display name, description, symbol, and cycles through all styles")
    func styleMetadata() {
        var seen = Set<DictationStyle>()
        var style = DictationStyle.polished
        for _ in DictationStyle.allCases {
            #expect(!style.displayName.isEmpty && !style.shortDescription.isEmpty && !style.symbolName.isEmpty)
            seen.insert(style)
            style = style.next
        }
        #expect(seen.count == DictationStyle.allCases.count)
        #expect(style == .polished)
    }
}

@Suite("Dictation Vocabulary Replacements and Hints")
struct DictationVocabularyTests {
    private let vocabulary = DictationVocabulary(
        terms: ["iPhone", "Afterword", "kubectl", " iphone ", ""],
        replacements: [
            DictationReplacement(from: "after word", to: "Afterword"),
            DictationReplacement(from: "ai", to: "AI"),
            DictationReplacement(from: "new york", to: "NYC"),
            DictationReplacement(from: "new york city", to: "New York City"),
            DictationReplacement(from: "   ", to: "ignored"),
            DictationReplacement(from: "same", to: "same"),
        ]
    )

    @Test("Replacements match whole words case-insensitively, never inside other words")
    func wholeWords() {
        #expect(vocabulary.applyingReplacements(to: "said the ai to the AI. ai's turn") == "said the AI to the AI. ai's turn")
        #expect(vocabulary.applyingReplacements(to: "Ai is here and pain is not") == "AI is here and pain is not")
        #expect(vocabulary.applyingReplacements(to: "visit openai.com or ai@example.com") == "visit openai.com or ai@example.com")
    }

    @Test("Multi-word phrases tolerate any whitespace and longer phrases win")
    func phrases() {
        #expect(vocabulary.applyingReplacements(to: "we flew to new  york city then new\nyork") == "we flew to New York City then NYC")
        #expect(vocabulary.applyingReplacements(to: "i love after word") == "i love Afterword")
    }

    @Test("A replacement's output is never rewritten by another rule")
    func noChaining() {
        let chained = DictationVocabulary(replacements: [
            DictationReplacement(from: "alpha", to: "beta"),
            DictationReplacement(from: "beta", to: "gamma"),
        ])
        #expect(chained.applyingReplacements(to: "alpha beta") == "beta gamma")
    }

    @Test("An empty target deletes the phrase and collapses the gap")
    func deletion() {
        let deleting = DictationVocabulary(replacements: [DictationReplacement(from: "you know", to: "")])
        #expect(deleting.applyingReplacements(to: "it was you know fine") == "it was fine")
    }

    @Test("Custom terms restore their exact spelling after formatting; lowercase terms are left alone")
    func termSpellings() {
        #expect(DictationFormatter.format("i love my iphone and after word", style: .polished, vocabulary: vocabulary) == "I love my iPhone and Afterword.")
        #expect(DictationFormatter.format("Kubectl apply", style: .polished, vocabulary: vocabulary) == "Kubectl apply.")
    }

    @Test("Replacements apply even in Verbatim")
    func verbatimReplacements() {
        #expect(DictationFormatter.format("ask the ai", style: .verbatim, vocabulary: vocabulary) == "ask the AI")
    }

    @Test("Recognition hints are trimmed, deduplicated, terms first, and capped")
    func hints() {
        #expect(vocabulary.cleanedTerms == ["iPhone", "Afterword", "kubectl"])
        #expect(vocabulary.recognitionHints == ["iPhone", "Afterword", "kubectl", "AI", "NYC", "New York City"])
        let many = DictationVocabulary(terms: (0..<250).map { "term\($0)" })
        #expect(many.recognitionHints.count == DictationVocabulary.maxHints)
        #expect(DictationVocabulary().isEmpty)
    }

    @Test("Vocabulary round-trips through JSON")
    func coding() throws {
        let data = try JSONEncoder().encode(vocabulary)
        #expect(try JSONDecoder().decode(DictationVocabulary.self, from: data) == vocabulary)
    }
}

@Suite("Dictation Formatter Regressions")
struct DictationFormatterRegressionTests {
    @Test("Underscore identifiers keep their informal words and lowercase i")
    func underscoreIdentifiers() {
        for style in [DictationStyle.polished, .clean, .casual] {
            let output = DictationFormatter.format("call gonna_helper with var_i_count", style: style)
            #expect(output.contains("gonna_helper"), "\(style): \(output)")
            #expect(output.contains("var_i_count"), "\(style): \(output)")
        }
        #expect(DictationFormatter.format("i think gonna rain", style: .polished) == "I think going to rain.")
    }

    @Test("Plus-tagged e-mail addresses survive replacements and every style")
    func plusTaggedEmail() {
        let vocabulary = DictationVocabulary(replacements: [
            DictationReplacement(from: "alerts", to: "alarms"),
            DictationReplacement(from: "ops", to: "operations"),
        ])
        #expect(vocabulary.applyingReplacements(to: "mail ops+alerts@example.com about alerts")
            == "mail ops+alerts@example.com about alarms")
        for style in DictationStyle.allCases {
            let output = DictationFormatter.format("email ops+alerts@example.com now", style: style, vocabulary: vocabulary)
            #expect(output.contains("ops+alerts@example.com"), "\(style): \(output)")
        }
    }

    @Test("Verbatim keeps tabs, indentation, and inner spacing")
    func verbatimWhitespace() {
        let code = "func run() {\n\treturn  1\n    // done\n}"
        #expect(DictationFormatter.format(code, style: .verbatim) == code)
        #expect(DictationFormatter.format("\n\n a\tb  \n\n", style: .verbatim) == "a\tb")
        #expect(DictationFormatter.format(" \t \n  ", style: .verbatim) == "")
        let vocabulary = DictationVocabulary(replacements: [DictationReplacement(from: "ai", to: "AI")])
        #expect(DictationFormatter.format("ask\tthe ai\n  indented", style: .verbatim, vocabulary: vocabulary)
            == "ask\tthe AI\n  indented")
    }

    @Test("Long dictations full of list markers format in linear time")
    func listMarkersStayLinear() {
        let bullets = String(repeating: "bullet point, bullet ", count: 1_500)
        let firsts = String(repeating: "first, apples. ", count: 1_500)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            _ = DictationFormatter.format(bullets, style: .notes)
            _ = DictationFormatter.format(firsts, style: .polished)
        }
        #expect(elapsed < .seconds(10), "took \(elapsed)")
        // Ordinary lists still format.
        #expect(DictationFormatter.format("bullet milk bullet eggs", style: .notes) == "- Milk\n- Eggs")
    }

    @Test("Code identifiers keep their case at a sentence start")
    func identifiersAtSentenceStart() {
        for style in [DictationStyle.polished, .clean, .notes] {
            let output = DictationFormatter.format("gonna_helper runs first. my_var is set", style: style)
            #expect(!output.contains("Gonna_helper") && output.contains("gonna_helper"), "\(style): \(output)")
            #expect(output.contains("my_var"), "\(style): \(output)")
        }
        #expect(DictationFormatter.format("it works. next one", style: .polished) == "It works. Next one.")
    }

    @Test("Many lists in one dictation each format, in linear time")
    func repeatedLists() {
        let one = "groceries: first milk, second eggs. "
        let text = String(repeating: one, count: 400)
        let clock = ContinuousClock()
        var output = ""
        let elapsed = clock.measure { output = DictationFormatter.format(text, style: .polished) }
        #expect(elapsed < .seconds(10), "took \(elapsed)")
        #expect(output.components(separatedBy: "1. Milk").count - 1 == 400, "\(output.prefix(200))")
        #expect(output.components(separatedBy: "2. Eggs").count - 1 == 400)
    }

    @Test("Markers that start no list earlier in a dictation never suppress a later list")
    func nonListMarkersDontSuppress() {
        // Forty "first"s with no "second" after them, then a bulleted list.
        let noise = String(repeating: "first we talked. ", count: 40)
        let output = DictationFormatter.format(noise + "the plan: bullet call Sam bullet email Jo", style: .polished)
        #expect(output.contains("- Call Sam"), "\(output.suffix(120))")
        #expect(output.contains("- Email Jo"), "\(output.suffix(120))")
    }

    @Test("A cardinal past Int's range is no number instead of a crash")
    func cardinalOverflow() {
        #expect(SpokenNumbers.cardinalValue(total: Int.max, current: 1) == nil)
        #expect(SpokenNumbers.cardinalValue(total: Int.max - 648, current: 648) == Int.max)
        #expect(SpokenNumbers.cardinalValue(total: 2_147_483_000, current: 648) == 2_147_483_648)
        _ = DictationFormatter.format(
            "nine hundred ninety nine trillion nine hundred ninety nine billion nine hundred ninety nine", style: .polished
        )
    }

    @Test("An earlier unpaired 'first' never absorbs a later numbered list, and consecutive lists stay separate")
    func earlierFirstDoesNotAbsorbLaterList() {
        let single = DictationFormatter.format(
            "First, check the date. First apples, second pears.",
            style: .polished
        )
        #expect(single == "First, check the date.\n1. Apples.\n2. Pears.", "\(single)")

        let consecutive = DictationFormatter.format(
            "First apples, second pears. First red, second blue, third green.",
            style: .polished
        )
        #expect(consecutive == "1. Apples.\n2. Pears.\n1. Red.\n2. Blue.\n3. Green.", "\(consecutive)")
    }
}
