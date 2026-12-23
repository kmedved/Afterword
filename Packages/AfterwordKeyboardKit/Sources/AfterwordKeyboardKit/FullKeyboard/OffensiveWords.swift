import Foundation

/// Words the keyboard never suggests or corrects to (`never-suggest.tsv`, beside this file:
/// LDNOOBW, as curated upstream in MIT-licensed anomalyco/hex): slurs and swear words, as Apple's
/// keyboard never offers them. Checked when a suggestion is looked up, not removed from the word
/// models, so spatial autocorrect still knows they're words and a word typed in full stays as typed.
struct OffensiveWords: Equatable, Sendable {
    /// Lowercased spellings and two-word expressions (one space between), accents kept.
    let entries: Set<String>

    /// Reads `layout<TAB>slur|swear<TAB>spelling` lines for `language`, and the `*` lines
    /// every layout shares; `#` starts a comment.
    init(tsv: String, language: String) {
        entries = Set(tsv.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard !line.hasPrefix("#"), fields.count == 3, fields[0] == "*" || fields[0] == language[...],
                  fields[1] == "slur" || fields[1] == "swear" else { return nil }
            let spelling = fields[2].lowercased().split(separator: " ").joined(separator: " ")
            return spelling.isEmpty ? nil : spelling
        })
    }

    /// Whether `candidate` (a word, or words split by spaces or hyphens) may not be offered:
    /// it, one of its words, or an expression it makes (with `previous`, the word before it) is
    /// one of them. An expression's words alone are fine ("blow", "job").
    func blocks(_ candidate: String, after previous: String? = nil) -> Bool {
        func blocked(_ text: String) -> Bool { entries.contains(text.lowercased()) }
        let parts = candidate.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        guard let first = parts.first else { return false }
        if parts.contains(where: blocked) { return true }
        if let previous, blocked(previous + " " + first) { return true }
        return zip(parts, parts.dropFirst()).contains { blocked($0 + " " + $1) }
    }

    /// English's list and the `*` lines, read once per process from the bundle (the keyboard's,
    /// or the app's for its keyboard preview).
    static let bundled = OffensiveWords(
        tsv: KeyboardKitResources.url(forResource: "never-suggest", withExtension: "tsv")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "",
        language: KeyboardLanguage.code
    )
}
