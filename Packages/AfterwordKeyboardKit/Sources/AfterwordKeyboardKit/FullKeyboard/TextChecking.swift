import UIKit

/// Narrow seam over `UITextChecker` so unit tests can run deterministically or against UIKit's dictionary.
@MainActor
protocol TextChecking: AnyObject {
    func isWordValid(_ word: String) -> Bool
    func guesses(for word: String) -> [String]
    func completions(for prefix: String) -> [String]
}

@MainActor
final class SystemTextChecker: TextChecking {
    private static let maxCachedWords = 2_048
    private static let language = "en_US"
    private var checker: UITextChecker?
    private var validityCache: [String: Bool] = [:]

    /// Afterword's own words once the typing model reads your taps (`AutocorrectEngine.decoder`):
    /// they add to `UITextChecker`'s, which still says which of them are names.
    var ownWords: BundledOwnWords? {
        didSet {
            validityCache.removeAll(keepingCapacity: true)
        }
    }

    /// Warms `UITextChecker` after the keyboard's first frame commits so cold open stays < 12 ms.
    func warmUp() {
        guard checker == nil else { return }
        let instance = UITextChecker()
        _ = instance.rangeOfMisspelledWord(
            in: "hello",
            range: NSRange(location: 0, length: 5),
            startingAt: 0,
            wrap: false,
            language: Self.language
        )
        checker = instance
    }

    private var activeChecker: UITextChecker {
        if let checker { return checker }
        let instance = UITextChecker()
        checker = instance
        return instance
    }

    func isWordValid(_ word: String) -> Bool {
        guard word.utf8.count <= 64 else { return computeWordValidity(word) }
        if let cached = validityCache[word] { return cached }
        let result = computeWordValidity(word)
        if validityCache.count >= Self.maxCachedWords {
            validityCache.removeAll(keepingCapacity: true)
        }
        validityCache[word] = result
        return result
    }

    private func computeWordValidity(_ word: String) -> Bool {
        guard let ownWords else { return systemKnows(word) }
        guard ownWords.knows(word) else { return systemIsSound && systemKnows(word) }
        // A lowercase word that `UITextChecker` knows only capitalised is a name.
        guard word.count >= 2, !word.contains(where: \.isUppercase), systemIsSound, let first = word.first else { return true }
        return !(systemKnows(first.uppercased() + word.dropFirst()) && !systemKnows(word))
    }

    /// Whether `UITextChecker`'s dictionary tells words from other letters: iOS can list a
    /// language whose word data isn't there, and then takes "qzxjvkq".
    private lazy var systemIsSound = !systemKnows("qzxjvkq")

    private func systemKnows(_ word: String) -> Bool {
        let ns = word as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard range.length > 0 else { return true }
        let misspelled = activeChecker.rangeOfMisspelledWord(
            in: word,
            range: range,
            startingAt: 0,
            wrap: false,
            language: Self.language
        )
        return misspelled.location == NSNotFound
    }

    func guesses(for word: String) -> [String] {
        let ns = word as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard range.length > 0 else { return [] }
        return activeChecker.guesses(forWordRange: range, in: word, language: Self.language) ?? []
    }

    func completions(for prefix: String) -> [String] {
        let ns = prefix as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard range.length > 0 else { return [] }
        return activeChecker.completions(forPartialWordRange: range, in: prefix, language: Self.language) ?? []
    }
}
