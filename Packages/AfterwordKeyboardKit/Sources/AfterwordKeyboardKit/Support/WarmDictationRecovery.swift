import AfterwordCore
import Foundation
import Observation

/// Decides when a warm-session dictation's audio may be deleted, and keeps what couldn't be
/// transcribed.
///
/// The keyboard gets such a dictation if it can (`KeyboardPendingRecordingStore.handOver`). If it
/// can't (the App Group refuses it, or iOS is older than 26), Afterword keeps it for its own notice
/// (`kept`): the record is saved beside the WAV in Afterword's temporary folder, which backups leave
/// out, and expires like the keyboard's. Its text is only ever shown to copy, never typed.
@MainActor
@Observable
public final class WarmDictationRecovery {
    /// How a dictation ended.
    public enum Ending: Equatable, Sendable {
        /// Its text went to the keyboard (or was copied here), or nothing was heard.
        case delivered
        /// Cancelled, or discarded here.
        case cancelled
        /// The keyboard tries it again. Its WAV may still be here, for the next launch to move.
        case handedOver
        /// Kept here, with its record on disk.
        case keptHere
        /// No record could be saved: it can only be tried again until Afterword closes.
        case notSaved

        public var mayDeleteAudio: Bool { self == .delivered || self == .cancelled }
    }

    public enum Transcription: Equatable, Sendable {
        case success(String)
        /// Why there's no text.
        case failure(String)
    }

    /// A dictation kept here to try again.
    public struct Kept: Equatable, Sendable {
        public let record: KeyboardPendingRecording
        /// Its record is on disk: it outlives this launch.
        public internal(set) var isSaved: Bool
        /// Why its last transcription failed.
        public internal(set) var problem = "Couldn't transcribe"
        public internal(set) var isRetrying = false
        /// What Try Again heard. The audio stays until this is copied or discarded.
        public internal(set) var text: String?
    }

    /// Oldest first.
    public private(set) var kept: [Kept] = []

    private let bridge: KeyboardBridge?
    private let directory: URL
    private static let filePrefix = "afterword-dictation-"

    /// As Afterword launches: finishes the hand-overs it was ended in the middle of, finds the
    /// dictations kept here, and deletes the WAVs no record names.
    public init(bridge: KeyboardBridge?, keyboardCanRetry: Bool, directory: URL = FileManager.default.temporaryDirectory) {
        let bridge = keyboardCanRetry ? bridge : nil
        self.bridge = bridge
        self.directory = directory
        if let bridge { KeyboardPendingRecordingStore.finishHandOvers(from: directory, bridge: bridge) }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasPrefix(Self.filePrefix) }
        kept = files.filter { $0.hasSuffix(".json") }
            .compactMap { try? JSONDecoder().decode(KeyboardPendingRecording.self, from: Data(contentsOf: directory.appendingPathComponent($0))) }
            .filter { !$0.isExpired() && FileManager.default.fileExists(atPath: audioURL(for: $0).path) }
            .sorted { $0.recordedAt < $1.recordedAt }
            .map { Kept(record: $0, isSaved: true) }
        var waiting = Set((bridge?.pendingRecordings ?? []).map(\.fileName))
        for record in kept.map(\.record) { waiting.formUnion([record.fileName, recordURL(for: record).lastPathComponent]) }
        for file in files where !waiting.contains(file) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    /// Where a new dictation is recorded.
    public func makeAudioURL() -> URL {
        directory.appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString).wav")
    }

    /// Before it's transcribed, so it's tried again even if Afterword is ended first.
    public func begin(_ record: KeyboardPendingRecording) {
        if bridge?.savePendingRecording(record) != true { _ = save(record) }
    }

    /// It couldn't be transcribed: the keyboard gets it, or it's kept here.
    public func keep(_ record: KeyboardPendingRecording, problem: String) -> Ending {
        if KeyboardPendingRecordingStore.handOver(audioURL(for: record), as: record, bridge: bridge) {
            try? FileManager.default.removeItem(at: recordURL(for: record))
            return .handedOver
        }
        let isSaved = save(record)
        kept.append(Kept(record: record, isSaved: isSaved, problem: problem))
        return isSaved ? .keptHere : .notSaved
    }

    /// Deletes the audio and every record of it, if `ending` allows.
    public func finish(_ record: KeyboardPendingRecording, as ending: Ending) {
        guard ending.mayDeleteAudio else { return }
        try? FileManager.default.removeItem(at: audioURL(for: record))
        try? FileManager.default.removeItem(at: recordURL(for: record))
        bridge?.clearPendingRecording(id: record.id)
        kept.removeAll { $0.record.id == record.id }
    }

    /// The notice's Try Again.
    public func retry(_ id: String, transcribe: @MainActor (URL, KeyboardPendingRecording) async -> Transcription) async {
        guard let index = kept.firstIndex(where: { $0.record.id == id }), !kept[index].isRetrying else { return }
        kept[index].isRetrying = true
        let record = kept[index].record
        let transcription = await transcribe(audioURL(for: record), record)
        // Gone if it was discarded meanwhile.
        guard let index = kept.firstIndex(where: { $0.record.id == id }) else { return }
        kept[index].isRetrying = false
        switch transcription {
        case .success(let text) where !text.isEmpty: kept[index].text = text
        case .success: kept[index].problem = "No speech heard"
        case .failure(let problem): kept[index].problem = problem
        }
        if !kept[index].isSaved { kept[index].isSaved = save(record) }
    }

    /// As Afterword comes forward: those kept past their day go.
    public func dropExpired() {
        for old in kept where old.record.isExpired() && !old.isRetrying { finish(old.record, as: .cancelled) }
    }

    private func audioURL(for record: KeyboardPendingRecording) -> URL {
        directory.appendingPathComponent(record.fileName)
    }

    private func recordURL(for record: KeyboardPendingRecording) -> URL {
        directory.appendingPathComponent(record.fileName + ".json")
    }

    /// Whether the record is on disk, from now or from `begin`.
    private func save(_ record: KeyboardPendingRecording) -> Bool {
        let url = recordURL(for: record)
        if let data = try? JSONEncoder().encode(record) { try? data.writePrivately(to: url) }
        return (try? Data(contentsOf: url)) != nil
    }
}
