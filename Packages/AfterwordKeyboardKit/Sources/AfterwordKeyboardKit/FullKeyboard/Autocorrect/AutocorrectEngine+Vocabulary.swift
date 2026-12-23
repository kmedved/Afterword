import Foundation

/// Afterword's vocabulary list (`CustomVocabularySettings.terms`) and learned dictation spellings as
/// the keys use them: programmer slang, names and other words the dictionary doesn't know are
/// kept as typed, spelled your way ("github" -> "GitHub"), completed in the strip and read by
/// Swipe typing.
@MainActor
extension AutocorrectEngine {
    /// The words your vocabulary adds to your own: each term, and each word of a phrase,
    /// expanded once per vocabulary edit (from Jex, github.com/joelhooks/jex, MIT) rather than on
    /// every suggestion refresh. `spellings` is the exact-spelling set the suggestion worker reads.
    struct VocabularyIndex {
        let words: [String]
        let spellings: Set<String>
        /// The first spelling of each word, by its lowercase.
        fileprivate let byLowercase: [String: String]
        /// The lowercase words only a phrase has ("code" of "Claude Code").
        fileprivate let phraseWords: Set<String>

        init(_ terms: [String]) {
            words = terms.flatMap { [$0] + ($0.contains(" ") ? $0.split(separator: " ").map(String.init) : []) }
            spellings = Set(words)
            byLowercase = Dictionary(words.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
            phraseWords = Set(byLowercase.keys).subtracting(terms.map { $0.lowercased() })
        }
    }

    /// The vocabulary or learned-dictation word `token` spells, whatever its capitals; nil when it isn't one.
    func vocabularyTerm(for token: String) -> String? {
        vocabularyIndex.byLowercase[token.lowercased()]
            ?? learning.dictationWords.first { mayOffer($0) && $0.caseInsensitiveCompare(token) == .orderedSame }
    }

    /// Whether `word` is in your vocabulary (or learned dictation fixes) spelled exactly so,
    /// capitals and all: it keeps them anywhere in a sentence, as you added it.
    func isVocabularySpelling(_ word: String) -> Bool {
        vocabularyIndex.spellings.contains(word) || learning.dictationWords.contains(word) && mayOffer(word)
    }

    /// Whether `word` is in your vocabulary only as part of a phrase, and an ordinary word by
    /// itself: "Claude Code" gives every "claude" its capital, but not every "code".
    func isOrdinaryPhraseWord(_ word: String) -> Bool {
        vocabularyIndex.phraseWords.contains(word.lowercased()) && checker.isWordValid(word.lowercased())
    }

    /// What space puts in for `token`, a vocabulary word: your spelling, with a capital you
    /// typed first ("github" -> "GitHub", "Kubectl" stays); nil when that is what you typed.
    static func vocabularySpelling(of token: String, as term: String) -> String? {
        let spelled = matchCase(of: token, onto: term)
        return spelled == token ? nil : spelled
    }

    /// Your vocabulary's first term that starts with `token` (two letters or more) and is
    /// longer, cased as `token` starts.
    func vocabularyCompletion(for token: String) -> String? {
        guard token.count >= 2 else { return nil }
        let lower = token.lowercased()
        if let term = vocabulary.first(where: { $0.count > token.count && $0.lowercased().hasPrefix(lower) }) {
            return Self.matchCase(of: token, onto: term)
        }
        guard let term = learning.dictationWords.first(where: {
            $0.count > token.count && $0.lowercased().hasPrefix(lower) && mayOffer($0)
        }) else { return nil }
        return Self.matchCase(of: token, onto: term)
    }
}
