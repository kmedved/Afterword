#if !os(watchOS)
import Foundation

/// Closed grammar for model-tagged `CODE` spans (ported from MIT-licensed anomalyco/hex #3701,
/// `src/dictation/cleanup/v2/itn/code.rs`; see THIRD_PARTY_NOTICES.md): spoken symbol joins
/// (`foo_bar`, `src/main.rs`, `--dry-run`, `@/components`, `foo::bar`) and spoken
/// `lowerCamelCase` identifiers (`useState`, `getUserById`, `camel case foo bar`).
///
/// Ordinary English prose the span head mislabels as `CODE` ("tuple variant", "blank fill blank
/// file", "tokens rose", "extra slash icon") lacks code syntax or identifier cues and returns
/// nil, so the caller keeps the words as heard.
nonisolated enum CleanupV3ITNCode {
    private enum Piece: Equatable {
        case word(String)
        case sym(String)

        var isSym: Bool {
            if case .sym = self { return true }
            return false
        }

        var text: String {
            switch self {
            case .word(let word): word
            case .sym(let sym): sym
            }
        }
    }

    private typealias Word = (raw: String, lower: String)

    /// UI, keyboard and typography nouns that follow a symbol name in prose ("extra slash icon",
    /// "slash command", "forward slash key", "plus button", "minus sign", "hash mark"). Sorted.
    static let symbolMetaNouns = [
        "badge", "badges", "button", "buttons", "char", "character", "characters", "chars",
        "command", "commands", "delimiter", "delimiters", "glyph", "glyphs", "icon", "icons",
        "key", "keys", "literal", "literals", "mark", "marks", "menu", "menus", "operator",
        "operators", "pill", "pills", "prefix", "prefixes", "prompt", "prompts", "separator",
        "separators", "shortcut", "shortcuts", "sign", "signs", "stroke", "strokes", "suffix",
        "suffixes", "symbol", "symbols", "syntax", "token", "tokens",
    ]

    /// Determiners and prose adjectives that modify "slash" in prose ("extra slash ...",
    /// "trailing slash ...", "weird slash ..."), never a bare two-segment path `a/b`. Sorted.
    static let slashProseModifiers = [
        "a", "an", "bare", "broken", "double", "duplicate", "extra", "leading", "literal",
        "missing", "my", "our", "random", "single", "stray", "that", "the", "these", "this",
        "those", "trailing", "unexpected", "weird", "your",
    ]

    /// Function words, pronouns, auxiliaries and prose adverbs that can't appear inside an
    /// unprefixed spoken `lowerCamelCase` identifier. Sorted.
    static let proseCamelBlocklist = [
        "a", "already", "also", "although", "am", "an", "and", "are", "at", "be", "because", "been",
        "being", "but", "can", "could", "did", "do", "does", "even", "had", "have", "he", "her", "him",
        "his", "how", "i", "its", "just", "may", "me", "might", "must", "my", "no", "nor", "not",
        "only", "or", "our", "really", "shall", "she", "should", "so", "still", "that", "the", "their",
        "them", "these", "they", "this", "those", "though", "unless", "until", "us", "very", "was",
        "we", "were", "what", "when", "where", "whether", "which", "while", "who", "whom", "whose",
        "why", "will", "would", "yet", "you", "your",
    ]

    /// Clause words right after "camel case" when the speaker is talking about camelCase in
    /// prose ("camel case in TypeScript", "camel case or snake case"). Sorted.
    static let explicitCamelHeadBlocklist = [
        "a", "an", "and", "are", "because", "but", "could", "for", "if", "in", "of", "or", "should",
        "that", "the", "this", "versus", "vs", "was", "were", "when", "where", "which", "while",
        "will", "with", "without", "would",
    ]

    /// Canonical React and UI hook stems for "use ..." spans. Sorted.
    static let reactHookStems = [
        "atom", "auth", "callback", "context", "debug", "deferred", "dispatch", "effect", "field",
        "focus", "form", "history", "hover", "id", "imperative", "knobs", "locale", "location",
        "memo", "motion", "mutation", "navigate", "optimistic", "params", "portal", "query",
        "reducer", "ref", "route", "router", "selector", "signal", "spring", "state", "store",
        "theme", "transition",
    ]

    private static let metaNouns = Set(symbolMetaNouns)
    private static let slashModifiers = Set(slashProseModifiers)
    private static let camelBlocklist = Set(proseCamelBlocklist)
    private static let camelHeadBlocklist = Set(explicitCamelHeadBlocklist)
    private static let hookStems = Set(reactHookStems)

    private static let codeMarkRegex = try! NSRegularExpression(pattern: "[_/\\-.:@#=~+]")
    private static let identifierRegex = try! NSRegularExpression(pattern: "^[a-z][a-z0-9]*$")
    private static let wrapperScalars: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "{", "}", "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "`",
    ]
    private static let trailingPunctScalars: Set<Unicode.Scalar> = [",", ".", "?", "!", ";", ":"]

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func codeSymbol(_ word: String) -> String? {
        switch word {
        case "dot": "."
        case "slash": "/"
        case "backslash": "\\"
        case "colon": ":"
        case "dash", "hyphen", "minus": "-"
        case "underscore": "_"
        case "plus": "+"
        case "hash": "#"
        case "equals": "="
        case "ampersand": "&"
        case "tilde": "~"
        default: nil
        }
    }

    private static func parsePieces(_ norms: [String]) -> [Piece] {
        let hasSlash = norms.contains("slash")
        var pieces: [Piece] = []
        pieces.reserveCapacity(norms.count)
        var i = 0
        while i < norms.count {
            let word = norms[i]
            let next = i + 1 < norms.count ? norms[i + 1] : nil
            if word == "forward" && next == "slash" {
                pieces.append(.sym("/"))
                i += 2
                continue
            }
            if word == "colon" && next == "colon" {
                pieces.append(.sym("::"))
                i += 2
                continue
            }
            if i == 0 && word == "at" && hasSlash {
                pieces.append(.sym("@"))
                i += 1
                continue
            }
            if let sym = codeSymbol(word) {
                pieces.append(.sym(sym))
            } else {
                pieces.append(.word(word))
            }
            i += 1
        }
        return pieces
    }

    private static func symbolCode(_ norms: [String]) -> String? {
        let pieces = parsePieces(norms)
        let symCount = pieces.filter(\.isSym).count
        guard symCount > 0, pieces.count >= 2 else { return nil }
        for index in 0..<(pieces.count - 1) {
            if case .word(let a) = pieces[index], case .word(let b) = pieces[index + 1] {
                let spelled = a.utf8.count == 1 && (b.utf8.count == 1 || b.utf8.allSatisfy { $0 >= 48 && $0 <= 57 })
                if !spelled { return nil }
            }
        }
        let embeddedCode = pieces.contains { piece in
            if case .word(let word) = piece { return matches(codeMarkRegex, word) }
            return false
        }
        if symCount == 1 && !embeddedCode {
            if pieces.last?.isSym == true { return nil }
            if pieces.count == 2, case .sym = pieces[0], case .word(let right) = pieces[1], metaNouns.contains(right) {
                return nil
            }
            if pieces.count == 3, case .word(let left) = pieces[0], case .sym(let sym) = pieces[1],
               case .word(let right) = pieces[2], sym != "_", sym != "::" {
                if metaNouns.contains(right) { return nil }
                if sym == "/" && slashModifiers.contains(left) { return nil }
            }
        }
        let joined = pieces.map(\.text).joined()
        return matches(codeMarkRegex, joined) ? joined : nil
    }

    /// `norm` without lowercasing.
    private static func trimmedCore(_ raw: String) -> String {
        let scalars = Array(raw.unicodeScalars)
        var start = 0
        while start < scalars.count && wrapperScalars.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && wrapperScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        while end > start && trailingPunctScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    private static func hasInternalUpper(_ raw: String) -> Bool {
        let chars = Array(trimmedCore(raw))
        guard chars.count >= 2 else { return false }
        for index in 0..<(chars.count - 1) where chars[index].isLowercase && chars[index + 1].isUppercase {
            return true
        }
        return false
    }

    private static func hasCasingStyleTail(_ words: ArraySlice<Word>) -> Bool {
        let list = Array(words)
        guard list.count >= 2 else { return false }
        let styles: Set<String> = ["camel", "snake", "kebab", "pascal", "title", "upper", "lower"]
        for index in 0..<(list.count - 1) where list[index + 1].lower == "case" && styles.contains(list[index].lower) {
            return true
        }
        return false
    }

    private static func lowerCamel(_ words: ArraySlice<Word>) -> String {
        var out = ""
        for (index, word) in words.enumerated() {
            if hasInternalUpper(word.raw) {
                let core = trimmedCore(word.raw)
                if let first = core.first {
                    out += index == 0 ? first.lowercased() : first.uppercased()
                    out += core.dropFirst()
                    continue
                }
            }
            if index == 0 {
                out += word.lower
            } else if let first = word.lower.first {
                out += first.uppercased()
                out += word.lower.dropFirst()
            }
        }
        return out
    }

    private static func isUnprefixedCamelIdentifier(_ words: [Word]) -> Bool {
        guard (2...6).contains(words.count),
              words.allSatisfy({ matches(identifierRegex, $0.lower) }),
              !hasCasingStyleTail(words[...]),
              !words.contains(where: { camelBlocklist.contains($0.lower) }) else {
            return false
        }
        for index in 1..<words.count where words[..<index].contains(where: { $0.lower == words[index].lower }) {
            return false
        }
        if words.contains(where: { hasInternalUpper($0.raw) }) { return true }
        let head = words[0].lower
        let tail = Array(words.dropFirst())
        // Each arm checks its own length: a `where` on a multi-pattern `case` binds only to the
        // last pattern, so this is an if-chain, matching `code.rs`'s guarded match arms in order.
        if head == "use" {
            if tail.contains(where: { hookStems.contains($0.lower) }) { return true }
            guard words.count >= 3 else { return false }
            switch (tail[0].lower, tail[1].lower) {
            case ("layout", "effect"), ("local", "storage"), ("session", "storage"): return true
            default: return false
            }
        }
        if (head == "get" || head == "set") && words.count == 2 {
            return ["attribute", "immediate", "interval", "item", "property", "state", "timeout"].contains(tail[0].lower)
        }
        let queryHeads: Set<String> = [
            "get", "find", "fetch", "load", "select", "query", "delete", "remove", "lookup", "filter", "sort", "group",
        ]
        if queryHeads.contains(head) && words.count >= 4 {
            return words[2..<(words.count - 1)].contains { $0.lower == "by" }
        }
        if (head == "on" || head == "handle") && words.count == 2 {
            return [
                "blur", "change", "click", "close", "focus", "input", "keydown", "keypress", "keyup",
                "mousedown", "mousemove", "mouseup", "press", "submit",
            ].contains(tail[0].lower)
        }
        if (head == "on" || head == "handle") && words.count == 3 {
            return ["key", "mouse", "pointer", "touch"].contains(tail[0].lower)
                && ["down", "enter", "leave", "move", "press", "up"].contains(tail[1].lower)
        }
        return false
    }

    /// A CODE span: "foo underscore bar" is `foo_bar`, "use state" is `useState`; nil keeps it.
    static func code(_ tokens: [String]) -> String? {
        let pairs: [Word] = tokens.compactMap { token in
            let lower = CleanupV3ITN.norm(token)
            return lower.isEmpty ? nil : (raw: token, lower: lower)
        }
        guard !pairs.isEmpty else { return nil }
        let norms = pairs.map(\.lower)
        if let joined = symbolCode(norms) {
            return joined
        }
        // Never fall through to camelCase if any spoken code symbol was present.
        if parsePieces(norms).contains(where: \.isSym) {
            return nil
        }
        let explicit: ArraySlice<Word>?
        if pairs.count >= 2, pairs[0].lower == "camel", pairs[1].lower == "case" {
            explicit = pairs[2...]
        } else if pairs.count >= 3, pairs[0].lower == "lower", pairs[1].lower == "camel", pairs[2].lower == "case" {
            explicit = pairs[3...]
        } else if pairs[0].lower == "camelcase" {
            explicit = pairs[1...]
        } else {
            explicit = nil
        }
        if let rest = explicit {
            if (2...6).contains(rest.count),
               rest.allSatisfy({ matches(identifierRegex, $0.lower) }),
               !hasCasingStyleTail(rest),
               let head = rest.first, !camelHeadBlocklist.contains(head.lower) {
                return lowerCamel(rest)
            }
            return nil
        }
        return isUnprefixedCamelIdentifier(pairs) ? lowerCamel(pairs[...]) : nil
    }
}
#endif
