import Foundation
import os

/// Feeds captured PCM (a recording's, a dictation's) into a `LiveTranscriptionSession` from a real-time capture callback
/// without dropping audio and without building a backlog.
///
/// Capture pushes small chunks (about 0.1 s) far more often than a large model can decode. Queuing each
/// chunk for its own `append` made a slow model run one rolling partial per 0.3 s of audio and fall
/// further behind the longer someone spoke (Cohere 2B on a MacBook Air: 11.5 s from key-up to text on a
/// 30 s dictation, docs/DECISIONS.md §22); a bounded queue instead dropped the oldest audio. Here pushes
/// only add to a pending buffer and wake the worker; the wake coalesces while the worker is busy, so
/// each `append` gets everything captured since the last one (at most one partial decode per batch) and
/// the lag stays at about one decode. The batch taken after `close()` is appended with
/// `emitPartial: false`, because `finish()`'s final decode supersedes any partial.
public final class LiveTranscriptionFeeder: Sendable {
    public typealias Append = @Sendable (_ samples: [Float], _ emitPartial: Bool) async throws -> Void

    private struct State {
        var pending: [Float] = []
        var totalSamples = 0
        var closed = false
        var cancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let wake: AsyncStream<Void>.Continuation
    private let worker: Task<Void, Never>

    /// An `append` that throws is reported to `onError`, and later audio is still appended.
    public init(
        priority: TaskPriority = .userInitiated,
        onError: @escaping @Sendable (Error) -> Void = { _ in },
        append: @escaping Append
    ) {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        worker = Task.detached(priority: priority) { [state] in
            func appendPending() async {
                let (samples, closed) = state.withLock { state in
                    defer { state.pending.removeAll(keepingCapacity: true) }
                    return (state.cancelled ? [] : state.pending, state.closed)
                }
                guard !samples.isEmpty else { return }
                do { try await append(samples, !closed) } catch { onError(error) }
            }
            for await _ in wakes { await appendPending() }
            // The stream ended (`close()` or `cancel()`): what arrived before it.
            await appendPending()
        }
    }

    deinit {
        cancel()
    }

    /// Queues captured samples. Returns false once the feeder is closed or cancelled (the samples are
    /// not counted then).
    @discardableResult
    public func push(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return true }
        let accepted = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.pending.append(contentsOf: samples)
            state.totalSamples += samples.count
            return true
        }
        if accepted { wake.yield(()) }
        return accepted
    }

    /// Samples accepted so far.
    public var totalSamples: Int { state.withLock { $0.totalSamples } }
    public var isClosed: Bool { state.withLock { $0.closed } }

    /// Stops accepting audio and waits until everything accepted has been appended.
    public func close() async {
        state.withLock { $0.closed = true }
        wake.finish()
        await worker.value
    }

    /// Drops pending audio and stops appending; an `append` already running finishes on its own.
    public func cancel() {
        state.withLock { state in
            state.cancelled = true
            state.closed = true
            state.pending.removeAll()
        }
        wake.finish()
        worker.cancel()
    }
}
