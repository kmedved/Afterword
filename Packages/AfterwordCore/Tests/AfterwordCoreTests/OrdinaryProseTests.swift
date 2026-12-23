import Foundation
import Testing
@testable import AfterwordCore

/// Every formatting rule is a word list that can also catch ordinary English. These sentences use the lists' own
/// words as plain words and must come out as written; the commands after them must still work.
@Suite("Ordinary prose comes out unchanged, and the commands beside it still work")
struct OrdinaryProseTests {
    private static let sentences = [
        // Abbreviations and initials end no sentence.
        "We meet at 5 p.m. on Tuesday.", "We meet at 5p.m. on Tuesday.", "The store opens at 9 a.m. and closes at 6.", "He moved to the U.S. in May.",
        "Bring snacks, drinks, etc. for the kids.", "It was Dr. Patel who called.", "This is the old plan vs. the new plan.",
        "Use a real name, e.g. your own.", "She works for Acme Inc. in Boston.", "The bacteria was E. coli after all.",
        "See p. 329 for the chart.", "So do I. Then we left.",
        // Punctuation names as nouns.
        "Remove the trailing comma from the list.", "We never use semicolons in this file.", "Add a leading dash to each line.",
        "The Oxford comma matters.", "That comma is wrong.", "The middle dash looks too long.", "Show ellipsis when it overflows.",
        "What is the retention period?", "The trial period ends Friday.", "He had a long period of rest.",
        "The question mark key is broken.", "I ran the hundred meter dash.", "Add a dash of salt.",
        "His colon surgery went well.", "She has a question mark tattoo.",
        // Line breaks and list markers as nouns.
        "Add an extra line break after the title.", "There is a trailing new line at the end.", "They launched a new line of shoes.",
        "Insert a complete line break between them.", "Number one is cost, number two is time.",
        "The first PR broke the build, the second PR fixed it.", "The first time was hard, the second time was easy.",
        "My first option is waiting, my second option is leaving.", "One is enough, two is plenty.",
        "The bullet train was late.", "Step one was easy, step two was not.", "Point taken.",
        // Fillers that are words.
        "She went to the ER last night.", "To err is human.", "UM beat OSU again.",
        // "at sign", "at the rate".
        "Take a look at sign in and sign up.", "She is good at sign language.", "We are growing at the rate of 5% a year.",
        "Look at the rate we're going.",
        // Code words and project symbols in English.
        "The model is available now.", "It was a round trip to Boston.", "We had to tear down the tent.",
        "The build is slow and the tests are flaky.", "There is a dot on the map.", "He made a slash in the canvas.",
        "I made it to dinner, and then I went home.", "Open the door and make some tea.", "Use camel case for variable names.",
        "Bugs, features, etc. are on the board.", "Please commit to a date.",
        // Numbers and counts.
        "Chapter one was long.", "He is one of a kind.", "Give me a second.", "Room 123 is free.",
        "Version 2.4.1 costs $4.99.", "It takes one or two days.",
    ]

    private static let commands: [(String, String)] = [
        ("send me the report period", "Send me the report."),
        ("hey sarah comma can you call me question mark", "Hey sarah, can you call me?"),
        ("the milk comma the eggs", "The milk, the eggs."),
        ("the food was good dash really good", "The food was good – really good."),
        ("first milk, second eggs", "1. Milk.\n2. Eggs."),
        ("hello there new line goodbye", "Hello there.\nGoodbye."),
        ("use the at sign", "Use the @."),
        ("john at the rate gmail dot com", "john@gmail.com"),
        ("we should, uh, go to the, um, store", "We should go to the store."),
        ("it was great, uh.", "It was great."),
        ("eggs, um, milk, and bread", "Eggs, milk, and bread."),
        ("um.", ""), ("um, uh.", ""), ("okay. um. so yes.", "Okay. So yes."),
        ("he said open quote hello close quote", "He said “hello”"),
    ]

    private static let codeCommands: [(String, String)] = [
        ("swift test dash dash parallel dash dash verbose", "Swift test --parallel --verbose"),
        ("rsync dash dash dry dash run dash dash delete", "Rsync --dry-run --delete"),
        ("ls dash a", "Ls -a"), ("git commit dash a dash m", "Git commit -a -m"),
        ("make it a test build dash I think it works", "Make it a test build – I think it works"),
        ("run the build dash a quick one", "Run the build – a quick one"),
        ("git commit dash m open quote fix the bug close quote", "Git commit -m \"fix the bug\""),
        ("open quote one close quote open quote two close quote", "\"One\" \"two\""),
        ("cat slash etc slash hosts", "Cat /etc/hosts"), ("save it to slash tmp", "Save it to /tmp"),
        ("the binary is in slash usr slash local slash bin", "The binary is in /usr/local/bin"),
        ("docs slash private slash notes dot md", "docs/private/notes.md"), ("let slash var", "Let slash var"),
        ("build slash tmp slash log dot txt", "build/tmp/log.txt"),
    ]

    private static let codeOptions = DictationFormatter.Options(endsWithPeriod: false, codeSymbols: true, preserveLowercaseTerms: true)

    @Test("Clean leaves ordinary sentences as written, in chat and in coding apps")
    func prose() {
        let symbols = ["isAvailable", "roundTrip", "tearDown", "RESULT_REVIEW"]
        for sentence in Self.sentences {
            #expect(DictationFormatter.format(sentence, style: .clean, projectSymbols: symbols) == sentence)
            let unstopped = sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence
            #expect(DictationFormatter.format(sentence, style: .clean, options: Self.codeOptions, projectSymbols: symbols) == unstopped)
        }
    }

    @Test("Spoken commands still become marks, lines, flags and paths")
    func commands() {
        for (spoken, written) in Self.commands {
            #expect(DictationFormatter.format(spoken, style: .clean) == written)
        }
        for (spoken, written) in Self.codeCommands {
            #expect(DictationFormatter.format(spoken, style: .clean, options: Self.codeOptions) == written)
        }
    }

    @Test("Casual keeps an ellipsis, an abbreviation's stop and a surname's capital")
    func casual() {
        for (spoken, written) in [
            ("I don't know...", "i don't know..."), ("Dinner is at 5 p.m.", "dinner is at 5 p.m."),
            ("Ask Dr. Smith about it.", "ask Dr. Smith about it"), ("So do I. Then we left.", "so do i. then we left"),
            ("It took 600 ms.", "it took 600 ms"), ("It starts on May 1st.", "it starts on May 1st"),
        ] {
            #expect(DictationFormatter.format(spoken, style: .casual) == written)
        }
        #expect(DictationFormatter.format("Meet at 5 p.m. on Tuesday.", style: .notes) == "Meet at 5 p.m. on Tuesday")
        #expect(DictationFormatter.format("We need eggs, etc.", style: .notes) == "We need eggs, etc.")
    }

    @Test("A straight quote before the cursor closes after a word and opens after a space")
    func straightQuotes() {
        for (before, joined) in [("He said \"hello\"", " And then"), ("He said \"", "And then"), ("\"", "And then"), ("(\"", "And then")] {
            #expect(DictationFormatter.insertionText(for: "And then", before: before, after: nil) == joined)
        }
    }
}
