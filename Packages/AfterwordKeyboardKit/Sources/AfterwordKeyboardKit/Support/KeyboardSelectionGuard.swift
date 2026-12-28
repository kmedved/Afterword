import AfterwordCore
import Foundation

/// Which selections the keyboard may replace in place. Typing over a selection deletes all of it, and a host can
/// report one with parts missing, so what it didn't report would be lost beyond Undo. 中 and Voice Edit Mode both ask here.
public enum KeyboardSelectionGuard {
    /// Why Voice Edit Mode won't rewrite a selection.
    public enum EditRejection: Equatable, Sendable {
        /// Over `DictationPipeline.maxSelectionLength` UTF-16 units.
        case tooLong
        /// Several sentences or lines: hosts can report it with parts missing (a three-sentence selection came back
        /// without its middle sentence, CBT-16).
        case severalSentences

        /// The strip's line for it.
        public var message: String {
            switch self {
            case .tooLong: "Selection too long to edit"
            case .severalSentences: "Edit one sentence at a time"
            }
        }
    }

    /// Why `selected` can't be rewritten in place; nil when it can, or when there's nothing in it to rewrite.
    public static func editRejection(_ selected: String?) -> EditRejection? {
        guard let selected else { return nil }
        if selected.utf16.count > DictationPipeline.maxSelectionLength { return .tooLong }
        return spansSeveralSentences(selected) ? .severalSentences : nil
    }

    /// Common abbreviations ending with `.` that do not end a sentence when followed by another word.
    private static let nonSentenceAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc",
        "e.g", "i.e", "a.m", "p.m", "u.s", "u.k", "no", "fig", "dept", "inc", "ltd",
    ]

    private static let westernBoundaryRegex = try! NSRegularExpression(
        pattern: #"([.!?]+)["'”’)\]）」]*\s+\S"#
    )

    /// Whether `text` holds more than one sentence or line: a line break, a Chinese/CJK sentence end
    /// (`。！？…`, with or without following space), or a Western sentence end (`. ! ?` followed by space and more,
    /// ignoring common abbreviations like `Dr.` or `p.m.`).
    static func spansSeveralSentences(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(where: \.isNewline) { return true }
        // Chinese and CJK sentences do not require spaces between them ("First。Last。", "第一句。 第二句").
        if trimmed.range(of: #"[。！？…]+["'”’)\]）」]*\s*\S"#, options: .regularExpression) != nil {
            return true
        }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        for match in westernBoundaryRegex.matches(in: trimmed, range: fullRange) {
            guard let punctRange = Range(match.range(at: 1), in: trimmed) else { continue }
            // `!`, `?`, and ellipses (`...`) always end a sentence; only a single `.` can be an abbreviation.
            if trimmed[punctRange] != "." { return true }
            let prefix = trimmed[..<punctRange.lowerBound]
            let tokenStart = prefix.lastIndex(where: { $0.isWhitespace || $0 == "(" || $0 == "\"" || $0 == "“" })
                .map { prefix.index(after: $0) } ?? prefix.startIndex
            let token = prefix[tokenStart...].lowercased()
            if nonSentenceAbbreviations.contains(token) { continue }
            return true
        }
        return false
    }
}
