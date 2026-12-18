import AfterwordCore
import Foundation

/// The keyboard's one `KeyboardPendingRecording`: saved as each dictation starts transcribing (or
/// the moment the keyboard hides mid-dictation), forgotten (and its WAV deleted) once its text is
/// typed or durably held, and kept when no engine could transcribe it, for the next keyboard to
/// transcribe (`retry`). Its record lives in the App Group bridge; its WAV in the extension's
/// temporary folder.
///
/// A WAV is reclaimed only after its text is safe: typed into the field, or written to the bridge
/// as a held dictation and read back (`persistHeld`). A hold that can't be confirmed on disk keeps
/// the WAV and its record, so the next keyboard transcribes it again. Nothing here needs the
/// keyboard's controller: a retry captures the bridge itself and finishes even when the controller
/// that started it is gone.
@MainActor
public enum KeyboardPendingRecordingStore {
    /// Recordings being transcribed in this process now (a dictation, or a retry).
    private static var inFlight: Set<String> = []
    /// Of those, the ones an earlier keyboard left (`retry`).
    private static var retrying: Set<String> = []

    /// Where `pending:` lines go (the keyboard's diagnostics log): an action and the record's
    /// id, attempts, length, and age, never text.
    public static var log: (String, KeyboardPendingRecording) -> Void = { _, _ in }

    public static func fileURL(
        for record: KeyboardPendingRecording,
        in directory: URL = FileManager.default.temporaryDirectory
    ) -> URL {
        directory.appendingPathComponent(record.fileName)
    }

    public static func isInFlight(_ id: String) -> Bool { inFlight.contains(id) }

    /// A dictation starts transcribing (or is checkpointed as the keyboard hides): its record
    /// takes the place of any older one, whose WAV goes unless it's being transcribed now. Calling
    /// it again for the same record updates it (its final length). The new record is saved before
    /// the older WAV goes: a keyboard ended between the two leaves an unrecorded WAV for the sweep,
    /// never the new recording unrecorded. A save that didn't take (read back) keeps the older WAV.
    public static func begin(
        _ record: KeyboardPendingRecording,
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        inFlight.insert(record.id)
        KeyboardCaptureFiles.protect(fileURL(for: record, in: directory))
        guard let bridge else { return }
        let older = bridge.pendingRecording
        bridge.setPendingRecording(record)
        if let older, older.id != record.id, !inFlight.contains(older.id), bridge.pendingRecording?.id == record.id {
            KeyboardCaptureFiles.discard(fileURL(for: older, in: directory))
            log("replaced", older)
        }
    }

    /// Its transcription ended without text to hold. Kept: the record stays (marked as
    /// reported) for the next keyboard. Otherwise (delivered, nothing heard, cancelled, or
    /// replaced by a newer one) the WAV and its record go.
    public static func end(
        _ record: KeyboardPendingRecording,
        bridge: KeyboardBridge?,
        keep: Bool,
        directory: URL = FileManager.default.temporaryDirectory,
        discard: (URL) -> Void = KeyboardCaptureFiles.discard
    ) {
        inFlight.remove(record.id)
        retrying.remove(record.id)
        if keep, let bridge, bridge.pendingRecording?.id == record.id {
            var kept = record
            kept.reported = true
            if kept.disposition() == .retry {
                bridge.setPendingRecording(kept)
                log("kept", kept)
                return
            }
        }
        discard(fileURL(for: record, in: directory))
        if bridge?.clearPendingRecording(id: record.id) == true, keep { log("discarded", record) }
    }

    /// Writes `held` to the bridge and reads it back: true only when it's on disk.
    @discardableResult
    public static func persistHeld(_ held: KeyboardHeldDictation, bridge: KeyboardBridge?) -> Bool {
        guard let bridge else { return false }
        bridge.setHeldDictation(held)
        guard let stored = bridge.heldDictation else { return false }
        return stored.id == held.id && stored.text == held.text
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
        /// The hold couldn't be confirmed on disk: the WAV and its record stay for another try.
        case holdFailed
        /// No text; kept for the next keyboard.
        case kept
        /// No text; the WAV went.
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
                // Never reclaim audio whose text isn't safe: the WAV stays (protected in this
                // process), and so does its record, for the next keyboard.
                inFlight.remove(record.id)
                retrying.remove(record.id)
                if let bridge, bridge.pendingRecording?.id == record.id {
                    var kept = record
                    kept.reported = true
                    bridge.setPendingRecording(kept)
                }
                log("hold-failed", record)
                return .holdFailed
            }
            end(record, bridge: bridge, keep: false, directory: directory, discard: discard)
            return .held
        case .none(let keep):
            end(record, bridge: bridge, keep: keep, directory: directory, discard: discard)
            let stillPending = keep && bridge?.pendingRecording?.id == record.id
            return stillPending ? .kept : .discarded
        }
    }

    /// As a keyboard loads, before the capture-file sweep: the pending recording's WAV is kept from
    /// the sweep, or deleted with its record when it's expired, tried too often, or gone.
    public static func protectFromSweep(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        guard let bridge, let record = bridge.pendingRecording, !inFlight.contains(record.id) else { return }
        let url = fileURL(for: record, in: directory)
        if record.disposition() == .discard || !FileManager.default.fileExists(atPath: url.path) {
            KeyboardCaptureFiles.discard(url)
            bridge.clearPendingRecording(id: record.id)
            log("discarded", record)
        } else {
            KeyboardCaptureFiles.protect(url)
        }
    }

    /// What the strip says about a recording kept to try again: nil when there's none, or it's
    /// this keyboard's own dictation under way.
    public static func savedRecording(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> KeyboardSavedRecording? {
        guard let bridge, let record = bridge.pendingRecording else { return nil }
        if retrying.contains(record.id) { return KeyboardSavedRecording(id: record.id, seconds: record.seconds, isRetrying: true) }
        guard !inFlight.contains(record.id), record.disposition(at: now) == .retry,
              FileManager.default.fileExists(atPath: fileURL(for: record, in: directory).path) else { return nil }
        return KeyboardSavedRecording(id: record.id, seconds: record.seconds, isRetrying: false)
    }

    /// The saved recording's ✕: deleted unheard, with its record.
    public static func discardSaved(
        id: String,
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory
    ) {
        guard let bridge, let record = bridge.pendingRecording, record.id == id, !inFlight.contains(id) else { return }
        KeyboardCaptureFiles.discard(fileURL(for: record, in: directory))
        bridge.clearPendingRecording(id: id)
        log("dismissed", record)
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

    /// Transcribes the recording an earlier keyboard left, when there is one and it isn't under
    /// way already. Its text is held durably (typing itself into its own field when that's safe,
    /// `KeyboardPendingRecording.insertDocument`, else offered as Paste dictation) before its WAV
    /// goes. The bridge is held for the whole retry, so a controller that goes away meanwhile
    /// loses nothing; `settled` (the controller, weakly) only hears about it.
    @discardableResult
    public static func retry(
        bridge: KeyboardBridge?,
        directory: URL = FileManager.default.temporaryDirectory,
        transcribe: @escaping @MainActor (URL, KeyboardPendingRecording) async -> RetryTranscription?,
        settled: @escaping @MainActor (Settlement) -> Void = { _ in },
        discard: @escaping (URL) -> Void = KeyboardCaptureFiles.discard
    ) -> Task<Settlement, Never>? {
        guard let bridge, let found = bridge.pendingRecording, !inFlight.contains(found.id) else { return nil }
        let url = fileURL(for: found, in: directory)
        guard found.disposition() == .retry, FileManager.default.fileExists(atPath: url.path) else {
            protectFromSweep(bridge: bridge, directory: directory)
            return nil
        }
        let insertInto = found.insertDocument()
        var record = found
        // Counted before it starts, so a recording that ends the keyboard can't do so forever.
        record.attempts += 1
        bridge.setPendingRecording(record)
        inFlight.insert(record.id)
        retrying.insert(record.id)
        KeyboardCaptureFiles.protect(url)
        log("retrying", record)
        // A keyboard iOS ended mid-dictation never finished its WAV's header.
        if KeyboardWAVRepair.repairIfNeeded(url) { log("repaired", record) }
        return Task { @MainActor in
            let finished = await transcribe(url, record)
            let settlement: Settlement
            if let text = finished?.text, !text.isEmpty {
                let held = KeyboardHeldDictation(text: text, document: insertInto, style: finished?.style ?? record.style)
                settlement = settle(record, delivery: .hold(held), bridge: bridge, directory: directory, discard: discard)
            } else {
                // No result at all (cancelled) keeps it: a retry is never thrown away unheard.
                settlement = settle(record, delivery: .none(keep: finished?.keep ?? true), bridge: bridge, directory: directory, discard: discard)
            }
            settled(settlement)
            return settlement
        }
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
