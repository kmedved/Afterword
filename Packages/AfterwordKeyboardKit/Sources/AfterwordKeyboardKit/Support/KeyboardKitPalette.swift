import SwiftUI
import UIKit

/// Afterword's accent colours, matching the iPhone app (`iPhoneRootView`): teal for the Afterword
/// key's warm core and actions, crimson for recording.
public enum KeyboardKitPalette {
    public static let accent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.34, green: 0.85, blue: 0.80, alpha: 1.0)
            : UIColor(red: 0.03, green: 0.45, blue: 0.42, alpha: 1.0)
    }
    public static let accentFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.07, green: 0.50, blue: 0.47, alpha: 1.0)
            : UIColor(red: 0.03, green: 0.46, blue: 0.43, alpha: 1.0)
    }
    public static let recording = UIColor(red: 0.78, green: 0.14, blue: 0.20, alpha: 1.0)

    public static var accentColor: Color { Color(uiColor: accent) }
    public static var accentFillColor: Color { Color(uiColor: accentFill) }
    public static var recordingColor: Color { Color(uiColor: recording) }
}
