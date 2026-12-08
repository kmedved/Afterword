import UIKit
import AfterwordCore

// Hex keyboard features Afterword leaves out, kept as inert hooks so Hex's call sites compile
// unchanged and later syncs stay mechanical:
// - In-keyboard Parakeet's download notice (Afterword's keyboard dictates with Apple Speech or
//   hands off to the app's warm session).
// - Live translation and its strip notice.
// - Multi-language input-mode signals: Afterword's keyboard types English only
//   (`syncLanguage`).
extension FullKeyboardView {
    var modelNotice: KeyboardStripNotice? { nil }
    func hideModelNotice() {}
    var translationNotice: KeyboardStripNotice? { nil }
    func refreshLanguageSignals() {}
}
