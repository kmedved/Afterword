import UIKit

/// The text-field traits the keyboard can see (`UITextInputTraits`), with UIKit's optionals kept.
public struct KeyboardFieldTraits: Equatable, Sendable {
    public var keyboardType: UIKeyboardType?
    public var textContentType: UITextContentType?
    public var isSecureTextEntry: Bool?
    public var autocorrectionType: UITextAutocorrectionType?
    public var autocapitalizationType: UITextAutocapitalizationType?
    public var returnKeyType: UIReturnKeyType?

    public init(
        keyboardType: UIKeyboardType? = nil,
        textContentType: UITextContentType? = nil,
        isSecureTextEntry: Bool? = nil,
        autocorrectionType: UITextAutocorrectionType? = nil,
        autocapitalizationType: UITextAutocapitalizationType? = nil,
        returnKeyType: UIReturnKeyType? = nil
    ) {
        self.keyboardType = keyboardType
        self.textContentType = textContentType
        self.isSecureTextEntry = isSecureTextEntry
        self.autocorrectionType = autocorrectionType
        self.autocapitalizationType = autocapitalizationType
        self.returnKeyType = returnKeyType
    }

    @MainActor
    public init(_ proxy: UITextDocumentProxy) {
        self.init(
            keyboardType: proxy.keyboardType,
            textContentType: proxy.textContentType,
            isSecureTextEntry: proxy.isSecureTextEntry,
            autocorrectionType: proxy.autocorrectionType,
            autocapitalizationType: proxy.autocapitalizationType,
            returnKeyType: proxy.returnKeyType
        )
    }
}

/// Which fields the keyboard leaves exactly as typed or dictated. The keys' autocorrect and the
/// dictation cleanup both ask here, so typing and dictation never disagree about a field.
///
/// Adapted from Jex's `needsLiteralText` (github.com/joelhooks/jex, MIT, a fork of
/// anomalyco/hex): a host can leave autocorrection and capitals at Default in a credential
/// field (a web login form without `autocorrect="off"`), so the field's security and content
/// traits decide, not its autocorrection preference.
public enum KeyboardFieldPolicy {
    /// Content types whose text is an identifier or a secret, not language.
    public static let literalContentTypes: Set<UITextContentType> = [
        .username, .emailAddress, .URL, .password, .newPassword, .oneTimeCode,
        .creditCardNumber, .creditCardSecurityCode, .telephoneNumber,
    ]

    /// Return keys of search boxes. (`.go` also ends address bars, but ordinary forms use it too.)
    public static let searchReturnKeys: Set<UIReturnKeyType> = [.search, .google, .yahoo, .route]

    /// The keys type literally: no autocorrect, text replacements, automatic capitals or word
    /// suggestions, and space is only a space.
    public static func keepsTextLiteral(_ traits: KeyboardFieldTraits) -> Bool {
        if traits.isSecureTextEntry == true { return true }
        if traits.keyboardType == .emailAddress || traits.keyboardType == .URL { return true }
        return traits.textContentType.map(literalContentTypes.contains) ?? false
    }

    /// Dictation cleanup leaves the transcript as heard: every literal field, plus search
    /// boxes, number and phone pads, and terminal-like fields (autocorrection off and no
    /// automatic capitals), where any rewrite would change what was meant.
    public static func blocksTextCleanup(_ traits: KeyboardFieldTraits) -> Bool {
        if keepsTextLiteral(traits) { return true }
        switch traits.keyboardType {
        case .webSearch, .numberPad, .phonePad, .decimalPad, .asciiCapableNumberPad:
            return true
        default:
            break
        }
        if traits.autocorrectionType == .no && traits.autocapitalizationType == UITextAutocapitalizationType.none {
            return true
        }
        if let returnKey = traits.returnKeyType, searchReturnKeys.contains(returnKey) { return true }
        if traits.returnKeyType == .go && traits.autocorrectionType == .no { return true }
        return false
    }
}
