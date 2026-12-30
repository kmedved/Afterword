import AfterwordCore
import UIKit

/// Whether the keys type into Afterword's Private section now (`KeyboardBridge.isPrivateField`): nothing typed or
/// dictated there is learned, kept or sent. Asked again before each write, since the section can close while the
/// keyboard stays up.
@MainActor
public enum KeyboardPrivateField {
    /// Tests set it without the App Group.
    static var override: Bool?
    private static let bridge = KeyboardKitStorage.bridge

    public static var isOn: Bool { override ?? bridge?.isPrivateField() ?? false }
}

/// The one privacy check for anything the keyboard keeps about what was written: opt-in
/// diagnostics, and personal-build training capture. It runs before anything is kept and
/// again when a dictation is finished.
///
/// A field qualifies only when its traits are known and it holds ordinary prose: not secure,
/// not literal (`KeyboardFieldPolicy.keepsTextLiteral`), nothing dictation cleanup leaves as
/// heard (`blocksTextCleanup`: number and phone pads), and no content type the typing journal
/// refuses (credentials, contact handles, every postal-address and payment-card field). Personal
/// builds also take search boxes and terminal-like fields (`opensSearchAndTerminals`);
/// distribution builds refuse those, and any search or Go return key. Never in the Private section.
@MainActor
public enum KeyboardCapturePolicy {
    /// Return keys of search boxes and address bars.
    static let searchReturnKeys = KeyboardFieldPolicy.searchReturnKeys.union([.go])

    /// Whether anything typed or dictated in a field with these traits may be kept. Unknown
    /// traits (nil) never qualify.
    public static func allowsCapture(
        _ traits: KeyboardFieldTraits?, opensSearchAndTerminals: Bool = KeyboardFieldPolicy.opensSearchAndTerminals
    ) -> Bool {
        guard let traits, !KeyboardPrivateField.isOn else { return false }
        if traits.isSecureTextEntry == true { return false }
        if KeyboardFieldPolicy.blocksTextCleanup(traits, opensSearchAndTerminals: opensSearchAndTerminals) { return false }
        if let content = traits.textContentType, TypingJournal.blockedContentTypes.contains(content) { return false }
        if !opensSearchAndTerminals, let returnKey = traits.returnKeyType, searchReturnKeys.contains(returnKey) { return false }
        return true
    }

    /// Voice Edit Mode rewrites a selection only in ordinary text, in every build: a rewrite may hold
    /// line breaks, and a terminal's selection is its scrollback.
    public static func allowsEdit(_ traits: KeyboardFieldTraits) -> Bool {
        allowsCapture(traits, opensSearchAndTerminals: false)
    }

    /// A typed dictation is kept only if it went into the same field it was started in: the same
    /// (known) document and the same traits, both allowed.
    public static func allowsFinishedCapture(
        started: KeyboardFieldTraits?, startedIn startDocument: UUID?,
        finished: KeyboardFieldTraits?, finishedIn finishDocument: UUID?
    ) -> Bool {
        guard allowsCapture(started), allowsCapture(finished), started == finished,
              let startDocument else { return false }
        return startDocument == finishDocument
    }
}

extension KeyboardFieldTraits {
    /// The traits of the field the keys type into.
    @MainActor
    init(target: KeyboardTextTarget) {
        self.init(
            keyboardType: target.keyboardType,
            textContentType: target.textContentType,
            isSecureTextEntry: target.isSecureTextEntry,
            autocorrectionType: target.autocorrectionType,
            autocapitalizationType: target.autocapitalizationType,
            returnKeyType: target.returnKeyType
        )
    }
}
