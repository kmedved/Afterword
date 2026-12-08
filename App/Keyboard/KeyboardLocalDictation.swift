import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Foundation
import UIKit
import os

/// In-keyboard dictation (iOS 26+): the hidden web view opens the microphone on the Dictate
/// key's touch-down so the first words aren't lost, the tap commits it, and Stop transcribes
/// the temporary WAV (with Parakeet or Cohere Nano in the keyboard when that's the engine and
/// it's loaded, `KeyboardParakeet` / `KeyboardCohereNano`, else `KeyboardSpeechEngine`), formats
/// it with the chosen style, and hands the text to the controller, which types it, or holds it
/// for the next keyboard if this one hid.
/// Each step checks `os_proc_available_memory()` first (`KeyboardMemoryGuard`); short headroom
/// reports `.blocked(.memory)` so the controller can offer Afterword's warm session instead.
@MainActor
final class KeyboardLocalDictation {
    enum Phase: Equatable {
        /// No capture.
        case idle
        /// The microphone is opening from a touch-down; not yet a dictation.
        case arming
        /// Tapped: waiting for the microphone.
        case starting
        case recording
        /// Stop tapped: the page flushes its last buffer, then the WAV is transcribed.
        case transcribing
    }

    enum Outcome: Equatable {
        case text(String, style: DictationStyle)
        case nothingHeard
        case blocked(KeyboardDictationBlock)
        case failed(String)
    }

    /// Longest in-keyboard dictation; Stop happens by itself after this.
    static let maxDuration: TimeInterval = 10 * 60
    /// Shorter captures than this hold no words.
    static let minDuration: TimeInterval = 0.3

    var onPhaseChange: ((Phase) -> Void)?
    /// Input loudness in dBFS while recording.
    var onLoudness: ((Float) -> Void)?
    /// Delivers a finished dictation; returns false when no keyboard is left to take it.
    var onOutcome: ((Outcome) -> Bool)?
    /// Where a finished dictation's text is held when no keyboard is left to type it, and the
    /// field it was started in. Captured when transcription starts, so the text survives the
    /// controller going away mid-transcription.
    var heldDictationBridge: () -> KeyboardBridge? = { nil }
    var jobDocument: UUID?
    /// The microphone couldn't open in the keyboard (permission, or the page failed).
    var onCaptureUnavailable: (() -> Void)?
    /// The style and vocabulary a finished dictation is formatted with, read as it finishes.
    var preferences: () -> KeyboardPreferences = { .default }

    private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { onPhaseChange?(phase) } }
    }
    private weak var hostView: UIView?
    private var capture: KeyboardWebCapture?
    private var pcm: KeyboardPCMFile?
    private var isCommitted = false
    private var style: DictationStyle = .polished
    private var stopFallback: DispatchWorkItem?
    /// Holds this dictation alive from Stop until `finishCapture` hands its WAV to the
    /// transcription task, so a keyboard controller going away mid-flush never drops it.
    private var retainedThroughFlush: KeyboardLocalDictation?
    /// Bridge captured at Stop so `finishCapture` can still hold the transcript if the controller
    /// deallocates during the 250 ms stop flush.
    private var retainedBridge: KeyboardBridge?
    private var durationLimit: DispatchWorkItem?
    private var transcription: Task<Void, Never>?
    /// `finishCapture` ran for this dictation (a page's "stopped" and the fallback both call it).
    private var isFinishing = false

    init(hostView: UIView) {
        self.hostView = hostView
        // Key haptics keep working while the microphone is open.
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
    }

    /// The WAV being written now, which a sweep must leave alone.
    var activeFileURL: URL? { pcm?.url }

    /// The Simulator runs extensions without a jetsam limit and reports zero headroom; on a
    /// device zero means the limit is reached.
    static var allowsZeroHeadroom: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    static func memoryDecision(for phase: KeyboardMemoryGuard.Phase) -> KeyboardMemoryGuard.Decision {
        KeyboardMemoryGuard.evaluate(available: memoryHeadroom, phase: phase, allowZeroAsUnlimited: allowsZeroHeadroom)
    }

    /// A dictation is under way (armed by a touch-down, or committed).
    var isActive: Bool { phase != .idle }

    /// Started and committed: the keyboard shows it.
    var isVisible: Bool { isCommitted && phase != .idle }

    static var memoryHeadroom: UInt64 { UInt64(os_proc_available_memory()) }

    /// The memory guard's decision for starting a capture now: a web view already made needs less.
    var captureMemory: KeyboardMemoryGuard.Decision {
        Self.memoryDecision(for: capture == nil ? .coldCapture : .warmCapture)
    }

    // MARK: - Starting

    /// Opens the microphone ahead of a tap. Returns false where memory is short.
    @discardableResult
    func arm() -> Bool {
        if phase != .idle { return true }
        guard captureMemory.isAllowed, let hostView else { return false }
        isCommitted = false
        isFinishing = false
        transcription?.cancel()
        transcription = nil
        let capture = self.capture ?? makeCapture(in: hostView)
        capture.attach(to: hostView)
        phase = .arming
        capture.start()
        return true
    }

    /// The tap: the armed capture becomes a dictation (arming now if the touch-down didn't).
    @discardableResult
    func begin(style: DictationStyle) -> Bool {
        if phase == .idle, !arm() { return false }
        guard phase == .arming else { return phase == .starting || phase == .recording }
        self.style = style
        isCommitted = true
        phase = pcm == nil ? .starting : .recording
        let limit = DispatchWorkItem { [weak self] in self?.stop() }
        durationLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxDuration, execute: limit)
        return true
    }

    func updateStyle(_ style: DictationStyle) {
        self.style = style
    }

    // MARK: - Ending

    /// The touch-down didn't become a dictation (a slide to the style menu, or another route).
    func discard() {
        guard phase == .arming, !isCommitted else { return }
        abandonCapture()
    }

    /// Stop: transcribe what was said, once the page hands over its last buffer.
    func stop() {
        guard isCommitted, phase == .starting || phase == .recording else { return }
        durationLimit?.cancel()
        durationLimit = nil
        phase = .transcribing
        capture?.stop()
        // A page that never answers (its process ended) still finishes.
        retainedThroughFlush = self
        retainedBridge = heldDictationBridge()
        // Strong on purpose: the fallback (or the page's "stopped") must run even if the
        // controller is gone; `finishCapture` and cleanup break the cycle.
        let fallback = DispatchWorkItem { self.finishCapture() }
        stopFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: fallback)
    }

    /// Cancel: nothing is transcribed and the audio is deleted.
    func cancel() {
        transcription?.cancel()
        transcription = nil
        abandonCapture()
    }

    /// The keyboard is hiding: an armed press is dropped, a dictation under way finishes
    /// without it (the controller holds the result for the next keyboard).
    func keyboardWillHide() {
        if !isCommitted {
            discard()
        } else if phase == .starting || phase == .recording {
            stop()
        }
    }

    /// iOS warned about memory: the idle web view (and its content process) goes. A dictation
    /// under way keeps its capture, since dropping it would lose what was said.
    func handleMemoryWarning() {
        guard phase == .idle else { return }
        releaseCapture()
    }

    // MARK: - Capture events

    private func makeCapture(in hostView: UIView) -> KeyboardWebCapture {
        let capture = KeyboardWebCapture(host: hostView)
        capture.onEvent = { [weak self] event in self?.handle(event) }
        self.capture = capture
        return capture
    }

    private func handle(_ event: KeyboardWebCapture.Event) {
        switch event {
        case .started(let sampleRate):
            guard phase == .arming || phase == .starting || phase == .recording else { return }
            if pcm == nil {
                do {
                    let url = KeyboardCaptureFiles.makeURL()
                    // Protected from any sweep until it's transcribed or discarded.
                    KeyboardCaptureFiles.protect(url)
                    do {
                        pcm = try KeyboardPCMFile(url: url, sampleRate: sampleRate)
                    } catch {
                        KeyboardCaptureFiles.discard(url)
                        throw error
                    }
                } catch {
                    return fail(.blocked(.captureUnavailable("Couldn't record in the keyboard")))
                }
            }
            if isCommitted, phase == .starting { phase = .recording }
        case .samples(let data, let peak):
            guard let pcm, phase != .idle else { return }
            pcm.append(data)
            onLoudness?(20 * log10(max(peak, 0.000_8)))
        case .stopped:
            if phase == .transcribing { finishCapture() }
        case .failed(let message):
            Logger.keyboard.error("in-keyboard capture failed: \(message, privacy: .public)")
            fail(.blocked(.captureUnavailable("The microphone isn't available in the keyboard")))
        case .processTerminated:
            releaseCapture()
            if phase == .transcribing {
                finishCapture()
            } else if isCommitted, phase == .recording, let pcm, pcm.duration >= Self.minDuration {
                // The page's process ended mid-dictation: transcribe what was already captured.
                durationLimit?.cancel()
                durationLimit = nil
                phase = .transcribing
                finishCapture()
            } else if phase != .idle {
                fail(.blocked(.captureUnavailable("The microphone stopped in the keyboard")))
            }
        }
    }

    private func fail(_ outcome: Outcome) {
        let wasCommitted = isCommitted
        abandonCapture()
        // A failed touch-down still tells the controller in-keyboard capture is unavailable,
        // so the tap that follows goes to the warm session; only a dictation reports it.
        if case .blocked(.captureUnavailable) = outcome { onCaptureUnavailable?() }
        if wasCommitted { deliver(outcome) }
    }

    private func deliver(_ outcome: Outcome) {
        _ = onOutcome?(outcome)
    }

    // MARK: - Transcribing

    private func finishCapture() {
        stopFallback?.cancel()
        stopFallback = nil
        // The page's "stopped", the 1.5 s fallback, and a process exit can each get here: only
        // the first finishes the dictation.
        guard phase == .transcribing, !isFinishing else { return }
        isFinishing = true
        // The transcription task (or the outcome below) owns the dictation from here.
        defer { retainedThroughFlush = nil }
        guard let pcm else {
            abandonCapture()
            deliver(.nothingHeard)
            return
        }
        self.pcm = nil
        pcm.close()
        let url = pcm.url
        guard pcm.duration >= Self.minDuration else {
            KeyboardCaptureFiles.discard(url)
            finishIdle()
            deliver(pcm.writeErrors > 0 ? .failed("Couldn't record in the keyboard") : .nothingHeard)
            return
        }
        guard Self.memoryDecision(for: .transcription).isAllowed else {
            KeyboardCaptureFiles.discard(url)
            finishIdle()
            deliver(.blocked(.memory))
            return
        }
        guard #available(iOS 26.0, *) else {
            KeyboardCaptureFiles.discard(url)
            finishIdle()
            deliver(.blocked(.captureUnavailable("Dictating in the keyboard needs iOS 26")))
            return
        }
        let preferences = preferences()
        let style = style
        let audioSeconds = pcm.duration
        // Taken now (falling back to the bridge captured at Stop if the controller already went away).
        let bridge = heldDictationBridge() ?? retainedBridge
        retainedBridge = nil
        let document = jobDocument
        transcription = Task { [weak self] in
            defer { KeyboardCaptureFiles.discard(url) }
            let outcome: Outcome
            do {
                let raw = try await Self.recognize(url, audioSeconds: audioSeconds, preferences: preferences)
                // Formatting is pure string work: off the main actor, so typing never stalls.
                let formatted = await Task.detached(priority: .userInitiated) {
                    DictationFormatter.format(raw, style: style, vocabulary: preferences.vocabulary, options: preferences.formatting)
                }.value
                outcome = formatted.isEmpty ? .nothingHeard : .text(formatted, style: style)
            } catch is CancellationError {
                return
            } catch KeyboardSpeechEngine.Failure.empty {
                outcome = .nothingHeard
            } catch KeyboardSpeechEngine.Failure.needsApp {
                outcome = .blocked(.speechModel)
            } catch KeyboardSpeechEngine.Failure.unavailable {
                outcome = .blocked(.captureUnavailable("Apple Speech isn't available in the keyboard"))
            } catch {
                outcome = .failed("Couldn't transcribe")
            }
            guard !Task.isCancelled else { return }
            guard let self else {
                if case .text(let text, let style) = outcome {
                    bridge?.setHeldDictation(KeyboardHeldDictation(text: text, document: document, style: style))
                }
                return
            }
            self.transcription = nil
            self.finishIdle()
            let delivered = self.onOutcome?(outcome) ?? false
            if !delivered, case .text(let text, let style) = outcome {
                bridge?.setHeldDictation(KeyboardHeldDictation(text: text, document: document, style: style))
            }
        }
    }

    /// The dictation's raw text: Parakeet or Cohere Nano in the keyboard when it's the engine and
    /// can take this recording, else Apple Speech, with the reason in the diagnostics log (never
    /// the text).
    @available(iOS 26.0, *)
    static func recognize(_ url: URL, audioSeconds: Double, preferences: KeyboardPreferences) async throws -> String {
        let started = ContinuousClock.now
        var fallback = ""
        switch preferences.warmEngine {
        case .parakeet:
            let variant = preferences.parakeetVariant
            switch await KeyboardParakeet.shared.transcribe(url, audioSeconds: audioSeconds, variant: variant) {
            case .success(let transcript) where !transcript.text.isEmpty:
                KeyboardDiagnostics.log.info("dictation: engine=\(variant) audio=\(Self.seconds(audioSeconds)) total=\(started.duration(to: .now))")
                return transcript.text
            case .success:
                fallback = " (\(variant) heard nothing)"
            case .failure(let unavailable):
                fallback = " (\(variant) \(unavailable.reason))"
            }
        case .cohereNano:
            let engine = KeyboardCohereNano.engineID
            switch await KeyboardCohereNano.shared.transcribe(url, audioSeconds: audioSeconds) {
            case .success(let transcript) where !transcript.text.isEmpty:
                KeyboardDiagnostics.log.info("dictation: engine=\(engine) audio=\(Self.seconds(audioSeconds)) total=\(started.duration(to: .now))")
                return transcript.text
            case .success:
                fallback = " (\(engine) heard nothing)"
            case .failure(let unavailable):
                fallback = " (\(engine) \(unavailable.reason))"
            }
        case .appleSpeech:
            break
        }
        let text = try await KeyboardSpeechEngine.transcribe(url, hints: preferences.vocabulary.recognitionHints)
        KeyboardDiagnostics.log.info("dictation: engine=apple-speech\(fallback) audio=\(Self.seconds(audioSeconds)) total=\(started.duration(to: .now))")
        return text
    }

    private static func seconds(_ value: Double) -> String { String(format: "%.1f s", value) }

    private func finishIdle() {
        retainedBridge = nil
        isCommitted = false
        isFinishing = false
        phase = .idle
    }

    // MARK: - Cleanup

    private func abandonCapture() {
        stopFallback?.cancel()
        stopFallback = nil
        retainedThroughFlush = nil
        retainedBridge = nil
        durationLimit?.cancel()
        durationLimit = nil
        if phase == .arming || phase == .starting || phase == .recording {
            capture?.stop()
        }
        if let pcm {
            pcm.close()
            KeyboardCaptureFiles.discard(pcm.url)
        }
        pcm = nil
        isCommitted = false
        isFinishing = false
        phase = .idle
    }

    private func releaseCapture() {
        capture?.tearDown()
        capture = nil
    }
}

extension Logger {
    static let keyboard = Logger(subsystem: "Afterword.Keyboard", category: "dictation")
}
