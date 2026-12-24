import Foundation
@testable import AfterwordCore

/// A new empty folder, deleted with this object. A suite keeps it in a property: each test runs in a suite of its own.
final class TemporaryFolder: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordCoreTests-\(UUID().uuidString)", isDirectory: true)

    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A new empty folder; the test removes it.
func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("AfterwordCoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// When the sample recordings and transcripts were made, unless a test says otherwise.
private let sampleDate = Date(timeIntervalSince1970: 1_796_060_000)

extension RecordingManifest {
    /// A recording whose audio file, `audio.aac`, holds `audio`.
    static func sample(
        of audio: Data, id: UUID = UUID(), at createdAt: Date = sampleDate, from device: SourceDevice = .iPhone,
        durationMs: Int = 1_000, locale: String? = nil, title: String? = nil, trashedAt: Date? = nil
    ) -> RecordingManifest {
        RecordingManifest(
            id: id, createdAt: createdAt, sourceDevice: device, audioFilename: "audio.aac", durationMs: durationMs,
            audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio), localeIdentifier: locale,
            title: title, trashedAt: trashedAt
        )
    }
}

extension Transcript {
    /// A US English transcript with one segment, from the start to `endMs`.
    static func sample(
        _ text: String, of recordingId: UUID = UUID(), engine: String = "apple-speech", model: String? = nil,
        at completedAt: Date = sampleDate, endMs: Int = 1_000
    ) -> Transcript {
        Transcript(
            recordingId: recordingId, engine: engine, model: model, localeIdentifier: "en_US", completedAt: completedAt,
            segments: [TranscriptSegment(startMs: 0, endMs: endMs, text: text)]
        )
    }
}
