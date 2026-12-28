#if !os(watchOS)
import AfterwordCore
import AVFAudio
import SwiftUI

/// Audio held in memory: a Notes attachment, decrypted to be played. Making one reads its length and never touches the
/// audio session. Nil when this device can't play it.
struct NoteAudio {
    let id: UUID
    let duration: TimeInterval
    private let data: Data
    private let typeHint: String?

    init?(id: UUID, data: Data, typeHint: String?) {
        self.id = id
        self.data = data
        self.typeHint = typeHint
        guard let player = try? Self.player(data, typeHint) else { return nil }
        duration = max(0, player.duration)
    }

    fileprivate func makePlayer() throws -> AVAudioPlayer { try Self.player(data, typeHint) }

    private static func player(_ data: Data, _ typeHint: String?) throws -> AVAudioPlayer {
        if let typeHint, let player = try? AVAudioPlayer(data: data, fileTypeHint: typeHint) { return player }
        return try AVAudioPlayer(data: data)
    }
}

/// App-scoped audio playback service supporting accurate seeking, transcript-segment tracking,
/// and safe AVAudioSession coordination on iOS.
@MainActor
@Observable
final class AudioPlaybackService: NSObject, AVAudioPlayerDelegate {
    private(set) var loadedRecordingID: UUID?
    private(set) var isPlaying = false
    /// Moves ten times a second while playing: only small views of their own should read it.
    private(set) var currentTimeSeconds: TimeInterval = 0
    private(set) var durationSeconds: TimeInterval = 0
    private(set) var playbackRate: Float = 1.0
    private(set) var lastError: String?

    private var player: AVAudioPlayer?
    private var loadedURL: URL?
    private var pollTask: Task<Void, Never>?
    private var wasPlayingBeforeInterruption = false
    private let log: AppLog

    /// Returns false while another component (e.g. an active recording) owns the shared `AVAudioSession`,
    /// so pausing or stopping playback never deactivates it underneath that component.
    var shouldDeactivateSessionOnStop: @MainActor () -> Bool = { true }

    /// Called right before playback activates `.playback` on the shared `AVAudioSession` (including
    /// loading to scrub or resuming after an interruption), so a warm dictation session yields first.
    var onWillActivatePlayback: @MainActor () -> Void = {}

    init(log: AppLog) {
        self.log = log
        super.init()
        installAudioSessionObservers()
    }

    func activeSegmentIndex(in transcript: Transcript?, for recordingID: UUID) -> Int? {
        guard loadedRecordingID == recordingID, let transcript, !transcript.segments.isEmpty else {
            return nil
        }
        let ms = Int((currentTimeSeconds * 1_000.0).rounded())
        if let exact = transcript.segments.first(where: { ms >= $0.startMs && ms <= $0.endMs }) {
            return exact.index
        }
        if isPlaying || currentTimeSeconds > 0 {
            return transcript.segments.last(where: { $0.startMs <= ms })?.index
        }
        return nil
    }

    func loadIfNeeded(recordingID: UUID, audioURL: URL, knownDurationMs: Int? = nil) throws {
        if loadedRecordingID == recordingID, loadedURL == audioURL, player != nil {
            return
        }
        stop()
        // Open the file before touching the session: one that can't be opened must not stop the user's music,
        // close a warm dictation's microphone, or leave the session active.
        let audioPlayer = try AVAudioPlayer(contentsOf: audioURL)
        #if os(iOS)
        onWillActivatePlayback()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        #endif

        audioPlayer.delegate = self
        audioPlayer.enableRate = true
        audioPlayer.rate = playbackRate
        audioPlayer.prepareToPlay()

        player = audioPlayer
        loadedRecordingID = recordingID
        loadedURL = audioURL
        currentTimeSeconds = 0
        let knownSeconds = knownDurationMs.map { TimeInterval($0) / 1_000.0 } ?? 0
        // Prefer exact AVAudioFile-measured manifest duration over ADTS header estimates when available.
        durationSeconds = knownSeconds > 0 ? knownSeconds : max(0, audioPlayer.duration)
        lastError = nil
    }

    /// Loads an attachment without touching the audio session; `play()` takes it, as for a recording.
    private func loadIfNeeded(_ audio: NoteAudio) throws {
        if loadedRecordingID == audio.id, player != nil { return }
        let audioPlayer = try audio.makePlayer()
        stop()
        audioPlayer.delegate = self
        audioPlayer.enableRate = true
        audioPlayer.rate = playbackRate
        player = audioPlayer
        loadedRecordingID = audio.id
        durationSeconds = audio.duration
        lastError = nil
    }

    /// Ask `AfterwordStore.toggleNoteAudio`, which checks that nothing is being recorded or dictated.
    func togglePlayPause(_ audio: NoteAudio) {
        do {
            try loadIfNeeded(audio)
            if isPlaying { pause() } else { play() }
        } catch {
            lastError = "Playback failed: \(error.localizedDescription)"
            log.error("AudioPlaybackService failed for attachment \(audio.id): \(error)")
        }
    }

    func seek(_ audio: NoteAudio, toSeconds seconds: TimeInterval) {
        guard (try? loadIfNeeded(audio)) != nil else { return }
        seek(toSeconds: seconds)
    }

    func clearLastError() {
        lastError = nil
    }

    func togglePlayPause(recordingID: UUID, audioURL: URL, knownDurationMs: Int? = nil) {
        lastError = nil
        do {
            try loadIfNeeded(recordingID: recordingID, audioURL: audioURL, knownDurationMs: knownDurationMs)
            if isPlaying {
                pause()
            } else {
                play()
            }
        } catch {
            lastError = "Playback failed: \(error.localizedDescription)"
            log.error("AudioPlaybackService failed for \(recordingID): \(error)")
        }
    }

    func play() {
        guard let player else { return }
        #if os(iOS)
        onWillActivatePlayback()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        } catch {
            log.warning("Failed activating playback audio session: \(error)")
        }
        #endif
        player.rate = playbackRate
        if player.currentTime >= max(0, durationSeconds - 0.05), durationSeconds > 0 {
            player.currentTime = 0
        }
        if player.play() {
            isPlaying = true
            lastError = nil
            startPolling()
        } else {
            isPlaying = false
            lastError = "Playback could not start. Another app may be using audio."
            log.error("AVAudioPlayer.play() returned false for \(loadedRecordingID?.uuidString ?? "unknown recording")")
            deactivateSessionIfAllowed()
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        wasPlayingBeforeInterruption = false
        stopPolling()
        if let player {
            currentTimeSeconds = clampTime(player.currentTime)
        }
        deactivateSessionIfAllowed()
    }

    func seek(toMilliseconds ms: Int, recordingID: UUID, audioURL: URL, knownDurationMs: Int? = nil, autoPlay: Bool = true) {
        lastError = nil
        do {
            try loadIfNeeded(recordingID: recordingID, audioURL: audioURL, knownDurationMs: knownDurationMs)
            let seconds = clampTime(TimeInterval(max(0, ms)) / 1_000.0)
            player?.currentTime = seconds
            currentTimeSeconds = seconds
            if autoPlay && !isPlaying {
                play()
            }
        } catch {
            lastError = "Seek failed: \(error.localizedDescription)"
            log.error("AudioPlaybackService seek failed for \(recordingID): \(error)")
        }
    }

    func seek(toSeconds seconds: TimeInterval) {
        guard let player else { return }
        let clamped = clampTime(seconds)
        player.currentTime = clamped
        currentTimeSeconds = clamped
    }

    func skip(bySeconds delta: TimeInterval) {
        seek(toSeconds: currentTimeSeconds + delta)
    }

    func setPlaybackRate(_ rate: Float) {
        let clamped = min(max(rate, 0.5), 2.5)
        playbackRate = clamped
        player?.rate = clamped
    }

    func stop() {
        stopPolling()
        let hadPlayer = player != nil
        player?.stop()
        player = nil
        loadedRecordingID = nil
        loadedURL = nil
        isPlaying = false
        wasPlayingBeforeInterruption = false
        currentTimeSeconds = 0
        durationSeconds = 0
        if hadPlayer {
            deactivateSessionIfAllowed()
        }
    }

    func stopIfPlaying(recordingID: UUID) {
        if loadedRecordingID == recordingID {
            stop()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedPlayer = ObjectIdentifier(player)
        Task { @MainActor in
            // Ignore late callbacks from a player that was already replaced by another recording.
            guard let current = self.player, ObjectIdentifier(current) == finishedPlayer else { return }
            self.isPlaying = false
            self.wasPlayingBeforeInterruption = false
            self.stopPolling()
            self.currentTimeSeconds = 0
            current.currentTime = 0
            self.deactivateSessionIfAllowed()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let message = error?.localizedDescription ?? "Unknown decode error"
        let failedPlayer = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == failedPlayer else { return }
            self.isPlaying = false
            self.wasPlayingBeforeInterruption = false
            self.stopPolling()
            self.lastError = "Audio decode error: \(message)"
            self.log.error("AVAudioPlayer decode error: \(message)")
        }
    }

    // MARK: - Audio Session

    /// Never removed: the service lives as long as the app.
    private func installAudioSessionObservers() {
        #if os(iOS)
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        }
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                // Headphones unplugged / AirPods disconnected: never continue out loud on the speaker.
                guard let self, self.isPlaying,
                      rawReason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                self.pause()
            }
        }
        #endif
    }

    #if os(iOS)
    private func handleInterruption(rawType: UInt?, rawOptions: UInt) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            // AVAudioPlayer pauses itself on interruption (phone call, Siri, alarm); mirror that state.
            guard isPlaying else { return }
            wasPlayingBeforeInterruption = true
            isPlaying = false
            stopPolling()
            if let player {
                currentTimeSeconds = clampTime(player.currentTime)
            }
        case .ended:
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            let resume = wasPlayingBeforeInterruption && shouldResume && player != nil
            wasPlayingBeforeInterruption = false
            if resume {
                play()
            }
        @unknown default:
            break
        }
    }
    #endif

    private func deactivateSessionIfAllowed() {
        #if os(iOS)
        guard shouldDeactivateSessionOnStop() else { return }
        let session = AVAudioSession.sharedInstance()
        // Only release a session this service configured for playback; recording uses `.playAndRecord`.
        guard session.category == .playback else { return }
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            log.warning("Failed deactivating playback audio session: \(error)")
        }
        #endif
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player, self.isPlaying else { break }
                self.currentTimeSeconds = self.clampTime(player.currentTime)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func clampTime(_ seconds: TimeInterval) -> TimeInterval {
        // Prefer the manifest's measured duration: AVAudioPlayer over-reports ADTS `.aac` durations by 1.4–2.8×.
        let upper = durationSeconds > 0 ? durationSeconds : (player?.duration ?? 0)
        guard upper > 0 else { return max(0, seconds) }
        return min(max(0, seconds), upper)
    }
}

/// Keeps `activeIndex` on the transcript segment being played. An empty view of its own, so the position's ten updates
/// a second end here instead of redrawing the transcript.
struct ActiveSegmentTracker: View {
    let playback: AudioPlaybackService
    let transcript: Transcript?
    let recordingID: UUID
    @Binding var activeIndex: Int?

    var body: some View {
        let index = playback.activeSegmentIndex(in: transcript, for: recordingID)
        Color.clear.onChange(of: index, initial: true) { activeIndex = index }
    }
}
#endif
