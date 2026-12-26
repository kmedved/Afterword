import Foundation

/// The cleanup settings that are the same on every device: one `Library`-zone record, the latest edit wins. API keys are
/// never in it (iCloud Keychain syncs those).
public struct DictationCloudSettings: Codable, Equatable, Sendable {
    public static let recordType = "DictationCloudSettings"
    public static let recordName = "dictation-cloud-settings"

    public var cleanupTier: DictationCleanupTier
    public var cloudModel: CloudTextModel
    public var useCloudInAutomatic: Bool
    public var sendSurroundingContext: Bool
    public var modifiedAt: Date

    public init(
        cleanupTier: DictationCleanupTier = .automatic,
        cloudModel: CloudTextModel = .gemini35FlashLite,
        useCloudInAutomatic: Bool = true,
        sendSurroundingContext: Bool = true,
        modifiedAt: Date = .distantPast
    ) {
        self.cleanupTier = cleanupTier
        self.cloudModel = cloudModel
        self.useCloudInAutomatic = useCloudInAutomatic
        self.sendSurroundingContext = sendSurroundingContext
        self.modifiedAt = modifiedAt
    }

    public func hasSameChoices(as other: DictationCloudSettings) -> Bool {
        var other = other
        other.modifiedAt = modifiedAt
        return self == other
    }
}

/// This device's copy of the shared cleanup settings, and what its own preferences last agreed with.
///
/// `base` tells an edit made here from one that arrived and isn't in the preferences yet. A device that never edited
/// them since they started to sync has no opinion: it takes on whatever another device chose, and never uploads its own.
public struct DictationCloudSettingsLedger: Codable, Equatable, Sendable {
    public private(set) var current: DictationCloudSettings?
    private var base: DictationCloudSettings?

    public init() {}

    /// Compares the preferences with what they were when last in step. Returns true for an edit made here, which now
    /// has to be uploaded.
    @discardableResult
    public mutating func reconcileLocal(_ local: DictationCloudSettings, now: Date = Date()) -> Bool {
        guard let base else {
            base = local
            return false
        }
        guard !local.hasSameChoices(as: base) else { return false }
        self.base = local
        if let current, local.hasSameChoices(as: current) { return false }
        var edited = local
        // Later than what it replaces, even if the device that made that edit has a fast clock.
        edited.modifiedAt = AfterwordJSONCoding.millisecondRounded(max(now, current?.modifiedAt.addingTimeInterval(0.001) ?? now))
        current = edited
        return true
    }

    /// Takes on a fetched record. Returns whether it won (also a tie, so both devices settle on the server's copy).
    @discardableResult
    public mutating func merge(_ remote: DictationCloudSettings) -> Bool {
        guard current.map({ remote.modifiedAt >= $0.modifiedAt }) ?? true else { return false }
        current = remote
        return true
    }

    /// A save clears the pending upload only if it acknowledges the edit still held here.
    public func acknowledgesCurrentEdit(_ saved: DictationCloudSettings) -> Bool {
        current?.modifiedAt == saved.modifiedAt
    }

    /// What the preferences still have to take on, or nil when they are in step. Ask right after `reconcileLocal`.
    public var pending: DictationCloudSettings? {
        guard let current, let base, !current.hasSameChoices(as: base) else { return nil }
        return current
    }

    /// The preferences now hold `settings`. Only once they are saved: a crash before that then applies them again.
    public mutating func didApply(_ settings: DictationCloudSettings) {
        base = settings
    }
}
