#if !os(watchOS)
import AfterwordCore
import AVFAudio
import Combine
import Foundation

/// App-scoped audio playback service supporting accurate seeking, transcript-segment tracking,
/// and safe AVAudioSession coordination on iOS.
@MainActor
final class AudioPlaybackService: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var loadedRecordingID: UUID?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTimeSeconds: TimeInterval = 0
    @Published private(set) var durationSeconds: TimeInterval = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var lastError: String?

    private var player: AVAudioPlayer?
    private var loadedURL: URL?
    private var pollTask: Task<Void, Never>?
    private let log: AppLog

    init(log: AppLog) {
        self.log = log
        super.init()
    }

    deinit {
        pollTask?.cancel()
    }

    var currentMilliseconds: Int {
        Int((currentTimeSeconds * 1_000.0).rounded())
    }

    func activeSegmentIndex(in transcript: Transcript?, for recordingID: UUID) -> Int? {
        guard loadedRecordingID == recordingID, let transcript, !transcript.segments.isEmpty else {
            return nil
        }
        let ms = currentMilliseconds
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
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        #endif

        let audioPlayer = try AVAudioPlayer(contentsOf: audioURL)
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

    func togglePlayPause(recordingID: UUID, audioURL: URL, knownDurationMs: Int? = nil) {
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
            startPolling()
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopPolling()
        if let player {
            currentTimeSeconds = clampTime(player.currentTime)
        }
    }

    func seek(toMilliseconds ms: Int, recordingID: UUID, audioURL: URL, knownDurationMs: Int? = nil, autoPlay: Bool = true) {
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
        player?.stop()
        player = nil
        loadedRecordingID = nil
        loadedURL = nil
        isPlaying = false
        currentTimeSeconds = 0
        durationSeconds = 0
    }

    func stopIfPlaying(recordingID: UUID) {
        if loadedRecordingID == recordingID {
            stop()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.stopPolling()
            self.currentTimeSeconds = 0
            self.player?.currentTime = 0
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let message = error?.localizedDescription ?? "Unknown decode error"
        Task { @MainActor in
            self.isPlaying = false
            self.stopPolling()
            self.lastError = "Audio decode error: \(message)"
            self.log.error("AVAudioPlayer decode error: \(message)")
        }
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player, self.isPlaying else { break }
                self.currentTimeSeconds = self.clampTime(player.currentTime)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func clampTime(_ seconds: TimeInterval) -> TimeInterval {
        let upper = max(durationSeconds, player?.duration ?? 0)
        guard upper > 0 else { return max(0, seconds) }
        return min(max(0, seconds), upper)
    }
}
#endif
