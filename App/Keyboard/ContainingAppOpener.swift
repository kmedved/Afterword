import UIKit

/// Opens an `afterword://keyboard/...` URL from the keyboard extension. Adapted from MIT-licensed
/// anomalyco/hex `ContainingAppOpener` (see THIRD_PARTY_NOTICES.md).
///
/// Keyboard extensions get no working URL opener: SwiftUI `Link`, the `openURL` environment
/// action, and `extensionContext.open` do nothing in a keyboard. The extension process still has
/// a `UIApplication` at the end of its responder chain, and its
/// `openURL:options:completionHandler:` works. That method is unavailable to extensions at
/// compile time, so it is called through the Objective-C runtime.
@MainActor
enum ContainingAppOpener {
    private typealias Completion = @convention(block) (Bool) -> Void
    private typealias OpenFunction = @convention(c) (
        AnyObject, Selector, NSURL, NSDictionary, Completion?
    ) -> Void

    /// Asks iOS to open `url`. Returns false when there's no opener at all; `completion` then
    /// reports (on the main actor) whether iOS actually opened it, since it can still decline.
    @discardableResult
    static func open(_ url: URL, from responder: UIResponder, completion: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard let application = application(from: responder),
              application.responds(to: selector) else {
            return false
        }
        let implementation = application.method(for: selector)
        let open = unsafeBitCast(implementation, to: OpenFunction.self)
        let handler = makeCompletion(completion)
        open(application, selector, url as NSURL, NSDictionary(), handler)
        return true
    }

    /// Built outside `@MainActor` so Swift 6 emits no main-actor executor check if iOS calls the
    /// ObjC completion block on a background queue.
    private nonisolated static func makeCompletion(
        _ completion: (@MainActor (Bool) -> Void)?
    ) -> Completion {
        { opened in
            Task { @MainActor in completion?(opened) }
        }
    }

    private static func application(from responder: UIResponder) -> UIResponder? {
        var current: UIResponder? = responder
        while let candidate = current {
            if candidate.isKind(of: UIApplication.self) {
                return candidate
            }
            current = candidate.next
        }
        // Before the keyboard's view is in a window its chain ends early; the extension's
        // application object is still reachable by key-value coding.
        return (UIApplication.self as AnyObject).value(forKey: "sharedApplication") as? UIResponder
    }
}
