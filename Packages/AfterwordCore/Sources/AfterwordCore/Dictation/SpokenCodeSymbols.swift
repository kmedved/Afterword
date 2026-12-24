import Foundation

/// Deterministic spoken code-symbol and identifier-casing formatter for prompt and terminal
/// dictation targets (`DictationFormatter.Options.codeSymbols`).
///
/// Runs after personal-dictionary replacements (so `"after word"` -> `"Afterword"` resolves before
/// joining into paths/identifiers) and before `SpokenLists` / `SpokenPunctuation` (so `"dash dash
/// verbose"` isn't turned into a bullet list or spaced en-dash).
///
/// Guardrails keep normal English prose untouched:
/// - Casing commands (`camel case`, `pascal case`, `snake case`, `kebab case`, `screaming snake case`,
///   `constant case`) stop at punctuation or prose stopwords and leave standalone mentions like
///   `"use camel case for variable names"` alone.
/// - `"dot"` joins only recognized extensions (`main.swift`, `decisions.md`, `package.json`) and
///   explicit dotfiles (`.gitignore`, `.env`), never `"a dot on the map"`.
/// - `"slash"` joins only path-shaped sequences (`docs/decisions.md`, `app/mac/dictation`), never
///   prose like `"a slash in the canvas"`.
/// - `"dash dash"` / `"double dash"` builds long CLI flags (`--verbose`, `--dry-run`); single short
///   flags (`-v`, `-m`) require a known CLI command or preceding flag context (`git commit -m`).
enum SpokenCodeSymbols {
    private struct Token {
        let core: String
        /// Kept, not computed: every step asks for it several times a word.
        let lower: String
        var trailingPunctuation: String
        let leadingPunctuation: String

        init(_ core: String, trailingPunctuation: String, leadingPunctuation: String) {
            self.core = core
            self.lower = core.lowercased()
            self.trailingPunctuation = trailingPunctuation
            self.leadingPunctuation = leadingPunctuation
        }

        var raw: String { leadingPunctuation + core + trailingPunctuation }
    }

    private static let leadingMarks: Set<Character> = ["(", "[", "{", "\"", "“", "‘", "'", "`"]
    private static let trailingMarks: Set<Character> = [",", ".", ";", ":", "!", "?", ")", "]", "}", "\"", "”", "’", "'", "`"]

    /// Prose stopwords that terminate an identifier casing command or disqualify a bare path segment.
    private static let casingStopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "for", "nor", "so", "yet",
        "in", "on", "at", "to", "from", "with", "into", "onto", "of", "by", "as", "about",
        "is", "are", "was", "were", "be", "been", "being", "has", "have", "had",
        "do", "does", "did", "will", "would", "should", "could", "can", "may", "might", "must",
        "that", "this", "these", "those", "which", "who", "whom", "where", "when", "while", "if", "then", "else",
        "here", "there", "now", "please", "instead", "because", "using", "via",
        "slash", "dot", "dash", "double", "comma", "period", "colon", "semicolon", "question", "exclamation",
        "new", "line", "paragraph",
    ]

    /// Articles and prepositions that must never form the left side of `<name> dot <ext>`.
    private static let dotLeftStopwords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your", "our", "his", "her", "its", "their",
        "some", "any", "one", "to", "of", "in", "on", "at", "for", "with", "by", "from", "is", "was", "be", "are",
        "and", "or", "but", "not", "no", "as",
    ]

    /// Prose words that must never form a bare path segment next to `"slash"`.
    private static let slashStopwords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "is", "are", "was", "were", "be", "been",
        "in", "on", "at", "to", "from", "with", "into", "of", "by", "for", "as", "about", "across", "through",
        "he", "she", "it", "they", "we", "you", "i", "him", "her", "them", "us",
        "big", "small", "deep", "long", "quick", "clean", "new", "old", "bad", "good",
        "took", "take", "make", "made", "got", "get", "had", "has", "have",
    ]

    /// Recognized root folder names that make a single `<root> slash <child>` unambiguously a path.
    private static let knownPathRoots: Set<String> = [
        "app", "apps", "src", "source", "sources", "lib", "libs", "pkg", "pkgs", "package", "packages",
        "doc", "docs", "script", "scripts", "test", "tests", "spec", "specs", "config", "configs",
        "component", "components", "util", "utils", "model", "models", "view", "views", "service", "services",
        "api", "cmd", "internal", "public", "private", "shared", "core", "common", "tools", "bin", "build",
        "dist", "out", "tmp", "usr", "etc", "var", "opt", "home", "etc", "mac", "ios", "iphone", "watch",
        "keyboard", "dictation", "transcription", "sync", "storage", "audio", "cli", "ui", "web", "server",
        "client", "backend", "frontend", "infra", "ci", "github", "workflows", "resources", "assets",
        "..", ".", "~",
    ]

    /// Recognized extensions for `<name> dot <ext>`.
    private static let knownExtensions: Set<String> = [
        "swift", "md", "markdown", "txt", "json", "jsonl", "yaml", "yml", "toml", "xml", "plist",
        "xcconfig", "pbxproj", "xcscheme", "entitlements", "strings", "xcstrings",
        "py", "pyi", "ipynb", "ts", "tsx", "js", "jsx", "mjs", "cjs", "rs", "go", "rb", "php", "java", "kt", "kts",
        "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "cs", "zig", "lua", "r", "sql",
        "sh", "zsh", "bash", "fish", "ps1", "bat",
        "html", "htm", "css", "scss", "sass", "less", "svg",
        "csv", "tsv", "env", "lock", "log", "ini", "cfg", "conf", "diff", "patch",
        "wav", "aac", "caf", "m4a", "mp3", "flac", "mp4", "mov", "png", "jpg", "jpeg", "webp", "gif", "pdf",
        "srt", "vtt", "mlmodel", "mlmodelc", "mlpackage", "xcodeproj", "xcworkspace", "app", "appex", "dmg",
        "zip", "tar", "gz", "tgz", "bz2", "xz",
        "com", "org", "net", "io", "dev", "ai", "edu", "gov", "local",
    ]

    /// Explicit dotfiles for `"dot <name>"` (e.g., `"dot gitignore"` -> `".gitignore"`).
    private static let knownDotfiles: Set<String> = [
        "gitignore", "gitattributes", "gitmodules", "gitconfig", "env", "zshrc", "bashrc", "bash_profile",
        "zprofile", "npmrc", "nvmrc", "dockerignore", "editorconfig", "prettierrc", "eslintrc", "clang-format",
        "swiftformat", "swiftlint", "claude", "codex", "github", "vscode",
    ]

    /// CLI executables that are nothing but that, after which even "dash a" is a flag ("ls dash a").
    private static let knownExecutables: Set<String> = [
        "git", "xcodebuild", "xcrun", "ls", "grep", "rg", "fd", "ssh", "scp", "rsync", "rm", "cp", "mv", "mkdir", "chmod",
        "chown", "tar", "unzip", "gzip", "sed", "awk", "uniq", "wc", "ps", "lsof", "afconvert", "ffmpeg", "python3",
        "pytest", "pip", "uv", "npm", "npx", "pnpm", "rustc", "docker", "kubectl", "gh", "jq", "cmake",
    ]

    /// Those, and commands and subcommands that are also everyday words ("make", "status"), after which
    /// `"dash <single-letter>"` is a short option flag, but "dash a" and "dash I" are not.
    private static let knownCLICommands = knownExecutables.union([
        "swift", "find", "curl", "zip", "sort", "head", "tail", "cat", "kill", "open", "say", "python", "node", "yarn",
        "bun", "cargo", "go", "helm", "terraform", "make", "ninja", "afterword", "claude", "codex", "cd",
        // Common git / swift / docker subcommands that precede short flags
        "commit", "checkout", "switch", "branch", "log", "diff", "status", "push", "pull", "fetch", "rebase",
        "merge", "stash", "reset", "add", "test", "build", "run", "exec", "apply", "delete", "get", "describe",
    ])

    /// Folders at the top of the disk: "cat slash etc slash hosts" is "cat /etc/hosts".
    private static let absoluteRoots: Set<String> = ["usr", "etc", "tmp", "var", "opt", "private", "Applications", "Users", "Library"]

    /// Formats spoken code symbols and casing commands line by line (preserving line breaks).
    static func format(_ text: String, language: String?) -> String {
        guard DictationLanguageCode.isEnglish(language), !text.isEmpty else { return text }
        return text
            .components(separatedBy: "\n")
            .map(formatLine)
            .joined(separator: "\n")
    }

    private static func formatLine(_ line: String) -> String {
        var tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(parseToken)
        guard !tokens.isEmpty else { return line }
        for step in [casingCommand, underscores, flags, dots, slashes] {
            var output: [Token] = []
            var i = 0
            while i < tokens.count {
                let (token, next) = step(tokens, i, &output) ?? (tokens[i], i + 1)
                output.append(token)
                i = next
            }
            tokens = output
        }
        return tokens.map(\.raw).joined(separator: " ")
    }

    // MARK: Tokenization

    private static func parseToken(_ raw: Substring) -> Token {
        var core = raw
        while core.count > 1, let first = core.first, leadingMarks.contains(first) { core.removeFirst() }
        let leading = raw.dropLast(core.count)
        let unmarked = core
        while core.count > 1, let last = core.last, trailingMarks.contains(last) { core.removeLast() }
        return Token(String(core), trailingPunctuation: String(unmarked.dropFirst(core.count)), leadingPunctuation: String(leading))
    }

    private static func isIdentifierWord(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func isSimpleAlphaNum(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func isPathToken(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." || $0 == "~") }
    }

    /// Whether the token at `i` is the bare word `word`, with no mark on either side.
    private static func isBare(_ word: String, _ tokens: [Token], _ i: Int, mayOpen: Bool = false) -> Bool {
        i < tokens.count && tokens[i].lower == word && tokens[i].trailingPunctuation.isEmpty
            && (mayOpen || tokens[i].leadingPunctuation.isEmpty)
    }

    /// The words of "a dot b dot c" from `start`, and where they end: every word but the first follows one of
    /// `joiners`, and none has a mark before it, nor after it unless it's the last. `accepts` gets the word's number.
    private static func chain(
        _ tokens: [Token], from start: Int, joiners: [String], accepts: (Token, Int) -> Bool
    ) -> (words: [Token], end: Int)? {
        guard start < tokens.count, accepts(tokens[start], 0) else { return nil }
        var words = [tokens[start]]
        var end = start + 1
        while words[words.count - 1].trailingPunctuation.isEmpty, end + 1 < tokens.count,
              joiners.contains(where: { isBare($0, tokens, end) }),
              tokens[end + 1].leadingPunctuation.isEmpty, accepts(tokens[end + 1], words.count) {
            words.append(tokens[end + 1])
            end += 2
        }
        return (words, end)
    }

    private static func joined(_ text: String, opening: Token, closing: Token) -> Token {
        Token(text, trailingPunctuation: closing.trailingPunctuation, leadingPunctuation: opening.leadingPunctuation)
    }

    // MARK: Casing commands

    private enum CasingKind {
        case camel
        case pascal
        case snake
        case screamingSnake
        case kebab
    }

    private static func casingCommand(_ tokens: [Token], _ i: Int, _: inout [Token]) -> (Token, Int)? {
        guard let (kind, length) = matchCasingCommand(tokens, at: i) else { return nil }
        var words: [Token] = []
        for token in tokens[(i + length)...].prefix(6) {
            guard words.last?.trailingPunctuation.isEmpty ?? true, token.leadingPunctuation.isEmpty,
                  isSimpleAlphaNum(token.core), !casingStopwords.contains(token.lower) else { break }
            words.append(token)
        }
        guard let last = words.last, words.count >= (kind == .pascal || kind == .screamingSnake ? 1 : 2) else { return nil }
        return (joined(joinCased(words.map(\.core), kind: kind), opening: tokens[i], closing: last), i + length + words.count)
    }

    private static func matchCasingCommand(_ tokens: [Token], at index: Int) -> (CasingKind, Int)? {
        let t0 = tokens[index]
        guard t0.trailingPunctuation.isEmpty else { return nil }
        let w0 = t0.lower
        if w0 == "screaming", index + 2 < tokens.count,
           tokens[index + 1].lower == "snake", tokens[index + 1].trailingPunctuation.isEmpty,
           tokens[index + 2].lower == "case", tokens[index + 2].trailingPunctuation.isEmpty {
            return (.screamingSnake, 3)
        }
        guard index + 1 < tokens.count else { return nil }
        let t1 = tokens[index + 1]
        guard t1.leadingPunctuation.isEmpty, t1.trailingPunctuation.isEmpty, t1.lower == "case" else { return nil }
        switch w0 {
        case "camel": return (.camel, 2)
        case "pascal": return (.pascal, 2)
        case "snake": return (.snake, 2)
        case "kebab": return (.kebab, 2)
        case "constant", "macro", "screaming": return (.screamingSnake, 2)
        default: return nil
        }
    }

    private static func joinCased(_ words: [String], kind: CasingKind) -> String {
        switch kind {
        case .camel:
            guard let first = words.first else { return "" }
            return first.lowercased() + words.dropFirst().map(capitalizedASCII).joined()
        case .pascal:
            return words.map(capitalizedASCII).joined()
        case .snake:
            return words.map { $0.lowercased() }.joined(separator: "_")
        case .screamingSnake:
            return words.map { $0.uppercased() }.joined(separator: "_")
        case .kebab:
            return words.map { $0.lowercased() }.joined(separator: "-")
        }
    }

    private static func capitalizedASCII(_ word: String) -> String {
        guard let first = word.first else { return "" }
        return first.uppercased() + word.dropFirst().lowercased()
    }

    // MARK: Symbols

    /// "max underscore count" -> max_count, "leading underscore name" -> _name.
    private static func underscores(_ tokens: [Token], _ i: Int, _: inout [Token]) -> (Token, Int)? {
        let leads = isBare("leading", tokens, i, mayOpen: true) && isBare("underscore", tokens, i + 1, mayOpen: true)
        let start = leads ? i + 2 : i
        guard let (words, end) = chain(tokens, from: start, joiners: ["underscore"], accepts: { token, number in
            isIdentifierWord(token.core) && (number > (leads ? 0 : 1) || !dotLeftStopwords.contains(token.lower))
        }), leads ? words[0].leadingPunctuation.isEmpty : words.count > 1 else { return nil }
        let name = words.map(\.core).joined(separator: "_")
        return (joined(leads ? "_" + name : name, opening: tokens[i], closing: words[words.count - 1]), end)
    }

    /// "dash dash dry dash run" -> --dry-run; "dash m" -> -m, only after a command or another flag.
    private static func flags(_ tokens: [Token], _ i: Int, _ output: inout [Token]) -> (Token, Int)? {
        let long: Int? = if ["dash-dash", "double-dash"].contains(where: { isBare($0, tokens, i, mayOpen: true) }) { 1 }
            else if ["dash", "double"].contains(where: { isBare($0, tokens, i, mayOpen: true) }), isBare("dash", tokens, i + 1) { 2 }
            else { nil }
        if let long, i + long < tokens.count, tokens[i + long].leadingPunctuation.isEmpty,
           let (words, end) = chain(tokens, from: i + long, joiners: ["dash", "hyphen"], accepts: { token, number in
               // "dash dash parallel dash dash verbose" is two flags, and "dash dash force dash m" too.
               isValidFlagToken(token.core) && (number == 0 || (token.lower != "dash" && token.core.count > 1))
           }) {
            // A pause the engine heard before the flag ("run tests, dash dash verbose") goes.
            if output.last?.trailingPunctuation == "," { output[output.count - 1].trailingPunctuation = "" }
            let name = words.map { $0.core.lowercased() }.joined(separator: "-")
            return (joined("--" + name, opening: tokens[i], closing: words[words.count - 1]), end)
        }
        guard isBare("dash", tokens, i, mayOpen: true), i + 1 < tokens.count, tokens[i + 1].leadingPunctuation.isEmpty,
              tokens[i + 1].core.count == 1, isValidFlagToken(tokens[i + 1].core), tokens[i + 1].core != "I",
              hasCLIContext(preceding: output, commands: tokens[i + 1].lower == "a" ? knownExecutables : knownCLICommands) else { return nil }
        return (joined("-" + tokens[i + 1].core, opening: tokens[i], closing: tokens[i + 1]), i + 2)
    }

    private static func isValidFlagToken(_ word: String) -> Bool {
        guard let first = word.first, first.isASCII, first.isLetter else { return false }
        return word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func hasCLIContext(preceding output: [Token], commands: Set<String>) -> Bool {
        guard !output.isEmpty else { return false }
        for token in output.suffix(4).reversed() {
            if token.core.hasPrefix("-") && token.core.count >= 2 { return true }
            if commands.contains(token.lower) { return true }
            if !token.trailingPunctuation.isEmpty && token.trailingPunctuation != "," { break }
        }
        return false
    }

    /// "dot gitignore" -> .gitignore, "main dot swift" -> main.swift.
    private static func dots(_ tokens: [Token], _ i: Int, _: inout [Token]) -> (Token, Int)? {
        if isBare("dot", tokens, i, mayOpen: true), i + 1 < tokens.count, tokens[i + 1].leadingPunctuation.isEmpty,
           knownDotfiles.contains(tokens[i + 1].lower) {
            return (joined("." + tokens[i + 1].lower, opening: tokens[i], closing: tokens[i + 1]), i + 2)
        }
        guard let (words, end) = chain(tokens, from: i, joiners: ["dot"], accepts: { token, number in
            number > 0 ? knownExtensions.contains(token.lower) : isPathToken(token.core) && !dotLeftStopwords.contains(token.lower)
        }), words.count > 1 else { return nil }
        let name = ([words[0].core] + words.dropFirst().map(\.lower)).joined(separator: ".")
        return (joined(name, opening: tokens[i], closing: words[words.count - 1]), end)
    }

    /// "docs slash decisions" -> docs/decisions, when it looks like a path; "slash etc slash hosts" -> /etc/hosts.
    private static func slashes(_ tokens: [Token], _ i: Int, _: inout [Token]) -> (Token, Int)? {
        let isAbsolute = isBare("slash", tokens, i, mayOpen: true) && i + 1 < tokens.count
            && tokens[i + 1].leadingPunctuation.isEmpty && absoluteRoots.contains(tokens[i + 1].core)
        guard let (words, end) = chain(tokens, from: isAbsolute ? i + 1 : i, joiners: ["slash"], accepts: { token, _ in
            isPathToken(token.core) && !slashStopwords.contains(token.lower)
        }) else { return nil }
        if isAbsolute, words.count > 1 || words[0].core == "tmp" {
            return (joined("/" + words.map(\.core).joined(separator: "/"), opening: tokens[i], closing: words[words.count - 1]), end)
        }
        guard words.count > 1 else { return nil }
        // The path after a command starts at the top of the disk, unless the "command" is a folder ("build").
        if absoluteRoots.contains(words[1].core), knownCLICommands.contains(words[0].lower), !knownPathRoots.contains(words[0].lower) {
            return nil
        }
        let looksLikePath = words.count > 2 || knownPathRoots.contains(words[0].lower) || words.contains {
            $0.core.contains(where: { "._-".contains($0) }) || $0.core.dropFirst().contains(where: \.isUppercase)
        }
        guard looksLikePath else { return nil }
        return (joined(words.map(\.core).joined(separator: "/"), opening: tokens[i], closing: words[words.count - 1]), end)
    }
}
