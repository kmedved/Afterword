import Foundation

/// The keyboard's bundled English typing resources (`Bundle.module`), the same inside the
/// keyboard extension, the containing app's Keyboard Sandbox, and unit tests.
public enum KeyboardKitResources {
    public static var bundle: Bundle { Bundle.module }

    public static func url(forResource name: String, withExtension ext: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: ext)
    }
}
