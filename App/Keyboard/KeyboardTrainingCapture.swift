#if AFTERWORD_OWNER_BUILD
import AfterwordCore
import AfterwordKeyboardKit
import Foundation
import UIKit

/// Personal builds only (`docs/TRAINING_CAPTURE.md`): keeps the owner's own keyboard dictations
/// (the WAV moved, never copied), what became of them, and everything typed (every word's
/// decision and correction, and every keystroke with the field's text, DEC-22) in the App Group's
/// `Training/` folder for the Mac Studio's pull. On by default for a device that has never had it
/// set (the owner can turn it off or pause it in Settings › Keyboard › Training Capture, and that
/// sticks), and everything expires on its own. Off home Wi-Fi it sends what's kept to the hub
/// over the tailnet (DEC-44): a minute after a kept dictation, or as the keyboard closes.
/// Distribution builds don't compile this file.
@MainActor
final class KeyboardTrainingCapture {
    static let shared: KeyboardTrainingCapture? = KeyboardKitStorage.containerURL.map {
        KeyboardTrainingCapture(
            store: TrainingStore(root: $0.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true)),
            container: $0
        )
    }

    /// At most this often, the keyboard deletes what has expired as it opens.
    static let sweepInterval: TimeInterval = 10 * 60
    /// At most this often, a kept dictation is followed by a sweep, so the storage cap holds
    /// through a long session.
    static let capCheckInterval: TimeInterval = 60
    static let typingBatch = 16
    /// A kept dictation goes to the hub this long after (sooner if the keyboard closes).
    static let uploadDelay: TimeInterval = 60
    /// Typing alone goes as the keyboard closes, at most this often.
    static let typingUploadInterval: TimeInterval = 3_600

    let store: TrainingStore
    private let container: URL
    private let queue = DispatchQueue(label: "afterword.keyboard.training", qos: .utility)
    private var device: TrainingDeviceInfo?
    private var lastSweep: Date?
    private var lastCapCheck: Date?
    private var pendingTyping: [TrainingTypingRecord] = []
    private lazy var uploader = TrainingHubUploader(
        store: store,
        configuration: TrainingHubUploader.backgroundConfiguration(identifier: TrainingHubUploader.keyboardSessionID, appGroup: KeyboardKitStorage.appGroup)
    )
    private var uploadTimer: Timer?
    private var keptSinceUpload = false

    init(store: TrainingStore, container: URL) {
        self.store = store
        self.container = container
    }

    /// Enrolled and not paused, as of the last time the keyboard opened.
    var isCapturing: Bool { device?.isCapturing == true }

    /// The keyboard is about to show: settings are read again, the keys' hooks are installed, and
    /// what has expired is deleted (off the main thread, at most every ten minutes).
    func keyboardWillAppear(fieldAllowsCapture: @escaping @MainActor () -> Bool) {
        device = store.device()
        if device == nil {
            // Opened before the app ever ran: capture starts on, as the app would set it.
            device = store.enrollByDefault(TrainingDeviceInfo(platform: "ios", name: UIDevice.current.name))
        }
        KeyboardTrainingHooks.isTypingCaptureOn = { [weak self] in
            guard let device = self?.device else { return false }
            return device.isCapturing && device.includeTyping
        }
        KeyboardTrainingHooks.keepTyping = { [weak self] record in self?.keepTyping(record) }
        KeyboardTrainingHooks.keepKeystrokes = { [weak self] record in self?.keepKeystrokes(record) }
        KeyboardTrainingHooks.isDictationCaptureOn = { [weak self] in
            (self?.isCapturing ?? false) && fieldAllowsCapture()
        }
        guard device != nil else { return }
        // Answers to uploads started before iOS ended this keyboard arrive now.
        let uploader = uploader
        queue.async { uploader.connect() }
        guard lastSweep.map({ Date().timeIntervalSince($0) >= Self.sweepInterval }) ?? true else { return }
        lastSweep = Date()
        let store = store
        queue.async { store.sweep() }
    }

    /// The keyboard is going away: the stretch of keystrokes under way ends, and typing still
    /// buffered is written. A dictation kept since the last upload goes to the hub now, as does
    /// typing when nothing went for an hour.
    func keyboardWillDisappear() {
        KeyboardTrainingHooks.keyboardWillHide()
        flushTyping()
        guard device != nil else { return }
        let last = store.uploadStatus().lastAttemptAt ?? 0
        if keptSinceUpload || Date().timeIntervalSince1970 - last >= Self.typingUploadInterval {
            sendToHub()
        }
    }

    /// Keeps a Warm Session dictation the app staged, now that its text was typed or offered.
    /// `fieldTraits`: the field it was said in, nil when another keyboard started it. Returns the kept record.
    func keepWarmDictation(
        jobID: String, delivery: KeyboardTrainingDelivery, fieldTraits: String?, typingModelState: String
    ) -> TrainingDictationRecord? {
        guard isCapturing else {
            discardWarmDictation(jobID: jobID)
            return nil
        }
        let kept = store.keepStagedWarm(jobID: jobID) {
            delivery.write(to: &$0)
            $0.fieldTraits = fieldTraits
            $0.typingModelState = typingModelState
        }
        if kept != nil { scheduleUpload() }
        return kept
    }

    /// A Warm Session dictation that went nowhere capture allows (or the tray was tapped).
    func discardWarmDictation(jobID: String) {
        let store = store
        queue.async { store.discardStagedWarm(jobID: jobID) }
    }

    /// Keeps a finished dictation and moves its WAV into the day's folder. Returns the kept record
    /// (its `audioFile` nil when the audio couldn't be moved, which then stays the caller's).
    func keepDictation(_ record: TrainingDictationRecord, audio: URL?) -> TrainingDictationRecord? {
        guard isCapturing else { return nil }
        let kept = store.appendDictation(record, audio: audio)
        if kept?.audioFile != nil, lastCapCheck.map({ Date().timeIntervalSince($0) >= Self.capCheckInterval }) ?? true {
            lastCapCheck = Date()
            let store = store
            queue.async { store.sweep() }
        }
        if kept != nil { scheduleUpload() }
        return kept
    }

    private func scheduleUpload() {
        keptSinceUpload = true
        guard uploadTimer == nil else { return }
        uploadTimer = Timer.scheduledTimer(withTimeInterval: Self.uploadDelay, repeats: false) { _ in
            Task { @MainActor in KeyboardTrainingCapture.shared?.sendToHub() }
        }
    }

    /// Sends what's kept (only what changed) and the keyboard's diagnostics, off the main thread.
    private func sendToHub() {
        uploadTimer?.invalidate()
        uploadTimer = nil
        keptSinceUpload = false
        let uploader = uploader
        let diagnostics = [
            container.appendingPathComponent("Library/Application Support/diagnostics/keyboard.log"),
            container.appendingPathComponent("Library/Application Support/diagnostics/keyboard.prev.log"),
            container.appendingPathComponent(KeyboardBridge.folderName, isDirectory: true).appendingPathComponent("last-dictation.json"),
        ]
        queue.async {
            uploader.sendStore()
            uploader.sendDiagnostics(diagnostics)
        }
    }

    /// What became of a kept dictation.
    func keepOutcome(_ record: TrainingOutcomeRecord) {
        let store = store
        queue.async { store.appendOutcome(record) }
    }

    private func keepTyping(_ record: TrainingTypingRecord) {
        pendingTyping.append(record)
        if pendingTyping.count >= Self.typingBatch { flushTyping() }
    }

    /// A finished stretch of keystrokes is written at once (each is already a batch).
    private func keepKeystrokes(_ record: TrainingKeystrokeRecord) {
        let store = store
        queue.async { store.appendKeystrokes([record]) }
    }

    private func flushTyping() {
        guard !pendingTyping.isEmpty else { return }
        let batch = pendingTyping
        pendingTyping.removeAll()
        let store = store
        queue.async { store.appendTyping(batch) }
    }
}
#endif
