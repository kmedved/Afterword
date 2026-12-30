import AfterwordCore
import AVFAudio
import Foundation

/// The keyboard's `KeyboardPendingRecording`s: one is saved as each dictation starts recording,
/// forgotten (and its WAV deleted) once its text
/// is typed or durably held, and kept when no engine could transcribe it, for the keyboard to
/// transcribe later, oldest first and one at a time (`retry`). A new dictation never takes an
/// earlier one's place. The records live in the App Group bridge; the WAVs in the extension's
/// temporary folder, or in the App Group for one the warm session handed over (`handOver`).
///
/// A WAV is reclaimed only after its text is safe: typed into the field, or written to the bridge
/// as a held dictation and read back (`persistHeld`). A hold that can't be confirmed on disk, or
/// that would replace another dictation's text still waiting to be pasted, keeps the WAV and its
/// record, so it's transcribed again later. A WAV whose record can't be brought up to date is set
/// apart (`KeyboardCaptureFiles.setApart`): only the strip's Retry transcribes it, since its
/// attempts may go uncounted, and its text is only ever offered to paste, since it may have been
/// said again. Nothing here needs the keyboard's controller: a retry captures the bridge itself and
/// finishes even when the controller that started it is gone.
@MainActor
public enum KeyboardPendingRecordingStore {
    /// Recordings being transcribed in this process now (a dictation, or a retry).
    private static var inFlight: Set<String> = []
    /// Of those, the ones an earlier keyboard left (`retry`).
    private static var retrying: Set<String> = []
    /// Recordings this process kept without delivering their text since a keyboard last appeared.
    /// Only the strip's Retry or the next keyboard tries them again: tried again by themselves,
    /// they would go through `maxAttempts` in moments and be deleted.
    private static var setAside: Set<String> = []
    /// The records of set-apart WAVs as they should be on disk.
    private static var unsaved: [String: KeyboardPendingRecording] = [:]

    /// Where `pending:` lines go (the keyboard's diagnostics log): an action and the record's
    /// id, attempts, length, and age, never text.
    public static var log: (String, KeyboardPendingRecording) -> Void = { _, _ in }

    /// Its WAV, set apart or not: in `directory` (the keyboard's temporary folder), or in the App Group.
    public static func fileURL(
        for record: KeyboardPendingRecording,
        in directory: URL = FileManager.default.temporaryDirectory,
        bridge: KeyboardBridge?
    ) -> URL {
        let folder = switch record.place {
        case .keyboard: directory
        case .appGroup: bridge?.pendingAudioDirectory ?? directory
        }
        let url = folder.appendingPathComponent(record.fileName)
        let apart = KeyboardCaptureFiles.setApartURL(url)
        return FileManager.default.fileExists(atPath: apart.path) ? apart : url
    }

    /// The pending recordings, oldest first, with what couldn't be saved of them.
    private static func records(_ bridge: KeyboardBridge) -> [KeyboardPendingRecording] {
        (bridge.pendingRecordings.filter { unsaved[$0.id] == nil } + unsaved.values).sorted { $0.recordedAt < $1.recordedAt }
    }

    /// Whether it's worth transcribing again. The attempts counted for a set-apart one don't end it: it wasn't they that
    /// failed, and it never starts by itself.
    private static func mayRetry(
        _ record: KeyboardPendingRecording, at url: URL, now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        isSetApart(url) ? !record.isEdit && !record.isExpired(at: now) : record.disposition(at: now) == .retry
    }

    private static func isSetApart(_ url: URL) -> Bool {
        url.lastPathComponent.hasSuffix(".set-apart.wav")
    }

    /// A dictation started recording: its record is saved beside any others. Calling it again for
    /// the same record updates it (its length, as the keyboard hides and as it's transcribed).
    public static func begin(
        _ record: KeyboardPendingRecording,
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        inFlight.insert(record.id)
        KeyboardCaptureFiles.protect(fileURL(for: record, in: directory, bridge: bridge))
        if let bridge, !save(record, bridge: bridge) { log("unsaved", record) }
    }

    /// Saves `record` and returns whether a later keyboard can use what's on disk. When the save
    /// fails, one saved earlier for the same recording will do if it's still to be tried, cleaned up
    /// alike, and types itself into no field `record` wouldn't.
    private static func save(_ record: KeyboardPendingRecording, bridge: KeyboardBridge) -> Bool {
        if bridge.savePendingRecording(record) { return true }
        guard let saved = bridge.pendingRecordings.first(where: { $0.id == record.id }) else { return false }
        let field = saved.insertDocument()
        #if !AFTERWORD_DISTRIBUTION
        guard saved.keepsForTraining == record.keepsForTraining else { return false }
        #endif
        return saved.disposition() == .retry && saved.blocksCleanup == record.blocksCleanup
            && saved.isEdit == record.isEdit && saved.isPrivate == record.isPrivate
            && (field == nil || field == record.insertDocument())
    }

    /// Keeps the WAV for another try, with its record or, when that can't be saved as it must be, set apart.
    private static func keep(_ record: KeyboardPendingRecording, at url: URL, bridge: KeyboardBridge) -> Bool {
        if save(record, bridge: bridge) {
            unsaved[record.id] = nil
        } else if isSetApart(url) || KeyboardCaptureFiles.setApart(url) {
            unsaved[record.id] = record
            log("unsaved", record)
        } else {
            return false
        }
        setAside.insert(record.id)
        return true
    }

    /// Its transcription ended without text to hold. Kept: the WAV and its record stay (marked as
    /// reported) for another try, the WAV even when the record can't be saved. Otherwise (delivered,
    /// nothing heard, cancelled, or tried too often) they go. Returns whether it's kept.
    @discardableResult
    public static func end(
        _ record: KeyboardPendingRecording,
        bridge: KeyboardBridge?,
        keep: Bool,
        directory: URL = FileManager.default.temporaryDirectory,
        discard: (URL) -> Void = KeyboardCaptureFiles.discard
    ) -> Bool {
        inFlight.remove(record.id)
        retrying.remove(record.id)
        let url = fileURL(for: record, in: directory, bridge: bridge)
        // A WAV that's gone was settled (or dismissed) by another keyboard meanwhile.
        if keep, let bridge, FileManager.default.fileExists(atPath: url.path) {
            var kept = record
            kept.reported = true
            if kept.disposition() == .retry, Self.keep(kept, at: url, bridge: bridge) {
                log("kept", kept)
                return true
            }
        }
        discard(url)
        unsaved[record.id] = nil
        if bridge?.clearPendingRecording(id: record.id) == true, keep { log("discarded", record) }
        return false
    }

    /// Writes `held` to the bridge and reads it back: true only when it's on disk. Never over
    /// another dictation's text that's still waiting there. The keyboard on screen by then, which
    /// may not be the one it was said in, hears about it at once.
    @discardableResult
    public static func persistHeld(_ held: KeyboardHeldDictation, bridge: KeyboardBridge?) -> Bool {
        guard bridge?.holdDictation(held) == true else { return false }
        KeyboardBridgeSignal.snapshot.post()
        return true
    }

    /// How a finished transcription's text was taken care of.
    public enum Delivery: Equatable, Sendable {
        /// Typed into its field.
        case typed
        /// To be held for the next keyboard (or offered as Paste dictation).
        case hold(KeyboardHeldDictation)
        /// No text (nothing heard, no engine could take it, or cancelled).
        case none(keep: Bool)
    }

    public enum Settlement: Equatable, Sendable {
        /// Typed into its field; the WAV went.
        case typed
        /// Held on disk (read back); the WAV went.
        case held
        /// The hold couldn't be confirmed on disk, or another dictation's text still waits
        /// there: the WAV stays for another try.
        case holdFailed
        /// No text; kept for the next keyboard.
        case kept
        /// The WAV went: there was no text, or it was tried too often.
        case discarded
    }

    /// Settles a finished transcription: the text is made safe first (typed, or held and read
    /// back), and only then is the WAV deleted.
    @discardableResult
    public static func settle(
        _ record: KeyboardPendingRecording,
        delivery: Delivery,
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        discard: (URL) -> Void = KeyboardCaptureFiles.discard
    ) -> Settlement {
        switch delivery {
        case .typed:
            end(record, bridge: bridge, keep: false, directory: directory, discard: discard)
            return .typed
        case .hold(let held):
            guard persistHeld(held, bridge: bridge) else {
                // Never reclaim audio whose text isn't safe: the WAV stays, with its record or set apart.
                inFlight.remove(record.id)
                retrying.remove(record.id)
                log("hold-failed", record)
                let url = fileURL(for: record, in: directory, bridge: bridge)
                if let bridge, FileManager.default.fileExists(atPath: url.path) {
                    var kept = record
                    kept.reported = true
                    // Its words were heard: `maxAttempts` never deletes it for this.
                    kept.attempts = min(kept.attempts, KeyboardPendingRecording.maxAttempts - 1)
                    if keep(kept, at: url, bridge: bridge) { return .holdFailed }
                }
                // Another keyboard settled it meanwhile, or nothing could find it again.
                discard(url)
                unsaved[record.id] = nil
                return .discarded
            }
            end(record, bridge: bridge, keep: false, directory: directory, discard: discard)
            return .held
        case .none(let keep):
            return end(record, bridge: bridge, keep: keep, directory: directory, discard: discard) ? .kept : .discarded
        }
    }

    /// As a keyboard loads, before the capture-file sweep: every pending recording's WAV is kept
    /// from the sweep, or deleted with its record when it's expired, tried too often, or gone. A
    /// WAV the warm session has yet to hand over isn't gone. A set-apart one no record names gets one
    /// again, for its own day. Returns whether the sweep may run: not without the App Group (Full
    /// Access off), nor while the records can't be read, since nothing then tells a pending
    /// recording's WAV from one left behind.
    public static func protectFromSweep(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        guard let bridge, let saved = bridge.readPendingRecordings() else { return false }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(KeyboardCaptureFiles.prefix) && name.hasSuffix(".set-apart.wav") {
            let fileName = name.replacingOccurrences(of: ".set-apart.wav", with: ".wav")
            guard !(saved + unsaved.values).contains(where: { $0.fileName == fileName }) else { continue }
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            let record = KeyboardPendingRecording(
                fileName: fileName, document: nil, style: .clean, blocksCleanup: true,
                isPrivate: KeyboardCaptureFiles.isPrivate(fileName), seconds: 0,
                recordedAt: (attributes?[.creationDate] as? Date ?? Date()).timeIntervalSince1970, reported: true
            )
            if !bridge.savePendingRecording(record) { unsaved[record.id] = record }
        }
        for record in records(bridge) where !inFlight.contains(record.id) {
            let url = fileURL(for: record, in: directory, bridge: bridge)
            let isGone = record.place == .keyboard && !FileManager.default.fileExists(atPath: url.path)
            if !mayRetry(record, at: url) || record.isEdit || isGone {
                KeyboardCaptureFiles.discard(url)
                unsaved[record.id] = nil
                bridge.clearPendingRecording(id: record.id)
                log("discarded", record)
            } else {
                KeyboardCaptureFiles.protect(url)
            }
        }
        return true
    }

    /// What the strip says about the recordings kept to try again: the one being tried now, or the
    /// next to try. Nil when there's none, or it's this keyboard's own dictation under way.
    public static func savedRecording(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> KeyboardSavedRecording? {
        guard let bridge else { return nil }
        let records = records(bridge)
        if let record = records.first(where: { retrying.contains($0.id) }) {
            return KeyboardSavedRecording(id: record.id, seconds: record.seconds, isRetrying: true)
        }
        guard let record = records.first(where: { isWaiting($0, bridge: bridge, directory: directory, at: now) }) else { return nil }
        return KeyboardSavedRecording(id: record.id, seconds: record.seconds, isRetrying: false)
    }

    /// Kept to try again, with its WAV here. A private one waits for the Private section to be open.
    private static func isWaiting(
        _ record: KeyboardPendingRecording,
        bridge: KeyboardBridge,
        directory: URL,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let url = fileURL(for: record, in: directory, bridge: bridge)
        return !inFlight.contains(record.id) && mayRetry(record, at: url, now: now) && FileManager.default.fileExists(atPath: url.path)
            && bridge.mayPass(isPrivate: record.isPrivate, recordedAt: record.recordedAt, now: Date(timeIntervalSince1970: now))
    }

    /// The saved recording's ✕: deleted unheard, with its record. The others stay.
    public static func discardSaved(
        id: String,
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        guard let bridge, let record = records(bridge).first(where: { $0.id == id }), !inFlight.contains(id) else { return }
        KeyboardCaptureFiles.discard(fileURL(for: record, in: directory, bridge: bridge))
        unsaved[id] = nil
        bridge.clearPendingRecording(id: id)
        log("dismissed", record)
    }

    /// A keyboard appeared: recordings an earlier one couldn't transcribe may be tried again.
    public static func keyboardAppeared() {
        setAside = []
    }

    /// The recording to transcribe next, oldest first. None while one is being transcribed in this
    /// process, or while another dictation's text waits to be pasted: there's room to hold one
    /// text, so the next recording is transcribed once that one is taken. `again`: one this
    /// keyboard already couldn't transcribe too, or one set apart.
    private static func next(bridge: KeyboardBridge, directory: URL, again: Bool) -> KeyboardPendingRecording? {
        guard inFlight.isEmpty,
              let record = records(bridge).first(where: {
                  (again || !setAside.contains($0.id) && !isSetApart(fileURL(for: $0, in: directory, bridge: bridge)))
                      && isWaiting($0, bridge: bridge, directory: directory)
              }),
              bridge.heldDictation?.isExpired() ?? true else { return nil }
        return record
    }

    /// Whether `retry` would start one now.
    public static func canRetry(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        again: Bool = false
    ) -> Bool {
        guard let bridge else { return false }
        return next(bridge: bridge, directory: directory, again: again) != nil
    }

    /// A retried recording's transcription: its text (nil when there was none), and whether
    /// to keep it for another try.
    public struct RetryTranscription: Equatable, Sendable {
        public var text: String?
        public var style: DictationStyle
        public var keep: Bool

        public init(text: String?, style: DictationStyle, keep: Bool) {
            self.text = text
            self.style = style
            self.keep = keep
        }
    }

    /// Transcribes the next recording kept to try again (`next`), if any. Its text is held durably
    /// (typing itself into its own field when that's safe, `KeyboardPendingRecording.insertDocument`,
    /// else offered as Paste dictation) before its WAV goes. The bridge is held for the whole
    /// retry, so a controller that goes away meanwhile loses nothing; `settled` (the controller,
    /// weakly) only hears about it.
    @discardableResult
    public static func retry(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        again: Bool = false,
        transcribe: @escaping @MainActor (URL, KeyboardPendingRecording) async -> RetryTranscription?,
        settled: @escaping @MainActor (Settlement) -> Void = { _ in },
        discard: @escaping (URL) -> Void = KeyboardCaptureFiles.discard
    ) -> Task<Settlement, Never>? {
        guard let bridge, let found = next(bridge: bridge, directory: directory, again: again) else { return nil }
        let url = fileURL(for: found, in: directory, bridge: bridge)
        if found.isEdit {
            inFlight.insert(found.id)
            retrying.insert(found.id)
            return Task { @MainActor in
                let settlement = settle(found, delivery: .none(keep: false), bridge: bridge, directory: directory, discard: discard)
                settled(settlement)
                return settlement
            }
        }
        var record = found
        record.reported = found.reported || isSetApart(url)
        let insertInto = record.insertDocument()
        // Counted before it starts, so a recording that ends the keyboard can't do so forever.
        record.attempts += 1
        if bridge.savePendingRecording(record) { unsaved[record.id] = nil }
        inFlight.insert(record.id)
        retrying.insert(record.id)
        KeyboardCaptureFiles.protect(url)
        log("retrying", record)
        // A keyboard iOS ended mid-dictation never finished its WAV's header, nor its record's length.
        if KeyboardWAVRepair.repairIfNeeded(url) { log("repaired", record) }
        if let audio = try? AVAudioFile(forReading: url) {
            record.seconds = Double(audio.length) / audio.fileFormat.sampleRate
            bridge.savePendingRecording(record)
        }
        return Task { @MainActor in
            let finished = await transcribe(url, record)
            let settlement: Settlement
            if let text = finished?.text, !text.isEmpty {
                var held = KeyboardHeldDictation(text: text, document: insertInto, style: finished?.style ?? record.style)
                if record.isPrivate { (held.isPrivate, held.recordedAt) = (true, record.recordedAt) }
                settlement = settle(record, delivery: .hold(held), bridge: bridge, directory: directory, discard: discard)
            } else {
                // No result at all (cancelled) keeps it: a retry is never thrown away unheard.
                settlement = settle(record, delivery: .none(keep: finished?.keep ?? true), bridge: bridge, directory: directory, discard: discard)
            }
            settled(settlement)
            return settlement
        }
    }

    // MARK: - From the warm session

    /// Gives the keyboard a dictation Afterword's warm session couldn't transcribe, as `record` (in
    /// `.appGroup`, named like `audio`). The record goes first, so a hand-over the app is ended in
    /// the middle of is finished at its next launch. Returns whether the keyboard has it: the
    /// record, and all of the WAV. If not, `audio` is still where it was.
    public static func handOver(_ audio: URL, as record: KeyboardPendingRecording, bridge: KeyboardBridge?) -> Bool {
        guard let bridge, let size = byteCount(audio), save(record, bridge: bridge) else { return false }
        // Speech: never in a backup, like the folder it comes from.
        try? bridge.pendingAudioDirectory.createBackupExcludedDirectory()
        let shared = fileURL(for: record, bridge: bridge)
        try? FileManager.default.moveItem(at: audio, to: shared)
        return byteCount(shared) == size
    }

    private static func byteCount(_ url: URL) -> Int? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
    }
}

/// A recording kept to try again, as the strip shows it (`KeyboardDictationModel.savedRecording`).
public struct KeyboardSavedRecording: Equatable, Sendable {
    public var id: String
    public var seconds: TimeInterval
    /// Being transcribed again now.
    public var isRetrying: Bool

    public init(id: String, seconds: TimeInterval, isRetrying: Bool) {
        self.id = id
        self.seconds = seconds
        self.isRetrying = isRetrying
    }
}
