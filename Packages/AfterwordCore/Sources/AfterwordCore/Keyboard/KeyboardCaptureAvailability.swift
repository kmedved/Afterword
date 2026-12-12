import Foundation

/// What the keyboard's capture page found WebKit able to do, from its one-line probe as it loads
/// (adapted from anomalyco/hex #3765, MIT): `getUserMedia` for the microphone and an
/// `AudioContext` to read the samples. iOS Lockdown Mode turns both off, and a keyboard
/// extension has no API that says so.
public struct KeyboardWebCaptureCapability: Equatable, Sendable {
    public let hasGetUserMedia: Bool
    public let hasAudioContext: Bool

    public init(hasGetUserMedia: Bool, hasAudioContext: Bool) {
        self.hasGetUserMedia = hasGetUserMedia
        self.hasAudioContext = hasAudioContext
    }

    /// Lockdown Mode's signature: WebKit's microphone or its audio is gone, so in-keyboard
    /// dictation can't record anything.
    public var isUnavailable: Bool { !hasGetUserMedia || !hasAudioContext }

    public static let available = KeyboardWebCaptureCapability(hasGetUserMedia: true, hasAudioContext: true)
}

/// Whether the keyboard's WebKit page can open the microphone at all, kept in the App Group
/// between keyboards. Each page load posts its `KeyboardWebCaptureCapability`, so the Dictate key
/// can say why it can't dictate here and hand the dictation to Afterword, where `AVAudioEngine`
/// still records, instead of failing through the capture's error path. A verdict recorded on
/// another iOS version is ignored: an update may lift or add the restriction.
public struct KeyboardCaptureAvailability {
    public static let availableKey = "keyboard.webCaptureAvailable"
    public static let checkedOnKey = "keyboard.webCaptureCheckedOn"
    /// The strip's line while the verdict stands.
    public static let lockdownLine = "Lockdown Mode blocks dictation in the keyboard"

    private let defaults: UserDefaults?

    /// `defaults` should be the App Group's; without one nothing is kept, and the keyboard never
    /// assumes Lockdown Mode.
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    /// The page found WebKit's microphone or its audio missing, on this iOS version.
    public var isUnavailable: Bool { isUnavailable(osVersion: Self.osVersion) }

    func isUnavailable(osVersion: String) -> Bool {
        guard defaults?.string(forKey: Self.checkedOnKey) == osVersion,
              let available = defaults?.object(forKey: Self.availableKey) as? Bool
        else { return false }
        return !available
    }

    /// Keeps the page's answer for the next dictation tap and the next keyboard. Returns whether
    /// it changed what `isUnavailable` says.
    @discardableResult
    public func record(_ capability: KeyboardWebCaptureCapability, osVersion: String = Self.osVersion) -> Bool {
        let wasUnavailable = isUnavailable(osVersion: osVersion)
        defaults?.set(!capability.isUnavailable, forKey: Self.availableKey)
        defaults?.set(osVersion, forKey: Self.checkedOnKey)
        return wasUnavailable != isUnavailable(osVersion: osVersion)
    }

    public func forget() {
        defaults?.removeObject(forKey: Self.availableKey)
        defaults?.removeObject(forKey: Self.checkedOnKey)
    }

    /// The running system, as stamped with each verdict.
    public static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}
