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
/// A recording is never lost to a model that isn't ready: it's saved as a
/// `KeyboardPendingRecording` as it starts transcribing, a dictation with nothing else to take it
/// waits for the chosen model to finish loading, and one no engine could transcribe (or that iOS
/// ended the keyboard during) is transcribed by the next keyboard (`KeyboardPendingRecordings`).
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
    /// The typing model's state as the diagnostics log names it ("loaded", "off", ...).
    var typingModelState: () -> String = { "off" }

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
    /// The loudest sample this dictation captured (0...1), for the diagnostics log.
    private var capturePeak: Float = 0
    /// When Stop was tapped for the latest dictation (its Stop-to-field time in the log).
    private(set) var lastStoppedAt: ContinuousClock.Instant?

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
        capturePeak = 0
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
        lastStoppedAt = .now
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
            capturePeak = max(capturePeak, peak)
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
        guard #available(iOS 26.0, *) else {
            KeyboardCaptureFiles.discard(url)
            finishIdle()
            deliver(.blocked(.captureUnavailable("Dictating in the keyboard needs iOS 26")))
            return
        }
        let preferences = preferences()
        // Taken now (falling back to the bridge captured at Stop if the controller already went away).
        let bridge = heldDictationBridge() ?? retainedBridge
        retainedBridge = nil
        let document = jobDocument
        // Stop to the page's last buffer (the 1.5 s fallback when the page never answers).
        let flush = lastStoppedAt.map { Self.seconds($0.duration(to: .now)) }
        let context = KeyboardTranscriptionContext(peak: capturePeak, typingState: typingModelState(), flush: flush)
        // Saved before anything else: if no engine can transcribe it now, or iOS ends the
        // keyboard mid-way, the next keyboard transcribes it.
        let record = KeyboardPendingRecording(fileName: url.lastPathComponent, document: document, style: style, seconds: pcm.duration)
        KeyboardPendingRecordings.begin(record, bridge: bridge)
        if !Self.memoryDecision(for: .transcription).isAllowed {
            // The idle web view's memory goes first: a dictation is worth more than a warm microphone.
            releaseCapture()
        }
        guard Self.memoryDecision(for: .transcription).isAllowed else {
            KeyboardDiagnostics.log.warning(KeyboardDiagnosticsLine.render(
                "dictation:",
                [("engine", "none"), ("result", "kept"), ("reason", "short of memory"),
                 ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1))] + KeyboardParakeet.memory().fields
            ))
            KeyboardPendingRecordings.end(record, bridge: bridge, keep: true)
            finishIdle()
            deliver(.blocked(.memory))
            return
        }
        transcription = Task { [weak self] in
            let finished = await Self.transcribe(url, record: record, preferences: preferences, context: context)
            // Cancelled: nothing is transcribed and the audio is deleted.
            guard let finished, !Task.isCancelled else {
                KeyboardPendingRecordings.end(record, bridge: bridge, keep: false)
                return
            }
            let outcome = finished.outcome
            guard let self else {
                if case .text(let text, let style) = outcome {
                    bridge?.setHeldDictation(KeyboardHeldDictation(text: text, document: document, style: style))
                }
                KeyboardPendingRecordings.end(record, bridge: bridge, keep: finished.keep)
                return
            }
            self.transcription = nil
            self.finishIdle()
            let delivered = self.onOutcome?(outcome) ?? false
            if !delivered, case .text(let text, let style) = outcome {
                bridge?.setHeldDictation(KeyboardHeldDictation(text: text, document: document, style: style))
            }
            KeyboardPendingRecordings.end(record, bridge: bridge, keep: finished.keep)
        }
    }

    /// A transcription's outcome, and whether its recording is kept for another try.
    struct Finished {
        let outcome: Outcome
        let keep: Bool
    }

    /// How long a dictation with nothing else to take it waits for the chosen model to finish
    /// loading (the first load compiles it: 26 s for Cohere Nano on an iPhone Duo).
    static let loadPatience: Duration = .seconds(60)

    /// What `recognize` did, for the diagnostics line.
    struct Trace {
        let selected: WarmSessionEngine
        /// The engine whose text it is ("none" if none finished).
        var engine: String?
        /// Why the chosen engine didn't take it, when another did.
        var fallback: String?
        var waited: Duration?
        /// "text", "empty" (nothing heard), or "kept" (no engine transcribed it).
        var result = "kept"
        var reason: String?
    }

    /// Transcribes and formats `url` (`record` says its length and style) and logs one
    /// `dictation:` line: the engine, the result, and why another engine took it (never the
    /// text). Nil when cancelled. `retry`: a recording an earlier keyboard left.
    @available(iOS 26.0, *)
    static func transcribe(
        _ url: URL,
        record: KeyboardPendingRecording,
        preferences: KeyboardPreferences,
        context: KeyboardTranscriptionContext,
        retry: Bool = false
    ) async -> Finished? {
        let started = ContinuousClock.now
        var trace = Trace(selected: preferences.warmEngine)
        let finished: Finished
        do {
            let raw = try await recognize(url, audioSeconds: record.seconds, preferences: preferences, trace: &trace)
            // Formatting is pure string work: off the main actor, so typing never stalls.
            let formatted = await Task.detached(priority: .userInitiated) {
                DictationFormatter.format(raw, style: record.style, vocabulary: preferences.vocabulary, options: preferences.formatting)
            }.value
            trace.result = formatted.isEmpty ? "empty" : "text"
            finished = Finished(outcome: formatted.isEmpty ? .nothingHeard : .text(formatted, style: record.style), keep: false)
        } catch is CancellationError {
            return nil
        } catch KeyboardSpeechEngine.Failure.empty {
            trace.result = "empty"
            finished = Finished(outcome: .nothingHeard, keep: false)
        } catch KeyboardSpeechEngine.Failure.needsApp {
            trace.reason = "apple speech model not installed"
            finished = Finished(outcome: .blocked(.speechModel), keep: true)
        } catch KeyboardSpeechEngine.Failure.unavailable {
            trace.reason = "apple speech unavailable"
            finished = Finished(outcome: .blocked(.captureUnavailable("Apple Speech isn't available in the keyboard")), keep: true)
        } catch {
            trace.reason = "failed"
            finished = Finished(outcome: .failed("Couldn't transcribe yet. Kept to try again"), keep: true)
        }
        let fields: [(String, String?)] = [
            ("engine", trace.engine ?? "none"),
            ("result", trace.result),
            ("selected", trace.selected.rawValue),
            ("fallback", trace.fallback),
            ("reason", trace.reason),
            ("waited", trace.waited.map { KeyboardDiagnosticsLine.seconds(Self.seconds($0)) }),
            ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1)),
            ("peakDBFS", retry ? nil : context.peakDBFS),
            ("flush", context.flush.map { KeyboardDiagnosticsLine.seconds($0) }),
            ("total", KeyboardDiagnosticsLine.seconds(Self.seconds(started.duration(to: .now)))),
            ("typing", context.typingState),
            ("typingReady", context.typingState == "loaded" ? "true" : "false"),
            ("pending", retry ? "retry" : nil),
            ("attempt", retry ? String(record.attempts) : nil),
        ]
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("dictation:", fields + KeyboardParakeet.memory().fields))
        return finished
    }

    /// The dictation's raw text: Parakeet or Cohere Nano in the keyboard when it's the engine and
    /// can take this recording, else Apple Speech. Empty text from the chosen model is silence
    /// (no engine returned empty text for any of the bench's 542 speech clips), never a reason to
    /// ask Apple Speech again. When the chosen model is still loading and Apple Speech's model
    /// isn't installed, it waits for the load rather than lose the recording.
    @available(iOS 26.0, *)
    static func recognize(_ url: URL, audioSeconds: Double, preferences: KeyboardPreferences, trace: inout Trace) async throws -> String {
        switch preferences.warmEngine {
        case .parakeet:
            let variant = preferences.parakeetVariant
            let parakeet = KeyboardParakeet.shared
            var result = await parakeet.transcribe(url, audioSeconds: audioSeconds, variant: variant)
            if case .failure(let unavailable) = result, unavailable.reason == KeyboardParakeet.Unavailable.stillLoading,
               await !KeyboardSpeechEngine.isInstalledNow() {
                let waitStarted = ContinuousClock.now
                let ready = try await parakeet.waitForLoad(of: variant, timeout: loadPatience)
                trace.waited = waitStarted.duration(to: .now)
                if ready { result = await parakeet.transcribe(url, audioSeconds: audioSeconds, variant: variant) }
            }
            switch result {
            case .success(let transcript):
                trace.engine = variant
                return transcript.text
            case .failure(let unavailable):
                trace.fallback = unavailable.reason
            }
        case .cohereNano:
            let nano = KeyboardCohereNano.shared
            var result = await nano.transcribe(url, audioSeconds: audioSeconds)
            if case .failure(let unavailable) = result, unavailable.reason == KeyboardCohereNano.Unavailable.stillLoading,
               await !KeyboardSpeechEngine.isInstalledNow() {
                let waitStarted = ContinuousClock.now
                let ready = try await nano.waitForLoad(timeout: loadPatience)
                trace.waited = waitStarted.duration(to: .now)
                if ready { result = await nano.transcribe(url, audioSeconds: audioSeconds) }
            }
            switch result {
            case .success(let transcript):
                trace.engine = KeyboardCohereNano.engineID
                return transcript.text
            case .failure(let unavailable):
                trace.fallback = unavailable.reason
            }
        case .appleSpeech:
            break
        }
        trace.engine = "apple-speech"
        return try await KeyboardSpeechEngine.transcribe(url, hints: preferences.vocabulary.recognitionHints)
    }

    nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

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

/// What a dictation's diagnostics line says beside its engine: how loud the capture got, and the
/// typing model's state as it finished (never text).
struct KeyboardTranscriptionContext: Sendable {
    /// The loudest sample in dBFS ("-23"), nil when unknown (a retried recording).
    let peakDBFS: String?
    let typingState: String
    /// Seconds from Stop until the page handed over its last buffer, nil when unknown.
    let flush: Double?

    init(peak: Float?, typingState: String, flush: Double? = nil) {
        peakDBFS = peak.map { String(format: "%.0f", 20 * log10(max($0, 0.000_01))) }
        self.typingState = typingState
        self.flush = flush
    }
}

/// The keyboard's one `KeyboardPendingRecording`: saved as each dictation starts transcribing,
/// forgotten (and its WAV deleted) once its text is delivered or nothing was heard, and kept when
/// no engine could transcribe it, for the next keyboard to transcribe (`retry`). Its record lives
/// in the App Group bridge; its WAV in this extension's temporary folder.
@MainActor
enum KeyboardPendingRecordings {
    /// Recordings being transcribed in this process now (a dictation, or a retry).
    private static var inFlight: Set<String> = []

    static func fileURL(for record: KeyboardPendingRecording) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(record.fileName)
    }

    /// A dictation starts transcribing: its record takes the place of any older one, whose WAV
    /// goes unless it's being transcribed now.
    static func begin(_ record: KeyboardPendingRecording, bridge: KeyboardBridge?) {
        inFlight.insert(record.id)
        guard let bridge else { return }
        if let older = bridge.pendingRecording, older.id != record.id, !inFlight.contains(older.id) {
            KeyboardCaptureFiles.discard(fileURL(for: older))
            log("replaced", older)
        }
        bridge.setPendingRecording(record)
    }

    /// Its transcription ended. Kept: the record stays (marked as reported) for the next keyboard.
    /// Otherwise (delivered, nothing heard, cancelled, or replaced by a newer one) the WAV and its
    /// record go.
    static func end(_ record: KeyboardPendingRecording, bridge: KeyboardBridge?, keep: Bool) {
        inFlight.remove(record.id)
        if keep, let bridge, bridge.pendingRecording?.id == record.id {
            var kept = record
            kept.reported = true
            if kept.disposition() == .retry {
                bridge.setPendingRecording(kept)
                log("kept", kept)
                return
            }
        }
        KeyboardCaptureFiles.discard(fileURL(for: record))
        if bridge?.clearPendingRecording(id: record.id) == true, keep { log("discarded", record) }
    }

    /// As a keyboard loads, before the capture-file sweep: the pending recording's WAV is kept from
    /// the sweep, or deleted with its record when it's expired, tried too often, or gone.
    static func protectFromSweep(bridge: KeyboardBridge?) {
        guard let bridge, let record = bridge.pendingRecording, !inFlight.contains(record.id) else { return }
        let url = fileURL(for: record)
        if record.disposition() == .discard || !FileManager.default.fileExists(atPath: url.path) {
            KeyboardCaptureFiles.discard(url)
            bridge.clearPendingRecording(id: record.id)
            log("discarded", record)
        } else {
            KeyboardCaptureFiles.protect(url)
        }
    }

    /// Transcribes the recording an earlier keyboard left, when there is one and it isn't under
    /// way already. `deliver` gets its text, its style, and the field it may type itself into
    /// (nil: offer it as Paste dictation, `KeyboardPendingRecording.insertDocument`).
    @available(iOS 26.0, *)
    static func retry(
        bridge: KeyboardBridge?,
        preferences: KeyboardPreferences,
        typingState: String,
        deliver: @escaping @MainActor (String, DictationStyle, UUID?) -> Void
    ) {
        guard let bridge, let found = bridge.pendingRecording, !inFlight.contains(found.id) else { return }
        let url = fileURL(for: found)
        guard found.disposition() == .retry, FileManager.default.fileExists(atPath: url.path) else {
            return protectFromSweep(bridge: bridge)
        }
        let insertInto = found.insertDocument()
        var record = found
        // Counted before it starts, so a recording that ends the keyboard can't do so forever.
        record.attempts += 1
        bridge.setPendingRecording(record)
        inFlight.insert(record.id)
        KeyboardCaptureFiles.protect(url)
        log("retrying", record)
        let context = KeyboardTranscriptionContext(peak: nil, typingState: typingState)
        Task { @MainActor in
            let finished = await KeyboardLocalDictation.transcribe(url, record: record, preferences: preferences, context: context, retry: true)
            if case .text(let text, let style)? = finished?.outcome {
                deliver(text, style, insertInto)
            }
            end(record, bridge: bridge, keep: finished?.keep ?? false)
        }
    }

    private static func log(_ action: String, _ record: KeyboardPendingRecording) {
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("pending:", [
            "action": action,
            "id": String(record.id.prefix(8)),
            "attempts": String(record.attempts),
            "reported": record.reported ? "true" : "false",
            "audio": KeyboardDiagnosticsLine.seconds(record.seconds, places: 1),
            "age": KeyboardDiagnosticsLine.seconds(Date().timeIntervalSince1970 - record.recordedAt, places: 0),
        ]))
    }
}
