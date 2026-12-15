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
/// sticks), and everything expires on its own.
/// Distribution builds don't compile this file.
@MainActor
final class KeyboardTrainingCapture {
    static let shared: KeyboardTrainingCapture? = KeyboardKitStorage.containerURL.map {
        KeyboardTrainingCapture(store: TrainingStore(root: $0.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true)))
    }

    /// At most this often, the keyboard deletes what has expired as it opens.
    static let sweepInterval: TimeInterval = 10 * 60
    /// At most this often, a kept dictation is followed by a sweep, so the storage cap holds
    /// through a long session.
    static let capCheckInterval: TimeInterval = 60
    static let typingBatch = 16

    let store: TrainingStore
    private let queue = DispatchQueue(label: "afterword.keyboard.training", qos: .utility)
    private var device: TrainingDeviceInfo?
    private var lastSweep: Date?
    private var lastCapCheck: Date?
    private var pendingTyping: [TrainingTypingRecord] = []

    init(store: TrainingStore) {
        self.store = store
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
        guard device != nil, lastSweep.map({ Date().timeIntervalSince($0) >= Self.sweepInterval }) ?? true else { return }
        lastSweep = Date()
        let store = store
        queue.async { store.sweep() }
    }

    /// The keyboard is going away: the stretch of keystrokes under way ends, and typing still
    /// buffered is written.
    func keyboardWillDisappear() {
        KeyboardTrainingHooks.keyboardWillHide()
        flushTyping()
    }

    /// Keeps a typed dictation and moves its WAV into the day's folder. Returns the kept record
    /// (its `audioFile` nil when the audio couldn't be moved, which then stays the caller's).
    func keepDictation(_ record: TrainingDictationRecord, audio: URL?) -> TrainingDictationRecord? {
        guard isCapturing else { return nil }
        let kept = store.appendDictation(record, audio: audio)
        if kept?.audioFile != nil, lastCapCheck.map({ Date().timeIntervalSince($0) >= Self.capCheckInterval }) ?? true {
            lastCapCheck = Date()
            let store = store
            queue.async { store.sweep() }
        }
        return kept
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
