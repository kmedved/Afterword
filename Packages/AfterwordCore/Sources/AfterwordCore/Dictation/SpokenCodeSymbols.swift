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
        var text: String
        var trailingPunctuation: String
        var leadingPunctuation: String

        var core: String { text }
        var lower: String { text.lowercased() }

        var raw: String { leadingPunctuation + text + trailingPunctuation }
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

    /// Common CLI executables after which `"dash <single-letter>"` is a short option flag.
    private static let knownCLICommands: Set<String> = [
        "git", "swift", "xcodebuild", "xcrun", "ls", "grep", "rg", "find", "fd", "curl", "ssh", "scp", "rsync",
        "rm", "cp", "mv", "mkdir", "chmod", "chown", "tar", "zip", "unzip", "gzip", "sed", "awk", "sort", "uniq",
        "head", "tail", "wc", "cat", "ps", "kill", "lsof", "open", "say", "afconvert", "ffmpeg", "python", "python3",
        "pytest", "pip", "uv", "node", "npm", "npx", "pnpm", "yarn", "bun", "cargo", "rustc", "go", "docker",
        "kubectl", "helm", "terraform", "gh", "jq", "make", "cmake", "ninja", "afterword", "claude", "codex",
        // Common git / swift / docker subcommands that precede short flags
        "commit", "checkout", "switch", "branch", "log", "diff", "status", "push", "pull", "fetch", "rebase",
        "merge", "stash", "reset", "add", "test", "build", "run", "exec", "apply", "delete", "get", "describe",
    ]

    /// Formats spoken code symbols and casing commands line by line (preserving line breaks).
    static func format(_ text: String, language: String?) -> String {
        guard DictationLanguageCode.isEnglish(language), !text.isEmpty else { return text }
        return text
            .components(separatedBy: "\n")
            .map(formatLine)
            .joined(separator: "\n")
    }

    private static func formatLine(_ line: String) -> String {
        let rawTokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard !rawTokens.isEmpty else { return line }
        var tokens = rawTokens.map(parseToken)

        tokens = applyingCasingCommands(tokens)
        tokens = applyingUnderscores(tokens)
        tokens = applyingFlags(tokens)
        tokens = applyingDotsAndDotfiles(tokens)
        tokens = applyingSlashes(tokens)

        return tokens.map(\.raw).joined(separator: " ")
    }

    // MARK: Tokenization

    private static func parseToken(_ raw: String) -> Token {
        var chars = Array(raw)
        var leading = ""
        while let first = chars.first, leadingMarks.contains(first), chars.count > 1 {
            leading.append(chars.removeFirst())
        }
        var trailing = ""
        while let last = chars.last, trailingMarks.contains(last), chars.count > 1 {
            // Keep trailing dot on ellipsis or leading-dot paths; strip normal punctuation.
            trailing.insert(chars.removeLast(), at: trailing.startIndex)
        }
        return Token(text: String(chars), trailingPunctuation: trailing, leadingPunctuation: leading)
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

    // MARK: 1. Casing commands

    private enum CasingKind {
        case camel
        case pascal
        case snake
        case screamingSnake
        case kebab
    }

    private static func applyingCasingCommands(_ tokens: [Token]) -> [Token] {
        var output: [Token] = []
        var i = 0
        while i < tokens.count {
            if let (kind, cmdLen) = matchCasingCommand(tokens, at: i) {
                let wordsStart = i + cmdLen
                var wordsEnd = wordsStart
                var words: [String] = []
                while wordsEnd < tokens.count && words.count < 6 {
                    let candidate = tokens[wordsEnd]
                    guard candidate.leadingPunctuation.isEmpty,
                          isSimpleAlphaNum(candidate.core),
                          !casingStopwords.contains(candidate.lower) else {
                        break
                    }
                    words.append(candidate.core)
                    wordsEnd += 1
                    if !candidate.trailingPunctuation.isEmpty {
                        break
                    }
                }
                let minimumWords = (kind == .pascal || kind == .screamingSnake) ? 1 : 2
                if words.count >= minimumWords {
                    let joined = joinCased(words, kind: kind)
                    let lastTok = tokens[wordsEnd - 1]
                    output.append(Token(
                        text: joined,
                        trailingPunctuation: lastTok.trailingPunctuation,
                        leadingPunctuation: tokens[i].leadingPunctuation
                    ))
                    i = wordsEnd
                    continue
                }
            }
            output.append(tokens[i])
            i += 1
        }
        return output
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

    // MARK: 2. Underscores

    private static func applyingUnderscores(_ tokens: [Token]) -> [Token] {
        var output: [Token] = []
        var i = 0
        while i < tokens.count {
            // Leading underscore: "leading underscore foo" or "underscore foo" when starting an identifier
            if tokens[i].lower == "leading", tokens[i].trailingPunctuation.isEmpty,
               i + 2 < tokens.count,
               tokens[i + 1].lower == "underscore", tokens[i + 1].trailingPunctuation.isEmpty,
               tokens[i + 2].leadingPunctuation.isEmpty,
               isIdentifierWord(tokens[i + 2].core), !dotLeftStopwords.contains(tokens[i + 2].lower) {
                var joined = "_" + tokens[i + 2].core
                var trailing = tokens[i + 2].trailingPunctuation
                var next = i + 3
                while trailing.isEmpty, next + 1 < tokens.count,
                      tokens[next].lower == "underscore", tokens[next].trailingPunctuation.isEmpty,
                      tokens[next + 1].leadingPunctuation.isEmpty, isIdentifierWord(tokens[next + 1].core) {
                    joined += "_" + tokens[next + 1].core
                    trailing = tokens[next + 1].trailingPunctuation
                    next += 2
                }
                output.append(Token(text: joined, trailingPunctuation: trailing, leadingPunctuation: tokens[i].leadingPunctuation))
                i = next
                continue
            }

            // Infix underscore chain: "<lhs> underscore <rhs> (underscore <more>)*"
            if tokens[i].trailingPunctuation.isEmpty,
               isIdentifierWord(tokens[i].core),
               !dotLeftStopwords.contains(tokens[i].lower),
               i + 2 < tokens.count,
               tokens[i + 1].leadingPunctuation.isEmpty,
               tokens[i + 1].lower == "underscore",
               tokens[i + 1].trailingPunctuation.isEmpty,
               tokens[i + 2].leadingPunctuation.isEmpty,
               isIdentifierWord(tokens[i + 2].core),
               !dotLeftStopwords.contains(tokens[i + 2].lower) {
                var joined = tokens[i].core + "_" + tokens[i + 2].core
                var trailing = tokens[i + 2].trailingPunctuation
                var next = i + 3
                while trailing.isEmpty, next + 1 < tokens.count,
                      tokens[next].leadingPunctuation.isEmpty,
                      tokens[next].lower == "underscore",
                      tokens[next].trailingPunctuation.isEmpty,
                      tokens[next + 1].leadingPunctuation.isEmpty,
                      isIdentifierWord(tokens[next + 1].core) {
                    joined += "_" + tokens[next + 1].core
                    trailing = tokens[next + 1].trailingPunctuation
                    next += 2
                }
                output.append(Token(text: joined, trailingPunctuation: trailing, leadingPunctuation: tokens[i].leadingPunctuation))
                i = next
                continue
            }

            output.append(tokens[i])
            i += 1
        }
        return output
    }

    // MARK: 3. CLI Flags

    private static func applyingFlags(_ tokens: [Token]) -> [Token] {
        var output: [Token] = []
        var i = 0
        while i < tokens.count {
            // Long flags: "dash dash <word>", "dash-dash <word>", "double dash <word>", "double-dash <word>"
            let longPrefixLen: Int? = {
                let w0 = tokens[i].lower
                if (w0 == "dash-dash" || w0 == "double-dash") && tokens[i].trailingPunctuation.isEmpty {
                    return 1
                }
                if (w0 == "dash" || w0 == "double"), tokens[i].trailingPunctuation.isEmpty,
                   i + 1 < tokens.count,
                   tokens[i + 1].leadingPunctuation.isEmpty,
                   tokens[i + 1].lower == "dash",
                   tokens[i + 1].trailingPunctuation.isEmpty {
                    return 2
                }
                return nil
            }()

            if let prefixLen = longPrefixLen, i + prefixLen < tokens.count {
                let target = tokens[i + prefixLen]
                if target.leadingPunctuation.isEmpty, isValidFlagToken(target.core) {
                    var flagName = target.core.lowercased()
                    var trailing = target.trailingPunctuation
                    var next = i + prefixLen + 1
                    // Allow hyphenated long flags: "dash dash dry dash run" -> "--dry-run"
                    while trailing.isEmpty, next + 1 < tokens.count,
                          tokens[next].leadingPunctuation.isEmpty,
                          (tokens[next].lower == "dash" || tokens[next].lower == "hyphen"),
                          tokens[next].trailingPunctuation.isEmpty,
                          tokens[next + 1].leadingPunctuation.isEmpty,
                          isValidFlagToken(tokens[next + 1].core) {
                        flagName += "-" + tokens[next + 1].core.lowercased()
                        trailing = tokens[next + 1].trailingPunctuation
                        next += 2
                    }
                    // Strip benign ASR comma directly before "--flag" ("run tests, dash dash verbose")
                    if var prev = output.last, prev.trailingPunctuation == "," {
                        prev.trailingPunctuation = ""
                        output[output.count - 1] = prev
                    }
                    output.append(Token(
                        text: "--" + flagName,
                        trailingPunctuation: trailing,
                        leadingPunctuation: tokens[i].leadingPunctuation
                    ))
                    i = next
                    continue
                }
            }

            // Short flags: "dash <single-letter>" ONLY in CLI context (after known CLI command or another flag)
            if tokens[i].lower == "dash", tokens[i].trailingPunctuation.isEmpty,
               i + 1 < tokens.count,
               tokens[i + 1].leadingPunctuation.isEmpty,
               tokens[i + 1].core.count == 1,
               tokens[i + 1].core.first?.isASCII == true,
               tokens[i + 1].core.first?.isLetter == true,
               hasCLIContext(preceding: output) {
                output.append(Token(
                    text: "-" + tokens[i + 1].core,
                    trailingPunctuation: tokens[i + 1].trailingPunctuation,
                    leadingPunctuation: tokens[i].leadingPunctuation
                ))
                i += 2
                continue
            }

            output.append(tokens[i])
            i += 1
        }
        return output
    }

    private static func isValidFlagToken(_ word: String) -> Bool {
        guard let first = word.first, first.isASCII, first.isLetter else { return false }
        return word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func hasCLIContext(preceding output: [Token]) -> Bool {
        guard !output.isEmpty else { return false }
        for token in output.suffix(4).reversed() {
            if token.core.hasPrefix("-") && token.core.count >= 2 { return true }
            if knownCLICommands.contains(token.lower) { return true }
            if !token.trailingPunctuation.isEmpty && token.trailingPunctuation != "," { break }
        }
        return false
    }

    // MARK: 4. Dotted filenames & dotfiles

    private static func applyingDotsAndDotfiles(_ tokens: [Token]) -> [Token] {
        var output: [Token] = []
        var i = 0
        while i < tokens.count {
            // Explicit dotfiles: "dot gitignore" -> ".gitignore", "dot env" -> ".env"
            if tokens[i].lower == "dot", tokens[i].trailingPunctuation.isEmpty,
               i + 1 < tokens.count,
               tokens[i + 1].leadingPunctuation.isEmpty,
               knownDotfiles.contains(tokens[i + 1].lower) {
                output.append(Token(
                    text: "." + tokens[i + 1].lower,
                    trailingPunctuation: tokens[i + 1].trailingPunctuation,
                    leadingPunctuation: tokens[i].leadingPunctuation
                ))
                i += 2
                continue
            }

            // Filename/domain with known extension: "<name> dot <ext> (dot <ext>)*"
            if tokens[i].trailingPunctuation.isEmpty,
               isPathToken(tokens[i].core),
               !dotLeftStopwords.contains(tokens[i].lower),
               i + 2 < tokens.count,
               tokens[i + 1].leadingPunctuation.isEmpty,
               tokens[i + 1].lower == "dot",
               tokens[i + 1].trailingPunctuation.isEmpty,
               tokens[i + 2].leadingPunctuation.isEmpty,
               knownExtensions.contains(tokens[i + 2].lower) {
                var joined = tokens[i].core + "." + tokens[i + 2].lower
                var trailing = tokens[i + 2].trailingPunctuation
                var next = i + 3
                while trailing.isEmpty, next + 1 < tokens.count,
                      tokens[next].leadingPunctuation.isEmpty,
                      tokens[next].lower == "dot",
                      tokens[next].trailingPunctuation.isEmpty,
                      tokens[next + 1].leadingPunctuation.isEmpty,
                      knownExtensions.contains(tokens[next + 1].lower) {
                    joined += "." + tokens[next + 1].lower
                    trailing = tokens[next + 1].trailingPunctuation
                    next += 2
                }
                output.append(Token(text: joined, trailingPunctuation: trailing, leadingPunctuation: tokens[i].leadingPunctuation))
                i = next
                continue
            }

            output.append(tokens[i])
            i += 1
        }
        return output
    }

    // MARK: 5. File paths ("slash")

    private static func applyingSlashes(_ tokens: [Token]) -> [Token] {
        var output: [Token] = []
        var i = 0
        while i < tokens.count {
            if tokens[i].trailingPunctuation.isEmpty,
               isPathToken(tokens[i].core),
               !slashStopwords.contains(tokens[i].lower),
               i + 2 < tokens.count,
               tokens[i + 1].leadingPunctuation.isEmpty,
               tokens[i + 1].lower == "slash",
               tokens[i + 1].trailingPunctuation.isEmpty,
               tokens[i + 2].leadingPunctuation.isEmpty,
               isPathToken(tokens[i + 2].core),
               !slashStopwords.contains(tokens[i + 2].lower) {
                var segments = [tokens[i].core, tokens[i + 2].core]
                var trailing = tokens[i + 2].trailingPunctuation
                var next = i + 3
                while trailing.isEmpty, next + 1 < tokens.count,
                      tokens[next].leadingPunctuation.isEmpty,
                      tokens[next].lower == "slash",
                      tokens[next].trailingPunctuation.isEmpty,
                      tokens[next + 1].leadingPunctuation.isEmpty,
                      isPathToken(tokens[next + 1].core),
                      !slashStopwords.contains(tokens[next + 1].lower) {
                    segments.append(tokens[next + 1].core)
                    trailing = tokens[next + 1].trailingPunctuation
                    next += 2
                }

                let looksLikePath = segments.count >= 3
                    || knownPathRoots.contains(segments[0].lowercased())
                    || segments.contains(where: { seg in
                        seg.contains(".") || seg.contains("_") || seg.contains("-")
                            || seg.dropFirst().contains(where: \.isUppercase)
                    })

                if looksLikePath {
                    output.append(Token(
                        text: segments.joined(separator: "/"),
                        trailingPunctuation: trailing,
                        leadingPunctuation: tokens[i].leadingPunctuation
                    ))
                    i = next
                    continue
                }
            }

            output.append(tokens[i])
            i += 1
        }
        return output
    }
}
