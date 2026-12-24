import CoreGraphics
import Foundation
import UIKit

/// One touch as the key plane reads it: where it is and when, plus its contact size.
struct KeyTouchSample: Equatable, Sendable {
    var point: CGPoint
    /// `UITouch.timestamp`, seconds on the `CACurrentMediaTime` clock.
    var timestamp: TimeInterval
    var majorRadius: CGFloat = 0
}

extension KeyTouchSample {
    @MainActor
    init(_ touch: UITouch, in view: UIView) {
        point = touch.location(in: view)
        timestamp = touch.timestamp
        majorRadius = touch.majorRadius
    }
}
