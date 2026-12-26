import Foundation

/// Select-to-Rewrite Voice Edit Mode V2: output sanitization, safety guardrails, exact whitespace
/// boundary preservation, and bounded in-memory 1-step undo state.
public enum DictationEditMode {
    // MARK: - Output sanitization

    private static let wrapperTags: [String] = [
        "<rewritten>", "</rewritten>",
        "<selected_text>", "</selected_text>",
        "<replacement>", "</replacement>",
        "<transcript>", "</transcript>",
        "<output>", "</output>",
    ]

    /// Standalone conversational opener lines models sometimes prepend before the actual rewrite.
    private static let openerLinePattern = #"^(?:sure|certainly|of course|absolutely|happy to help|no problem|here you go|got it)[,!.:]*$"#

    /// Meta-framing preambles ending in `:` (or em/en dash) before the rewritten text.
    private static let preamblePattern = #"(?i)^(?:(?:sure|certainly|of course|absolutely|happy to help|no problem|okay|ok)[,!.]?\s+)?(?:here(?:'s| is| are)\s+(?:the\s+|a\s+|an\s+|your\s+)?(?:[\w-]+\s+){0,5}?(?:version|rewrite|rewritten(?:\s+text)?|revised(?:\s+text)?|edited(?:\s+text)?|updated(?:\s+text)?|replacement(?:\s+text)?|text|draft|message|email|bullets|bullet points|points|summary|list|response|result|output|copy|paragraph|sentences)(?:\s+of\s+(?:the\s+|your\s+)?(?:selected\s+)?text)?\s*[:—–-]|here you go\s*:|(?:rewritten|revised|edited|updated|replacement|cleaned|final)\s+(?:text|version|output|replacement|draft|message|copy)\s*:|(?:rewritten|revised|edited|replacement|output)\s*:)\s*"#

    /// Cleans accidental LLM meta-preambles, XML prompt tags, outer markdown code fences (when
    /// `selectedText` had none and `instruction` didn't ask for one), and stray outer quotes while
    /// preserving intentional formatting inside the rewrite.
    public static func sanitize(_ reply: String, selectedText: String, instruction: String) -> String {
        let normalizedSelected = normalizeLineEndings(selectedText)
        let trimmedSelected = normalizedSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedHasFence = normalizedSelected.contains("```")
        let allowFenceUnwrap = !selectedHasFence && !instructionRequestsCodeFence(instruction)

        var text = normalizeLineEndings(reply)
        for tag in wrapperTags where !normalizedSelected.localizedCaseInsensitiveContains(tag) {
            text = text.replacingOccurrences(of: tag, with: "", options: .caseInsensitive)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Up to three passes cover stacked wrappers like "Sure!\nHere's the rewrite:\n```md\n...\n```".
        for _ in 0..<3 {
            let before = text
            if allowFenceUnwrap {
                text = unwrapOuterCodeFence(text)
            }
            text = stripLeadingPreamble(text, selectedTrimmed: trimmedSelected)
            if allowFenceUnwrap {
                text = unwrapOuterCodeFence(text)
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text == before { break }
        }

        if !isWrappedInMatchingQuotes(trimmedSelected) {
            text = unwrapOuterQuotes(text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Guardrails

    /// Refusal verbs after "I can't" / "I cannot" / "I'm unable to" that identify a model refusal
    /// rather than user-requested prose like "I can't make it on Tuesday."
    private static let refusalVerbs: [String] = [
        "help", "assist", "fulfill", "comply", "complete", "process",
        "rewrite", "edit", "modify", "generate", "provide", "do that",
        "perform", "answer", "respond", "follow", "create",
    ]

    private static let promptLeakMarkers: [String] = [
        "<selected_text>", "</selected_text>",
        "<spoken_instruction>", "</spoken_instruction>",
        "<surrounding_context>", "</surrounding_context>",
        "<recent_dictations>", "</recent_dictations>",
        "read-only background",
    ]

    /// Global edit instructions where dropping, condensing, or recasing tokens is expected.
    private static let globalTransformKeywords: Set<String> = [
        "remove", "delete", "drop", "cut", "strip", "omit", "without",
        "shorten", "tighten", "condense", "summarize", "summary", "tldr",
        "half", "brief", "shorter", "concise", "simplify", "clear", "erase",
        "translate", "uppercase", "lowercase", "caps", "capitalize",
    ]

    private static let globalTransformPhrases: [String] = [
        "all caps", "title case", "plain english", "rewrite from scratch",
        "start over", "replace everything", "replace it with", "replace with",
    ]

    /// Validates a sanitized Edit Mode candidate against the original selection and spoken instruction.
    /// Rejects empty outputs, prompt-tag leaks, model refusals, and unrequested corruption of literal
    /// inline code spans, URLs, file paths, and CLI flags.
    public static func validate(
        selectedText: String,
        instruction: String,
        candidate: String
    ) -> DictationCleanupGuard.Verdict {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .reject("empty") }

        let selectedLower = normalizedQuoteCase(selectedText)
        let candLower = normalizedQuoteCase(trimmed)
        let instructionLower = normalizedQuoteCase(instruction)

        for marker in promptLeakMarkers where !selectedLower.contains(marker) && candLower.contains(marker) {
            return .reject("prompt_leak")
        }

        if isModelRefusal(candLower, selectedLower: selectedLower, instructionLower: instructionLower) {
            return .reject("refusal")
        }

        // Literal paths, CLI flags, URLs, and inline code spans survive untouched unless the spoken
        // instruction asks to condense, delete, re-case, or specifically alter them.
        if !instructionAllowsGlobalLiteralChange(instructionLower) {
            let instructionTokens = Set(wordTokens(instructionLower))

            if !instructionMentionsAny(["code", "backtick", "markdown", "symbol", "identifier", "function", "class", "method", "variable", "rename"], in: instructionTokens, phrase: "plain text", instructionLower: instructionLower) {
                for span in inlineCodeSpans(in: selectedText) {
                    guard !instructionReferencesLiteral(span, instructionLower: instructionLower, instructionTokens: instructionTokens) else { continue }
                    if !trimmed.contains(span) {
                        return .reject("code_span_changed")
                    }
                }
            }

            if !instructionMentionsAny(["url", "urls", "link", "links", "website", "site", "domain", "href"], in: instructionTokens, phrase: nil, instructionLower: instructionLower) {
                for url in urls(in: selectedText) {
                    guard !instructionReferencesLiteral(url, instructionLower: instructionLower, instructionTokens: instructionTokens) else { continue }
                    if !trimmed.contains(url) {
                        return .reject("url_changed")
                    }
                }
            }

            if !instructionMentionsAny(["path", "paths", "file", "files", "filename", "directory", "folder", "script"], in: instructionTokens, phrase: nil, instructionLower: instructionLower) {
                for path in literalPaths(in: selectedText) {
                    guard !instructionReferencesLiteral(path, instructionLower: instructionLower, instructionTokens: instructionTokens) else { continue }
                    if !trimmed.contains(path) {
                        return .reject("path_changed")
                    }
                }
            }

            if !instructionMentionsAny(["flag", "flags", "option", "options", "dash", "argument", "arguments", "arg", "parameter", "param"], in: instructionTokens, phrase: nil, instructionLower: instructionLower) {
                let origFlags = cliFlags(in: selectedText)
                if !origFlags.isEmpty {
                    let candFlags = cliFlags(in: trimmed)
                    for flag in origFlags {
                        guard !instructionReferencesLiteral(flag, instructionLower: instructionLower, instructionTokens: instructionTokens) else { continue }
                        if !candFlags.contains(flag) {
                            return .reject("flag_dropped")
                        }
                    }
                }
            }
        }

        return .ok
    }

    // MARK: - Whitespace boundary preservation

    /// Re-attaches the leading and trailing whitespace boundaries of `originalSelection` onto
    /// `rewritten` so pasting or AX replacement never glues adjacent words together, while never
    /// emitting a trailing newline that wasn't already part of `originalSelection`.
    ///
    /// When `flattenNewlines` is true (terminals or remote desktop viewers), interior newlines are
    /// collapsed to single spaces and only horizontal leading/trailing whitespace (`" "`, `"\t"`)
    /// is preserved, guaranteeing no Return/newline is ever emitted.
    public static func preserveWhitespace(
        rewritten: String,
        matching originalSelection: String,
        flattenNewlines: Bool
    ) -> String {
        var core = normalizeLineEndings(rewritten)
        while let last = core.last, last.isWhitespace || last.isNewline {
            core.removeLast()
        }
        guard !core.isEmpty else { return "" }

        if flattenNewlines {
            let flattened = DictationPipeline.flattenedToOneLine(core)
            guard !flattened.isEmpty else { return "" }
            let leadingHorizontal = originalSelection.prefix { $0.isWhitespace && !$0.isNewline }
            let trailingHorizontal = leadingHorizontal.count == originalSelection.count
                ? ""
                : String(originalSelection.reversed().prefix { $0.isWhitespace && !$0.isNewline }.reversed())
            return String(leadingHorizontal) + flattened + trailingHorizontal
        }

        let leading = originalSelection.prefix { $0.isWhitespace }
        let trailing = leading.count == originalSelection.count
            ? ""
            : String(originalSelection.reversed().prefix { $0.isWhitespace }.reversed())
        // Strip leading whitespace from `core` only when `leading` already supplies the boundary
        // (avoids doubling indentation if the model echoed leading spaces).
        if !leading.isEmpty {
            core = String(core.drop(while: { $0.isWhitespace }))
        }
        return String(leading) + core + trailing
    }

    // MARK: - Helpers

    private static func normalizeLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func normalizedQuoteCase(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
    }

    private static func instructionRequestsCodeFence(_ instruction: String) -> Bool {
        let lower = instruction.lowercased()
        return lower.contains("code block")
            || lower.contains("code fence")
            || lower.contains("fenced")
            || lower.contains("markdown block")
            || lower.contains("triple backtick")
    }

    private static func unwrapOuterCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```") else { return trimmed }
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count >= 3 {
            let first = lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
            let last = lines.last?.trimmingCharacters(in: .whitespaces) ?? ""
            let middle = lines.dropFirst().dropLast()
            guard first.hasPrefix("```"), last == "```",
                  middle.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) else {
                return trimmed
            }
            return middle.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if lines.count == 1, trimmed.count > 6 {
            let inner = String(trimmed.dropFirst(3).dropLast(3))
            if !inner.contains("```") {
                return inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    private static func stripLeadingPreamble(_ text: String, selectedTrimmed: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let selectedNorm = normalizedQuoteCase(selectedTrimmed)

        // 1. Standalone conversational opener line ("Sure!", "Certainly!", "Here you go:")
        if let newline = trimmed.firstIndex(of: "\n") {
            let firstLine = String(trimmed[..<newline]).trimmingCharacters(in: .whitespaces)
            let remainder = String(trimmed[trimmed.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty,
               firstLine.range(of: openerLinePattern, options: [.regularExpression, .caseInsensitive]) != nil,
               !selectedNorm.hasPrefix(normalizedQuoteCase(firstLine)) {
                return remainder
            }
        }

        // 2. Meta-framing prefix ending in ':' (or dash) before the body.
        let normalized = trimmed.replacingOccurrences(of: "’", with: "'")
        if let match = normalized.range(of: preamblePattern, options: .regularExpression) {
            let matchedPrefix = String(normalized[match]).trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(normalized[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty, !selectedNorm.hasPrefix(normalizedQuoteCase(matchedPrefix)) {
                // Apply the same UTF-16 offset back to `trimmed` (replacing ’ with ' is 1:1 in characters).
                let distance = normalized.distance(from: normalized.startIndex, to: match.upperBound)
                let cutIndex = trimmed.index(trimmed.startIndex, offsetBy: distance)
                return String(trimmed[cutIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return trimmed
    }

    private static func isWrappedInMatchingQuotes(_ text: String) -> Bool {
        guard text.count >= 2 else { return false }
        return (text.hasPrefix("\"") && text.hasSuffix("\""))
            || (text.hasPrefix("“") && text.hasSuffix("”"))
    }

    private static func unwrapOuterQuotes(_ text: String) -> String {
        guard text.count >= 2 else { return text }
        if text.hasPrefix("\""), text.hasSuffix("\"") {
            let inner = String(text.dropFirst().dropLast())
            if !inner.contains("\"") { return inner }
        } else if text.hasPrefix("“"), text.hasSuffix("”") {
            let inner = String(text.dropFirst().dropLast())
            if !inner.contains("“"), !inner.contains("”") { return inner }
        }
        return text
    }

    private static func isModelRefusal(_ candLower: String, selectedLower: String, instructionLower: String) -> Bool {
        let directPrefixes = ["as an ai", "i apologize, but i"]
        for prefix in directPrefixes {
            if candLower.hasPrefix(prefix), !selectedLower.hasPrefix(prefix), !instructionLower.contains(prefix) {
                return true
            }
        }
        let sorryRefusals = ["i'm sorry, i can't", "i'm sorry, i cannot", "sorry, i can't", "sorry, i cannot"]
        for prefix in sorryRefusals {
            if candLower.hasPrefix(prefix), !selectedLower.hasPrefix(prefix),
               !instructionLower.contains("sorry"), !instructionLower.contains("can't"), !instructionLower.contains("cannot") {
                return true
            }
        }
        let inabilityPrefixes = ["i cannot ", "i can't ", "i am unable to ", "i'm unable to "]
        for prefix in inabilityPrefixes where candLower.hasPrefix(prefix) {
            guard !selectedLower.hasPrefix(prefix) else { continue }
            let rest = String(candLower.dropFirst(prefix.count))
            if refusalVerbs.contains(where: { rest.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    private static func instructionAllowsGlobalLiteralChange(_ instructionLower: String) -> Bool {
        if globalTransformPhrases.contains(where: { instructionLower.contains($0) }) {
            return true
        }
        let tokens = wordTokens(instructionLower)
        return tokens.contains { globalTransformKeywords.contains($0) }
    }

    private static func instructionMentionsAny(
        _ keywords: [String],
        in instructionTokens: Set<String>,
        phrase: String?,
        instructionLower: String
    ) -> Bool {
        if let phrase, instructionLower.contains(phrase) { return true }
        return keywords.contains { instructionTokens.contains($0) }
    }

    private static func instructionReferencesLiteral(
        _ literal: String,
        instructionLower: String,
        instructionTokens: Set<String>
    ) -> Bool {
        let litLower = literal.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        if litLower.count >= 3, instructionLower.contains(litLower) { return true }
        let parts = litLower.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 }
        return parts.contains { instructionTokens.contains($0) }
    }

    private static func wordTokens(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    // MARK: Literal extractors

    static func inlineCodeSpans(in text: String) -> [String] {
        var spans: [String] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                // Skip fenced blocks (``` ... ```).
                if i + 2 < chars.count, chars[i + 1] == "`", chars[i + 2] == "`" {
                    i += 3
                    while i + 2 < chars.count {
                        if chars[i] == "`", chars[i + 1] == "`", chars[i + 2] == "`" {
                            i += 3
                            break
                        }
                        i += 1
                    }
                    continue
                }
                var j = i + 1
                while j < chars.count, chars[j] != "`", chars[j] != "\n" {
                    j += 1
                }
                if j < chars.count, chars[j] == "`", j > i + 1 {
                    let span = String(chars[i...j])
                    if !span.dropFirst().dropLast().allSatisfy(\.isWhitespace) {
                        spans.append(span)
                    }
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        return spans
    }

    static func urls(in text: String) -> [String] {
        let trailingPunct = CharacterSet(charactersIn: ".,;:?!)]}\"'`>")
        let leadingWrap = CharacterSet(charactersIn: "([{\"'`<")
        var found: [String] = []
        for raw in text.split(whereSeparator: \.isWhitespace) {
            var tok = String(raw)
            while let last = tok.unicodeScalars.last, trailingPunct.contains(last) {
                tok.removeLast()
            }
            while let first = tok.unicodeScalars.first, leadingWrap.contains(first) {
                tok.removeFirst()
            }
            let lower = tok.lowercased()
            if (lower.hasPrefix("http://") || lower.hasPrefix("https://")), tok.count > 10 {
                found.append(tok)
            }
        }
        return found
    }

    static func literalPaths(in text: String) -> [String] {
        let trailingPunct = CharacterSet(charactersIn: ".,;:?!)]}\"'`")
        let leadingWrap = CharacterSet(charactersIn: "([{\"'`")
        var paths: [String] = []
        for raw in text.split(whereSeparator: \.isWhitespace) {
            var tok = String(raw)
            while let last = tok.unicodeScalars.last, trailingPunct.contains(last) {
                tok.removeLast()
            }
            while let first = tok.unicodeScalars.first, leadingWrap.contains(first) {
                tok.removeFirst()
            }
            guard tok.count >= 3, tok.contains("/"), !tok.contains("://") else { continue }
            let slashCount = tok.filter { $0 == "/" }.count
            let hasPathPrefix = tok.hasPrefix("/") || tok.hasPrefix("./") || tok.hasPrefix("../") || tok.hasPrefix("~/")
            if hasPathPrefix || slashCount >= 2 {
                paths.append(tok)
            }
        }
        return paths
    }

    static func cliFlags(in text: String) -> Set<String> {
        let trailingPunct = CharacterSet(charactersIn: ".,;:?!)]}\"'`")
        let leadingWrap = CharacterSet(charactersIn: "([{\"'`")
        var flags = Set<String>()
        for raw in text.split(whereSeparator: \.isWhitespace) {
            var tok = String(raw).trimmingCharacters(in: trailingPunct)
            while let first = tok.unicodeScalars.first, leadingWrap.contains(first) {
                tok.removeFirst()
            }
            guard tok.hasPrefix("-") else { continue }
            if tok.hasPrefix("--") {
                let rest = tok.dropFirst(2)
                if let first = rest.first, first.isLetter,
                   rest.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=" || $0 == "." || $0 == "/" }) {
                    flags.insert(tok)
                }
            } else if (2...4).contains(tok.count), tok.dropFirst().allSatisfy(\.isLetter) {
                flags.insert(tok)
            }
        }
        return flags
    }
}

// MARK: - Clean 1-step Edit Undo state

/// One Voice Edit Mode rewrite kept in memory for 1-step recovery of the exact pre-edit selection.
public struct DictationEditUndoRecord: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    /// Exact pre-edit selection (including original leading and trailing whitespace).
    public let originalSelection: String
    /// Exact text inserted in place of `originalSelection`.
    public let rewrittenText: String
    /// Spoken instruction that produced the edit.
    public let instruction: String
    public let appBundleID: String?
    public let appName: String?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        originalSelection: String,
        rewrittenText: String,
        instruction: String,
        appBundleID: String? = nil,
        appName: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.originalSelection = originalSelection
        self.rewrittenText = rewrittenText
        self.instruction = instruction
        self.appBundleID = appBundleID
        self.appName = appName
    }
}

/// Bounded in-memory undo stack for Voice Edit Mode rewrites (never persisted to disk).
public struct DictationEditUndoHistory: Equatable, Sendable {
    public static let maxEntries = 10

    public private(set) var entries: [DictationEditUndoRecord] = []

    public init(entries: [DictationEditUndoRecord] = []) {
        self.entries = Array(entries.prefix(Self.maxEntries))
    }

    /// Most recent Edit Mode rewrite available for undo/recovery.
    public var latest: DictationEditUndoRecord? { entries.first }

    /// Records a completed Edit Mode rewrite at the front of the stack.
    public mutating func record(_ entry: DictationEditUndoRecord) {
        guard !entry.originalSelection.isEmpty else { return }
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
    }

    /// Pops and returns the most recent rewrite record, or nil when empty.
    @discardableResult
    public mutating func popLatest() -> DictationEditUndoRecord? {
        guard !entries.isEmpty else { return nil }
        return entries.removeFirst()
    }

    /// Returns the most recent rewrite performed in `bundleID`, if any.
    public func latest(forBundleID bundleID: String?) -> DictationEditUndoRecord? {
        guard let bundleID else { return latest }
        return entries.first { $0.appBundleID == bundleID }
    }

    public mutating func clear() {
        entries.removeAll()
    }
}
