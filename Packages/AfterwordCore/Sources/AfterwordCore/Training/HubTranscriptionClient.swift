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
        let (stream, continuation) = AsyncStream<Event<LocalValue>>.makeStream()
        func after(_ delay: Duration, _ event: Event<LocalValue>) -> Task<Void, Never> {
            Task { if (try? await Task.sleep(for: delay)) != nil { continuation.yield(event) } }
        }
        // Unstructured: a recognizer that can't be cancelled must not hold up the answer.
        let hubTask = Task(priority: .userInitiated) { continuation.yield(.hub(await hub())) }
        let localTask = Task(priority: .userInitiated) {
            do { continuation.yield(.localSuccess(try await local())) } catch { continuation.yield(.localFailure(error)) }
        }
        var timers = [after(hubDeadline, .deadline)]
        defer {
            hubTask.cancel()
            localTask.cancel()
            timers.forEach { $0.cancel() }
            continuation.finish()
        }

        return try await withTaskCancellationHandler {
            var localResult: Result<LocalValue, any Error>?
            var hubMiss: HubTranscriptionAttempt?
            var deadlineFired = false
            func deadlineMiss() -> HubTranscriptionAttempt { .miss(reason: .deadlineExceeded, totalMs: started.elapsedMilliseconds) }

            for await event in stream {
                switch event {
                case .hub(.hit(let text, let engine, let asrMs, let totalMs)):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return .hub(text: trimmed, engine: engine, asrMs: asrMs, totalMs: totalMs) }
                    hubMiss = .miss(reason: .empty, totalMs: totalMs)
                case .hub(let miss): hubMiss = miss
                case .localSuccess(let value): localResult = .success(value)
                case .localFailure(let error):
                    // Only the hub is left: give it until `rescueDeadline`.
                    localResult = .failure(error)
                    timers.append(after(rescueDeadline - started.duration(to: .now), .rescueDeadline))
                case .deadline:
                    // From here on the first local text wins; a failed local still waits for its rescue.
                    if case .success? = localResult { hubMiss = deadlineMiss() } else { deadlineFired = true }
                case .rescueDeadline: hubMiss = deadlineMiss()
                }
                if deadlineFired, hubMiss == nil, case .success? = localResult { hubMiss = deadlineMiss() }
                if let hubMiss, let localResult { return .local(value: try localResult.get(), hub: hubMiss) }
            }
            throw CancellationError()
        } onCancel: {
            continuation.finish()
        }
    }

}

private extension ContinuousClock.Instant {
    var elapsedMilliseconds: Int { max(0, Int((duration(to: .now) / .milliseconds(1)).rounded())) }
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
    /// 60 s cap for iOS keyboard extension uploads (~1.92 MiB) so long clips never spike extension RAM.
    public static let keyboardMaxPCMBytes = 60 * sampleRate * 2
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
    /// Whether each hub answered the last time it was asked (a ping, or a transcription).
    private var answeredByURL: [String: Bool] = [:]
    private var activeTasks: [UUID: Task<(Data, URLResponse), any Error>] = [:]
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

    public func currentAbortGeneration() -> UInt64 {
        lock.withLock { abortGeneration }
    }

    /// Cancels every in-flight `/v1/transcribe` request immediately and invalidates any request
    /// still encoding from an earlier `abortGeneration` (called on `keyboardWillHide`).
    public func abortActiveRequests() {
        lock.withLock {
            abortGeneration &+= 1
            for task in activeTasks.values { task.cancel() }
            activeTasks.removeAll()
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
        session.dataTask(with: request) { [self] _, response, _ in
            note(answered: response != nil, by: endpoint)
        }.resume()
    }

    /// Whether `endpoint`'s hub answered when last asked (false until it has): a dictation waits
    /// for its text only then. Away from home a silent hub would otherwise hold up every one.
    public static func isAnswering(_ endpoint: TrainingHubEndpoint) -> Bool { shared.isAnswering(endpoint) }

    func isAnswering(_ endpoint: TrainingHubEndpoint) -> Bool {
        lock.withLock { answeredByURL[endpoint.url] ?? false }
    }

    private func note(answered: Bool, by endpoint: TrainingHubEndpoint) {
        lock.withLock { answeredByURL[endpoint.url] = answered }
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

        let token = UUID(), session = session
        let data: Data, response: URLResponse
        do {
            let task: Task<(Data, URLResponse), any Error> = try lock.withLock {
                guard expectedAbortGeneration == nil || abortGeneration == expectedAbortGeneration else { throw CancellationError() }
                let task = Task { [request] in try await session.data(for: request) }
                activeTasks[token] = task
                return task
            }
            defer { lock.withLock { _ = activeTasks.removeValue(forKey: token) } }
            (data, response) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            let code = (error as? URLError)?.code
            let reason: HubTranscriptionMissReason = Task.isCancelled || error is CancellationError || code == .cancelled ? .cancelled
                : code == .timedOut ? .deadlineExceeded : .offline
            if reason != .cancelled { note(answered: false, by: endpoint) }
            return .miss(reason: reason, totalMs: started.elapsedMilliseconds)
        }

        note(answered: true, by: endpoint)
        let totalMs = started.elapsedMilliseconds
        guard let http = response as? HTTPURLResponse else {
            return .miss(reason: .invalidReply, totalMs: totalMs)
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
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

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 8_192),
              let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8_192) else { return .empty }
        var pcm = Data()
        pcm.reserveCapacity(min(limit, estimatedSamples * 2))
        var readError: (any Error)?
        while true {
            if Task.isCancelled { return .cancelled }
            var convertError: NSError?
            let status = converter.convert(to: output, error: &convertError) { _, outStatus in
                do {
                    if file.framePosition < totalSourceFrames { try file.read(into: input) } else { input.frameLength = 0 }
                } catch {
                    readError = error
                    input.frameLength = 0
                }
                outStatus.pointee = input.frameLength > 0 ? .haveData : .endOfStream
                return input.frameLength > 0 ? input : nil
            }
            if let error = readError ?? convertError { throw error }
            if output.frameLength > 0, let samples = output.int16ChannelData?[0] {
                if pcm.count + Int(output.frameLength) * 2 > limit { return .tooLong }
                pcm.append(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            }
            if status != .haveData { break }
        }
        return pcm.isEmpty ? .empty : .pcm(pcm)
    }
    #endif

    // MARK: - Internals

    private static func sanitizedLocale(_ locale: String?) -> String? {
        guard let raw = locale?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.count <= 32,
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return raw
    }
}
#endif
