import Foundation

/// Finding the `#topic`, `[[link` or `/command` being typed before the caret.
public enum MarkdownToken {
    public enum Kind: Sendable { case topic, link, command }

    public struct Match: Equatable, Sendable {
        public let kind: Kind
        public let query: String
        /// Where the token starts, in UTF-16 units from the start of the line.
        public let offset: Int
    }

    /// - Parameter prefix: the current line up to the caret.
    public static func find(in prefix: String, allowsTopics: Bool) -> Match? {
        let ns = prefix as NSString
        // [[link: an unclosed "[[" on this line, not too long ago.
        let open = ns.range(of: "[[", options: .backwards)
        if open.location != NSNotFound {
            let query = ns.substring(from: open.location + 2)
            if !query.contains("]"), !query.contains("["), query.count <= 60 {
                return Match(kind: .link, query: query, offset: open.location)
            }
        }
        // /command at the start of a line.
        if let match = command.firstMatch(in: prefix, range: NSRange(location: 0, length: ns.length)) {
            return Match(kind: .command, query: ns.substring(with: match.range(at: 2)), offset: match.range(at: 1).location)
        }
        // #topic after a space or at the start of a line ("# " is a heading).
        if allowsTopics, let match = topic.firstMatch(in: prefix, range: NSRange(location: 0, length: ns.length)) {
            return Match(kind: .topic, query: ns.substring(with: match.range(at: 2)), offset: match.range(at: 1).location)
        }
        return nil
    }

    private static let command = try! NSRegularExpression(pattern: "^[ \\t]*(/([\\p{L}\\p{N}]*))$")
    private static let topic = try! NSRegularExpression(pattern: "(?:^|[ \\t])(#([\\p{L}\\p{N}_\\-]*))$")
}

/// List markers at the start of a line: "- ", "- [ ] ", "1. ".
public struct MarkdownListMarker: Sendable {
    public let indent: String
    /// The marker to start the next line with.
    public let next: String
    public let isEmptyItem: Bool

    private static let pattern = try! NSRegularExpression(pattern: "^([ \\t]*)([-*+] \\[[ xX]\\] |[-*+] |(\\d{1,9})([.)]) )(.*)$")

    public init?(line: String) {
        let ns = line as NSString
        guard let match = Self.pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        indent = ns.substring(with: match.range(at: 1))
        let marker = ns.substring(with: match.range(at: 2))
        if match.range(at: 3).location != NSNotFound, let number = Int(ns.substring(with: match.range(at: 3))) {
            next = "\(number + 1)\(ns.substring(with: match.range(at: 4))) "
        } else if marker.contains("[") {
            next = String(marker.prefix(1)) + " [ ] "
        } else {
            next = marker
        }
        isEmptyItem = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static let checklist = try! NSRegularExpression(pattern: "^([ \\t]*)[-*+] \\[[ xX]\\] ")
    private static let bullet = try! NSRegularExpression(pattern: "^([ \\t]*)([-*+]|\\d{1,9}[.)]) ")
    private static let numbered = try! NSRegularExpression(pattern: "^([ \\t]*)\\d{1,9}[.)] ")
    private static let heading = try! NSRegularExpression(pattern: "^(#{1,6}) ")

    private static func strip(_ regex: NSRegularExpression, _ line: String) -> (indent: String, rest: String)? {
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: match.range(at: 1)), ns.substring(from: match.range.location + match.range.length))
    }

    private static func indentAndRest(_ line: String) -> (String, String) {
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        return (indent, String(line.dropFirst(indent.count)))
    }

    public static func toggleChecklist(_ line: String) -> String {
        if let stripped = strip(checklist, line) { return stripped.indent + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + "- [ ] " + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "- [ ] " + rest
    }

    public static func toggleBullet(_ line: String) -> String {
        if let stripped = strip(checklist, line) { return stripped.indent + "- " + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "- " + rest
    }

    public static func toggleNumbered(_ line: String, number: Int) -> String {
        if let stripped = strip(numbered, line) { return stripped.indent + stripped.rest }
        if let stripped = strip(checklist, line) { return stripped.indent + "\(number). " + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + "\(number). " + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "\(number). " + rest
    }

    public static func indent(_ line: String) -> String {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
        return "  " + line
    }

    public static func outdent(_ line: String) -> String {
        if line.hasPrefix("\t") { return String(line.dropFirst()) }
        if line.hasPrefix("  ") { return String(line.dropFirst(2)) }
        if line.hasPrefix(" ") { return String(line.dropFirst()) }
        return line
    }

    /// None → "# " → "## " → "### " → none.
    public static func cycleHeading(_ line: String) -> String {
        let ns = line as NSString
        if let match = heading.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            let level = match.range(at: 1).length
            let rest = ns.substring(from: match.range.length)
            return level >= 3 ? rest : String(repeating: "#", count: level + 1) + " " + rest
        }
        return "# " + line
    }
}
