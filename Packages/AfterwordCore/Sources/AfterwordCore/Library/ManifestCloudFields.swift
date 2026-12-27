import Foundation

/// What to do with one CloudKit field when saving a manifest onto the record CloudKit last returned.
public enum CloudFieldUpdate<Value: Equatable & Sendable>: Equatable, Sendable {
    /// Leave whatever the record holds (another device may have set it).
    case keep
    case set(Value)
    case clear
}

/// Decides how manifest v3 fields go onto a `Recording` record without ever erasing data a manifest merely lacks.
///
/// A device that ran a pre-v3 build rewrote its local manifests without the v3 keys; after upgrading, its manifest
/// has no tags or origin although CloudKit does. Writing `nil` for those would wipe other devices' data. So a v3
/// field is written only when the local manifest has a value, cleared only by a newer explicit edit (tags), and
/// stripped only for tombstones.
public struct ManifestV3CloudUpdates: Equatable, Sendable {
    public var origin: CloudFieldUpdate<RecordingOrigin> = .keep
    public var recordedAt: CloudFieldUpdate<RecordedAtEvidence> = .keep
    public var tags: CloudFieldUpdate<[String]> = .keep
    public var tagsModifiedAt: CloudFieldUpdate<Date> = .keep
    public var testing: CloudFieldUpdate<Bool> = .keep
    public var testingModifiedAt: CloudFieldUpdate<Date> = .keep
    public var captureGroupID: CloudFieldUpdate<UUID> = .keep
    public var audioLayout: CloudFieldUpdate<RecordingAudioLayout> = .keep
    public var callApp: CloudFieldUpdate<String> = .keep

    /// - `storedTagsModifiedAt`: the record's current `tagsModifiedAt` (nil when it has none).
    public static func updates(for manifest: RecordingManifest, storedTagsModifiedAt: Date?) -> ManifestV3CloudUpdates {
        if manifest.isTombstoned {
            return ManifestV3CloudUpdates(
                origin: .clear, recordedAt: .clear, tags: .clear, tagsModifiedAt: .clear,
                testing: .clear, testingModifiedAt: .clear, captureGroupID: .clear, audioLayout: .clear, callApp: .clear
            )
        }
        var updates = ManifestV3CloudUpdates()
        if let origin = manifest.origin { updates.origin = .set(origin) }
        if let recordedAt = manifest.recordedAt { updates.recordedAt = .set(recordedAt) }
        if let group = manifest.captureGroupID { updates.captureGroupID = .set(group) }
        if let layout = manifest.audioLayout { updates.audioLayout = .set(layout) }
        if let app = manifest.callApp { updates.callApp = .set(app) }

        if let tags = manifest.tags {
            updates.tags = .set(tags)
            if let modified = manifest.tagsModifiedAt { updates.tagsModifiedAt = .set(modified) }
        } else if let modified = manifest.tagsModifiedAt,
                  storedTagsModifiedAt.map({ AfterwordJSONCoding.millisecondRounded(modified) > AfterwordJSONCoding.millisecondRounded($0) }) ?? true {
            // All tags removed by an edit newer than what CloudKit has.
            updates.tags = .clear
            updates.tagsModifiedAt = .set(modified)
        }

        if let testing = manifest.testing {
            updates.testing = .set(testing)
            if let modified = manifest.testingModifiedAt { updates.testingModifiedAt = .set(modified) }
        }
        return updates
    }
}

/// Selection helpers shared by the Mac library (bulk actions) and tests.
public enum LibrarySelection {
    /// The part of a selection that is actually on screen: bulk Trash / Tag / Use for testing act only on recordings
    /// the current scope, filter and search show, never on ones a search has hidden.
    public static func actionable(_ selection: Set<UUID>, visible: [UUID]) -> Set<UUID> {
        selection.intersection(visible)
    }
}

extension LibraryGrouping {
    /// The other live recordings of the same event (same `captureGroupID`), e.g. the Watch half of an iPhone capture.
    public static func pairedCaptures<Item: Sendable>(
        of manifest: RecordingManifest,
        in items: [Item],
        manifest itemManifest: (Item) -> RecordingManifest
    ) -> [Item] {
        guard let group = manifest.captureGroupID else { return [] }
        return items.filter {
            let other = itemManifest($0)
            return other.captureGroupID == group && other.id != manifest.id && other.isLive
        }
    }
}
