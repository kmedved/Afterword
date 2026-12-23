import Foundation

/// Dictated lists and line breaks as lines, with string rules and no model, in English and
/// Spanish; other languages are left as they are. Runs inside a style, after its fillers and
/// before its punctuation (`DictationTextRules.format(_:style:language:lists:)`), so each style
/// ends the lines its own way.
///
/// - "new line", "new paragraph" (desktop's Labs › Spoken formatting words; "nueva línea",
///   "nuevo párrafo", "salto de línea") become one or two line breaks, and the commas around
///   them go. Never at the very start, after "a", "the", "my", "una", … ("a new line of shoes"),
///   or before "of", "is", "de", … .
/// - Numbered lists: "first … second …" ("1st … 2nd …", "primero … segundo …",
///   "en primer lugar …"), "number one … number two …" ("step", "item", "point", "número",
///   "paso"), or "one, … two, …" ("uno, … dos, …", "1. … 2. …") become "1. …" lines. The
///   markers count up from one, there are at least two items, none is empty, and every
///   marker starts a clause: the start, after a mark (".", ",", ";", ":", …) or a line break,
///   or after "and"/"then"/"y"/"luego" that do. A marker that is the sentence's subject starts
///   no item ("number one is cost", "first option is"). A bare number needs its comma ("one, …");
///   "finally" or "lastly" ("por último") ends a list of two or more.
/// - Bullets: "bullet", "bullet point", "next bullet", "next item", "dash" ("viñeta",
///   "guion", "siguiente elemento") said at least twice become "- …" lines, as the Notes style
///   already writes bullets (a hyphen reads in every app's plain text and is what Markdown and
///   Notes take for a list). "dash" and "guion" need a clause start; "bullet" may follow any
///   word but "a", "the", "to", … ("a bullet hit the wall").
/// - Text before the first marker is its own line, given a colon unless it ends a sentence;
///   a last item ends at its first sentence, and what follows is its own line. Items start
///   with a capital and lose a trailing comma, period, "and" or "or".
enum SpokenLists {
    static func format(_ text: String, language: String?) -> String {
        guard let table = Table.forLanguage(language), !text.isEmpty else { return text }
        return listing(breaking(text, table), table)
    }

    // MARK: Words

    private struct Token {
        let text: String
        let isWord: Bool
        /// Lowercased, accents and "ñ" folded: "Viñeta" reads "vineta".
        let folded: String
    }

    /// Alternating words (letters, digits, apostrophes) and the separators between them.
    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord: Bool?
        func flush() {
            guard let isWord = currentIsWord else { return }
            let folded = isWord ? current.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) : current
            tokens.append(Token(text: current, isWord: isWord, folded: folded))
        }
        for character in text {
            let isWord = character.isLetter || character.isNumber || character == "'" || character == "’"
            if currentIsWord == isWord {
                current.append(character)
            } else {
                flush()
                current = String(character)
                currentIsWord = isWord
            }
        }
        flush()
        return tokens
    }

    private static func joined(_ tokens: ArraySlice<Token>) -> String {
        tokens.map(\.text).joined()
    }

    /// Marks that end a clause, so a marker after them starts one.
    private static let clauseBoundaries: Set<Character> = [".", ",", ";", ":", "!", "?", "…", "—", "–", "\n", "(", "¿", "¡"]

    private struct Words {
        let tokens: [Token]
        let table: Table

        func isWord(_ index: Int) -> Bool { tokens.indices.contains(index) && tokens[index].isWord }

        func spacesOnly(_ index: Int) -> Bool {
            tokens.indices.contains(index) && !tokens[index].isWord
                && tokens[index].text.allSatisfy { $0 == " " || $0 == "\t" }
        }

        /// Where `words` said one after another (spaces between) starting at `index` end.
        func phrase(_ words: [String], at index: Int) -> Int? {
            var position = index
            for (number, word) in words.enumerated() {
                if number > 0 {
                    guard spacesOnly(position) else { return nil }
                    position += 1
                }
                guard isWord(position), tokens[position].folded == word else { return nil }
                position += 1
            }
            return position
        }

        /// The word right after the separator at `end`, when only spaces come between.
        func nextWord(after end: Int) -> String? {
            spacesOnly(end) && isWord(end + 1) ? tokens[end + 1].folded : nil
        }

        /// The word right before `index`, when only spaces come between.
        func previousWord(before index: Int) -> String? {
            index >= 2 && spacesOnly(index - 1) && isWord(index - 2) ? tokens[index - 2].folded : nil
        }

        /// Whether the word at `index`, a noun and a verb, is the noun: words go on after it
        /// ("email went out") and are no object ("email Sam", "test the build", "commit 3 files").
        func isNoun(_ index: Int) -> Bool {
            guard let next = nextWord(after: index + 1), let first = tokens[index + 2].text.first else { return false }
            return !table.objectStarters.contains(next) && !first.isUppercase && !first.isNumber
        }

        /// Whether the word at `index` starts a clause: the text's start, after a mark or a
        /// line break, or after connectors ("and then") that start one.
        func startsClause(_ index: Int) -> Bool {
            var position = index
            while position >= 2 {
                if tokens[position - 1].text.contains(where: clauseBoundaries.contains) { return true }
                guard table.connectors.contains(tokens[position - 2].folded) else { return false }
                position -= 2
            }
            return true
        }

        /// The separator after the word ending at `end`, "" at the end of the text.
        func separator(at end: Int) -> String {
            tokens.indices.contains(end) && !tokens[end].isWord ? tokens[end].text : ""
        }

        /// A number said as a word or written in digits ("two", "dos", "2"), 1 to 20.
        func number(at index: Int) -> Int? {
            guard isWord(index) else { return nil }
            let word = tokens[index].folded
            if let value = table.cardinals[word] { return value }
            guard word.count <= 2, word.allSatisfy(\.isASCII), let value = Int(word), (1...20).contains(value) else { return nil }
            return value
        }
    }

    // MARK: Line breaks

    private static func breaking(_ text: String, _ table: Table) -> String {
        let words = Words(tokens: tokenize(text), table: table)
        let tokens = words.tokens
        var out = ""
        var index = 0
        var sawWord = false
        while index < tokens.count {
            if tokens[index].isWord, sawWord, let (breaks, end) = lineBreak(at: index, words) {
                while let last = out.last, last == " " || last == "\t" || last == "," || last == ";" {
                    out.removeLast()
                }
                out += breaks
                index = end
                if index < tokens.count, !tokens[index].isWord {
                    out += tokens[index].text.drop { " \t,.;:".contains($0) }
                    index += 1
                }
                continue
            }
            sawWord = sawWord || tokens[index].isWord
            out += tokens[index].text
            index += 1
        }
        return out
    }

    private static func lineBreak(at index: Int, _ words: Words) -> (String, Int)? {
        for (phrase, breaks) in words.table.breaks {
            guard let end = words.phrase(phrase, at: index) else { continue }
            if let previous = words.previousWord(before: index), words.table.determiners.contains(previous) { return nil }
            if let next = words.nextWord(after: end), words.table.breakFollowers.contains(next) { return nil }
            return (breaks, end)
        }
        return nil
    }

    // MARK: Lists

    private enum Family: Hashable {
        case ordinal
        case cardinal
        case keyword(String)
        case bullet
    }

    private struct Marker {
        let family: Family
        /// The item's number; 0 for "finally".
        let value: Int
        let start: Int
        let end: Int
    }

    private static func markers(_ words: Words) -> [Marker] {
        var found: [Marker] = []
        var index = 0
        while index < words.tokens.count {
            if words.isWord(index), let marker = marker(at: index, words) {
                found.append(marker)
                index = marker.end
            } else {
                index += 1
            }
        }
        return found
    }

    private static func marker(at index: Int, _ words: Words) -> Marker? {
        let table = words.table
        let word = words.tokens[index].folded

        for (phrase, needsMark) in table.finals {
            guard let end = words.phrase(phrase, at: index), words.startsClause(index) else { continue }
            let after = words.separator(at: end)
            if needsMark, !after.hasPrefix(","), !after.hasPrefix(":") { continue }
            return Marker(family: .ordinal, value: 0, start: index, end: end)
        }
        for (phrase, value) in table.ordinalPhrases {
            guard let end = words.phrase(phrase, at: index), words.startsClause(index) else { continue }
            return Marker(family: .ordinal, value: value, start: index, end: end)
        }
        if table.keywords.contains(word), words.spacesOnly(index + 1), let value = words.number(at: index + 2),
           words.startsClause(index) {
            // "Number one is cost, number two is time" is a sentence about each, not its item.
            if let next = words.nextWord(after: index + 3), table.keywordFollowers.contains(next) { return nil }
            return Marker(family: .keyword(word), value: value, start: index, end: index + 3)
        }
        for (phrase, strict) in table.bullets {
            guard let end = words.phrase(phrase, at: index) else { continue }
            let previous = words.previousWord(before: index)
            let starts = words.startsClause(index)
                || (!strict && !(previous.map(table.determiners.contains) ?? false))
            if !starts { return nil }
            if let next = words.nextWord(after: end), table.bulletFollowers.contains(next) { return nil }
            return Marker(family: .bullet, value: 1, start: index, end: end)
        }
        if let value = table.ordinal(word), words.startsClause(index) {
            if words.spacesOnly(index + 1), words.phrase(table.ofAll, at: index + 2) != nil {
                return Marker(family: .ordinal, value: value, start: index, end: index + 1 + 2 * table.ofAll.count)
            }
            if let next = words.nextWord(after: index + 1) {
                if table.ordinalFollowers.contains(next) { return nil }
                if table.ordinalNounVerbs.contains(next), words.isNoun(index + 2) { return nil }
            }
            return Marker(family: .ordinal, value: value, start: index, end: index + 1)
        }
        if let value = words.number(at: index), words.startsClause(index) {
            // A bare number counts only with its mark and a space after: "one, eggs", "1. eggs",
            // never "1:30" or "1.5".
            let separator = words.separator(at: index + 1)
            guard let mark = separator.first, ",:.)".contains(mark),
                  separator.dropFirst().first?.isWhitespace ?? (index + 2 >= words.tokens.count) else { return nil }
            return Marker(family: .cardinal, value: value, start: index, end: index + 1)
        }
        return nil
    }

    /// Full list formats that may fail (an item left empty only by connectors, "and, two")
    /// before the rest of a dictation is left as written. Markers that can't start a list, and
    /// runs whose items are visibly empty, cost nothing and never count.
    static let maxFailedLists = 32

    /// Lookups over one dictation's markers, built once: which marker positions hold each
    /// family's values, where each separator run ends a sentence, and which token spans hold a
    /// word. Every list (and every list after one) is found from these, so the text is
    /// tokenized and scanned once, never again per list.
    private struct ListIndex {
        let words: Words
        let markers: [Marker]
        /// Marker positions by family and value, ascending.
        let positions: [Family: [Int: [Int]]]
        /// For each marker index, the next strictly-later value-1 marker in the same family (O(1) lookup).
        let nextStartAfter: [Int?]
        /// Bullet marker positions, ascending.
        let bullets: [Int]
        /// Words among the first `i` tokens.
        let wordPrefix: [Int]
        /// The first sentence end (or line break) at or after each token, memoized.
        var sentenceEnds: [Int: (end: Int, tailBreak: String)] = [:]

        init(words: Words, markers: [Marker]) {
            self.words = words
            self.markers = markers
            var positions: [Family: [Int: [Int]]] = [:]
            var bullets: [Int] = []
            for (position, marker) in markers.enumerated() {
                if marker.family == .bullet {
                    bullets.append(position)
                } else {
                    positions[marker.family, default: [:]][marker.value, default: []].append(position)
                }
            }
            self.positions = positions
            self.bullets = bullets
            var nextStart = Array<Int?>(repeating: nil, count: markers.count)
            var lastStartByFamily: [Family: Int] = [:]
            for idx in markers.indices.reversed() {
                let marker = markers[idx]
                if marker.family != .bullet {
                    nextStart[idx] = lastStartByFamily[marker.family]
                    if marker.value == 1 {
                        lastStartByFamily[marker.family] = idx
                    }
                }
            }
            self.nextStartAfter = nextStart
            var prefix = [0]
            prefix.reserveCapacity(words.tokens.count + 1)
            for token in words.tokens { prefix.append(prefix[prefix.count - 1] + (token.isWord ? 1 : 0)) }
            wordPrefix = prefix
        }

        func hasWord(from start: Int, to end: Int) -> Bool {
            guard start < end else { return false }
            return wordPrefix[min(end, wordPrefix.count - 1)] - wordPrefix[min(start, wordPrefix.count - 1)] > 0
        }

        /// The first position after `position` holding `value` in `family`.
        func next(_ family: Family, value: Int, after position: Int) -> Int? {
            guard let list = positions[family]?[value] else { return nil }
            var low = 0, high = list.count
            while low < high {
                let mid = (low + high) / 2
                if list[mid] <= position { low = mid + 1 } else { high = mid }
            }
            return low < list.count ? list[low] : nil
        }

        /// The numbered run starting at marker `position` (value 1): each next number in order,
        /// ended early by "finally" once it has two items, and never crossing a fresh value-1
        /// marker in the same family (so an earlier prose "First, ..." cannot absorb a later
        /// "First apples, second pears." list).
        func numberedRun(from position: Int) -> [Marker] {
            let first = markers[position]
            var run = [first]
            var current = position
            while true {
                let nextStart = nextStartAfter[current]
                var following = next(first.family, value: run.count + 1, after: current)
                var finale = run.count >= 2 ? next(first.family, value: 0, after: current) : nil
                if let nextStart {
                    if let f = following, f > nextStart { following = nil }
                    if let fin = finale, fin > nextStart { finale = nil }
                }
                switch (following, finale) {
                case let (following?, finale?) where finale < following:
                    run.append(markers[finale])
                    return run
                case let (following?, _):
                    run.append(markers[following])
                    current = following
                case let (nil, finale?):
                    run.append(markers[finale])
                    return run
                case (nil, nil):
                    return run
                }
            }
        }

        /// Whether every item of `run` holds a word (cheap; `format` still has the last say).
        func itemsHaveWords(_ run: [Marker]) -> Bool {
            for (number, marker) in run.enumerated() where number + 1 < run.count {
                if !hasWord(from: marker.end, to: run[number + 1].start) { return false }
            }
            guard let last = run.last else { return false }
            return hasWord(from: last.end, to: words.tokens.count)
        }

        /// Where the last item, starting at `start`, ends: its first sentence end or line break.
        mutating func sentenceEnd(after start: Int) -> (end: Int, tailBreak: String) {
            if let known = sentenceEnds[start] { return known }
            let tokens = words.tokens
            var found = (end: tokens.count, tailBreak: "\n")
            var sawWord = false
            for index in start..<tokens.count {
                if tokens[index].isWord {
                    sawWord = true
                    continue
                }
                guard sawWord, index + 1 < tokens.count else { continue }
                let separator = tokens[index].text
                if separator.contains("\n") || endsSentence(separator, after: tokens[index - 1].folded) {
                    found = (index, separator.contains("\n\n") ? "\n\n" : "\n")
                    break
                }
            }
            sentenceEnds[start] = found
            return found
        }
    }

    /// A formatted list: its text (with the lead-in before it) and where the text after it starts.
    private struct FormattedList {
        let text: String
        /// The separator token after the last item, or nil when the list ends the text.
        let itemsEnd: Int?
        let tailBreak: String
    }

    private static func listing(_ text: String, _ table: Table) -> String {
        let words = Words(tokens: tokenize(text), table: table)
        let found = markers(words)
        guard !found.isEmpty else { return text }
        var index = ListIndex(words: words, markers: found)
        let tokens = words.tokens
        var output = ""
        var segmentStart = 0
        var markerStart = 0
        var failures = 0
        var formattedAny = false
        while true {
            while markerStart < found.count, found[markerStart].start < segmentStart { markerStart += 1 }
            guard failures < maxFailedLists,
                  let list = firstFormattedList(&index, segmentStart: segmentStart, markerStart: markerStart, failures: &failures) else {
                guard formattedAny else { return text }
                output += joined(tokens[segmentStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return output
            }
            formattedAny = true
            output += list.text
            guard let itemsEnd = list.itemsEnd, itemsEnd + 1 < tokens.count,
                  index.hasWord(from: itemsEnd + 1, to: tokens.count) else { return output }
            // What follows is its own line, and may hold the next list.
            output += list.tailBreak
            segmentStart = itemsEnd + 1
            while segmentStart < tokens.count, !tokens[segmentStart].isWord,
                  tokens[segmentStart].text.allSatisfy(\.isWhitespace) {
                segmentStart += 1
            }
        }
    }

    /// The first list among the markers at or after `markerStart` / token `segmentStart` that formats:
    /// numbered runs counting up from 1, and two bullets or more.
    private static func firstFormattedList(
        _ index: inout ListIndex,
        segmentStart: Int,
        markerStart: Int,
        failures: inout Int
    ) -> FormattedList? {
        let markers = index.markers
        var bulletCursor = 0
        for position in markerStart..<markers.count {
            let first = markers[position]
            guard first.start >= segmentStart else { continue }
            let run: [Marker]
            if first.family == .bullet {
                while bulletCursor < index.bullets.count, index.bullets[bulletCursor] < position { bulletCursor += 1 }
                let remaining = index.bullets[bulletCursor...]
                guard remaining.count >= 2 else { continue }
                run = remaining.map { markers[$0] }
            } else {
                guard first.value == 1 else { continue }
                run = index.numberedRun(from: position)
                guard run.count >= 2 else { continue }
            }
            // A run with an empty item ("one, two, three, go") is no list; a later one may be.
            guard index.itemsHaveWords(run) else { continue }
            if let formatted = format(run, &index, segmentStart: segmentStart) { return formatted }
            failures += 1
            if failures >= maxFailedLists { return nil }
        }
        return nil
    }

    private static func format(_ run: [Marker], _ index: inout ListIndex, segmentStart: Int) -> FormattedList? {
        let tokens = index.words.tokens
        let table = index.words.table
        guard let last = run.last else { return nil }

        // The last item ends at its first sentence (or line); what follows is its own line.
        let (itemsEnd, tailBreak) = index.sentenceEnd(after: last.end)

        var items: [String] = []
        for (number, marker) in run.enumerated() {
            let end = number + 1 < run.count ? run[number + 1].start : itemsEnd
            var raw = joined(tokens[marker.end..<end])
            // The last item keeps its sentence's mark ("?", "!") but not what follows.
            if number + 1 == run.count, itemsEnd < tokens.count {
                let separator = tokens[itemsEnd].text
                raw += separator.prefix { !$0.isWhitespace }
            }
            let item = cleanItem(raw, table)
            guard !item.isEmpty else { return nil }
            items.append(item)
        }

        var output = ""
        let leadIn = joined(tokens[segmentStart..<run[0].start])
        let leadTrimmed = String(leadIn.reversed().drop { $0 == " " || $0 == "\t" }.reversed())
        if leadTrimmed.hasSuffix("\n") {
            output = leadTrimmed
        } else {
            var lead = stripTrailingConnectors(leadIn.trimmingCharacters(in: .whitespacesAndNewlines), table)
            while let mark = lead.last, ",;-–—".contains(mark) {
                lead.removeLast()
                lead = lead.trimmingCharacters(in: .whitespaces)
            }
            if let mark = lead.last {
                if mark.isLetter || mark.isNumber { lead += ":" }
                output = lead + "\n"
            }
        }

        let isBullet = run[0].family == .bullet
        output += items.enumerated()
            .map { isBullet ? "- " + $0.element : "\($0.offset + 1). " + $0.element }
            .joined(separator: "\n")
        return FormattedList(text: output, itemsEnd: itemsEnd < tokens.count ? itemsEnd : nil, tailBreak: tailBreak)
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "jr", "sr", "prof", "vs", "etc", "inc", "ltd", "approx", "sra", "dra", "ud", "uds",
    ]

    /// Whether `separator` ends a sentence after `word`: ".", "!", "?" or "…" then a space,
    /// never after "Dr" or an initial.
    private static func endsSentence(_ separator: String, after word: String) -> Bool {
        guard let markIndex = separator.firstIndex(where: { ".!?…".contains($0) }),
              separator[separator.index(after: markIndex)...].first?.isWhitespace == true else { return false }
        if separator[markIndex] == "." && (abbreviations.contains(word) || (word.count == 1 && word.first?.isLetter == true)) {
            return false
        }
        return true
    }

    /// An item's text: no leading marks, no trailing comma, period, "and" or "or", and a capital
    /// first letter (never on "iPhone" or an address).
    private static func cleanItem(_ raw: String, _ table: Table) -> String {
        var item = String(raw.drop { " \t\n,:.;)-–—".contains($0) })
        var previous = ""
        while previous != item {
            previous = item
            item = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.hasSuffix("..."), let mark = item.last, ",;:.".contains(mark) {
                item.removeLast()
            }
            item = stripTrailingConnectors(item, table)
        }
        return capitalizingFirstWord(item)
    }

    /// `text` without the connectors ("and", "y luego") a next item's marker leaves at its end.
    private static func stripTrailingConnectors(_ text: String, _ table: Table) -> String {
        var text = text
        while let space = text.lastIndex(where: { $0 == " " || $0 == "," }) {
            let last = text[text.index(after: space)...].folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            guard table.connectors.contains(last) || table.alternatives.contains(last) else { break }
            text = String(text[..<space]).trimmingCharacters(in: .whitespaces)
            while text.last == "," { text.removeLast() }
        }
        return text
    }

    private static func capitalizingFirstWord(_ text: String) -> String {
        guard let first = text.firstIndex(where: \.isLetter) else { return text }
        let word = text[first...].prefix { !$0.isWhitespace }
        if word.contains("@") || word.contains("_") || word.dropFirst().contains(where: \.isUppercase) { return text }
        var result = text
        result.replaceSubrange(first...first, with: String(text[first]).uppercased())
        return result
    }

    // MARK: Words per language

    private struct Table {
        /// Phrases that break a line.
        let breaks: [([String], String)]
        /// Words before a phrase that make it a noun, not a command: "a new line", "the bullet".
        let determiners: Set<String>
        /// Words after "new line" that make it a noun: "new line of shoes".
        let breakFollowers: Set<String>
        let connectors: Set<String>
        /// "or", stripped from an item's end like a connector.
        let alternatives: Set<String>
        let ordinals: [String: Int]
        /// Ordinal suffixes written after digits: "1st", "2nd".
        let digitOrdinalSuffixes: [String]
        let ordinalPhrases: [([String], Int)]
        /// Words right after an ordinal that keep it prose: "first time", "second guess".
        let ordinalFollowers: Set<String>
        /// Words that do so only as nouns: "first email went out", not "first email Sam".
        let ordinalNounVerbs: Set<String>
        /// Words that start a verb's object: "the", "it".
        let objectStarters: Set<String>
        /// "first of all".
        let ofAll: [String]
        /// "finally", "lastly"; the flag asks for a comma after ("last, …").
        let finals: [([String], Bool)]
        let cardinals: [String: Int]
        /// "number one", "step one".
        let keywords: Set<String>
        /// Words right after a keyword's number that keep it prose: "number one is cost".
        let keywordFollowers: Set<String>
        /// Bullet phrases, longest first; the flag asks for a clause start.
        let bullets: [([String], Bool)]
        /// Words right after "bullet" that keep it prose: "bullet points", "bullet train".
        let bulletFollowers: Set<String>

        func ordinal(_ word: String) -> Int? {
            if let value = ordinals[word] { return value }
            for suffix in digitOrdinalSuffixes where word.hasSuffix(suffix) {
                let digits = word.dropLast(suffix.count)
                if !digits.isEmpty, digits.count <= 2, digits.allSatisfy(\.isASCII), let value = Int(digits),
                   (1...20).contains(value) {
                    return value
                }
            }
            return nil
        }

        static func forLanguage(_ language: String?) -> Table? {
            let code = language.flatMap { Locale(identifier: $0).language.languageCode?.identifier } ?? "en"
            switch code {
            case "en": return english
            case "es": return spanish
            default: return nil
            }
        }

        static let english = Table(
            breaks: [(["new", "paragraph"], "\n\n"), (["new", "line"], "\n"), (["line", "break"], "\n")],
            determiners: [
                "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our", "their",
                "one", "another", "every", "each", "any", "some", "no", "to", "of", "in", "on", "with", "for", "at",
                "by", "from", "silver", "magic", "rubber", "plastic", "stray", "whole", "entire",
            ],
            breakFollowers: [
                "of", "items", "item", "is", "was", "are", "were", "has", "had", "will", "would", "that", "which",
                "for", "from", "cook", "cooks", "worker", "workers", "manager", "managers", "up", "breaks",
            ],
            connectors: ["and", "then", "also", "plus"],
            alternatives: ["or"],
            ordinals: [
                "first": 1, "firstly": 1, "second": 2, "secondly": 2, "third": 3, "thirdly": 3, "fourth": 4,
                "fourthly": 4, "fifth": 5, "fifthly": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
                "tenth": 10,
            ],
            digitOrdinalSuffixes: ["st", "nd", "rd", "th"],
            ordinalPhrases: [],
            ordinalFollowers: [
                "time", "times", "place", "thing", "things", "one", "ones", "day", "days", "week", "weeks", "month",
                "months", "year", "years", "half", "class", "person", "people", "hand", "floor", "grade", "round",
                "prize", "guess", "guessed", "guessing", "nature", "rate", "aid", "base", "cousin", "cousins", "date",
                "name", "impression", "choice", "language", "lady", "world", "edition", "gear", "love", "sight",
                "glance", "mate", "chance", "try", "attempt", "look", "night", "kiss", "draft", "opinion", "wave",
                "quarter", "season", "episode", "chapter", "page", "row", "team", "degree", "letter", "word", "words",
                "course", "act", "part", "period", "hour", "minute", "thought", "thoughts", "off", "up", "to", "in",
                "on", "at", "and", "or", "is", "was", "came", "come", "served", "last", "of", "string", "fiddle",
                "semester", "term", "born", "child", "son", "daughter", "baby", "wife", "husband", "job", "line",
                "generation", "step", "steps", "officer", "lieutenant", "amendment", "street", "avenue", "best",
                "most", "largest", "biggest", "pr", "option", "bug", "version", "meeting",
            ],
            ordinalNounVerbs: ["interview", "issue", "test", "commit", "email"],
            objectStarters: [
                "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our", "their",
                "it", "them", "him", "me", "us", "everyone", "everything", "all", "every", "each", "any", "some",
            ],
            ofAll: ["of", "all"],
            finals: [(["last", "but", "not", "least"], false), (["finally"], false), (["lastly"], false), (["last"], true)],
            cardinals: [
                "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
                "ten": 10,
            ],
            keywords: ["number", "step", "item", "point"],
            keywordFollowers: ["is", "was", "are", "were", "isn't", "isn’t", "wasn't", "wasn’t", "has", "had", "will"],
            bullets: [
                (["bullet", "point"], false), (["next", "bullet"], false), (["next", "item"], false),
                (["bullet"], false), (["dash"], true),
            ],
            bulletFollowers: [
                "points", "proof", "proofs", "train", "trains", "wound", "wounds", "hole", "holes", "journal",
                "journals", "casing", "casings", "shell", "shells", "ant", "ants", "is", "was", "hit", "hits",
                "went", "flew", "of", "in", "list", "lists",
            ]
        )

        static let spanish = Table(
            breaks: [
                (["nuevo", "parrafo"], "\n\n"), (["nueva", "linea"], "\n"), (["salto", "de", "linea"], "\n"),
            ],
            determiners: [
                "un", "una", "el", "la", "los", "las", "este", "esta", "estos", "estas", "ese", "esa", "eso", "mi",
                "mis", "tu", "tus", "su", "sus", "nuestra", "nuestro", "otra", "otro", "cada", "de", "del", "con",
                "en", "para", "por", "al", "a",
            ],
            breakFollowers: ["de", "del", "es", "fue", "que", "para", "y"],
            connectors: ["y", "e", "luego", "despues", "tambien"],
            alternatives: ["o", "u"],
            ordinals: [
                "primero": 1, "primera": 1, "primeramente": 1, "segundo": 2, "segunda": 2, "tercero": 3,
                "tercera": 3, "cuarto": 4, "cuarta": 4, "quinto": 5, "quinta": 5, "sexto": 6, "sexta": 6,
                "septimo": 7, "septima": 7, "octavo": 8, "octava": 8, "noveno": 9, "novena": 9, "decimo": 10,
                "decima": 10,
            ],
            digitOrdinalSuffixes: ["º", "ª"],
            ordinalPhrases: [
                (["en", "primer", "lugar"], 1), (["en", "segundo", "lugar"], 2), (["en", "tercer", "lugar"], 3),
                (["en", "cuarto", "lugar"], 4), (["en", "quinto", "lugar"], 5),
            ],
            ordinalFollowers: [
                "vez", "veces", "lugar", "dia", "dias", "plato", "piso", "mano", "grado", "premio", "parte", "nombre",
                "ano", "anos", "mes", "semana", "momento", "paso", "pasos", "hijo", "hija", "ministro", "ministra",
                "actor", "plano", "mundo", "tiempo", "ciclo", "curso", "nivel", "puesto", "de", "del", "en", "que",
                "es", "fue", "y", "o", "a", "con", "amor", "intento", "capitulo", "temporada", "clase", "fila",
            ],
            ordinalNounVerbs: [],
            objectStarters: [],
            ofAll: ["de", "todo"],
            finals: [
                (["en", "ultimo", "lugar"], false), (["por", "ultimo"], false), (["finalmente"], false),
            ],
            cardinals: [
                "uno": 1, "una": 1, "dos": 2, "tres": 3, "cuatro": 4, "cinco": 5, "seis": 6, "siete": 7, "ocho": 8,
                "nueve": 9, "diez": 10,
            ],
            keywords: ["numero", "paso"],
            keywordFollowers: ["es", "fue"],
            bullets: [
                (["siguiente", "vineta"], false), (["siguiente", "elemento"], false), (["vineta"], false),
                (["guion"], true),
            ],
            bulletFollowers: ["de", "del", "es", "fue", "que"]
        )
    }
}
