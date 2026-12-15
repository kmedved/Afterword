import Foundation
import os

/// Feeds captured PCM into a `LiveTranscriptionSession` (or any batch consumer) from a real-time capture
/// callback without dropping audio and without building a backlog.
///
/// Capture pushes small chunks (about 0.1 s) far more often than a large model can decode. Queuing each
/// chunk for its own `append` made a slow model run one rolling partial per 0.3 s of audio and fall
/// further behind the longer someone spoke (Cohere 2B on a MacBook Air: 11.5 s from key-up to text on a
/// 30 s dictation, docs/DECISIONS.md §22); a bounded queue instead dropped the oldest audio. Here pushes
/// only add to a pending buffer and wake the worker; the wake coalesces while the worker is busy, so
/// each `append` gets everything captured since the last one (at most one partial decode per batch) and
/// the lag stays at about one decode. The batch taken after `close()` is appended with
/// `emitPartial: false`, because `finish()`'s final decode supersedes any partial.
public final class LiveTranscriptionFeeder: @unchecked Sendable {
    public typealias Append = @Sendable (_ samples: [Float], _ emitPartial: Bool) async throws -> Void

    /// What the worker does after an `append` throws.
    public enum ErrorPolicy: Sendable {
        /// Stop appending; `close()` returns the error (a dictation must not insert partial text).
        case stop
        /// Report it and keep appending later audio (a live preview beside a recording).
        case `continue`(@Sendable (Error) -> Void)
    }

    private struct State {
        var pending: [Float] = []
        var totalSamples = 0
        var closed = false
        var cancelled = false
        var failure: Error?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let wake: AsyncStream<Void>.Continuation
    private let worker: Task<Error?, Never>

    public init(priority: TaskPriority = .userInitiated, onError policy: ErrorPolicy = .stop, append: @escaping Append) {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let state = self.state

        /// Everything pending, whether `close()` has happened, and whether to stop appending.
        @Sendable func take() -> (samples: [Float], closed: Bool, stop: Bool) {
            state.withLockUnchecked { s in
                defer { s.pending.removeAll(keepingCapacity: true) }
                let stop: Bool
                if s.cancelled {
                    stop = true
                } else if case .stop = policy {
                    stop = s.failure != nil
                } else {
                    stop = false
                }
                return (s.pending, s.closed, stop)
            }
        }

        @Sendable func run(_ samples: [Float], emitPartial: Bool) async {
            do {
                try await append(samples, emitPartial)
            } catch {
                state.withLockUnchecked { s in
                    if s.failure == nil { s.failure = error }
                }
                if case .continue(let report) = policy { report(error) }
            }
        }

        self.worker = Task.detached(priority: priority) {
            for await _ in wakes {
                let batch = take()
                if batch.stop || Task.isCancelled { continue }
                guard !batch.samples.isEmpty else { continue }
                await run(batch.samples, emitPartial: !batch.closed)
            }
            // The stream ended (`close()` or `cancel()`): whatever arrived before close goes to
            // `finish()`'s final decode, with no partial first.
            let rest = take()
            if !rest.stop, !Task.isCancelled, !rest.samples.isEmpty {
                await run(rest.samples, emitPartial: false)
            }
            return state.withLockUnchecked { $0.failure }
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
        let accepted = state.withLockUnchecked { s -> Bool in
            guard !s.closed, !s.cancelled else { return false }
            s.pending.append(contentsOf: samples)
            s.totalSamples += samples.count
            return true
        }
        if accepted { wake.yield(()) }
        return accepted
    }

    /// Samples accepted so far.
    public var totalSamples: Int { state.withLockUnchecked { $0.totalSamples } }

    public var isClosed: Bool { state.withLockUnchecked { $0.closed } }
    public var isCancelled: Bool { state.withLockUnchecked { $0.cancelled } }

    /// Stops accepting audio, waits until everything accepted has been appended, and returns the first
    /// `append` error (nil when every append succeeded or after `cancel()`). Safe to call more than once.
    @discardableResult
    public func close() async -> Error? {
        state.withLockUnchecked { $0.closed = true }
        wake.finish()
        let failure = await worker.value
        return isCancelled ? nil : failure
    }

    /// Drops pending audio and stops appending; an `append` already running finishes on its own.
    public func cancel() {
        state.withLockUnchecked { s in
            s.cancelled = true
            s.closed = true
            s.pending.removeAll()
        }
        wake.finish()
        worker.cancel()
    }
}
