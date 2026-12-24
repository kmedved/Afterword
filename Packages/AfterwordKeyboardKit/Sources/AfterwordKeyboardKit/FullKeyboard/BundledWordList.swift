import AfterwordCore
import Foundation

/// One of the keyboard's own sorted word lists beside the typing model: `en.valid`, the real
/// words outside the model (`build-valid-words.py`), `en.names`, how often the books write a word
/// with a capital, and `en.spellings`, words people write with capitals ("GitHub").
typealias BundledWordList = SortedWordList

extension SortedWordList {
    /// The keyboard's lists, each mapped once per process.
    static let valid = bundled("valid")
    static let names = bundled("names")
    static let spellings = bundled("spellings")

    private static func bundled(_ kind: String) -> BundledWordList? {
        KeyboardKitResources.url(forResource: KeyboardLanguage.code, withExtension: kind).flatMap { BundledWordList(url: $0) }
    }
}

/// The keyboard's own words: its typing model's and `en.valid`'s, which augment `UITextChecker`.
struct BundledOwnWords: Sendable {
    let model: TypingDecoderModel
    let list: BundledWordList

    /// Whether `word` is one, case-folded and with ’ read as '. The lookups allocate nothing;
    /// folding a word with a capital or a ’ copies it.
    func knows(_ word: String) -> Bool {
        guard !word.isEmpty else { return true }
        var lower = word.contains(where: \.isUppercase) ? word.lowercased() : word
        if lower.contains("\u{2019}") { lower = lower.replacingOccurrences(of: "\u{2019}", with: "'") }
        return model.index(of: lower) != nil || list.contains(lower)
    }
}
