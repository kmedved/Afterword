import UIKit
import AfterwordCore

/// Touch bookkeeping that is no key's own: dropping a selection's finger, and dropping every
/// finger when the keyboard goes away or the field changes under it.
@MainActor
extension FullKeyboardEngine {
    func cancelAllTouches() {
        let hadTouches = !touches.isEmpty || activeAccentMenu != nil || isSwiping
        touches.removeAll()
        touchOrder.removeAll()
        isSwiping = false
        swipePreview = nil
        activeAccentMenu = nil
        activeAccentTouchID = nil
        if shift.isHeld {
            shift.shiftUp()
            logState("cancel")
        }
        if hadTouches { onChange?() }
    }
}
