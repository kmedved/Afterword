// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Parses an incoming Markdown or plain-text file (such as an Afterword
/// transcript export) into Darko Notes's title + body pair.
public enum ImportedMarkdown {
    public struct Parsed: Equatable, Sendable {
        public let title: String
        public let body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }

        /// Combined text in Darko Notes's single-string Markdown storage format.
        public var noteText: String {
            if title.isEmpty && body.isEmpty { return "" }
            if body.isEmpty { return title }
            return title + "\n" + body
        }
    }

    /// Normalizes line endings, lifts a leading Markdown `# Heading` into the
    /// page title (stripping `# ` and one following blank line), and falls back
    /// to `fallbackTitle` (typically the filename stem) when there is no H1.
    public static func parse(text: String, fallbackTitle: String) -> Parsed {
        let normalized = normalize(text)
        let fallback = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return Parsed(title: fallback, body: "")
        }

        var lines = normalized.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        guard let firstLine = lines.first else {
            return Parsed(title: fallback, body: "")
        }

        if let heading = parseH1(firstLine) {
            var remaining = Array(lines.dropFirst())
            if let next = remaining.first, next.trimmingCharacters(in: .whitespaces).isEmpty {
                remaining.removeFirst()
            }
            let title = heading.isEmpty ? fallback : heading
            return Parsed(title: title, body: remaining.joined(separator: "\n"))
        }

        if !fallback.isEmpty {
            return Parsed(title: fallback, body: lines.joined(separator: "\n"))
        }

        var remaining = Array(lines.dropFirst())
        if let next = remaining.first, next.trimmingCharacters(in: .whitespaces).isEmpty {
            remaining.removeFirst()
        }
        return Parsed(title: firstLine.trimmingCharacters(in: .whitespaces), body: remaining.joined(separator: "\n"))
    }

    /// Normalized text suitable for appending to an existing note (keeps any
    /// `# Heading` as a section divider).
    public static func appendableText(from text: String) -> String {
        var lines = normalize(text).components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        return lines.joined(separator: "\n")
    }

    private static func normalize(_ text: String) -> String {
        var s = text
        if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        while s.hasSuffix("\n") { s.removeLast() }
        return s
    }

    /// Returns the heading text if `line` is a Markdown level-1 heading (`# ...`),
    /// stripping optional ATX closing `#` markers. Returns `nil` for `##` or plain text.
    private static func parseH1(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#") else { return nil }
        let afterHash = trimmed.dropFirst()
        if afterHash.isEmpty { return "" }
        // Only single-# headings become the page title; `##` stays in the body.
        guard let firstAfter = afterHash.first, firstAfter == " " || firstAfter == "\t" else {
            return nil
        }
        var content = afterHash.trimmingCharacters(in: .whitespaces)
        // Optional ATX closing hashes preceded by whitespace (`# Title #`).
        if let spaceBeforeHashes = content.range(of: #"[ \t]+#+$"#, options: .regularExpression) {
            content.removeSubrange(spaceBeforeHashes)
        }
        return content.trimmingCharacters(in: .whitespaces)
    }
}
