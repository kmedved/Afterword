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

    /// Whether `text` holds more than one sentence or line: a line break, or a sentence's end
    /// (. ! ? … or their Chinese forms, maybe closed by a quote or bracket) followed by space and more.
    static func spansSeveralSentences(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(where: \.isNewline) { return true }
        return trimmed.range(of: #"[.!?…。！？]+["'”’)\]）」]*\s+\S"#, options: .regularExpression) != nil
    }
}
