import Foundation

/// The record zones Afterword keeps in the user's private CloudKit database. Large files have zones of their own, so that
/// an iPhone can follow everything else without ever downloading them (Invariant 3). What happens to the Private section's
/// zones says nothing about the open library's, and the other way round.
public enum CloudZone: String, CaseIterable, Sendable {
    /// Recordings, transcripts, summaries, notes and dictation settings.
    case library = "Library"
    /// Recordings' audio and files attached to notes.
    case audio = "Audio"
    /// The Private section, sealed.
    case privateItems = "Private"
    /// The Private section's audio and attached files, sealed.
    case privateAssets = "PrivateAssets"

    public var isPrivate: Bool { self == .privateItems || self == .privateAssets }
    public var holdsLargeFiles: Bool { self == .audio || self == .privateAssets }

    /// What a device fetches by itself. An iPhone downloads a large file only when it is opened.
    public static func fetched(byPhone isPhone: Bool) -> [CloudZone] { allCases.filter { !isPhone || !$0.holdsLargeFiles } }
}
