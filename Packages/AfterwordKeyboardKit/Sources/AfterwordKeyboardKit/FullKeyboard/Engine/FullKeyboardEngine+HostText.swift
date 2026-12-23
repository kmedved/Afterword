import Foundation
import UIKit

/// The text field the keys type into. `UITextDocumentProxy` in the keyboard; a fake in tests.
@MainActor
protocol KeyboardTextTarget: AnyObject {
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    var hasText: Bool { get }
    var autocapitalizationType: UITextAutocapitalizationType? { get }
    var autocorrectionType: UITextAutocorrectionType? { get }
    var keyboardType: UIKeyboardType? { get }
    var returnKeyType: UIReturnKeyType? { get }
    var enablesReturnKeyAutomatically: Bool? { get }
    var textContentType: UITextContentType? { get }
    var isSecureTextEntry: Bool? { get }
    var smartQuotesType: UITextSmartQuotesType? { get }
    var smartDashesType: UITextSmartDashesType? { get }
    var selectedText: String? { get }
    /// `UITextDocumentProxy.documentIdentifier`: the field, where UIKit names it.
    var documentIdentifier: UUID? { get }
    func insertText(_ text: String)
    func deleteBackward()
    func adjustTextPosition(byCharacterOffset offset: Int)
}

extension KeyboardTextTarget {
    var autocorrectionType: UITextAutocorrectionType? { .default }
    var enablesReturnKeyAutomatically: Bool? { false }
    var textContentType: UITextContentType? { nil }
    var isSecureTextEntry: Bool? { nil }
    var selectedText: String? { nil }
    var documentIdentifier: UUID? { nil }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}

public extension UITextDocumentProxy {
    /// Reads `documentIdentifier` without trapping when UIKit's Objective-C proxy returns `nil`
    /// despite its nonnull header annotation (observed on iOS 27.3 during `viewDidLoad()`, where
    /// direct `.documentIdentifier` access calls `UUID._unconditionallyBridgeFromObjectiveC(nil)`).
    @MainActor
    var safeDocumentIdentifier: UUID? {
        let selector = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard responds(to: selector) else { return nil }
        return perform(selector)?.takeUnretainedValue() as? UUID
    }
}

@MainActor
final class DocumentProxyTextTarget: KeyboardTextTarget {
    let proxy: () -> UITextDocumentProxy?

    init(_ proxy: @escaping () -> UITextDocumentProxy?) {
        self.proxy = proxy
    }

    var documentContextBeforeInput: String? { proxy()?.documentContextBeforeInput }
    var hasText: Bool { proxy()?.hasText ?? false }
    var autocapitalizationType: UITextAutocapitalizationType? { proxy()?.autocapitalizationType }
    var autocorrectionType: UITextAutocorrectionType? { proxy()?.autocorrectionType }
    var keyboardType: UIKeyboardType? { proxy()?.keyboardType }
    var returnKeyType: UIReturnKeyType? { proxy()?.returnKeyType }
    var enablesReturnKeyAutomatically: Bool? { proxy()?.enablesReturnKeyAutomatically }
    var textContentType: UITextContentType? { proxy()?.textContentType ?? nil }
    var isSecureTextEntry: Bool? { proxy()?.isSecureTextEntry }
    var selectedText: String? { proxy()?.selectedText }
    var documentIdentifier: UUID? { proxy()?.safeDocumentIdentifier }
    func insertText(_ text: String) { proxy()?.insertText(text) }
    func deleteBackward() { proxy()?.deleteBackward() }
    func adjustTextPosition(byCharacterOffset offset: Int) { proxy()?.adjustTextPosition(byCharacterOffset: offset) }
}

/// Unified shadow tracker (`HostShadowText`) around Afterword's own `insertText` and `deleteBackward`
/// calls. UIKit delivers `UIInputViewController.textDidChange` asynchronously after Afterword's own
/// edits, and WebView / Spotlight proxies can lag behind by one or more edits (even reporting
/// `hasText == false` or `nil` right after the first character). `HostShadowText` distinguishes
/// Afterword's own edit echoes (`isOwnEditEcho`) and lagging reports (`hostIsBehind` / `typingContext`)
/// from genuine external edits, selections, field clears, and cursor moves.
@MainActor
extension FullKeyboardEngine {
    /// How long Afterword trusts `hostShadow` while a lagging proxy has not yet caught up to `expected`.
    static let typingContextLifetime: TimeInterval = 0.5

    /// Shadow record of Afterword's most recent edit (`insertText` or `deleteBackward`).
    struct HostShadowText {
        /// What the host reported before Afterword's edit went in.
        var reported: String?
        /// What Afterword expects `textBefore` (`SmartPunctuation.plain`) to equal once caught up.
        var expected: String
        /// The last rendered character before the cursor (preserving curly quotes for `smartened`).
        var rawLast: Character?
        /// The text after the cursor when Afterword's edit went in.
        var after: String?
        /// The host document identifier when Afterword's edit went in.
        var document: UUID?
        /// Deadline past which a lagging host is no longer assumed to be catching up.
        var until: TimeInterval
        /// What the edits before this one left, until their own deadlines: a host more than one
        /// edit behind may report any of them.
        var earlier: [(text: String, until: TimeInterval)] = []
        /// Whether `target.hasText` has been observed as `true` after this edit (distinguishes a
        /// lagging empty-field proxy whose `hasText` stays `false` from a field cleared on Send).
        var sawHasText: Bool
        /// Whether `textDidChange` already observed the caught-up `expected` text.
        var sawExpected = false
        /// Whether `didEdit()` has already refreshed auto-capitalization and suggestions for `expected`.
        var refreshedSuggestions = false
    }

    /// Runs a single- or multi-step `target` mutation while fencing synchronous re-entrant
    /// `textDidChange` callbacks so intermediate `deleteBackward` steps never look external.
    @discardableResult
    func withOwnEdit<T>(_ body: () -> T) -> T {
        ownEditDepth += 1
        defer {
            ownEditDepth -= 1
            // Afterword: Training Capture reads what the field holds once the edit is in.
            if ownEditDepth == 0 { typingLog?.ownEditApplied() }
        }
        return body()
    }

    /// Whether the host's `reported` is of `text`: all of it, or its end, from a host that shows only the last
    /// few hundred characters. Fewer than 64 could end any text.
    func isReport(_ reported: String?, of text: String) -> Bool {
        guard let reported else { return false }
        return reported == text || reported.count >= 64 && text.hasSuffix(reported)
    }

    /// Whether the host proxy is still behind Afterword's most recent edit.
    var hostIsBehind: Bool {
        guard let shadow = hostShadow, !shadow.sawExpected, clock() <= shadow.until,
              (target.selectedText ?? "").isEmpty,
              target.documentContextAfterInput == shadow.after,
              shadow.document == nil || target.documentIdentifier == nil || target.documentIdentifier == shadow.document
        else { return false }
        if !target.hasText {
            // Honor `hostShadow` when `reported == nil` even if `hasText == false` (lagging
            // WKWebView / Spotlight empty-field proxies), while treating a field that already had
            // text and dropped back to `!hasText` (Send) as cleared.
            guard !shadow.sawHasText, shadow.reported == nil, !shadow.expected.isEmpty else {
                return false
            }
        }
        guard let reported = textBefore else { return !shadow.expected.isEmpty }
        if isReport(reported, of: shadow.expected) { return false }
        let now = clock()
        if reported == shadow.reported || shadow.earlier.contains(where: { $0.until >= now && isReport(reported, of: $0.text) }) { return true }
        let baseCount = shadow.reported?.count ?? 0
        if shadow.expected.count >= baseCount {
            return reported.count >= baseCount && shadow.expected.hasPrefix(reported)
        } else {
            return reported.count <= baseCount
                && (shadow.reported?.hasPrefix(reported) ?? false)
                && reported.hasPrefix(shadow.expected)
        }
    }

    /// Whether `target.documentContextBeforeInput` has not yet caught up to Afterword's own recent edit.
    var isHostLagging: Bool {
        guard let shadow = hostShadow, clock() <= shadow.until else { return false }
        return !isReport(textBefore, of: shadow.expected)
    }

    /// Whether a `textDidChange()` notification is the host echoing (or still catching up to)
    /// Afterword's own `insertText` / `deleteBackward`, rather than an external edit, selection, clear,
    /// or cursor movement.
    var isOwnEditEcho: Bool {
        if ownEditDepth > 0 { return true }
        guard let shadow = hostShadow,
              (target.selectedText ?? "").isEmpty,
              target.documentContextAfterInput == shadow.after,
              shadow.document == nil || target.documentIdentifier == nil || target.documentIdentifier == shadow.document
        else { return false }
        if hostIsBehind { return true }
        guard clock() <= shadow.until || shadow.sawExpected else { return false }
        if shadow.expected.isEmpty {
            return !target.hasText || (textBefore ?? "").isEmpty
        }
        guard target.hasText, let reported = textBefore, !reported.isEmpty else { return false }
        // The whole of it, or its end: a host that shows only the last few hundred characters
        // drops the front of a long text as it grows. Once it has shown the edit, a short end is someone else's.
        return isReport(reported, of: shadow.expected) || !shadow.sawExpected && shadow.expected.hasSuffix(reported)
    }

    /// The text before the cursor as word boundaries, suggestions, and casing read it: the host's,
    /// unless the proxy still lags Afterword's recent edit, then what Afterword wrote.
    var typingContext: String? {
        guard hostIsBehind, let shadow = hostShadow else { return textBefore }
        return shadow.expected
    }

    /// The character right before the cursor with curly quotes preserved: from `hostShadow` while
    /// the proxy lags `insertText`, else from `target.documentContextBeforeInput`.
    var rawLastCharacterBeforeCursor: Character? {
        if hostIsBehind, let shadow = hostShadow {
            return shadow.rawLast
        }
        return target.documentContextBeforeInput?.last
    }

    /// Records what Afterword's own insert of `inserted` after `before` leaves before the cursor.
    func rememberTypingContext(before: String?, inserted: String) {
        let plainInserted = SmartPunctuation.plain(inserted)
        let expected = (before ?? "") + plainInserted
        let rawLast: Character? = if !inserted.isEmpty {
            inserted.last
        } else if before == nil || before?.isEmpty == true {
            nil
        } else {
            rawLastCharacterBeforeCursor ?? before?.last
        }
        remember(expected, rawLast: rawLast)
    }

    /// Records what Afterword's own `deleteBackward()` of `count` characters from `before` leaves.
    func rememberShadowDelete(before: String?, count: Int) {
        let remaining = String((before ?? "").dropLast(max(0, count)))
        remember(remaining, rawLast: remaining.last)
    }

    private func remember(_ expected: String, rawLast: Character?) {
        let now = clock()
        var earlier: [(text: String, until: TimeInterval)] = []
        if let last = hostShadow, !last.sawExpected {
            earlier = last.earlier.filter { $0.until >= now }
            earlier += [last.reported, last.expected].compactMap { text in text.map { ($0, last.until) } }
        }
        hostShadow = HostShadowText(
            reported: textBefore,
            expected: expected,
            rawLast: rawLast,
            after: target.documentContextAfterInput,
            document: target.documentIdentifier,
            until: now + Self.typingContextLifetime,
            earlier: earlier,
            sawHasText: false
        )
    }

    /// Marks that Afterword's own edit and its synchronous `didEdit()` pass have completed.
    func noteOwnEditCompleted() {
        if target.hasText {
            hostShadow?.sawHasText = true
        }
        hostShadow?.after = target.documentContextAfterInput
        if let current = target.documentIdentifier {
            hostShadow?.document = current
        }
        hostShadow?.refreshedSuggestions = true
    }

    /// Clears shadow state when moving the cursor or handing control to an external path.
    func forgetTypingContext() {
        hostShadow = nil
    }

    /// Marks `hostShadow` settled once the host catches up, keeping it so duplicate UIKit
    /// `textDidChange()` notifications for the same report remain recognized as echoes.
    func settleTypingContext() {
        guard hostShadow != nil, !hostIsBehind else { return }
        if target.hasText { hostShadow?.sawHasText = true }
        hostShadow?.sawExpected = true
        hostShadow?.expected = textBefore ?? ""
    }
}
