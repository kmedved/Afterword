import Foundation
import Testing
@testable import AfterwordCore

/// `LiveTranscriptionFeeder`: Mac push-to-talk and live text while recording both feed the live
/// session through it (docs/DECISIONS.md §22).
@Suite("Live transcription feeder")
struct LiveTranscriptionFeederTests {
    /// What the consumer saw, and a gate that holds the first append open until the test releases it.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [(samples: [Float], emitPartial: Bool)] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var gateOpen = false
        private var entered = 0

        var calls: [(samples: [Float], emitPartial: Bool)] { lock.withLock { batches } }
        var enteredCount: Int { lock.withLock { entered } }
        var allSamples: [Float] { calls.flatMap(\.samples) }

        func record(_ samples: [Float], _ emitPartial: Bool) {
            lock.withLock {
                entered += 1
                batches.append((samples, emitPartial))
            }
        }

        /// Blocks the caller until `open()`.
        func waitAtGate() async {
            await withCheckedContinuation { continuation in
                let open = lock.withLock { () -> Bool in
                    if gateOpen { return true }
                    gate = continuation
                    return false
                }
                if open { continuation.resume() }
            }
        }

        func open() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                gateOpen = true
                defer { gate = nil }
                return gate
            }
            waiting?.resume()
        }
    }

    struct Boom: Error {}

    static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func everySampleArrivesInOrderAndChunksCoalesce() async {
        let recorder = Recorder()
        let feeder = LiveTranscriptionFeeder { samples, emitPartial in
            recorder.record(samples, emitPartial)
            try await Task.sleep(for: .milliseconds(30))
        }
        var expected: [Float] = []
        for chunk in 0..<100 {
            let samples = [Float](repeating: Float(chunk), count: 160)
            expected += samples
            #expect(feeder.push(samples))
        }
        #expect(await feeder.close() == nil)
        #expect(recorder.allSamples == expected)
        #expect(feeder.totalSamples == expected.count)
        // 100 pushes while the consumer is busy collapse into a handful of batches, not 100 appends.
        #expect(recorder.calls.count <= 5)
        #expect(!feeder.push([1]))
    }

    @Test func theBatchTakenAfterCloseSkipsThePartial() async {
        let recorder = Recorder()
        let feeder = LiveTranscriptionFeeder { samples, emitPartial in
            recorder.record(samples, emitPartial)
            if recorder.enteredCount == 1 { await recorder.waitAtGate() }
        }
        feeder.push([1, 1])
        await Self.waitUntil { recorder.enteredCount == 1 }
        feeder.push([2, 2])
        let closing = Task { await feeder.close() }
        await Self.waitUntil { feeder.isClosed }
        recorder.open()
        #expect(await closing.value == nil)
        let calls = recorder.calls
        #expect(calls.map(\.samples) == [[1, 1], [2, 2]])
        #expect(calls.map(\.emitPartial) == [true, false])
    }

    @Test func stopPolicyStopsAppendingAfterAFailure() async {
        let recorder = Recorder()
        let feeder = LiveTranscriptionFeeder(onError: .stop) { samples, emitPartial in
            recorder.record(samples, emitPartial)
            throw Boom()
        }
        feeder.push([1])
        await Self.waitUntil { recorder.enteredCount == 1 }
        feeder.push([2])
        let error = await feeder.close()
        #expect(error is Boom)
        #expect(recorder.calls.count == 1)
    }

    @Test func continuePolicyReportsAndKeepsAppending() async {
        let recorder = Recorder()
        let reported = Recorder()
        let feeder = LiveTranscriptionFeeder(onError: .continue({ _ in reported.record([], false) })) { samples, emitPartial in
            recorder.record(samples, emitPartial)
            if recorder.enteredCount == 1 { throw Boom() }
        }
        feeder.push([1])
        await Self.waitUntil { recorder.enteredCount == 1 }
        feeder.push([2])
        _ = await feeder.close()
        #expect(recorder.allSamples == [1, 2])
        #expect(reported.calls.count == 1)
    }

    @Test func cancelDropsPendingAudioAndRejectsPushes() async {
        let recorder = Recorder()
        let feeder = LiveTranscriptionFeeder { samples, emitPartial in
            recorder.record(samples, emitPartial)
            if recorder.enteredCount == 1 { await recorder.waitAtGate() }
        }
        feeder.push([1])
        await Self.waitUntil { recorder.enteredCount == 1 }
        feeder.push([2])
        feeder.cancel()
        #expect(!feeder.push([3]))
        recorder.open()
        #expect(await feeder.close() == nil)
        #expect(recorder.allSamples == [1])
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// 10 s of speech pushed in 0.1 s chunks into a model that takes 100 ms per decode: rolling partials
    /// by audio time would be 33 decodes (one per 0.3 s), each waiting behind the last. Batched, the
    /// partials stay bounded by elapsed time, nothing decodes a partial after close, and `finish()`
    /// decodes exactly once.
    @Test func aSlowDecoderNoLongerRunsOnePartialPerCadence() async throws {
        let decodes = Counter()
        let session = LiveTranscriptionSession(configuration: .cohere2BDictation, decoder: { _, _ in
            decodes.bump()
            try await Task.sleep(for: .milliseconds(100))
            return LiveTranscriptionDecodeResult(text: "words")
        }, onEvent: { _ in })
        let feeder = LiveTranscriptionFeeder { samples, emitPartial in
            try await session.append(samples: samples, emitPartial: emitPartial)
        }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<100 {
            feeder.push((0..<1_600).map { _ in Float.random(in: -0.2...0.2, using: &generator) })
            try await Task.sleep(for: .milliseconds(10))
        }
        let atClose = decodes.count
        #expect(await feeder.close() == nil)
        // At most the batch already taken before close still decodes a partial.
        let afterClose = decodes.count
        #expect(afterClose <= atClose + 1)
        #expect(afterClose < 33)
        _ = try await session.finish()
        #expect(decodes.count == afterClose + 1)
        #expect(feeder.totalSamples == 160_000)
    }
}

@Suite("Live session after a failed commit")
struct LiveSessionFailedCommitTests {
    final class Decodes: @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [Int] = []
        func record(_ count: Int) -> Int { lock.withLock { sizes.append(count); return sizes.count } }
        var all: [Int] { lock.withLock { sizes } }
    }

    /// A commit that throws mid-batch must still consume the frames it processed: otherwise the next
    /// append or `finish()` processes them again and the transcript repeats speech (live text while
    /// recording keeps appending after an error).
    @Test func aFailedPauseCommitNeverReplaysAudio() async throws {
        var generator = SystemRandomNumberGenerator()
        let speech = (0..<14_400).map { _ in Float.random(in: -0.2...0.2, using: &generator) }  // 0.9 s
        let silence = [Float](repeating: 0, count: 17_280)  // 1.08 s, past the 1.0 s pause
        let decodes = Decodes()
        let session = LiveTranscriptionSession(configuration: .cohere2BDictation, decoder: { samples, _ in
            if decodes.record(samples.count) == 1 { throw CancellationError() }
            return LiveTranscriptionDecodeResult(text: "hello")
        }, onEvent: { _ in })
        await #expect(throws: CancellationError.self) {
            try await session.append(samples: speech + silence, emitPartial: false)
        }
        _ = try await session.finish()
        let sizes = decodes.all
        #expect(sizes.count == 2)
        #expect(sizes.allSatisfy { $0 <= speech.count + silence.count })
    }
}
