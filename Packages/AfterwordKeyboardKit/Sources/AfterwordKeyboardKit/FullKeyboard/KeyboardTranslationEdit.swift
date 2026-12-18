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
    /// At least `KeyboardTranslationEdit.maxInPlaceCharacters`: maybe past what the host shows.
    case long
    /// The field showed less than the whole draft when it was replaced (found out and undone).
    case partial
    /// A selection of several sentences or lines: hosts can report it with parts missing (a
    /// three-sentence selection came back without its middle sentence, CBT-16), and typing over a
    /// selection deletes all of it, so it's never replaced in place.
    case severalSentences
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
    /// Hosts report a window of about 300 characters before the cursor (Messages and a native
    /// editor, iOS 27.2 simulator, CBT-16), so a draft showing this much or more may be longer
    /// than what shows: it goes to the compose bar (where selecting it and tapping 中 translates
    /// exactly the selection) rather than risk replacing only the part shown.
    static let maxInPlaceCharacters = 280

    static func plan(_ snapshot: TranslationFieldSnapshot) -> TranslationSourcePlan {
        // Any selection is the source, even only spaces (then there's nothing to translate):
        // the draft around a selection is never read as the whole field. Typing over a selection
        // deletes all of it, so it's replaced in place only when it's one sentence on one line,
        // the shape hosts report whole.
        if let selected = snapshot.selected {
            return spansSeveralSentences(selected) ? .compose(.severalSentences) : .selection(selected)
        }
        let draft = snapshot.before + snapshot.after
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        if draft.contains(where: \.isNewline) { return .compose(.multiLine) }
        if draft.count >= maxInPlaceCharacters { return .compose(.long) }
        return .draft(draft)
    }

    /// Whether `text` holds more than one sentence or line: a line break, or a sentence's end
    /// (. ! ? … or their Chinese forms, maybe closed by a quote or bracket) followed by space and more.
    static func spansSeveralSentences(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(where: \.isNewline) { return true }
        return trimmed.range(of: #"[.!?…。！？]+["'”’)\]）」]*\s+\S"#, options: .regularExpression) != nil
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
            switch beginDraftReplace(draft, snapshot: snapshot, target: target) {
            case .deleted(let pending):
                return finishDraftReplace(pending, translation: translation, engine: engine, target: target)
            case .fieldChanged:
                return .fieldChanged
            case .partial:
                return .partial
            }
        case .empty, .compose:
            return .fieldChanged
        }
    }

    /// A draft deleted for its translation, kept to put the English back exactly.
    struct PendingDraft: Equatable {
        let draft: String
        /// UTF-16 units after the cursor when it was read (where the cursor goes back).
        let afterUnits: Int
        let document: UUID?
    }

    enum DraftDeletion: Equatable {
        case deleted(PendingDraft)
        case fieldChanged
        case partial
    }

    /// The first half of replacing a draft: only if the field still shows `snapshot`, the
    /// cursor goes to the draft's end and the draft is deleted. Anything still showing then is
    /// draft the field didn't show, and the English goes straight back.
    static func beginDraftReplace(_ draft: String, snapshot: TranslationFieldSnapshot, target: KeyboardTextTarget) -> DraftDeletion {
        guard TranslationFieldSnapshot(target) == snapshot else { return .fieldChanged }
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
        let pending = PendingDraft(draft: draft, afterUnits: afterUnits, document: snapshot.document)
        guard fieldLooksEmpty(target) else {
            restoreDraft(pending, target: target)
            return .partial
        }
        return .deleted(pending)
    }

    /// The second half, once the field has had its say: text still before the cursor or
    /// anywhere in the field (a host that showed only a paragraph or a window of the draft) puts
    /// the English back; otherwise the Chinese goes in, and a field that refuses it gets the
    /// English back too.
    static func finishDraftReplace(
        _ pending: PendingDraft, translation: String, engine: TranslationEngine, target: KeyboardTextTarget
    ) -> ApplyResult {
        guard fieldLooksEmpty(target) else {
            restoreDraft(pending, target: target)
            return .partial
        }
        target.insertText(translation)
        guard !translation.isEmpty, target.hasText else {
            restoreDraft(pending, target: target)
            return .rejected
        }
        return .applied(TranslationApplied(
            kind: .draft, original: pending.draft, translation: translation, trailing: "",
            document: pending.document, after: "", cursorBack: pending.afterUnits, engine: engine
        ))
    }

    /// The English back exactly as it was, cursor and all.
    static func restoreDraft(_ pending: PendingDraft, target: KeyboardTextTarget) {
        target.insertText(pending.draft)
        if pending.afterUnits > 0 { target.adjustTextPosition(byCharacterOffset: -pending.afterUnits) }
    }

    static func fieldLooksEmpty(_ target: KeyboardTextTarget) -> Bool {
        (target.documentContextBeforeInput ?? "").isEmpty && (target.documentContextAfterInput ?? "").isEmpty && !target.hasText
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
        // A field that refused the Chinese gets the English back, and the caller offers Insert.
        guard TranslationFieldSnapshot(target).before.hasSuffix(translation + trailing) else {
            target.insertText(core + trailing)
            return nil
        }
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
        // Nothing to put back (an Insert offer's English never left the field): deletions only,
        // as Undo dictation does. An empty insertText made Messages bring the deleted Chinese
        // back when the conversation reopened (CBT-16, eighth simulator review).
        let restored = applied.original + applied.trailing
        if !restored.isEmpty { target.insertText(restored) }
        if applied.cursorBack > 0 { target.adjustTextPosition(byCharacterOffset: -applied.cursorBack) }
        return true
    }
}
