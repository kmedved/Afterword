import Foundation
import os

/// Push-to-talk recognition on a model that decodes whole windows (Cohere, Parakeet).
///
/// Complete windows are decoded once each, in order, as they fill. The window still being spoken is decoded again
/// and again: 60 ms into every pause, and every `cadence` of new sound (less often on a model that needs more than a
/// third of that time). Each result goes to the HUD, and the newest one becomes the dictation's text when nothing
/// but the room followed it, so the text is usually ready by the time the release tail ends.
///
/// A soft last word must never be left out (CBT-87). `finish()` therefore takes that result only if it covers
/// everything up to 60 ms past the last sound (`DictationRoomLevel.soundUpTo`: 4 dB above the room, or 2.5 dB in the
/// high frequencies of a final consonant; the release tail's own rule is 8 dB). Otherwise it decodes the whole open
/// window.
public final class DictationWindowSession: Sendable {
    private static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * 16_000)

    private struct Job: Sendable {
        let samples: [Float]
        /// How much of the dictation it covers, for the open window; nil for a complete one.
        let upTo: Int?
        /// The text can't do without it: a complete window, or the open one once the dictation is over.
        let isNeeded: Bool
    }

    private struct State: Sendable {
        /// 60 ms: a pause long enough to decode at, and what a decode must hold past the last sound.
        static let pause = 960

        var windows: WhisperUtteranceDecoder.WindowBuffer
        /// How much new sound is worth another decode while it goes on.
        var spacing: Int
        var room = DictationRoomLevel()
        /// Complete windows waiting for their decode, and the text of the decoded ones.
        var complete: [[Float]] = []
        var texts: [String] = []
        /// The open window's newest decode.
        var open: (upTo: Int, text: String)?
        /// How much had been said when the open window was last decoded.
        var asked = 0
        var isClosed = false
        var hasEnded = false

        mutating func next() -> Job? {
            if !complete.isEmpty { return Job(samples: complete.removeFirst(), upTo: nil, isNeeded: true) }
            let total = windows.totalSamples, sound = room.soundUpTo
            guard open?.upTo ?? 0 < min(total, sound + Self.pause) else { return nil }
            let hasPaused = total >= sound + Self.pause && asked < sound + Self.pause
            guard isClosed || (sound > 0 && (hasPaused || total - asked >= spacing)),
                  let samples = windows.openWindow else { return nil }
            asked = total
            return Job(samples: samples, upTo: total, isNeeded: isClosed)
        }
    }

    /// The text so far, each time it changes.
    public let partials: AsyncStream<String>
    private let partial: AsyncStream<String>.Continuation
    private let wake: AsyncStream<Void>.Continuation
    private let worker: Task<String, Error>
    private let state: OSAllocatedUnfairLock<State>
    private let onEnd: @Sendable () -> Void

    /// `onEnd` runs once, when the session finishes or is cancelled.
    public init(
        configuration: WhisperUtteranceDecoder.Configuration,
        cadence: Double = 0.3,
        onEnd: @escaping @Sendable () -> Void = {},
        decode: @escaping WhisperUtteranceDecoder.WindowDecoder
    ) {
        let state = OSAllocatedUnfairLock(initialState: State(
            windows: .init(configuration: configuration), spacing: Int(cadence * 16_000)
        ))
        self.state = state
        self.onEnd = onEnd
        let (partials, partial) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        (self.partials, self.partial) = (partials, partial)
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        worker = Task.detached(priority: .userInitiated) {
            func text() -> String {
                let parts = state.withLock { $0.texts + [$0.open?.text ?? ""] }
                return WhisperUtteranceDecoder.stitchOverlappingChunks(parts, maxOverlapWords: configuration.maxOverlapWords)
            }
            func decodeWaiting() async throws {
                while let job = state.withLock({ $0.next() }) {
                    do {
                        try Task.checkCancellation()
                        let start = ContinuousClock.now
                        let text = try await WhisperUtteranceDecoder.decode(
                            samples: job.samples, configuration: configuration, decode: decode
                        )
                        let seconds = (ContinuousClock.now - start) / .seconds(1)
                        state.withLock { state in
                            state.spacing = Int(max(cadence, 3 * seconds) * 16_000)
                            if let upTo = job.upTo {
                                state.open = (upTo, text)
                            } else {
                                state.texts.append(text)
                                state.open = nil
                            }
                        }
                    } catch where !job.isNeeded && !Task.isCancelled {
                        continue // Only an early look failed: the window is decoded again.
                    }
                    partial.yield(text())
                }
            }
            for await _ in wakes { try await decodeWaiting() }
            try await decodeWaiting()
            return text()
        }
    }

    deinit { cancel() }

    public func append(_ samples: [Float]) {
        state.withLock { state in
            guard !state.isClosed else { return }
            let accepted = samples.prefix(max(0, Self.maxSamples - state.windows.totalSamples))
            state.room.append(accepted)
            state.complete += state.windows.append(accepted)
        }
        wake.yield()
    }

    /// The dictation's text and how much audio it was. Throws `CancellationError` after `cancel()`.
    public func finish() async throws -> (text: String, samples: Int) {
        let samples = try state.withLock { state in
            guard !state.isClosed else { throw CancellationError() }
            state.isClosed = true
            return state.windows.totalSamples
        }
        partial.finish()
        wake.finish()
        defer { end() }
        let text = try await withTaskCancellationHandler { try await worker.value } onCancel: { cancel() }
        guard !worker.isCancelled else { throw CancellationError() }
        return (text, samples)
    }

    public func cancel() {
        state.withLock { $0.isClosed = true }
        worker.cancel()
        partial.finish()
        wake.finish()
        end()
    }

    private func end() {
        let isFirst = state.withLock { state in
            defer { state.hasEnded = true }
            return !state.hasEnded
        }
        if isFirst { onEnd() }
    }
}
