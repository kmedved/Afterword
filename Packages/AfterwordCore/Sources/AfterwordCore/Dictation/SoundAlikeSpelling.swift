import Foundation

/// Custom vocabulary's sound-alike spellings, English only (adapted from MIT-licensed `anomalyco/hex`
/// `ios/HEXShared/Spelling/SoundAlikeSpelling.swift`).
///
/// A transcribed proper name or product that sounds like a listed custom term and is spelled nearly
/// the same takes the listed spelling (`"Stacy"` → `"Stacey"`, `"John"` → `"Jon"`,
/// `"Sarah's"` → `"Sara's"`, `"Jeff"` → `"Geoff"`, `"Versal"` → `"Vercel"`). Runs after exact
/// `DictationVocabulary.restoringTermSpellings`, on every speech engine (Mac push-to-talk and
/// iPhone keyboard alike), with zero model weights or latency overhead.
///
/// Safety guards:
/// - By default (`allowDistinctiveLowercaseTerms == false`), a term qualifies only if it is one
///   word of at least three letters starting with an uppercase letter (a name or product, never a
///   short/lowercase word like `"kubectl"` or `"git"`), and a transcript word qualifies only if the
///   engine capitalized it (not all-caps) and it isn't itself listed.
/// - Literal tokens are never touched: a word right next to `@`, `/`, `\`, `+`, `_`, `-`, `.`, `=`,
///   `#`, `$`, `~` or a backtick inside an e-mail, URL, path, `snake_case` name or CLI flag
///   (`Stacy@example.com`, `/Users/Stacy/config.json`, `Stacy_id`, `--Stacy`) keeps its spelling,
///   the same token boundary `DictationVocabulary.wordRegex` uses. The one exception is a web address's host, where a
///   label that sounds like a listed term takes its spelling (`webAddresses`).
/// - Months and weekdays (`"May"`, `"June"`, `"August"`) are capitalized by grammar, never names to
///   respell.
/// - Matching by folded spelling (`"Catherine"` / `"Katherine"` → `"katherine"`) applies anywhere.
/// - Matching by `SoundKey` (voicing-preserving Metaphone consonants + first vowel sound + vowel
///   ending + syllable count) applies only inside a sentence and not right after another
///   capitalized word (preserving titles like `"A Study in Scarlet"`), within 1
///   Damerau-Levenshtein edit when both words have at most 4 letters (`"New"` never becomes
///   `"Neon"`) and within 2 edits otherwise (`"Jeff"` → `"Geoff"`).
/// - A capitalized sentence opener that is a common English word (`commonSentenceOpeners`, or
///   `isCommonWord` when the caller has a dictionary) keeps its spelling (`"Fill in the form."`
///   never becomes `"Phil in the form."`).
/// - When `allowDistinctiveLowercaseTerms == true` (prompt/terminal code profiles), distinctive
///   all-lowercase technical terms of at least 6 letters (`"kubectl"`, `"bigballpy"`, `"darkoglm"`)
///   also qualify against capitalized ASR mishearings (`"Qbectl"`, `"Cubectl"`, `"BigBulpy"`) or
///   >=6-letter lowercase mishearings that match by folded spelling or `SoundKey` within 2 edits,
///   but never against a word `isCommonWord` knows (`"morning commute"` never becomes
///   `"morning commit"`) or a common sentence opener.
/// - Ties (two terms fitting equally well) leave the word as heard.
public enum SoundAlikeSpelling {
    private static let minDistinctiveLowercaseLength = 6
    /// Words (and terms) this short or shorter allow one sound-alike edit; longer ones allow two.
    private static let shortWordLength = 4

    /// High-frequency English sentence-opening words (imperatives, auxiliaries, common nouns)
    /// whose initial capital is grammatical rather than a proper-name signal, preventing folded
    /// false positives such as `"Mark the calendar"` → `"Marc the calendar"`, `"Will this work"` →
    /// `"Wil this work"`, or `"Fill in the form"` → `"Phil in the form"`. Callers with a real
    /// dictionary also pass `isCommonWord`, which covers every other common word.
    static let commonSentenceOpeners: Set<String> = [
        "able", "about", "act", "add", "after", "again", "aim", "air", "all", "also", "and", "any",
        "are", "art", "ask", "away", "back", "bake", "ball", "band", "bank", "bar", "bay", "bear",
        "beat", "bell", "belt", "best", "bill", "bird", "black", "bless", "block", "bloom", "blue",
        "bond", "brand", "brick", "bring", "brook", "brown", "burn", "bush", "but", "buy", "call",
        "can", "car", "care", "carry", "case", "cat", "cell", "cent", "chance", "chase", "check",
        "chip", "cite", "city", "clay", "clean", "clear", "click", "cliff", "clock", "close", "code",
        "come", "cook", "copy", "core", "cost", "crack", "cross", "cut", "cycle", "dance", "dash",
        "dawn", "day", "deck", "dense", "dock", "does", "down", "drew", "drop", "each", "end", "even",
        "ever", "face", "faith", "fall", "far", "fell", "fence", "few", "field", "fill", "fine",
        "fish", "fit", "fix", "for", "force", "frank", "free", "from", "fry", "fun", "get", "gold",
        "good", "grace", "grant", "graph", "gray", "green", "grey", "guy", "had", "hall", "hang",
        "hard", "has", "have", "head", "hear", "heat", "help", "her", "here", "hill", "his", "hit",
        "hold", "home", "hope", "hot", "how", "hunt", "jack", "jam", "job", "joy", "just", "keen",
        "keep", "key", "kick", "kind", "king", "knock", "lace", "lane", "last", "law", "lay", "lean",
        "learn", "leave", "less", "let", "lie", "light", "like", "line", "list", "live", "lock",
        "long", "look", "lot", "love", "low", "luck", "make", "man", "many", "map", "mark", "max",
        "may", "mean", "meet", "mice", "mile", "mill", "miss", "mock", "more", "most", "move",
        "much", "must", "near", "neat", "need", "new", "next", "nice", "nick", "not", "note", "now",
        "off", "old", "once", "one", "only", "open", "other", "our", "out", "over", "own", "pace",
        "pack", "page", "park", "part", "pass", "pat", "pay", "peace", "per", "phase", "phone",
        "photo", "pick", "pine", "place", "plan", "play", "please", "poll", "pool", "post", "pray",
        "press", "price", "pull", "push", "put", "quick", "race", "rack", "rain", "raw", "ray",
        "reach", "read", "red", "rest", "rice", "rich", "ride", "ring", "rob", "rock", "roll",
        "room", "rose", "round", "row", "rule", "run", "rush", "sage", "sail", "sale", "salt",
        "same", "sand", "save", "saw", "say", "scale", "sea", "seal", "see", "seek", "seem", "sell",
        "send", "sense", "set", "shall", "share", "she", "ship", "shock", "shore", "short",
        "should", "show", "sick", "sign", "since", "sing", "sit", "six", "skip", "sky", "slack",
        "slice", "slow", "small", "smart", "snow", "sock", "some", "soon", "sort", "sound", "space",
        "spring", "stack", "stand", "star", "start", "stay", "step", "stick", "still", "stock",
        "stone", "stop", "store", "storm", "story", "street", "strong", "such", "sum", "summer",
        "sun", "sure", "swift", "sync", "tab", "tag", "take", "talk", "tan", "tap", "tax", "tea",
        "team", "tell", "ten", "tense", "test", "than", "thank", "thanks", "that", "the", "then",
        "there", "these", "they", "thick", "think", "this", "those", "though", "three", "through",
        "tie", "time", "tip", "today", "too", "top", "trace", "track", "trick", "try", "turn",
        "twice", "two", "under", "until", "use", "very", "via", "voice", "wait", "walk", "want",
        "war", "ward", "warm", "warn", "was", "wash", "watch", "water", "way", "wear", "web", "week",
        "well", "were", "west", "what", "when", "where", "which", "while", "white", "who", "whole",
        "why", "wide", "wild", "will", "win", "wind", "wing", "winter", "wire", "wise", "wish",
        "with", "wood", "word", "work", "would", "wrap", "write", "year", "yes", "yet", "you",
        "young", "your",
    ]

    /// Months and weekdays: capitalized by grammar anywhere in a sentence, never a name heard
    /// with another spelling (`"meet in May"` never becomes `"meet in Mae"`).
    static let calendarWords: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday",
    ]

    /// `text` with sound-alike spellings of `terms` restored (see the type's notes).
    ///
    /// `isCommonWord` (optional) says whether a lowercase word is an ordinary dictionary word (the
    /// same checker `DictationFormatter.insertionText(isWord:)` takes). When given, a common word
    /// opening a sentence is never respelled as a name, and a common word is never respelled as a
    /// lowercase technical term.
    public static func apply(
        _ terms: [String],
        to text: String,
        language: String? = "en",
        allowDistinctiveLowercaseTerms: Bool = false,
        isCommonWord: (@Sendable (String) -> Bool)? = nil
    ) -> String {
        let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard lang.isEmpty || lang.lowercased().hasPrefix("en"), !text.isEmpty else { return text }
        let text = respellingEmails(terms, in: respellingHosts(terms, in: text, isCommonWord: isCommonWord), isCommonWord: isCommonWord)
        let (listed, candidates) = prepared.value(for: PreparedKey(terms: terms, lowercase: allowDistinctiveLowercaseTerms)) {
            (Set(terms.map(letters)), terms.compactMap { Term($0, allowDistinctiveLowercase: allowDistinctiveLowercaseTerms) })
        }
        guard !candidates.isEmpty else { return text }
        let hasLowercaseTechnical = candidates.contains(where: \.isLowercaseTechnical)

        var output = ""
        output.reserveCapacity(text.count)
        var copied = text.startIndex
        let all = words(in: text)
        for (index, word) in all.enumerated() {
            guard !isInsideLiteral(word.range, in: text) else { continue }
            let opensSentence = startsSentence(word.range.lowerBound, in: text)
            let followsCapital = index > 0 && !opensSentence
                && all[index - 1].stem.first?.isUppercase == true
                && !startsSentence(all[index - 1].range.lowerBound, in: text)
            guard let term = match(
                word,
                candidates: candidates,
                listed: listed,
                opensSentence: opensSentence,
                soundsAlike: !opensSentence && !followsCapital,
                hasLowercaseTechnical: hasLowercaseTechnical,
                isCommonWord: isCommonWord
            ) else { continue }
            output.append(contentsOf: text[copied..<word.range.lowerBound])
            output.append(term)
            output.append(word.possessive)
            copied = word.range.upperBound
        }
        output.append(contentsOf: text[copied...])
        return output
    }

    private struct PreparedKey: Equatable, Sendable {
        let terms: [String]
        let lowercase: Bool
    }

    private static let prepared = LastBuilt<PreparedKey, (listed: Set<String>, candidates: [Term])>()

    private struct Term: Sendable {
        let text: String
        let letters: String
        let folded: String
        let key: SoundKey
        let isLowercaseTechnical: Bool

        init?(_ term: String, allowDistinctiveLowercase: Bool) {
            let trimmed = term.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 3, trimmed.allSatisfy(\.isLetter) else { return nil }
            let startsUpper = trimmed.first?.isUppercase == true
            let isAllLower = trimmed == trimmed.lowercased()
            if startsUpper {
                isLowercaseTechnical = false
            } else if allowDistinctiveLowercase, isAllLower, trimmed.count >= SoundAlikeSpelling.minDistinctiveLowercaseLength {
                isLowercaseTechnical = true
            } else {
                return nil
            }
            text = trimmed
            letters = SoundAlikeSpelling.letters(trimmed)
            guard letters.count >= 3 else { return nil }
            folded = SoundAlikeSpelling.folded(letters)
            key = SoundKey(letters)
        }
    }

    private struct Word {
        let range: Range<String.Index>
        let stem: String
        let possessive: String
    }

    private static func match(
        _ word: Word,
        candidates: [Term],
        listed: Set<String>,
        opensSentence: Bool,
        soundsAlike: Bool,
        hasLowercaseTechnical: Bool,
        isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String? {
        let stem = word.stem
        let stemIsCapitalized = stem.first?.isUppercase == true
        // A lowercase word can only become a distinctive lowercase technical term (when one is
        // listed and the word is long enough); names and products need a capital.
        guard stemIsCapitalized || (hasLowercaseTechnical && stem.count >= minDistinctiveLowercaseLength) else { return nil }
        guard stem.count >= 3, stem.allSatisfy(\.isLetter) else { return nil }
        // All caps ("STACY", "API") is an acronym or emphasis, never respelled.
        if stemIsCapitalized, stem == stem.uppercased() { return nil }
        let heard = letters(stem)
        guard heard.count >= 3, !listed.contains(heard), !calendarWords.contains(heard) else { return nil }
        // Asked at most once, and only for a word that could still change.
        let isCommon = isCommonWord?(heard) == true
        // A capitalized common word opening a sentence is grammar, not a name; a lowercase common
        // word is never a technical term. Neither can match any term, so skip the scoring.
        let isCommonOpener = opensSentence && (commonSentenceOpeners.contains(heard) || isCommon)
        if isCommonOpener || (!stemIsCapitalized && isCommon) { return nil }
        let heardFolded = folded(heard)
        let heardKey = SoundKey(heard)

        // Rank: spelled the same once folded (0), else sounds the same (1 + edits).
        var best: (term: String, rank: Int)?
        var tied = false
        for term in candidates {
            if !term.isLowercaseTechnical {
                // Proper-name / product terms require the transcript word to be capitalized.
                guard stemIsCapitalized else { continue }
            } else {
                // Distinctive lowercase technical terms (>=6 letters) require either a capitalized
                // ASR guess ("Qbectl", "BigBulpy") or a >=6-letter word of comparable length, and
                // never take over an ordinary dictionary word ("commute" is never "commit").
                guard stemIsCapitalized || heard.count >= minDistinctiveLowercaseLength, !isCommon else { continue }
            }
            let allowPhonetic = term.isLowercaseTechnical
                ? (heard.count >= minDistinctiveLowercaseLength && (soundsAlike || stemIsCapitalized))
                : soundsAlike
            let rank: Int
            if term.folded == heardFolded {
                rank = 0
            } else if allowPhonetic, term.key == heardKey,
                      let edits = editDistance(heard, term.letters, limit: maxEdits(heard, term.letters)) {
                rank = 1 + edits
            } else {
                continue
            }
            if let current = best, rank >= current.rank {
                if rank == current.rank, term.text != current.term { tied = true }
                continue
            }
            best = (term.text, rank)
            tied = false
        }
        return tied ? nil : best?.term
    }

    /// Sound-alike edits allowed between `heard` and a term: one when both are short (at most
    /// `shortWordLength` letters, so `"May"`/`"Mae"`-style pairs need a near-identical spelling and
    /// `"New"` never reaches `"Neon"`), else two (`"Jeff"` → `"Geoff"`, `"Versal"` → `"Vercel"`).
    static func maxEdits(_ heard: String, _ term: String) -> Int {
        max(heard.count, term.count) <= shortWordLength ? 1 : 2
    }

    /// Whether one to three spoken words (`["a", "luwa", "soon"]`, `["adayami"]`) sound like the single
    /// dictionary word `term` (`"Oluwaseun"`, `"Adeyemi"`), for `DictationCleanupGuard`'s glossary credit.
    /// The words are joined, then must share `term`'s folded spelling, or its consonant skeleton (Metaphone
    /// consonants with vowels dropped, at least two of them) within `max(2, term letters / 3)` letter edits.
    /// `"Quabina"` never matches `"Oluwaseun"`, and `"cancel"` never matches `"Adeyemi"`.
    ///
    /// The lips make "b", "p" and "v" alike, and recognizers mix them up (`"PvP stats"` or `"PPP stats"` for `"pbpstats"`),
    /// so they count as one consonant here. Never for a word of prose in `apply`, which respells without a model's judgement.
    public static func spokenSpanMatches(_ heard: [String], term: String) -> Bool {
        let joined = letters(heard.joined())
        let target = letters(term)
        guard joined.count >= 3, target.count >= 3 else { return false }
        if folded(joined) == folded(target) { return true }
        let targetSkeleton = consonantSkeleton(target)
        guard targetSkeleton.count >= 2 else { return false }
        let heardSkeleton = consonantSkeleton(joined)
        guard heardSkeleton == targetSkeleton || withoutRepeats(heardSkeleton) == withoutRepeats(targetSkeleton) else { return false }
        return editDistance(joined, target, limit: max(2, target.count / 3)) != nil
    }

    /// Phonetic check used by `DictationCleanupGuard` when cleanup introduces an unspoken glossary
    /// term or proper name (`"DK kit"` → `"DecayKit"`, `"BB Gone"` → `"bibigon"`, `"darker boost"`
    /// → `"darkoboost"`, `"our APM kit"` → `"our RapmKit"`). Requires either a `spokenSpanMatches`
    /// match, an exact consonant-skeleton match of ≥3 consonants with bounded letter edits (vowel
    /// elision in spoken letter names like `DK`/`BB`), or a close long-compound edit (≤2 edits on
    /// ≥6-letter strings sharing first and last consonants). Never matches unrelated terms such as
    /// `"Select Base"`/`"Sift"`/`"Baruda"`/`"CFS Plus"`/`"Kashi"` → `"CatBoost"`.
    static func spokenCleanupTermMatches(_ heard: [String], term: String) -> Bool {
        if spokenSpanMatches(heard, term: term) { return true }
        let rawHeard = heard.joined().lowercased()
        let rawTarget = term.lowercased()
        // Digits distinguish identifiers (`DS4` vs `DS3`, `T3` vs `T1`): never fold away differing digits.
        if rawHeard.filter(\.isNumber) != rawTarget.filter(\.isNumber) { return false }
        let joined = letters(rawHeard)
        let target = letters(rawTarget)
        guard joined.count >= 3, target.count >= 3 else { return false }
        if joined == target { return true }
        func phonetic(_ s: String) -> String {
            s.replacingOccurrences(of: "qu", with: "kw")
                .replacingOccurrences(of: "mh", with: "v")
                .replacingOccurrences(of: "lm", with: "m")
        }
        let phJoined = phonetic(joined)
        let phTarget = phonetic(target)
        if phJoined != joined || phTarget != target {
            if spokenSpanMatches([phJoined], term: phTarget) { return true }
        }
        let heardSkel = withoutRepeats(consonantSkeleton(phJoined))
        let targetSkel = withoutRepeats(consonantSkeleton(phTarget))
        if targetSkel.count >= 3, heardSkel == targetSkel,
           editDistance(phJoined, phTarget, limit: max(3, phTarget.count / 2)) != nil {
            return true
        }
        // Long compound words with a minor consonant slip (`"darker boost"` → `"darkoboost"`,
        // `"our APM kit"` → `"our RapmKit"`): require same first & last consonant and ≤2 edits.
        if min(phJoined.count, phTarget.count) >= 6,
           heardSkel.count >= 3, targetSkel.count >= 3,
           heardSkel.first == targetSkel.first, heardSkel.last == targetSkel.last,
           editDistance(phJoined, phTarget, limit: 2) != nil {
            return true
        }
        return false
    }

    /// The same for a phrase of several words, whose words needn't break where the heard ones did: `"shockwalk"` or
    /// `"shock walk"` for `"shot clock"`. It matches as one word would, or when both have as many syllables, start and
    /// end on the same consonant and differ in at most two of five consonants.
    public static func spokenSpanMatches(_ heard: [String], phrase: [String]) -> Bool {
        if spokenSpanMatches(heard, term: phrase.joined()) { return true }
        guard phrase.count > 1 else { return false }
        let joined = letters(heard.joined())
        let target = letters(phrase.joined())
        let heardSkeleton = consonantSkeleton(joined)
        let skeleton = consonantSkeleton(target)
        guard min(heardSkeleton.count, skeleton.count) >= 4,
              heardSkeleton.first == skeleton.first, heardSkeleton.last == skeleton.last,
              SoundKey(joined).syllables == SoundKey(target).syllables else { return false }
        return editDistance(heardSkeleton, skeleton, limit: max(heardSkeleton.count, skeleton.count) * 2 / 5) != nil
    }

    /// Metaphone consonants of `word` with every vowel (including a sounded leading one) removed, and "p" and "v"
    /// written "b".
    private static func consonantSkeleton(_ word: String) -> String {
        String(consonants(Array(word)).filter { !isVowel($0) }.map { "pv".contains($0) ? "b" : $0 })
    }

    /// `skeleton` with each voiced consonant written as its unvoiced twin.
    private static func unvoiced(_ skeleton: String) -> String {
        let twins: [Character: Character] = ["g": "k", "d": "t", "z": "s", "j": "x"]
        return String(skeleton.lowercased().map { twins[$0] ?? $0 })
    }

    private static func withoutRepeats(_ skeleton: String) -> String {
        skeleton.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
    }

    /// Whether one to three spoken words (`["kmedvinovsky"]`, `["medvinovsky"]`, `["k", "med", "vinovsky"]`)
    /// are a phonetically close hearing of a known email address's local part (`"kmedvedovsky"`).
    ///
    /// Preserves non-letter discriminators (digits and `+` subaddress tags) so `jsmith2` never matches `jsmith1`
    /// and `jsmith+2` never matches `jsmith+1`. Handles exact/folded/consonant-skeleton matches via
    /// `spokenSpanMatches`, plus longer personal handles (`>= 6` letters) within `max(2, length / 4)` letter edits
    /// and `max(1, skeleton / 3)` consonant-skeleton edits (covering `d↔n` mishearings and a dropped leading initial
    /// letter such as `medvinovsky` -> `kmedvedovsky`, while refusing a different leading initial like `jmedvedovsky`
    /// or unrelated names like `alice`).
    public static func emailLocalPartMatches(_ heard: [String], target: String) -> Bool {
        let rawHeard = heard.joined().lowercased()
        let rawTarget = target.lowercased()
        // Digits and +tags identify distinct mailboxes (jsmith2 vs jsmith1, a+1 vs a+2): never fold them away.
        let heardDigits = rawHeard.filter(\.isNumber)
        let targetDigits = rawTarget.filter(\.isNumber)
        guard heardDigits == targetDigits else { return false }
        let heardPlus = rawHeard.firstIndex(of: "+").map { String(rawHeard[$0...]) }
        let targetPlus = rawTarget.firstIndex(of: "+").map { String(rawTarget[$0...]) }
        guard heardPlus == targetPlus else { return false }

        let joined = letters(rawHeard)
        let expected = letters(rawTarget)
        guard expected.count >= 3, joined.count >= 3 else { return false }
        let heardSkeleton = consonantSkeleton(joined)
        let expectedSkeleton = consonantSkeleton(expected)
        // A long handle broken across multiple English words ("game at Vadovsky" for "kmedvedovsky") matches when all
        // consonants match up to voicing; keep explicit initials ("G Medvedovsky") and single handles ("gmedvedovsky")
        // gated by `startsMatch` so a different leading initial never redirects an address.
        if expectedSkeleton.count >= 7, heard.count >= 2, (heard.first?.count ?? 0) >= 2,
           unvoiced(heardSkeleton) == unvoiced(expectedSkeleton) {
            return true
        }
        let startsMatch = heardSkeleton.first == expectedSkeleton.first
            || (expectedSkeleton.count >= 5
                && heardSkeleton.first == expectedSkeleton[expectedSkeleton.index(after: expectedSkeleton.startIndex)])
        guard startsMatch else { return false }
        if spokenSpanMatches(heard, term: target) { return true }
        guard expected.count >= 6, joined.count >= 5 else { return false }
        guard editDistance(joined, expected, limit: max(2, expected.count / 4)) != nil else { return false }
        guard heardSkeleton.count >= 4, expectedSkeleton.count >= 4 else { return false }
        guard heardSkeleton.last == expectedSkeleton.last else { return false }
        return editDistance(heardSkeleton, expectedSkeleton, limit: max(1, expectedSkeleton.count / 3)) != nil
    }

    // MARK: - Email addresses

    /// An email address written in a dictation (`kmedvedovsky@gmail.com`).
    public struct EmailAddress: Equatable, Sendable {
        public let local: String
        public let domain: String
        public let fullRange: Range<String.Index>
        public var normalized: String { "\(local.lowercased())@\(domain.lowercased())" }
    }

    private static let emailAddress = try! NSRegularExpression(
        pattern: #"(?<![\w/:@\\~.+=\-#?`])([A-Za-z0-9][A-Za-z0-9._%+-]{0,63})@((?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,})(?![\w@/`-])(?!\.\w)"#,
        options: .caseInsensitive
    )

    public static func emailAddresses(in text: String) -> [EmailAddress] {
        guard text.contains("@") else { return [] }
        return emailAddress.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let fullRange = Range(match.range, in: text),
                  let localRange = Range(match.range(at: 1), in: text),
                  let domainRange = Range(match.range(at: 2), in: text) else { return nil }
            // Never match an email embedded inside a URL, filesystem path, or backticked code literal.
            let tokenStart = text[..<fullRange.lowerBound].lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
            let tokenEnd = text[fullRange.upperBound...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let token = text[tokenStart..<tokenEnd]
            if token.contains("://") || token.contains("/") || token.contains("\\") || token.contains("`") {
                return nil
            }
            return EmailAddress(
                local: String(text[localRange]),
                domain: String(text[domainRange]),
                fullRange: fullRange
            )
        }
    }

    /// Parses `term` when the whole trimmed string is a single email address.
    public static func parseEmailTerm(_ term: String) -> (local: String, domain: String, exact: String)? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("@"),
              let found = emailAddresses(in: trimmed).first,
              found.fullRange == trimmed.startIndex..<trimmed.endIndex else { return nil }
        return (found.local.lowercased(), found.domain.lowercased(), trimmed)
    }

    /// `text` with each misheard email address replaced when `terms` includes a unique email on the same domain
    /// whose local part matches via `emailLocalPartMatches` (`kmedvinovsky@gmail.com` or `medvinovsky@gmail.com`
    /// -> `kmedvedovsky@gmail.com`). Never fires unless `terms` explicitly lists an email address, and never
    /// alters common English local parts (`support@gmail.com`) or already-listed emails. One that was said and never
    /// written as an address (`Kmedvinovsky at gmail.com`) is written as one (`joiningSpokenEmails`).
    private static func respellingEmails(
        _ terms: [String], in text: String, isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String {
        let knownEmails = terms.compactMap(parseEmailTerm)
        guard !knownEmails.isEmpty else { return text }
        let text = joiningSpokenEmails(knownEmails, in: text, isCommonWord: isCommonWord)
        let addresses = emailAddresses(in: text)
        guard !addresses.isEmpty else { return text }
        let listed = Set(knownEmails.map { "\($0.local)@\($0.domain)" })
        var output = text
        for address in addresses.reversed() {
            let normalized = address.normalized
            let heardLocal = address.local.lowercased()
            guard !listed.contains(normalized),
                  heardLocal.count >= 5,
                  !commonSentenceOpeners.contains(heardLocal),
                  isCommonWord?(heardLocal) != true else { continue }
            let domain = address.domain.lowercased()
            let matches = knownEmails.filter {
                $0.domain == domain && emailLocalPartMatches([heardLocal], target: $0.local)
            }
            let uniqueTargets = Set(matches.map { "\($0.local)@\($0.domain)" })
            if uniqueTargets.count == 1, let match = matches.first {
                output.replaceSubrange(address.fullRange, with: match.exact)
            }
        }
        return output
    }

    /// The email addresses of `terms` written where `text` says them, for addresses learned outside the dictionary.
    /// Before any cleanup, so a model that fails, runs late or is refused can't cost the speaker their own address.
    static func restoringEmails(
        _ terms: [String], in text: String, language: String?, isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String {
        guard DictationLanguageCode.isEnglish(language) else { return text }
        return respellingEmails(terms, in: text, isCommonWord: isCommonWord)
    }

    /// `text` with "<name> at <domain>" written as the one known address it sounds like. The domain must be that address's
    /// own ("gmail.com" or "gmail dot com"), and the name the one to three words right before "at". The closest reading
    /// wins, then the shortest, and two addresses equally close change nothing: "at" is an ordinary word, so an address
    /// nobody listed is left to the cleanup model.
    private static func joiningSpokenEmails(
        _ known: [(local: String, domain: String, exact: String)], in text: String, isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String {
        guard text.range(of: " at ", options: .caseInsensitive) != nil else { return text }
        var output = text
        // Longest domains first so multi-label domains ("example.com.au") match before prefixes ("example.com").
        for domain in Set(known.map(\.domain)).sorted(by: { ($0.count, $0) > ($1.count, $1) }) {
            let host = domain.split(separator: ".").map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"(?:\.|[ \t]+dot[ \t]+)"#)
            guard let spoken = try? NSRegularExpression(
                pattern: #"[ \t]+at[ \t]+"# + host + #"(?![\w@/`?#-])(?!\.\w)(?![ \t]+dot[ \t]+[A-Za-z0-9])"#,
                options: .caseInsensitive
            ) else { continue }
            let ends = spoken.matches(in: output, range: NSRange(output.startIndex..., in: output)).compactMap { Range($0.range, in: output) }
            for end in ends.reversed() {
                // Never rewrite inside backticked inline code spans (`...`).
                let backticksBefore = output[..<end.lowerBound].reduce(0) { $0 + ($1 == "`" ? 1 : 0) }
                if backticksBefore % 2 == 1 { continue }
                let line = output[..<end.lowerBound].lastIndex(where: \.isNewline).map { output.index(after: $0) } ?? output.startIndex
                let words = output[line..<end.lowerBound].split(whereSeparator: \.isWhitespace)
                var best: (exact: String, start: String.Index, edits: Int)?
                var isTied = false
                for length in 1...3 where length <= words.count {
                    let span = words.suffix(length)
                    guard span.allSatisfy(isSpokenHandlePart) else { break }
                    let heard = span.map { $0.lowercased() }
                    let joined = heard.joined()
                    let before = words.dropLast(length).last
                    for address in known where address.domain == domain {
                        let isExact = joined == address.local
                        guard isExact || joined.count >= 5 && !commonSentenceOpeners.contains(joined) && isCommonWord?(joined) != true
                                && emailLocalPartMatches(heard, target: address.local) else { continue }
                        // "svetlana dot medvedovsky", "S Medvedovsky" and "Svetlana Medvedovsky" are somebody else's.
                        if ["dot", "underscore", "dash", "hyphen", "plus"].contains(before?.lowercased()) { continue }
                        if joined.first != address.local.first, let before, belongsToName(before, isCommonWord: isCommonWord) { continue }
                        let edits = editDistance(letters(joined), letters(address.local), limit: joined.count + address.local.count) ?? .max
                        if let current = best, edits >= current.edits {
                            if edits == current.edits, address.exact != current.exact { isTied = true }
                            continue
                        }
                        best = (address.exact, span.first!.startIndex, edits)
                        isTied = false
                    }
                }
                if let best, !isTied { output.replaceSubrange(best.start..<end.upperBound, with: best.exact) }
            }
        }
        return output
    }

    /// A word that can be part of a spoken handle: nothing around it, so no sentence, quote, path or code ends there.
    private static func isSpokenHandlePart(_ word: Substring) -> Bool {
        guard let first = word.first, let last = word.last, first.isLetter || first.isNumber, last.isLetter || last.isNumber else { return false }
        return word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) }
    }

    /// Whether the word before a handle that lost its first letter reads as an initial or a first name.
    private static func belongsToName(_ word: Substring, isCommonWord: (@Sendable (String) -> Bool)?) -> Bool {
        let lower = word.lowercased()
        if word.count == 1 { return lower != "a" && lower != "i" }
        return word.first?.isUppercase == true && word.last?.isLetter == true
            && !commonSentenceOpeners.contains(lower) && isCommonWord?(lower) != true
    }

    // MARK: - Web addresses

    /// A web address as it is written in a dictation ("https://docs.example.com/a").
    struct WebAddress {
        /// "https://", or empty.
        let prefix: String
        /// The host's parts, lowercase, and where each is.
        let labels: [String]
        let ranges: [Range<String.Index>]
        /// What follows the host ("/a"), without the sentence's own punctuation.
        let path: String
    }

    /// Only everyday endings, none of them a file's ("main.swift", "setup.py" and "Afterword.app" are no addresses).
    /// Never part of a path or an e-mail address.
    private static let webAddress = try! NSRegularExpression(
        pattern: #"(?<![\w@/\\~.+=-])(https?://)?((?:[a-z0-9-]+\.)+(?:com|org|net|edu|gov|io|ai|co|dev|tv))(?![\w@-])(?!\.\w)([:/?#][^\s"'`<>()\[\]]*)?"#,
        options: .caseInsensitive
    )

    static func webAddresses(in text: String) -> [WebAddress] {
        guard text.contains(".") else { return [] }
        return webAddress.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let host = Range(match.range(at: 2), in: text) else { return nil }
            func group(_ index: Int) -> String { Range(match.range(at: index), in: text).map { String(text[$0]) } ?? "" }
            let labels = text[host].split(separator: ".")
            var path = group(3)
            while let last = path.last, ".,;:?!/".contains(last) { path.removeLast() }
            return WebAddress(
                prefix: group(1).lowercased(), labels: labels.map { $0.lowercased() },
                ranges: labels.map { $0.startIndex..<$0.endIndex }, path: path
            )
        }
    }

    /// `text` with each host label that sounds like exactly one listed word spelled as it: a spoken "tracking dot PPP stats
    /// dot com" is an address of "pbpstats". Never the last label, an ordinary word, or one of fewer than six letters.
    private static func respellingHosts(
        _ terms: [String], in text: String, isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String {
        let addresses = webAddresses(in: text)
        guard !addresses.isEmpty else { return text }
        let names = Set(terms.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= minDistinctiveLowercaseLength && $0.allSatisfy(\.isLetter) }.map { $0.lowercased() })
        var output = text
        for address in addresses.reversed() {
            for (label, range) in zip(address.labels, address.ranges).dropLast().reversed() {
                guard label.count >= minDistinctiveLowercaseLength, label.allSatisfy(\.isLetter), !names.contains(label),
                      !commonSentenceOpeners.contains(label), isCommonWord?(label) != true else { continue }
                let matches = names.filter { spokenSpanMatches([label], term: $0) }
                if matches.count == 1, let name = matches.first { output.replaceSubrange(range, with: name) }
            }
        }
        return output
    }

    /// Whether the word at `range` is part of a literal token (e-mail, URL, path, `snake_case`
    /// name, CLI flag, `key=value`, `#tag`, `$VAR`, inline code) rather than a spoken word,
    /// mirroring `DictationVocabulary.wordRegex`'s boundaries: never right after `@ / \ + _ - . = # $ ~`
    /// or a backtick, never right before `_` or a backtick, never right before `@ / \ + =` that
    /// continues into anything but a space, and never right before `.` or `-` that continues into a
    /// letter or digit (a sentence's closing `.` or a spaced dash between words is fine).
    static func isInsideLiteral(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let before = text[text.index(before: range.lowerBound)]
            if "@/\\+_-.=#$~`".contains(before) { return true }
        }
        guard range.upperBound < text.endIndex else { return false }
        let after = text[range.upperBound]
        if after == "_" || after == "`" { return true }
        guard "@/\\+-.=".contains(after) else { return false }
        let next = text.index(after: range.upperBound)
        guard next < text.endIndex else { return false }
        let following = text[next]
        return following.isLetter || following.isNumber || (after != "." && after != "-" && !following.isWhitespace)
    }

    // MARK: - Spelling

    /// Lowercase ASCII letters, diacritics removed.
    public static func letters(_ word: String) -> String {
        // Plain ASCII (nearly every English transcript word) needs no Unicode folding.
        if word.utf8.allSatisfy({ $0 < 0x80 }) {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(word.utf8.count)
            for byte in word.utf8 {
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"): bytes.append(byte)
                case UInt8(ascii: "A")...UInt8(ascii: "Z"): bytes.append(byte | 0x20)
                default: continue
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased().filter { ("a"..."z").contains($0) })
    }

    /// Evens out spellings English names write interchangeably: "ph" is "f", "ck" and a hard
    /// "c" are "k", "chr" is "kr", a soft "c" is "s", "ae" is "e", a leading "ai" is "a",
    /// a final "y", "ey", "ie", "ee" or "i" is "i", any other "y" is "i", a silent "h"
    /// (after a vowel before a consonant or the end, or after g, k, r, d, b, j or w) goes,
    /// and doubled letters are single.
    public static func folded(_ word: String) -> String {
        var s = Array(letters(word))
        func replace(_ from: String, _ to: String) {
            let f = Array(from), t = Array(to)
            var out: [Character] = []
            var i = 0
            while i < s.count {
                if i + f.count <= s.count, Array(s[i..<(i + f.count)]) == f {
                    out += t
                    i += f.count
                } else {
                    out.append(s[i])
                    i += 1
                }
            }
            s = out
        }
        replace("ph", "f")
        replace("chr", "kr")
        replace("ck", "k")
        if s.starts(with: ["a", "i"]) { s.remove(at: 1) }
        for (i, c) in s.enumerated() where c == "c" {
            let next = i + 1 < s.count ? s[i + 1] : nil
            if next == "h" { continue }
            s[i] = next.map { "eiy".contains($0) } == true ? "s" : "k"
        }
        replace("ae", "e")
        for ending in ["ey", "ie", "ee"] where s.count > 3 && String(s.suffix(2)) == ending {
            s.removeLast(2)
            s.append("i")
        }
        s = s.map { $0 == "y" ? "i" : $0 }
        var kept: [Character] = []
        for (i, c) in s.enumerated() {
            if c == "h", i > 0 {
                let previous = s[i - 1]
                let next = i + 1 < s.count ? s[i + 1] : nil
                if isVowel(previous), next.map(isVowel) != true { continue }
                if "gkrdbjw".contains(previous) { continue }
            }
            if let last = kept.last, last == c { continue }
            kept.append(c)
        }
        return String(kept)
    }

    /// How a word sounds, roughly: Metaphone's consonants (Lawrence Philips, 1990) with
    /// voicing kept (d, g and v stay apart from t, k and f), "chr" read as "kr" and "y" read
    /// as a vowel after the first letter; plus the first vowel sound, whether the word ends
    /// on a vowel sound, and how many vowel groups it has.
    public struct SoundKey: Equatable, Sendable {
        public let consonants: String
        public let firstVowel: String
        public let endsOnVowel: Bool
        public let syllables: Int

        public init(_ word: String) {
            var w = Array(SoundAlikeSpelling.letters(word))
            // A leading "q" followed by a consonant (e.g. "Qbectl" for "kubectl", "Qbit" for "Qubit")
            // is pronounced with the letter-name vowel ("kyoo" -> "ku").
            if w.count >= 2, w[0] == "q", !isVowel(w[1]) {
                w = ["k", "u"] + w.dropFirst()
            }
            consonants = SoundAlikeSpelling.consonants(w)
            var start = 0
            while start < w.count, !(isVowel(w[start]) || (w[start] == "y" && start > 0)) { start += 1 }
            var end = start
            while end < w.count, isVowel(w[end]) || w[end] == "y" { end += 1 }
            firstVowel = Self.vowelSound(String(w[start..<end]))
            var tail = w
            if tail.count > 2, tail.last == "h", isVowel(tail[tail.count - 2]) { tail.removeLast() }
            if let last = tail.last {
                endsOnVowel = "aiouy".contains(last)
                    || (last == "e" && tail.count > 1 && isVowel(tail[tail.count - 2]))
            } else {
                endsOnVowel = false
            }
            var groups = 0
            var inGroup = false
            for (i, c) in tail.enumerated() {
                let vowel = isVowel(c) || (c == "y" && i > 0)
                if vowel, !inGroup { groups += 1 }
                inGroup = vowel
            }
            if tail.count > 2, tail.last == "e", !isVowel(tail[tail.count - 2]), groups > 1 { groups -= 1 }
            syllables = groups
        }

        private static let sounds: [String: String] = [
            "a": "a", "ai": "a", "ay": "a", "ae": "a", "aa": "a",
            "e": "e", "ee": "e", "ea": "e", "ei": "e", "ey": "e", "eo": "e",
            "i": "i", "y": "i", "ia": "i", "ya": "i", "ie": "i", "yi": "i", "io": "i", "yo": "i",
            "o": "o", "oa": "o", "oe": "o", "au": "o", "aw": "o",
            "oi": "oi", "oy": "oi", "ou": "ou", "ow": "ou",
            "u": "u", "ue": "u", "oo": "u", "ui": "u",
        ]

        private static func vowelSound(_ group: String) -> String {
            sounds[group] ?? sounds[String(group.prefix(2))] ?? sounds[String(group.prefix(1))] ?? ""
        }
    }

    private static func consonants(_ letters: [Character]) -> String {
        var w = letters
        for (prefix, replacement) in [("kn", "n"), ("gn", "n"), ("pn", "n"), ("ae", "e"), ("wr", "r")]
        where w.starts(with: Array(prefix)) {
            w = Array(replacement) + w.dropFirst(prefix.count)
            break
        }
        if w.first == "x" { w[0] = "s" }
        if w.starts(with: ["w", "h"]) { w.remove(at: 1) }
        var single: [Character] = []
        for c in w where !(single.last == c && c != "c") { single.append(c) }
        w = single

        func at(_ i: Int) -> Character? { i >= 0 && i < w.count ? w[i] : nil }
        func vowel(_ c: Character?) -> Bool { c.map { isVowel($0) || $0 == "y" } ?? false }
        func soft(_ c: Character?) -> Bool { c.map { "eiy".contains($0) } ?? false }
        var out: [Character] = []
        for (i, c) in w.enumerated() {
            let next = at(i + 1), previous = at(i - 1)
            if isVowel(c) || (c == "y" && i > 0) {
                if i == 0 { out.append(c) }
                continue
            }
            switch c {
            case "b":
                if !(previous == "m" && i == w.count - 1) { out.append("b") }
            case "c":
                if next == "h" {
                    out.append(previous == "s" || at(i + 2) == "r" ? "k" : "x")
                } else if next == "i", at(i + 2) == "a" {
                    out.append("x")
                } else if soft(next) {
                    if previous != "s" { out.append("s") }
                } else {
                    out.append("k")
                }
            case "d":
                out.append(next == "g" && soft(at(i + 2)) ? "j" : "d")
            case "g":
                if next == "h", !(i + 2 >= w.count || vowel(at(i + 2))) { continue }
                if next == "n", i + 2 == w.count { continue }
                if previous == "d", soft(next) { continue }
                out.append(soft(next) ? "j" : "g")
            case "h":
                if let previous, "cspgt".contains(previous) { continue }
                if i > 0, !vowel(next) { continue }
                out.append("h")
            case "k":
                if previous != "c" { out.append("k") }
            case "p":
                out.append(next == "h" ? "f" : "p")
            case "q":
                out.append("k")
            case "s":
                out.append(next == "h" || (next == "i" && (at(i + 2) == "o" || at(i + 2) == "a")) ? "x" : "s")
            case "t":
                if next == "i", at(i + 2) == "o" || at(i + 2) == "a" {
                    out.append("x")
                } else if next == "h" {
                    out.append("0")
                } else if !(next == "c" && at(i + 2) == "h") {
                    out.append("t")
                }
            case "w":
                if vowel(next) { out.append("w") }
            case "x":
                out += ["k", "s"]
            case "y":
                if vowel(next) { out.append("y") }
            case "z":
                out.append("s")
            default:
                out.append(c)
            }
        }
        var key: [Character] = []
        for c in out where key.last != c { key.append(c) }
        return String(key)
    }

    private static func isVowel(_ c: Character) -> Bool {
        "aeiou".contains(c)
    }

    /// Edits (insert, delete, substitute, swap two neighbours) from `a` to `b`, or nil past `limit`.
    static func editDistance(_ a: String, _ b: String, limit: Int) -> Int? {
        let a = Array(a), b = Array(b)
        guard abs(a.count - b.count) <= limit else { return nil }
        var d = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in stride(from: 1, through: a.count, by: 1) {
            for j in stride(from: 1, through: b.count, by: 1) {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count] <= limit ? d[a.count][b.count] : nil
    }

    // MARK: - Words

    private static func words(in text: String) -> [Word] {
        var words: [Word] = []
        var start: String.Index?
        for index in text.indices {
            let c = text[index]
            if c.isLetter || c.isNumber || c == "'" || c == "’" {
                if start == nil { start = index }
            } else if let s = start {
                append(s..<index, of: text, to: &words)
                start = nil
            }
        }
        if let s = start { append(s..<text.endIndex, of: text, to: &words) }
        return words
    }

    private static func append(_ range: Range<String.Index>, of text: String, to words: inout [Word]) {
        var word = text[range]
        while let last = word.last, last == "'" || last == "’" { word = word.dropLast() }
        guard let first = word.first, first.isLetter else { return }
        var stem = String(word), possessive = ""
        for suffix in ["'s", "’s"] where stem.hasSuffix(suffix) {
            stem.removeLast(2)
            possessive = suffix
        }
        guard !stem.contains("'"), !stem.contains("’") else { return }
        let end = text.index(range.lowerBound, offsetBy: stem.count + possessive.count)
        words.append(Word(range: range.lowerBound..<end, stem: stem, possessive: possessive))
    }

    /// Whether only spaces, quotes or an opening bracket separate the word from the text's
    /// start or the end of a sentence, where every word has a capital.
    private static func startsSentence(_ index: String.Index, in text: String) -> Bool {
        var i = index
        while i > text.startIndex {
            i = text.index(before: i)
            let c = text[i]
            if c == " " || c == "\t" || "\"“”'‘(".contains(c) { continue }
            return ".!?…:\n".contains(c)
        }
        return true
    }
}
