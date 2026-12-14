import AfterwordCore
import Foundation

/// The field as the keys read it: the text around the cursor, a selection, and which field.
struct TranslationFieldSnapshot: Equatable {
    var before: String
    var after: String
    var selected: String?
    var document: UUID?

    @MainActor
    init(_ target: KeyboardTextTarget) {
        before = target.documentContextBeforeInput ?? ""
        after = target.documentContextAfterInput ?? ""
        let selection = target.selectedText ?? ""
        selected = selection.isEmpty ? nil : selection
        document = target.documentIdentifier
    }

    init(before: String, after: String, selected: String? = nil, document: UUID?) {
        self.before = before
        self.after = after
        self.selected = selected
        self.document = document
    }
}

/// What a tap on 中 translates, from what the field shows.
enum TranslationSourcePlan: Equatable {
    /// The selected text, replaced by typing over the selection.
    case selection(String)
    /// The whole draft: everything before and after the cursor, which must be all of it.
    case draft(String)
    /// Nothing to read: the compose bar opens to type the English in.
    case empty
    /// The field can't be trusted to show the whole draft: the compose bar opens instead of
    /// replacing part of it.
    case compose(TranslationComposeReason)
}

enum TranslationComposeReason: Equatable {
    /// Several lines: hosts show only some of a multi-line draft around the cursor.
    case multiLine
    /// Longer than `KeyboardTranslationEdit.maxInPlaceCharacters`: past what hosts reliably show.
    case long
    /// The field showed less than the whole draft when it was replaced (found out and undone).
    case partial
}

/// A translation that went into the field, and how to take it back (Undo puts the exact
/// English back).
struct TranslationApplied: Equatable {
    enum Kind: Equatable {
        case selection, draft, dictation, compose
    }

    let kind: Kind
    /// The English the translation replaced, put back by Undo.
    let original: String
    /// What went in for it.
    let translation: String
    /// Whitespace kept after the translation (a dictation's trailing space).
    let trailing: String
    let document: UUID?
    /// The field's text after the cursor right after it went in.
    let after: String
    /// UTF-16 units Undo moves the cursor back after putting the English back (a draft whose
    /// cursor was mid-text gets its cursor back where it was).
    let cursorBack: Int
    let engine: TranslationEngine
}

/// Reads the source for a tap on 中, puts a translation in place of it only while the field
/// still holds exactly what was read, and takes it back. Every edit goes through the field's own
/// `deleteBackward` and `insertText`, so the host's undo and autocorrect see a normal edit.
@MainActor
enum KeyboardTranslationEdit {
    /// Hosts reliably show a few hundred characters either side of the cursor; a longer draft
    /// goes to the compose bar rather than risk replacing only the part shown.
    static let maxInPlaceCharacters = 600

    static func plan(_ snapshot: TranslationFieldSnapshot) -> TranslationSourcePlan {
        // Any selection is the source, even only spaces (then there's nothing to translate):
        // the draft around a selection is never read as the whole field.
        if let selected = snapshot.selected { return .selection(selected) }
        let draft = snapshot.before + snapshot.after
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        if draft.contains(where: \.isNewline) { return .compose(.multiLine) }
        if draft.count > maxInPlaceCharacters { return .compose(.long) }
        return .draft(draft)
    }

    enum ApplyResult: Equatable {
        case applied(TranslationApplied)
        /// The field changed while the translation was on its way: nothing was touched.
        case fieldChanged
        /// The field held more than it showed: the English was put back as it was.
        case partial
        /// The field took the deletion but not the Chinese: the English was put back.
        case rejected
    }

    /// Puts `translation` in place of what `plan` read from `snapshot`, only if the field still
    /// shows exactly `snapshot`.
    static func apply(
        _ translation: String,
        plan: TranslationSourcePlan,
        snapshot: TranslationFieldSnapshot,
        engine: TranslationEngine,
        target: KeyboardTextTarget
    ) -> ApplyResult {
        guard TranslationFieldSnapshot(target) == snapshot else { return .fieldChanged }
        switch plan {
        case .selection(let selected):
            target.insertText(translation)
            return .applied(TranslationApplied(
                kind: .selection, original: selected, translation: translation, trailing: "",
                document: snapshot.document, after: target.documentContextAfterInput ?? "", cursorBack: 0, engine: engine
            ))
        case .draft(let draft):
            let afterUnits = snapshot.after.utf16.count
            if afterUnits > 0 {
                target.adjustTextPosition(byCharacterOffset: afterUnits)
                let moved = TranslationFieldSnapshot(target)
                guard moved.after.isEmpty, moved.before == draft else {
                    // The cursor didn't land at the draft's end: put it back, change nothing.
                    target.adjustTextPosition(byCharacterOffset: -afterUnits)
                    return .partial
                }
            }
            for _ in 0..<draft.count { target.deleteBackward() }
            // Whatever is still before the cursor, or anywhere in the field (a host that shows
            // only the cursor's paragraph), is draft the field didn't show: the English goes back
            // exactly as it was, cursor and all.
            guard (target.documentContextBeforeInput ?? "").isEmpty, !target.hasText else {
                target.insertText(draft)
                if afterUnits > 0 { target.adjustTextPosition(byCharacterOffset: -afterUnits) }
                return .partial
            }
            target.insertText(translation)
            // A field that refuses the Chinese is left empty: the English goes back.
            guard !translation.isEmpty, target.hasText else {
                target.insertText(draft)
                if afterUnits > 0 { target.adjustTextPosition(byCharacterOffset: -afterUnits) }
                return .rejected
            }
            return .applied(TranslationApplied(
                kind: .draft, original: draft, translation: translation, trailing: "",
                document: snapshot.document, after: "", cursorBack: afterUnits, engine: engine
            ))
        case .empty, .compose:
            return .fieldChanged
        }
    }

    /// Puts `translation` in place of a dictation the keys just typed (`inserted`, between
    /// `before` and `after`), only while it's still right before the cursor in the same field.
    static func applyToDictation(
        _ translation: String,
        inserted: String,
        before: String,
        after: String,
        document: UUID?,
        engine: TranslationEngine,
        target: KeyboardTextTarget
    ) -> TranslationApplied? {
        let now = TranslationFieldSnapshot(target)
        guard now.document == document, now.selected == nil, now.after == after,
              now.before.hasSuffix(inserted) else { return nil }
        let core = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return nil }
        let trailing = String(inserted.reversed().prefix(while: \.isWhitespace).reversed())
        for _ in 0..<(core.count + trailing.count) { target.deleteBackward() }
        target.insertText(translation + trailing)
        return TranslationApplied(
            kind: .dictation, original: core, translation: translation, trailing: trailing,
            document: document, after: after, cursorBack: 0, engine: engine
        )
    }

    /// Whether Undo can take `applied` back now: the same named field, nothing selected, the
    /// translation right before the cursor, and the text after it as it went in.
    static func canUndo(_ applied: TranslationApplied, target: KeyboardTextTarget) -> Bool {
        let now = TranslationFieldSnapshot(target)
        guard let document = applied.document, now.document == document, now.selected == nil else { return false }
        return now.before.hasSuffix(applied.translation + applied.trailing) && now.after == applied.after
    }

    /// Replaces the translation with the English it replaced. Returns whether it did.
    @discardableResult
    static func undo(_ applied: TranslationApplied, target: KeyboardTextTarget) -> Bool {
        guard canUndo(applied, target: target) else { return false }
        for _ in 0..<(applied.translation + applied.trailing).count { target.deleteBackward() }
        target.insertText(applied.original + applied.trailing)
        if applied.cursorBack > 0 { target.adjustTextPosition(byCharacterOffset: -applied.cursorBack) }
        return true
    }
}
