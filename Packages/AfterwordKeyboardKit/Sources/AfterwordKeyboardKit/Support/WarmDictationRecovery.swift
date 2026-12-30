import AfterwordCore
import AVFAudio
import Foundation
import Observation

/// Decides when a warm-session dictation's audio may be deleted, and keeps what couldn't be
/// transcribed or handed over.
///
/// A dictation is Afterword's from the moment it starts recording: its WAV, with its record beside
/// it, is in Afterword's own `folder`. One that couldn't be transcribed goes to the keyboard if it
/// can (`KeyboardPendingRecordingStore.handOver`), and is the keyboard's from then on. If it can't
/// (the App Group refuses it, or iOS is older than 26), it stays for Afterword's own notice
/// (`kept`) and is offered to the keyboard again as Afterword launches or comes forward
/// (`resume`), until it expires like the keyboard's. Only one of the two can ever try it again.
/// Text heard here is only ever shown to copy, never typed.
@MainActor
@Observable
public final class WarmDictationRecovery {
    /// How a dictation ended.
    public enum Ending: Equatable, Sendable {
        /// Its text went to the keyboard (or was copied here), or nothing was heard.
        case delivered
        /// Cancelled, or discarded here.
        case cancelled
        /// The keyboard has it, to try again.
        case handedOver
        /// Kept here, with a record on disk.
        case keptHere
        /// No record could be saved: it's only here until Afterword closes.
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
        /// A record of it is on disk: it outlives this launch.
        public internal(set) var isSaved: Bool
        /// Why its last transcription failed.
        public internal(set) var problem = "Couldn't transcribe"
        public internal(set) var isRetrying = false
        /// What was heard. The audio stays until this is copied or discarded.
        public internal(set) var text: String?
    }

    /// Oldest first, with a private one only while the Private section is open.
    public var kept: [Kept] { all.filter { mayShow($0.record) } }
    private var all: [Kept] = []

    /// Where dictations are recorded and kept: unlike the temporary folder, iOS never clears it.
    public static let folder = URL.applicationSupportDirectory.appendingPathComponent("WarmDictations", isDirectory: true)

    private let bridge: KeyboardBridge?
    private let isPrivateOpen: () -> Bool
    private let keyboardCanRetry: Bool
    private let directory: URL
    private let temporary: URL
    /// Whether everything `load` had to read could be read.
    private var isLoaded = false
    /// The WAVs being recorded or transcribed now.
    private var underWay: Set<String> = []
    private static let filePrefix = "afterword-dictation-"

    /// As Afterword launches. `temporary` is where builds up to 3d7aaf5 recorded.
    public init(
        bridge: KeyboardBridge?, keyboardCanRetry: Bool,
        directory: URL = WarmDictationRecovery.folder, temporary: URL = FileManager.default.temporaryDirectory
    ) {
        self.bridge = keyboardCanRetry ? bridge : nil
        isPrivateOpen = { bridge?.isPrivateSectionOpen() ?? false }
        self.keyboardCanRetry = keyboardCanRetry
        self.directory = directory
        self.temporary = temporary
        resume()
    }

    /// As Afterword launches, and each time it comes forward: those kept past their day go, and the
    /// keyboard is offered the others again, but for one being tried here or whose text is shown.
    public func resume() {
        if !isLoaded { load() }
        for item in all where !item.isRetrying {
            if item.record.isExpired() {
                finish(item.record, as: .cancelled)
            } else if item.text == nil {
                if handOver(item.record) {
                    all.removeAll { $0.record.id == item.record.id }
                } else if let index = all.firstIndex(where: { $0.record.id == item.record.id }) {
                    all[index].isSaved = own(item.record)
                }
            }
        }
    }

    /// Finds the dictations Afterword was ended during or kept, and deletes the files no record
    /// names. While a record can't be read (say, before the iPhone is first unlocked), nothing is
    /// deleted, and `resume` looks again.
    private func load() {
        let files = FileManager.default
        try? directory.createBackupExcludedDirectory()
        for name in Self.dictations(in: temporary) {
            try? files.moveItem(at: temporary.appendingPathComponent(name), to: directory.appendingPathComponent(name))
        }
        let names = Self.dictations(in: directory)
        let pending = keyboardCanRetry ? bridge?.readPendingRecordings() : []
        var isReadable = pending != nil
        var records: [KeyboardPendingRecording] = []
        for name in names where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else {
                isReadable = false
                continue
            }
            if let record = try? JSONDecoder().decode(KeyboardPendingRecording.self, from: data) { records.append(record) }
        }
        for record in pending ?? [] where record.place == .appGroup {
            // The keyboard's, unless its WAV never left here.
            if !records.contains(where: { $0.id == record.id }) { records.append(record) }
            // No keyboard may load to drop it.
            if record.isExpired() { KeyboardPendingRecordingStore.discardSaved(id: record.id, bridge: bridge) }
        }
        for var record in records where names.contains(record.fileName) && !isKnown(record.fileName) {
            if record.isEdit {
                finish(record, as: .cancelled)
                continue
            }
            // Afterword was ended while it recorded.
            if record.seconds == 0 {
                guard let seconds = Self.mendedLength(audioURL(for: record)) else {
                    finish(record, as: .cancelled)
                    continue
                }
                record.seconds = seconds
            }
            all.append(Kept(record: record, isSaved: true))
        }
        all.sort { $0.record.recordedAt < $1.record.recordedAt }
        guard isReadable else { return }
        isLoaded = true
        for name in names where !isKnown(name.replacingOccurrences(of: ".json", with: "")) {
            try? files.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func mayShow(_ record: KeyboardPendingRecording) -> Bool { !record.isPrivate || isPrivateOpen() }

    private func isKnown(_ fileName: String) -> Bool {
        underWay.contains(fileName) || all.contains { $0.record.fileName == fileName }
    }

    private static func dictations(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(filePrefix) }
    }

    /// The length of a WAV whose writer never closed it, or nil when there's nothing to hear in it,
    /// as the warm session decides at Stop.
    private static func mendedLength(_ url: URL) -> TimeInterval? {
        KeyboardWAVRepair.repairIfNeeded(url)
        guard let audio = try? AVAudioFile(forReading: url), let levels = DictationAudioLevels.measure(audioURL: url) else { return nil }
        let seconds = Double(audio.length) / audio.fileFormat.sampleRate
        let isSilent = WarmDictationPolicy.isSilent(loudestPeak: Float(pow(10, levels.peakDBFS / 20)))
        return seconds < WarmDictationPolicy.minimumDuration || isSilent ? nil : seconds
    }

    /// Where a new dictation is recorded.
    public func makeAudioURL() -> URL {
        try? directory.createBackupExcludedDirectory()
        return directory.appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString).wav")
    }

    /// As it starts recording, and again with its length once it stops: from here on, the next
    /// launch finds it if Afterword is ended first.
    public func begin(_ record: KeyboardPendingRecording) {
        underWay.insert(record.fileName)
        if !save(record) { bridge?.savePendingRecording(record) }
    }

    /// Its text goes to the keyboard: `publish` writes it there and says whether it reads back. If
    /// not, the text is shown here to copy, and until it is, the audio and record stay: a relaunch
    /// tries it again.
    public func deliver(_ text: String, of record: KeyboardPendingRecording, publish: () -> Bool) -> Ending {
        publish() ? .delivered : keepHere(record, text: text)
    }

    /// It couldn't be transcribed: the keyboard gets it, or it's kept here.
    public func keep(_ record: KeyboardPendingRecording, problem: String) -> Ending {
        guard !record.isEdit else { return .cancelled }
        return handOver(record) ? .handedOver : keepHere(record, problem: problem)
    }

    private func keepHere(_ record: KeyboardPendingRecording, problem: String = "", text: String? = nil) -> Ending {
        let isSaved = own(record)
        all.append(Kept(record: record, isSaved: isSaved, problem: problem, text: mayShow(record) ? text : nil))
        return isSaved ? .keptHere : .notSaved
    }

    /// Deletes the audio and every record of it, if `ending` allows.
    public func finish(_ record: KeyboardPendingRecording, as ending: Ending) {
        underWay.remove(record.fileName)
        guard ending.mayDeleteAudio else { return }
        try? FileManager.default.removeItem(at: audioURL(for: record))
        try? FileManager.default.removeItem(at: recordURL(for: record))
        bridge?.clearPendingRecording(id: record.id)
        all.removeAll { $0.record.id == record.id }
    }

    /// The Private section closed: what was heard in it goes. Its audio stays until it's open again, or for its day.
    public func forgetPrivateText() {
        for index in all.indices where all[index].record.isPrivate { all[index].text = nil }
    }

    /// The notice's Try Again.
    public func retry(_ id: String, transcribe: @MainActor (URL, KeyboardPendingRecording) async -> Transcription) async {
        guard let index = all.firstIndex(where: { $0.record.id == id }), !all[index].isRetrying else { return }
        all[index].isRetrying = true
        let record = all[index].record
        let transcription = await transcribe(audioURL(for: record), record)
        // Gone if it was discarded meanwhile.
        guard let index = all.firstIndex(where: { $0.record.id == id }) else { return }
        all[index].isRetrying = false
        switch transcription {
        case .success(let text) where !text.isEmpty: all[index].text = mayShow(record) ? text : nil
        case .success: all[index].problem = "No speech heard"
        case .failure(let problem): all[index].problem = problem
        }
        if !all[index].isSaved { all[index].isSaved = own(record) }
    }

    /// Whether the keyboard has it now, and Afterword no longer does.
    private func handOver(_ record: KeyboardPendingRecording) -> Bool {
        guard KeyboardPendingRecordingStore.handOver(audioURL(for: record), as: record, bridge: bridge) else { return false }
        try? FileManager.default.removeItem(at: recordURL(for: record))
        return true
    }

    /// Makes it Afterword's alone: the keyboard's list forgets it once its record is saved here. If
    /// only that list names it, the next launch finds it there. Returns whether either does.
    private func own(_ record: KeyboardPendingRecording) -> Bool {
        guard save(record) else { return bridge?.pendingRecordings.contains { $0.id == record.id } == true }
        bridge?.clearPendingRecording(id: record.id)
        return true
    }

    private func audioURL(for record: KeyboardPendingRecording) -> URL {
        directory.appendingPathComponent(record.fileName)
    }

    private func recordURL(for record: KeyboardPendingRecording) -> URL {
        directory.appendingPathComponent(record.fileName + ".json")
    }

    /// Whether the record is on disk, from now or from before (then without its length).
    private func save(_ record: KeyboardPendingRecording) -> Bool {
        let url = recordURL(for: record)
        if let data = try? JSONEncoder().encode(record) { try? data.writePrivately(to: url) }
        return (try? JSONDecoder().decode(KeyboardPendingRecording.self, from: Data(contentsOf: url)))?.id == record.id
    }
}
