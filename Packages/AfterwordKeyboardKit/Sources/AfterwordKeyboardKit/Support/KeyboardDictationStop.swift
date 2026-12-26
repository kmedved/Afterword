import AfterwordCore

/// The values the keyboard needs after Stop, when its controller may already be gone.
public struct KeyboardDictationStop: Sendable {
    public let preferences: KeyboardPreferences
    public let at: ContinuousClock.Instant

    public init(preferences: () -> KeyboardPreferences) {
        self.preferences = preferences()
        self.at = .now
    }
}
