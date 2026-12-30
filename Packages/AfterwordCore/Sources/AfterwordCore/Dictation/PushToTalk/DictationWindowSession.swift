import Foundation
import os

/// Push-to-talk recognition on a model that decodes whole windows (Cohere, Parakeet).
///
/// The text always comes from decoding every captured sample: complete windows once each, in order, as they fill, and
/// the open one in `finish()`. Nothing here judges what is speech, so a soft last word is never left out (CBT-87).
/// `LiveTranscriptionSession` hears the same audio for the HUD only: it may skip quiet speech or fall behind.
public final class DictationWindowSession: Sendable {
    private static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * 16_000)

    private struct State: Sendable {
        var windows: WhisperUtteranceDecoder.WindowBuffer
        var isClosed = false
        var hasEnded = false
    }

    /// The HUD's text so far, each time it changes.
    public let partials: AsyncStream<String>
    private let partial: AsyncStream<String>.Continuation
    private let preview: LiveTranscriptionFeeder
    private let windows: AsyncStream<[Float]>.Continuation
    private let worker: Task<String, Error>
    private let state: OSAllocatedUnfairLock<State>
    private let onEnd: @Sendable () -> Void

    /// `onEnd` runs once, when the session finishes or is cancelled.
    /// `biasVersion` is read before each window is decoded and again at `finish()`; any window decoded under an earlier
    /// version is decoded once more so a dictation that moved into Private drops terms heard under hub context.
    public init(
        configuration: WhisperUtteranceDecoder.Configuration,
        preview previewConfiguration: LiveTranscriptionSession.Configuration,
        biasVersion: @escaping @Sendable () -> Int = { 0 },
        onEnd: @escaping @Sendable () -> Void = {},
        previewDecode: @escaping LiveTranscriptionSession.Decoder,
        decode: @escaping WhisperUtteranceDecoder.WindowDecoder
    ) {
        state = OSAllocatedUnfairLock(initialState: State(windows: .init(configuration: configuration)))
        self.onEnd = onEnd
        let (partials, partial) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        (self.partials, self.partial) = (partials, partial)

        let committed = OSAllocatedUnfairLock(initialState: [String]())
        let live = LiveTranscriptionSession(configuration: previewConfiguration, decoder: previewDecode) { event in
            let segments = committed.withLock { committed in
                switch event {
                case .partial(let text, _):
                    return committed + [text]
                case .final(let text, _, _, _):
                    committed.append(text)
                    return committed
                }
            }
            let text = LiveTranscriptionSession.joinSegments(segments)
            if !text.isEmpty { partial.yield(text) }
        }
        preview = LiveTranscriptionFeeder { try await live.append(samples: $0, emitPartial: $1) }

        let (stream, windows) = AsyncStream<[Float]>.makeStream()
        self.windows = windows
        worker = Task.detached(priority: .userInitiated) {
            var decoded: [(samples: [Float], text: String, version: Int)] = []
            for await window in stream {
                try Task.checkCancellation()
                let version = biasVersion()
                let text = try await WhisperUtteranceDecoder.decode(
                    samples: window, configuration: configuration, decode: decode
                )
                decoded.append((window, text, version))
            }
            let finalVersion = biasVersion()
            var texts: [String] = []
            texts.reserveCapacity(decoded.count)
            for item in decoded {
                try Task.checkCancellation()
                if item.version == finalVersion {
                    texts.append(item.text)
                } else {
                    texts.append(try await WhisperUtteranceDecoder.decode(
                        samples: item.samples, configuration: configuration, decode: decode
                    ))
                }
            }
            return WhisperUtteranceDecoder.stitchOverlappingChunks(texts, maxOverlapWords: configuration.maxOverlapWords)
        }
    }

    deinit { cancel() }

    public func append(_ samples: [Float]) {
        state.withLock { state in
            let accepted = samples.prefix(max(0, Self.maxSamples - state.windows.totalSamples))
            guard !state.isClosed, !accepted.isEmpty else { return }
            for window in state.windows.append(accepted) { windows.yield(window) }
            preview.push(samples)
        }
    }

    /// The dictation's text and how much audio it was. Throws `CancellationError` after `cancel()`.
    public func finish() async throws -> (text: String, samples: Int) {
        let samples = try state.withLock { state in
            guard !state.isClosed else { throw CancellationError() }
            state.isClosed = true
            // First, so no other preview gets in ahead of the last window.
            preview.cancel()
            if let last = state.windows.openWindow { windows.yield(last) }
            return state.windows.totalSamples
        }
        partial.finish()
        windows.finish()
        defer { end() }
        let text = try await withTaskCancellationHandler { try await worker.value } onCancel: { cancel() }
        guard !worker.isCancelled else { throw CancellationError() }
        return (text, samples)
    }

    public func cancel() {
        state.withLock { $0.isClosed = true }
        preview.cancel()
        worker.cancel()
        partial.finish()
        windows.finish()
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
