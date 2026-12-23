#if !AFTERWORD_DISTRIBUTION
import Foundation
#if os(iOS) || os(macOS)
import AVFoundation
#endif

/// Why a remote hub Cohere 2B attempt did not produce the dictation's text.
public enum HubTranscriptionMissReason: String, Codable, Equatable, Sendable {
    case notConfigured = "not-configured"
    case deadlineExceeded = "deadline"
    case busy
    case unavailable
    case offline
    case unauthorized
    case httpError = "http-error"
    case invalidReply = "invalid-reply"
    case empty
    case cancelled
    case tooLong = "too-long"
    /// The keyboard had no room to hold the clip's PCM beside the local recognizer racing it.
    case lowMemory = "low-memory"
}

/// Outcome of one `POST /v1/transcribe` attempt against the owner's M5 Hub over Tailscale.
public enum HubTranscriptionAttempt: Equatable, Sendable {
    case hit(text: String, engine: String, asrMs: Int, totalMs: Int)
    case miss(reason: HubTranscriptionMissReason, totalMs: Int, statusCode: Int? = nil)

    public var isHit: Bool {
        if case .hit = self { return true }
        return false
    }

    public var totalMs: Int {
        switch self {
        case .hit(_, _, _, let ms), .miss(_, let ms, _):
            return ms
        }
    }

    public var statusLabel: String {
        isHit ? "hit" : "miss"
    }

    public var missReason: HubTranscriptionMissReason? {
        if case .miss(let reason, _, _) = self { return reason }
        return nil
    }
}

/// Winner of racing the hub's Cohere 2B against the device's local recognizer.
public enum HubTranscriptionRaceResult<LocalValue: Sendable>: Sendable {
    case hub(text: String, engine: String, asrMs: Int, totalMs: Int)
    case local(value: LocalValue, hub: HubTranscriptionAttempt)
}

/// Races the owner's M5 Hub (`POST /v1/transcribe`, Cohere 2.0 2B) against the device's local
/// recognizer under a strict pre-insertion deadline.
///
/// - Never inserts twice or overwrites already-inserted text.
/// - On `503 busy`, `503 unavailable`, offline, or any fast error, falls straight back to local
///   without waiting out the deadline.
/// - If local is still running past `hubDeadline` (e.g. cold compile or long clip), keeps racing
///   until whichever finishes first; if local fails, lets hub finish within `rescueDeadline`.
public enum HubTranscriptionRacer {
    private enum Event<LocalValue: Sendable>: Sendable {
        case hub(HubTranscriptionAttempt)
        case localSuccess(LocalValue)
        case localFailure(any Error)
        case deadline
        case rescueDeadline
    }

    public static func race<LocalValue: Sendable>(
        hubDeadline: Duration,
        rescueDeadline: Duration = .seconds(3),
        hub: @escaping @Sendable () async -> HubTranscriptionAttempt,
        local: @escaping @Sendable () async throws -> LocalValue
    ) async throws -> HubTranscriptionRaceResult<LocalValue> {
        let started = ContinuousClock.now
        let (stream, continuation) = AsyncStream<Event<LocalValue>>.makeStream(bufferingPolicy: .unbounded)

        let hubTask = Task(priority: .userInitiated) {
            let attempt = await hub()
            continuation.yield(.hub(attempt))
        }
        let localTask = Task(priority: .userInitiated) {
            do {
                let value = try await local()
                continuation.yield(.localSuccess(value))
            } catch {
                continuation.yield(.localFailure(error))
            }
        }
        let deadlineTask = Task {
            try? await Task.sleep(for: hubDeadline)
            guard !Task.isCancelled else { return }
            continuation.yield(.deadline)
        }

        let rescueBox = MutexTaskBox()
        let cancelAll: @Sendable () -> Void = {
            hubTask.cancel()
            localTask.cancel()
            deadlineTask.cancel()
            rescueBox.cancel()
            continuation.finish()
        }

        return try await withTaskCancellationHandler {
            var localValue: LocalValue?
            var localError: (any Error)?
            var hubMiss: HubTranscriptionAttempt?
            var deadlineFired = false

            for await event in stream {
                if Task.isCancelled {
                    cancelAll()
                    throw CancellationError()
                }
                switch event {
                case .hub(let attempt):
                    switch attempt {
                    case .hit(let text, let engine, let asrMs, let totalMs):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            localTask.cancel()
                            deadlineTask.cancel()
                            rescueBox.cancel()
                            continuation.finish()
                            return .hub(text: trimmed, engine: engine, asrMs: asrMs, totalMs: totalMs)
                        }
                        hubMiss = .miss(reason: .empty, totalMs: totalMs)
                    case .miss:
                        hubMiss = attempt
                    }
                    deadlineTask.cancel()
                    rescueBox.cancel()
                    if let value = localValue {
                        continuation.finish()
                        return .local(value: value, hub: hubMiss!)
                    }
                    if let error = localError {
                        continuation.finish()
                        throw error
                    }

                case .localSuccess(let value):
                    if let miss = hubMiss {
                        deadlineTask.cancel()
                        rescueBox.cancel()
                        continuation.finish()
                        return .local(value: value, hub: miss)
                    }
                    if deadlineFired {
                        hubTask.cancel()
                        rescueBox.cancel()
                        continuation.finish()
                        return .local(value: value, hub: .miss(reason: .deadlineExceeded, totalMs: elapsedMs(since: started)))
                    }
                    localValue = value

                case .localFailure(let error):
                    if hubMiss != nil {
                        deadlineTask.cancel()
                        rescueBox.cancel()
                        continuation.finish()
                        throw error
                    }
                    localError = error
                    deadlineTask.cancel()
                    let remaining = rescueDeadline - started.duration(to: .now)
                    if remaining <= .zero {
                        hubTask.cancel()
                        continuation.finish()
                        throw error
                    }
                    rescueBox.set(Task {
                        try? await Task.sleep(for: remaining)
                        guard !Task.isCancelled else { return }
                        continuation.yield(.rescueDeadline)
                    })

                case .deadline:
                    deadlineFired = true
                    if let value = localValue {
                        hubTask.cancel()
                        rescueBox.cancel()
                        continuation.finish()
                        return .local(value: value, hub: .miss(reason: .deadlineExceeded, totalMs: elapsedMs(since: started)))
                    }

                case .rescueDeadline:
                    if let error = localError {
                        hubTask.cancel()
                        continuation.finish()
                        throw error
                    }
                }
            }
            cancelAll()
            throw CancellationError()
        } onCancel: {
            cancelAll()
        }
    }

    private static func elapsedMs(since started: ContinuousClock.Instant) -> Int {
        let duration = started.duration(to: .now)
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return max(0, Int((seconds * 1_000).rounded()))
    }
}

private final class MutexTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func set(_ task: Task<Void, Never>) {
        lock.withLock {
            self.task?.cancel()
            self.task = task
        }
    }

    func cancel() {
        let existing = lock.withLock { () -> Task<Void, Never>? in
            let current = task
            task = nil
            return current
        }
        existing?.cancel()
    }
}

/// Guarantees a `CheckedContinuation` is resumed at most once even when cancellation races task completion.
private final class OnceContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: Value) {
        let c = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        c?.resume(returning: value)
    }
}

/// Tailnet HTTPS client for live Cohere 2.0 (2B) dictation on the owner's M5 Hub.
///
/// Uses the same per-device `Training/hub.json` endpoint and Bearer token provisioned by
/// `scripts/training-pull.py`, over an ephemeral keep-alive `URLSession` (cellular allowed,
/// never waits for connectivity). Never writes audio to disk.
public final class HubTranscriptionClient: @unchecked Sendable {
    public static let shared = HubTranscriptionClient()
    public static let hubCohere2BEngineID = "hub-cohere-2.0"
    public static let sampleRate = 16_000
    /// 10 MiB ≈ 327 s of 16 kHz mono Int16 PCM (matches `maxUtteranceSeconds`).
    public static let maxPCMBytes = 10 * 1024 * 1024
    /// The longest keyboard dictation sent to the hub: 300 s (~9.2 MiB of PCM, inside
    /// `maxPCMBytes`). The keyboard holds that one buffer only while the request runs (the request
    /// shares it, never copies it) and sends it only with room for it beside the local recognizer
    /// racing it (`keyboardHasRoomToUpload`); longer or tighter goes straight to local.
    public static let keyboardMaxSeconds = 300
    public static let keyboardMaxPCMBytes = keyboardMaxSeconds * sampleRate * 2
    /// Room a keyboard keeps free beyond the upload and the local recognizer (8 MiB).
    public static let keyboardUploadMargin = 8 * 1_048_576
    /// Pre-insertion hard deadlines.
    public static let defaultPhoneDeadline: Duration = .milliseconds(500)
    public static let defaultMacDeadline: Duration = .milliseconds(350)
    public static let warmThrottleSeconds: TimeInterval = 15

    public enum AudioEncodeResult: Sendable {
        case pcm(Data)
        case tooLong
        case empty
        case cancelled
    }

    private struct Reply: Decodable {
        var ok: Bool?
        var text: String?
        var engine: String?
        var asrMs: Int?
        var code: String?
        var error: String?
    }

    private let session: URLSession
    private let lock = NSLock()
    private var lastWarmByURL: [String: ContinuousClock.Instant] = [:]
    private var activeTasks: [UUID: URLSessionDataTask] = [:]
    /// Monotonic counter bumped by `abortActiveRequests()` so a hide during encoding never starts a request.
    private var abortGeneration: UInt64 = 0

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? Self.defaultConfiguration()
        self.session = URLSession(configuration: config)
    }

    public static func defaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }

    /// Bytes of 16 kHz mono Int16 PCM `audioSeconds` of audio encodes to.
    public static func pcmBytes(audioSeconds: Double) -> Int {
        Int((max(0, audioSeconds) * Double(sampleRate)).rounded(.up)) * 2
    }

    /// Whether a keyboard with `available` bytes left (`os_proc_available_memory`) may hold
    /// `audioSeconds` of PCM for the hub while the local recognizer racing it needs
    /// `localHeadroom`. `available` 0 is a process iOS sets no limit for (the Simulator): it may.
    public static func keyboardHasRoomToUpload(audioSeconds: Double, available: Int, localHeadroom: Int) -> Bool {
        guard available > 0 else { return true }
        return available >= pcmBytes(audioSeconds: audioSeconds) + max(0, localHeadroom) + keyboardUploadMargin
    }

    public func currentAbortGeneration() -> UInt64 {
        lock.withLock { abortGeneration }
    }

    /// Cancels every in-flight `/v1/transcribe` request immediately and invalidates any request
    /// still encoding from an earlier `abortGeneration` (called on `keyboardWillHide`).
    public func abortActiveRequests() {
        let tasks = lock.withLock { () -> [URLSessionDataTask] in
            abortGeneration &+= 1
            let current = Array(activeTasks.values)
            activeTasks.removeAll()
            return current
        }
        for task in tasks {
            task.cancel()
        }
    }

    /// Pre-warms Tailscale + TLS + HTTP/2 and wakes the hub's Cohere 2B Metal 4 GPU while the
    /// user is speaking. Non-blocking, throttled, 0 ms touch-down/key-down impact.
    public func warmUp(endpoint: TrainingHubEndpoint?) {
        guard let endpoint, endpoint.isUsable, let base = URL(string: endpoint.url) else { return }
        let shouldSend = lock.withLock { () -> Bool in
            let now = ContinuousClock.now
            if let last = lastWarmByURL[endpoint.url], (now - last) < .seconds(Self.warmThrottleSeconds) {
                return false
            }
            lastWarmByURL[endpoint.url] = now
            return true
        }
        guard shouldSend else { return }
        var request = URLRequest(url: base.appendingPathComponent("v1").appendingPathComponent("ping"))
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        session.dataTask(with: request) { _, _, _ in }.resume()
    }

    /// Sends raw 16 kHz mono little-endian Int16 PCM to `<hub>/v1/transcribe`.
    public func transcribe(
        pcm16kInt16: Data,
        locale: String? = nil,
        endpoint: TrainingHubEndpoint,
        timeout: Duration = .seconds(5),
        abortGeneration expectedAbortGeneration: UInt64? = nil
    ) async -> HubTranscriptionAttempt {
        let started = ContinuousClock.now
        guard !Task.isCancelled else {
            return .miss(reason: .cancelled, totalMs: 0)
        }
        if let expectedAbortGeneration, currentAbortGeneration() != expectedAbortGeneration {
            return .miss(reason: .cancelled, totalMs: 0)
        }
        guard endpoint.isUsable, let base = URL(string: endpoint.url) else {
            return .miss(reason: .notConfigured, totalMs: 0)
        }
        guard !pcm16kInt16.isEmpty, pcm16kInt16.count % 2 == 0 else {
            return .miss(reason: .empty, totalMs: 0)
        }
        guard pcm16kInt16.count <= Self.maxPCMBytes else {
            return .miss(reason: .tooLong, totalMs: 0)
        }

        var request = URLRequest(url: base.appendingPathComponent("v1").appendingPathComponent("transcribe"))
        request.httpMethod = "POST"
        let timeoutSec = max(0.25, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        request.timeoutInterval = timeoutSec
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(Self.sampleRate), forHTTPHeaderField: "X-Afterword-Sample-Rate")
        if let locale = Self.sanitizedLocale(locale) {
            request.setValue(locale, forHTTPHeaderField: "X-Afterword-Locale")
        }
        request.httpBody = pcm16kInt16

        let token = UUID()
        let result: (Data?, URLResponse?, Error?) = await withTaskCancellationHandler {
            await withCheckedContinuation { rawContinuation in
                let once = OnceContinuation(rawContinuation)
                let task = session.dataTask(with: request) { [weak self] data, response, error in
                    self?.removeTask(token)
                    once.resume(returning: (data, response, error))
                }
                let registered = self.registerTask(token, task: task, expectedAbortGeneration: expectedAbortGeneration)
                if registered {
                    task.resume()
                } else {
                    once.resume(returning: (nil, nil, URLError(.cancelled)))
                }
            }
        } onCancel: {
            self.cancelTask(token)
        }

        let totalMs = Self.elapsedMs(since: started)
        if let error = result.2 {
            if let urlError = error as? URLError {
                switch urlError.code {
                case .cancelled:
                    return .miss(reason: .cancelled, totalMs: totalMs)
                case .timedOut:
                    return .miss(reason: .deadlineExceeded, totalMs: totalMs)
                default:
                    return .miss(reason: .offline, totalMs: totalMs)
                }
            }
            return .miss(reason: Task.isCancelled ? .cancelled : .offline, totalMs: totalMs)
        }

        guard let http = result.1 as? HTTPURLResponse else {
            return .miss(reason: .invalidReply, totalMs: totalMs)
        }
        let reply = result.0.flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }
        switch http.statusCode {
        case 200:
            guard reply?.ok == true, let text = reply?.text else {
                return .miss(reason: .invalidReply, totalMs: totalMs, statusCode: 200)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .miss(reason: .empty, totalMs: totalMs, statusCode: 200)
            }
            return .hit(
                text: trimmed,
                engine: reply?.engine ?? CohereModelCatalog.cohere2BID,
                asrMs: reply?.asrMs ?? totalMs,
                totalMs: totalMs
            )
        case 401:
            return .miss(reason: .unauthorized, totalMs: totalMs, statusCode: 401)
        case 413:
            return .miss(reason: .tooLong, totalMs: totalMs, statusCode: 413)
        case 503:
            let reason: HubTranscriptionMissReason = reply?.code == "busy" ? .busy : .unavailable
            return .miss(reason: reason, totalMs: totalMs, statusCode: 503)
        default:
            return .miss(reason: .httpError, totalMs: totalMs, statusCode: http.statusCode)
        }
    }

    // MARK: - PCM Encoding

    /// Encodes 16 kHz mono Float32 samples into little-endian Int16 PCM bytes.
    public static func encodePCM16kInt16(fromFloatSamples samples: [Float]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data()
        data.reserveCapacity(samples.count * 2)
        appendFloatChunk(samples, into: &data)
        return data
    }

    private static func appendFloatChunk(_ samples: UnsafeBufferPointer<Float>, into data: inout Data) {
        guard !samples.isEmpty else { return }
        let start = data.count
        data.count += samples.count * 2
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let out = base.advanced(by: start).assumingMemoryBound(to: Int16.self)
            for i in 0..<samples.count {
                let clamped = max(-1.0, min(1.0, samples[i]))
                let scaled = clamped < 0 ? clamped * 32768.0 : clamped * 32767.0
                out[i] = Int16(max(-32768.0, min(32767.0, scaled.rounded()))).littleEndian
            }
        }
    }

    private static func appendFloatChunk(_ samples: [Float], into data: inout Data) {
        samples.withUnsafeBufferPointer { appendFloatChunk($0, into: &data) }
    }

    #if os(iOS) || os(macOS)
    /// Streams an audio file (e.g. 24/48/16 kHz keyboard WAV) directly into little-endian 16 kHz
    /// mono Int16 PCM bytes without allocating a full-file Float buffer. Checks duration against
    /// `maxBytes` before allocating, and stops promptly on task cancellation.
    public static func encodePCM16kInt16(
        fromAudioFileURL url: URL,
        maxBytes: Int = maxPCMBytes
    ) throws -> AudioEncodeResult {
        if Task.isCancelled { return .cancelled }
        let file = try AVAudioFile(forReading: url)
        let totalSourceFrames = file.length
        guard totalSourceFrames > 0 else { return .empty }

        let sourceFormat = file.processingFormat
        let ratio = Double(sampleRate) / max(sourceFormat.sampleRate, 1)
        let estimatedSamples = Int(ceil(Double(totalSourceFrames) * ratio))
        guard estimatedSamples > 0 else { return .empty }
        let limit = min(maxBytes, maxPCMBytes)
        // Reject oversized clips up front before allocating any conversion buffers.
        if estimatedSamples * 2 > limit + 4_096 {
            return .tooLong
        }

        let inputChunkFrames: AVAudioFrameCount = 8_192
        var pcm = Data()
        pcm.reserveCapacity(min(limit, estimatedSamples * 2))

        if sourceFormat.sampleRate == Double(sampleRate),
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32,
           !sourceFormat.isInterleaved {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunkFrames) else {
                return .empty
            }
            while file.framePosition < totalSourceFrames {
                if Task.isCancelled { return .cancelled }
                let remaining = totalSourceFrames - file.framePosition
                buffer.frameLength = 0
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(inputChunkFrames), remaining)))
                let count = Int(buffer.frameLength)
                guard count > 0, let channel = buffer.floatChannelData?[0] else { break }
                if pcm.count + count * 2 > limit { return .tooLong }
                appendFloatChunk(UnsafeBufferPointer(start: channel, count: count), into: &pcm)
            }
            return pcm.isEmpty ? .empty : .pcm(pcm)
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return .empty
        }

        let outputChunkFrames = max(AVAudioFrameCount(4096), AVAudioFrameCount(ceil(Double(inputChunkFrames) * ratio)) + 64)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputChunkFrames),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputChunkFrames) else {
            return .empty
        }

        var reachedEOF = false
        var readError: Error?
        while true {
            if Task.isCancelled { return .cancelled }
            outputBuffer.frameLength = 0
            var convertError: NSError?
            let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = totalSourceFrames - file.framePosition
                if remaining <= 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inputBuffer.frameLength = 0
                    try file.read(into: inputBuffer, frameCount: AVAudioFrameCount(min(Int64(inputChunkFrames), remaining)))
                    if inputBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inputBuffer
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let convertError { throw convertError }
            let count = Int(outputBuffer.frameLength)
            if count > 0, let channel = outputBuffer.floatChannelData?[0] {
                if pcm.count + count * 2 > limit { return .tooLong }
                appendFloatChunk(UnsafeBufferPointer(start: channel, count: count), into: &pcm)
            }
            if status == .endOfStream || (status == .inputRanDry && reachedEOF) {
                break
            }
        }
        return pcm.isEmpty ? .empty : .pcm(pcm)
    }
    #endif

    // MARK: - Internals

    private func registerTask(
        _ token: UUID,
        task: URLSessionDataTask,
        expectedAbortGeneration: UInt64?
    ) -> Bool {
        lock.withLock {
            guard !Task.isCancelled else { return false }
            if let expectedAbortGeneration, abortGeneration != expectedAbortGeneration {
                return false
            }
            activeTasks[token] = task
            return true
        }
    }

    private func removeTask(_ token: UUID) {
        lock.withLock { _ = activeTasks.removeValue(forKey: token) }
    }

    private func cancelTask(_ token: UUID) {
        let task = lock.withLock { activeTasks.removeValue(forKey: token) }
        task?.cancel()
    }

    private static func sanitizedLocale(_ locale: String?) -> String? {
        guard let raw = locale?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.count <= 32,
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return raw
    }

    private static func elapsedMs(since started: ContinuousClock.Instant) -> Int {
        let duration = started.duration(to: .now)
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return max(0, Int((seconds * 1_000).rounded()))
    }
}
#endif
