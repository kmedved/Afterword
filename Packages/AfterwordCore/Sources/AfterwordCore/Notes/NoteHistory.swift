import Foundation

/// A note's text as it once was.
public struct NoteVersion: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The last change to that text.
    public let date: Date
    /// When it was put aside, for the one that replaced it.
    public let keptAt: Date
    public let text: String

    public var id: String { NoteText.digest("\(date.timeIntervalSince1970) \(text)") }
}

/// What a note's manifest says of its history. It changes with the history, so sync sees one more thing that differs.
public struct NoteHistorySummary: Codable, Equatable, Hashable, Sendable {
    public let sha256: String
    public let lastKeptAt: Date
}

/// Earlier texts of a note, the oldest first, in one file beside it (`history.json`). It keeps the text only: topics, fields
/// and attachments aren't part of it.
///
/// A text is put aside when another replaces it, if it had stood for a while, if nothing was put aside for a while, or if half
/// of it goes at once. So typing for an hour adds a few versions, not thousands.
enum NoteHistory {
    static let maximumCount = 50
    static let maximumBytes = 1_000_000

    private struct File: Codable {
        var schemaVersion = 1
        let versions: [NoteVersion]
    }

    static func shouldKeep(_ note: StoredNote, replacedBy text: String, at now: Date) -> Bool {
        let last = note.manifest.history?.lastKeptAt ?? note.createdAt
        return now.timeIntervalSince(note.modifiedAt) >= 120 || now.timeIntervalSince(last) >= 600
            || (note.text.utf8.count >= 40 && text.utf8.count * 2 <= note.text.utf8.count)
    }

    static func adding(_ text: String, from date: Date, to versions: [NoteVersion], at now: Date) -> [NoteVersion] {
        guard !NoteText.isEffectivelyEmpty(text), versions.last?.text != text else { return versions }
        return merge(versions, [NoteVersion(date: date, keptAt: AfterwordJSONCoding.millisecondRounded(now), text: text)])
    }

    /// Everything either has, within the limits. Two devices that merge the same histories get the same one.
    static func merge(_ first: [NoteVersion], _ second: [NoteVersion]) -> [NoteVersion] {
        var known: [String: NoteVersion] = [:]
        for version in first + second {
            // Both devices put the same text aside.
            if let same = known[version.id], same.keptAt <= version.keptAt { continue }
            known[version.id] = version
        }
        var versions = known.values.sorted { ($0.date, $0.keptAt, $0.text) < ($1.date, $1.keptAt, $1.text) }
        var bytes = versions.reduce(0) { $0 + $1.text.utf8.count }
        // The one closest to the next goes first. The oldest and the newest stay, unless those two are too long.
        while versions.count > maximumCount || bytes > maximumBytes, versions.count > 1 {
            let closest = versions.count == 2 ? 0 : (1..<versions.count - 1).min {
                (versions[$0 + 1].date.timeIntervalSince(versions[$0].date), $0) < (versions[$1 + 1].date.timeIntervalSince(versions[$1].date), $1)
            }!
            bytes -= versions.remove(at: closest).text.utf8.count
        }
        return versions
    }

    /// Whether `theirs` leaves out one of these though it had room for it. The device it comes from never knew of that one.
    static func isUnknown(anyOf versions: [NoteVersion], to theirs: [NoteVersion]) -> Bool {
        let (known, bytes) = (Set(theirs.map(\.id)), theirs.reduce(0) { $0 + $1.text.utf8.count })
        return theirs.count < maximumCount && versions.contains { !known.contains($0.id) && bytes + $0.text.utf8.count <= maximumBytes }
    }

    static func encode(_ versions: [NoteVersion]) throws -> Data { try AfterwordJSONCoding.makeEncoder().encode(File(versions: versions)) }

    static func decode(_ data: Data) throws -> [NoteVersion] {
        let file = try AfterwordJSONCoding.makeDecoder().decode(File.self, from: data)
        return file.versions
    }

    static func summary(of versions: [NoteVersion], encoded: Data) -> NoteHistorySummary? {
        versions.map(\.keptAt).max().map { NoteHistorySummary(sha256: AudioDigest.sha256Hex(data: encoded), lastKeptAt: $0) }
    }
}
