import Foundation

/// Select-to-Rewrite Voice Edit Mode V2: output sanitization, safety guardrails, exact whitespace
/// boundary preservation, and bounded in-memory 1-step undo state.
public enum DictationEditMode {
    /// Selection identity is byte-exact. Swift String equality also accepts canonically equivalent spellings.
    public static func selectionMatches(_ current: String?, original: String?) -> Bool {
        guard let current, let original, !original.isEmpty else { return false }
        return current.utf8.elementsEqual(original.utf8)
    }

    // MARK: - Output sanitization

    private static let wrapperTags: [String] = [
        "<rewritten>", "</rewritten>",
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
        let trimmedSelected = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedHasFence = selectedText.contains("```")
        let allowFenceUnwrap = !selectedHasFence && !instructionRequestsCodeFence(instruction)

        var text = reply
        for tag in wrapperTags where !selectedText.localizedCaseInsensitiveContains(tag) {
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
        "read-only background",
    ]

    private static let literalEditCommand = #"(?i)\b(?:change|replace|rename|update|correct|fix|remove|delete|drop|omit|strip)\b"#
    private static let numberPattern = #"(?i)(?<![\w./-])[-+]?\d+(?:[.,:]\d+)*(?:[%°]|[ap]\.?m\.?)?(?![\w/])"#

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

        if DictationCleanupGuard.leaksBackground(trimmed, original: selectedText) { return .reject("prompt_leak") }
        for marker in promptLeakMarkers where !selectedLower.contains(marker) && candLower.contains(marker) {
            return .reject("prompt_leak")
        }

        if isModelRefusal(candLower, selectedLower: selectedLower, instructionLower: instructionLower) {
            return .reject("refusal")
        }

        if candLower == instructionLower, candLower != selectedLower {
            return .reject("instruction_echo")
        }

        let groups: [(extract: (String) -> Set<String>, reason: String)] = [
            (codeSpans, "code_span_changed"),
            (urls, "url_changed"),
            (DictationCleanupGuard.literalPaths, "path_changed"),
            (DictationCleanupGuard.cliFlags, "flag_dropped"),
            (numbers, "number_changed"),
        ]
        // A request to shorten prose cannot authorize changing its literals. Require an edit command
        // that names the specific literal (or its spoken spelling).
        for (extract, reason) in groups {
            for literal in extract(selectedText).subtracting(extract(trimmed)) {
                if !instructionRequestsEdit(of: literal, in: instructionLower) {
                    return .reject(reason)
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
        let core = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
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
        return String(leading) + core + trailing
    }

    // MARK: - Helpers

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
        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.count >= 3 {
            let first = lines.first?.trimmingCharacters(in: .whitespaces) ?? ""
            let last = lines.last?.trimmingCharacters(in: .whitespaces) ?? ""
            let middle = lines.dropFirst().dropLast()
            guard first.hasPrefix("```"), last == "```",
                  middle.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) else {
                return trimmed
            }
            if let start = middle.first?.startIndex, let end = middle.last?.endIndex {
                return trimmed[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            }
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
        if let newline = trimmed.firstIndex(where: \.isNewline) {
            let firstLine = String(trimmed[..<newline]).trimmingCharacters(in: .whitespaces)
            let remainder = String(trimmed[trimmed.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if firstLine.range(of: openerLinePattern, options: [.regularExpression, .caseInsensitive]) != nil,
               !selectedNorm.hasPrefix(normalizedQuoteCase(firstLine)) {
                return remainder
            }
        }

        // 2. Meta-framing prefix ending in ':' (or dash) before the body.
        let normalized = trimmed.replacingOccurrences(of: "’", with: "'")
        if let match = normalized.range(of: preamblePattern, options: .regularExpression) {
            let matchedPrefix = String(normalized[match]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !selectedNorm.hasPrefix(normalizedQuoteCase(matchedPrefix)) {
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

    private static func instructionRequestsEdit(of literal: String, in instruction: String) -> Bool {
        let target = spokenWords(literal)
        guard !target.isEmpty else { return false }
        // Keep "change Tuesday to Thursday and add the deck" from authorizing changes to the deck URL.
        let clauses = instruction.components(separatedBy: " and ")
        return clauses.contains { clause in
            guard let command = clause.range(of: literalEditCommand, options: .regularExpression) else { return false }
            let subject = String(clause[command.upperBound...])
                .components(separatedBy: " to ").first ?? ""
            let words = " " + spokenWords(subject) + " "
            if words.contains(" " + target + " ") { return true }
            // A named filename is enough to identify a path without reading its directories aloud.
            if literal.contains("/"), !literal.contains("://"), let basename = literal.split(separator: "/").last {
                return words.contains(" " + spokenWords(String(basename)) + " ")
            }
            return false
        }
    }

    private static func spokenWords(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "%", with: " percent")
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    private static func matches(_ pattern: String, in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Set(regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        })
    }

    private static func codeSpans(_ text: String) -> Set<String> {
        matches(#"```[\s\S]*?```|``[^`\r\n]+``|`[^`\r\n]+`"#, in: text)
    }

    private static func numbers(_ text: String) -> Set<String> {
        // List numbering is structure, so changing bullets to a numbered list is allowed.
        let body = text.replacingOccurrences(of: #"(?m)^\h*\d+[.)]\h+"#, with: "", options: .regularExpression)
        return matches(numberPattern, in: body)
    }

    private static func urls(_ text: String) -> Set<String> {
        let trailingPunct = CharacterSet(charactersIn: ".,;:?!)]}\"'`>")
        let leadingWrap = CharacterSet(charactersIn: "([{\"'`<")
        var found = Set<String>()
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
                found.insert(tok)
            }
        }
        return found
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
