import AfterwordCore
import Foundation

/// Where the keyboard keeps what it learns and its own settings: the App Group named in the
/// host bundle's Info.plist (`AfterwordAppGroup`), shared by the keyboard extension and the
/// containing app. Without an App Group (unit tests, a missing entitlement) everything falls back
/// to nothing being stored, never to `UserDefaults.standard`.
public enum KeyboardKitStorage {
    /// The App Group identifier, or nil where the host bundle doesn't name one.
    public static let appGroup: String? = KeyboardBridge.appGroupIdentifier()

    /// The App Group's defaults, or nil without one.
    public static var defaults: UserDefaults? {
        appGroup.flatMap { UserDefaults(suiteName: $0) }
    }

    /// The App Group's container, or nil without one (or without Full Access in the keyboard).
    public static var containerURL: URL? {
        appGroup.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }

    /// The bridge shared with the containing app, or nil without an App Group.
    public static var bridge: KeyboardBridge? {
        appGroup.flatMap { KeyboardBridge(appGroup: $0) }
    }
}
