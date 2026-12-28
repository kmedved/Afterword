#if !AFTERWORD_DISTRIBUTION
import AVFoundation
import Foundation
import Synchronization

/// Turns mono audio of any sample rate into the hub's 16 kHz mono little-endian Int16 PCM, a chunk at a time. The
/// converter keeps its state between chunks, so they join without a click wherever they were cut.
public final class StreamingPCM16kResampler {
    public let sampleRate: Double
    /// Nil when the audio already is 16 kHz.
    private let converter: AVAudioConverter?

    /// Nil for a rate nothing records at.
    public init?(sampleRate: Double) {
        self.sampleRate = sampleRate
        let target = Double(HubTranscriptionClient.sampleRate)
        guard sampleRate != target else {
            converter = nil
            return
        }
        guard sampleRate >= 8_000, let source = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: target, channels: 1),
              let converter = AVAudioConverter(from: source, to: output) else { return nil }
        self.converter = converter
    }

    /// `data`: mono little-endian Int16.
    public func append(int16 data: Data) -> Data {
        guard converter != nil else { return data.prefix(data.count & ~1) }
        var samples = [Int16](repeating: 0, count: data.count / 2)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return append(samples.map { Float(Int16(littleEndian: $0)) / 32_768 })
    }

    public func append(_ samples: [Float]) -> Data {
        guard let converter else { return HubTranscriptionClient.encodePCM16kInt16(fromFloatSamples: samples) }
        guard !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return Data()
        }
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        return convert(input, atEnd: false)
    }

    /// The last few milliseconds the converter held back. Nothing can be appended after it.
    public func finish() -> Data {
        converter == nil ? Data() : convert(nil, atEnd: true)
    }

    private func convert(_ input: AVAudioPCMBuffer?, atEnd: Bool) -> Data {
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4_096) else { return Data() }
        var pcm = Data(), next = input
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                guard let buffer = next else {
                    status.pointee = atEnd ? .endOfStream : .noDataNow
                    return nil
                }
                next = nil
                status.pointee = .haveData
                return buffer
            }
            if output.frameLength > 0 {
                let samples = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
                pcm.append(HubTranscriptionClient.encodePCM16kInt16(fromFloatSamples: Array(samples)))
            }
            guard status == .haveData else { return withExtendedLifetime(input) { pcm } }
        }
    }
}

/// One dictation's audio, sent to the hub while the owner is still speaking (`POST /v1/transcribe/chunk`), so that Stop
/// only has the last fraction of a second to send (`/finish`) and gets back the text, cleaned up when asked.
///
/// One request at a time, in order. A failed chunk, or a network too slow for the speaker, ends the upload: `finish`
/// then answers with a miss at once and the device's own recognizer has the dictation. The device keeps its own
/// recording either way. Everything here runs on its own queue: an audio callback only hands over a copy.
public final class HubStreamingSession: @unchecked Sendable {
    /// About 150 ms of audio.
    public static let chunkBytes = 4_800
    public static let flushIntervalMs = 150
    /// About 8 s of audio that couldn't be sent yet.
    public static let maxBufferedBytes = 256 * 1024
    private static let chunkTimeout: Duration = .seconds(5)

    private enum Ending {
        case ready(seq: Int, tail: Data)
        case miss(HubTranscriptionMissReason, statusCode: Int?)
    }

    public let streamID = UUID().uuidString
    public let endpoint: TrainingHubEndpoint
    private let client: HubTranscriptionClient
    private let abortGeneration: UInt64
    private let queue = DispatchQueue(label: "com.kmedved.afterword.hub-stream", qos: .userInitiated)

    // Only on `queue`.
    private var resampler: StreamingPCM16kResampler?
    /// 16 kHz PCM not sent yet.
    private var buffer = Data()
    private var totalBytes = 0
    /// The next chunk's number: how many the hub has.
    private var seq = 0
    private var upload: Task<Void, Never>?
    private var isFlushScheduled = false
    /// No more audio is taken: finished, aborted or failed.
    private var isClosed = false
    private var failure: (reason: HubTranscriptionMissReason, statusCode: Int?)?
    /// `finish`, waiting for the chunk on its way.
    private var finishing: CheckedContinuation<Ending, Never>?
    /// Lock-free gate checked from real-time audio callbacks so closed/failed streams stop allocating immediately.
    private let accepting = Atomic<Bool>(true)

    public var isAcceptingAudio: Bool { accepting.load(ordering: .relaxed) }
    private let finishAudioBytes = Atomic<Int>(-1)
    /// True once a `/transcribe/finish` carrying cloud cleanup was handed to the network; cancelling the race after
    /// that point cannot undo an already-billed provider request on the hub.
    private let dispatchedCleanupFinish = Atomic<Bool>(false)

    public var didDispatchCleanupFinish: Bool { dispatchedCleanupFinish.load(ordering: .acquiring) }

    /// PCM bytes carried in the finish request, excluding the metadata envelope.
    public var stopTailBytes: Int? {
        let bytes = finishAudioBytes.load(ordering: .relaxed)
        return bytes < 0 ? nil : bytes
    }

    public init(endpoint: TrainingHubEndpoint, client: HubTranscriptionClient = .shared) {
        self.endpoint = endpoint
        self.client = client
        abortGeneration = client.currentAbortGeneration()
    }

    // MARK: - Audio

    /// `data`: mono little-endian Int16 at `sampleRate`.
    public func appendInt16(_ data: Data, sampleRate: Double) {
        queue.async { [self] in append(at: sampleRate) { $0.append(int16: data) } }
    }

    /// Mono samples at `sampleRate`.
    public func appendFloat(_ samples: [Float], sampleRate: Double = Double(HubTranscriptionClient.sampleRate)) {
        queue.async { [self] in append(at: sampleRate) { $0.append(samples) } }
    }

    private func append(at sampleRate: Double, _ resample: (StreamingPCM16kResampler) -> Data) {
        guard !isClosed else { return }
        if resampler?.sampleRate != sampleRate {
            // The input changed (a headset came or went).
            drainResampler()
            resampler = StreamingPCM16kResampler(sampleRate: sampleRate)
        }
        guard let resampler else { return fail(.empty) }
        add(resample(resampler))
        send()
        scheduleFlush()
    }

    private func drainResampler() {
        if let rest = resampler?.finish() { add(rest) }
        resampler = nil
    }

    private func add(_ pcm: Data) {
        buffer.append(pcm)
        totalBytes += pcm.count
        if totalBytes > HubTranscriptionClient.maxPCMBytes {
            fail(.tooLong)
        } else if buffer.count > Self.maxBufferedBytes {
            fail(.slowUpload)
        }
    }

    // MARK: - Upload

    /// Sends what is waiting, once it's worth a request (`isDue`: whatever there is) and the last one is done.
    private func send(isDue: Bool = false) {
        guard !isClosed, upload == nil, !buffer.isEmpty, isDue || buffer.count >= Self.chunkBytes else { return }
        let chunk = buffer
        buffer = Data()
        upload = Task { [self, seq] in
            let answer = await client.post(
                "transcribe/chunk", body: chunk, headers: headers(seq: seq), endpoint: endpoint,
                timeout: Self.chunkTimeout, abortGeneration: abortGeneration
            )
            queue.async { self.finishedUpload(answer) }
        }
    }

    private func scheduleFlush() {
        guard !isFlushScheduled, !isClosed, !buffer.isEmpty else { return }
        isFlushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(Self.flushIntervalMs)) { [weak self] in
            guard let self else { return }
            isFlushScheduled = false
            send(isDue: true)
            scheduleFlush()
        }
    }

    private func finishedUpload(_ answer: HubTranscriptionClient.Answer) {
        upload = nil
        guard failure == nil else { return }
        switch answer {
        case .reply(200, _):
            seq += 1
            if finishing != nil { end() } else { send() }
        case .reply(let statusCode, let body):
            fail(HubTranscriptionClient.missReason(statusCode: statusCode, body: body), statusCode: statusCode)
        case .miss(let reason):
            fail(reason)
        }
    }

    private func headers(seq: Int) -> [String: String] {
        [
            "X-Afterword-Stream-ID": streamID, "X-Afterword-Seq": String(seq),
            "X-Afterword-Sample-Rate": String(HubTranscriptionClient.sampleRate),
        ]
    }

    /// Gives the dictation up here and on the hub, which has already dropped a stream it refused (`statusCode`).
    private func fail(_ reason: HubTranscriptionMissReason, statusCode: Int? = nil) {
        guard failure == nil else { return }
        failure = (reason, statusCode)
        isClosed = true
        accepting.store(false, ordering: .relaxed)
        buffer = Data()
        resampler = nil
        if statusCode == nil, seq > 0 || upload != nil { client.postAbort(streamID: streamID, endpoint: endpoint) }
        upload?.cancel()
        if finishing != nil { end() }
    }

    /// The dictation was discarded: nothing more goes, and the hub forgets what it has.
    public func abort() {
        queue.async { [self] in
            // A finish already on its way is cancelled by its own task.
            if !isClosed || finishing != nil { fail(.cancelled) }
        }
    }

    // MARK: - Finish

    /// Sends the rest of the audio with `metadata` and returns the hub's text. A dictation too short to have sent a
    /// chunk is this one request. `timeout` covers it all, the chunk still on its way included.
    public func finish(
        metadata: HubFinishMetadata,
        timeout: Duration = .seconds(5),
        abortGeneration: UInt64? = nil
    ) async -> HubTranscriptionAttempt {
        let started = ContinuousClock.now
        let ending = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { self.close(within: timeout, continuation) }
            }
        } onCancel: {
            abort()
        }
        switch ending {
        case .miss(let reason, let statusCode):
            return .miss(reason: reason, totalMs: started.elapsedMilliseconds, statusCode: statusCode)
        case .ready(let seq, let tail):
            finishAudioBytes.store(tail.count, ordering: .relaxed)
            if metadata.cleanup?.wantsCleanup == true {
                dispatchedCleanupFinish.store(true, ordering: .releasing)
            }
            let answer = await client.post(
                "transcribe/finish", body: metadata.envelope(tail: tail), contentType: "application/vnd.afterword.finish",
                headers: headers(seq: seq), endpoint: endpoint, timeout: timeout - started.duration(to: .now),
                abortGeneration: abortGeneration ?? self.abortGeneration
            )
            // Not known to have arrived: the hub may still hold the audio.
            if case .miss = answer, seq > 0 { client.postAbort(streamID: streamID, endpoint: endpoint) }
            return HubTranscriptionClient.attempt(answer, started: started)
        }
    }

    private func close(within timeout: Duration, _ continuation: CheckedContinuation<Ending, Never>) {
        guard finishing == nil, !isClosed || failure != nil else {
            return continuation.resume(returning: .miss(.cancelled, statusCode: nil)) // finished before
        }
        finishing = continuation
        accepting.store(false, ordering: .relaxed)
        if failure == nil { drainResampler() }
        guard failure == nil, upload != nil else { return end() }
        isClosed = true
        queue.asyncAfter(deadline: .now() + .milliseconds(timeout.milliseconds)) { [weak self] in
            if let self, finishing != nil { fail(.deadlineExceeded) }
        }
    }

    /// Answers `finish`, now that no chunk is on its way.
    private func end() {
        guard let finishing else { return }
        self.finishing = nil
        isClosed = true
        if let failure {
            finishing.resume(returning: .miss(failure.reason, statusCode: failure.statusCode))
        } else if totalBytes == 0 {
            finishing.resume(returning: .miss(.empty, statusCode: nil))
        } else {
            finishing.resume(returning: .ready(seq: seq, tail: buffer))
            buffer = Data()
        }
    }
}
#endif
