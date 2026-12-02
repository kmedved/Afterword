import Combine
import UIKit

/// A plain text buffer the keyboard can type into outside a keyboard extension: the iPhone
/// app's Keyboard Sandbox binds one to the live keys so you can try typing, swipe, autocorrect
/// and dictation without switching keyboards. The cursor is a character offset into `text`.
@MainActor
public final class KeyboardTextBuffer: ObservableObject {
    @Published public private(set) var text: String
    @Published public private(set) var cursor: Int
    /// The text changed from outside the keys (`replace(with:)`); the host re-reads its context.
    var onExternalChange: (() -> Void)?
    /// The buffer's field identity, as `UITextDocumentProxy.documentIdentifier` names a field:
    /// always named (stable for the buffer's life), so the Sandbox's dictation Undo works.
    public internal(set) var documentIdentifier: UUID? = UUID()

    public init(text: String = "") {
        self.text = text
        cursor = text.count
    }

    /// Replaces the whole buffer (the Sandbox's Clear) and puts the cursor at the end.
    public func replace(with newText: String) {
        text = newText
        cursor = newText.count
        onExternalChange?()
    }

    private var cursorIndex: String.Index {
        text.index(text.startIndex, offsetBy: min(max(0, cursor), text.count))
    }
}

extension KeyboardTextBuffer: KeyboardTextTarget {
    var documentContextBeforeInput: String? { String(text[..<cursorIndex]) }
    var documentContextAfterInput: String? { String(text[cursorIndex...]) }
    var hasText: Bool { !text.isEmpty }
    var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
    var autocorrectionType: UITextAutocorrectionType? { .default }
    var keyboardType: UIKeyboardType? { .default }
    var returnKeyType: UIReturnKeyType? { .default }
    var keyboardAppearance: UIKeyboardAppearance? { .default }
    var smartQuotesType: UITextSmartQuotesType? { .default }
    var smartDashesType: UITextSmartDashesType? { .default }

    func insertText(_ inserted: String) {
        let index = cursorIndex
        let boundary = text[..<index].utf16.count + inserted.utf16.count
        text.insert(contentsOf: inserted, at: index)
        // A combining mark ("\u{0301}") or joiner merges with its neighbor into one character,
        // so the cursor moves by the actual character delta, never by `inserted.count`.
        cursor = Self.characterOffset(in: text, utf16Offset: boundary)
    }

    func deleteBackward() {
        guard cursor > 0, !text.isEmpty else { return }
        let end = cursorIndex
        guard end > text.startIndex else { return }
        let start = text.index(before: end)
        let boundary = text[..<start].utf16.count
        text.removeSubrange(start..<end)
        cursor = Self.characterOffset(in: text, utf16Offset: boundary)
    }

    /// The character offset at UTF-16 offset `utf16Offset` in `text`, clamped to the text. An
    /// offset inside a character (two pieces merged into one grapheme) lands after it.
    static func characterOffset(in text: String, utf16Offset: Int) -> Int {
        var characters = 0
        var consumed = 0
        for character in text {
            guard consumed < utf16Offset else { break }
            consumed += character.utf16.count
            characters += 1
        }
        return characters
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursor = min(max(0, cursor + offset), text.count)
    }
}
