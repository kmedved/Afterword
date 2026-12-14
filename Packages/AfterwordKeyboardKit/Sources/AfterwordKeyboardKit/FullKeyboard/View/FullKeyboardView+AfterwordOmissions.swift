import UIKit
import AfterwordCore

// Hex keyboard features Afterword leaves out, kept as inert hooks so Hex's call sites compile
// unchanged and later syncs stay mechanical:
// - In-keyboard Parakeet's download notice (Afterword's keyboard dictates with Apple Speech or
//   hands off to the app's warm session).
// - Hex's sticky "Translate what I say" dictation mode (Afterword's 中 key translates on one tap
//   or one hold instead; its notice is `translationNotice` in FullKeyboardView+Translation).
// - Multi-language input-mode signals: Afterword's keyboard types English only
//   (`syncLanguage`).
extension FullKeyboardView {
    var modelNotice: KeyboardStripNotice? { nil }
    func hideModelNotice() {}
    func refreshLanguageSignals() {}
}
