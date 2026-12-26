#if !AFTERWORD_DISTRIBUTION
import Foundation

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
    /// The network fell too far behind the speaker to stream the audio.
    case slowUpload = "slow-upload"
}

/// Outcome of one attempt (`POST /v1/transcribe`, or a stream's `/finish`) against the owner's M5 Hub over Tailscale.
public enum HubTranscriptionAttempt: Equatable, Sendable {
    /// `text` is what was heard; `cleanup`, what the hub made of it when the device asked for that.
    case hit(text: String, engine: String, asrMs: Int, totalMs: Int, cleanup: HubPipelinedCleanup? = nil)
    case miss(reason: HubTranscriptionMissReason, totalMs: Int, statusCode: Int? = nil)

    public var isHit: Bool {
        if case .hit = self { return true }
        return false
    }

    public var totalMs: Int {
        switch self {
        case .hit(_, _, _, let ms, _), .miss(_, let ms, _):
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
    case hub(text: String, engine: String, asrMs: Int, totalMs: Int, cleanup: HubPipelinedCleanup? = nil)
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
    /// An empty local result leaves the hub a chance to rescue the dictation.
    public static func requireSpeech(in text: String, orThrow error: any Error) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw error }
    }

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
        // A failed local always leaves the hub at least a second past its own deadline.
        let effectiveRescue = max(rescueDeadline, hubDeadline + .seconds(1))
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
                case .hub(.hit(let text, let engine, let asrMs, let totalMs, let cleanup)):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return .hub(text: trimmed, engine: engine, asrMs: asrMs, totalMs: totalMs, cleanup: cleanup)
                    }
                    hubMiss = .miss(reason: .empty, totalMs: totalMs)
                case .hub(let miss): hubMiss = miss
                case .localSuccess(let value): localResult = .success(value)
                case .localFailure(let error):
                    // Only the hub is left: give it until `rescueDeadline`.
                    localResult = .failure(error)
                    timers.append(after(effectiveRescue - started.duration(to: .now), .rescueDeadline))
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

extension ContinuousClock.Instant {
    var elapsedMilliseconds: Int { duration(to: .now).milliseconds }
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
    /// Pre-insertion hard deadlines. The phone's covers a cellular Tailnet round trip (519 ms median,
    /// 653 ms p90 away from home Wi-Fi, where 500 ms missed 14 of 17 dictations); a longer clip
    /// takes longer to upload, so `phoneDeadline(audioSeconds:)` adds to it, up to `maxPhoneDeadline`.
    public static let defaultPhoneDeadline: Duration = .milliseconds(1_000)
    public static let maxPhoneDeadline: Duration = .milliseconds(2_000)
    public static let defaultMacDeadline: Duration = .milliseconds(350)
    /// The Mac's deadline when the hub also cleans up: its answer then replaces a cleanup this device would wait for.
    public static let macPipelinedDeadline: Duration = .milliseconds(1_200)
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

    /// How long the phone waits for the hub's text for a clip of `audioSeconds`: 1 s plus 15 ms per
    /// second of audio (about 1.3 s for 20 s, 1.9 s for 60 s), never more than `maxPhoneDeadline`.
    public static func phoneDeadline(audioSeconds: Double) -> Duration {
        .milliseconds(min(2_000, 1_000 + Int((max(0, audioSeconds) * 15).rounded())))
    }

    /// The phone's deadline when the hub also cleans up. The audio is already there, so a long clip adds little: 1.4 s
    /// plus 5 ms per second, never more than `maxPhoneDeadline`.
    public static func phonePipelinedDeadline(audioSeconds: Double) -> Duration {
        .milliseconds(min(2_000, 1_400 + Int((max(0, audioSeconds) * 5).rounded())))
    }

    /// What the hub's cleanup may take of `deadline`, so that when it's late the raw text still arrives in time: the
    /// rest is for the round trip and the recognizer.
    public static func pipelinedCleanupTimeoutMs(within deadline: Duration) -> Int {
        max(0, deadline.milliseconds - 300)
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
        guard endpoint.isUsable else {
            return .miss(reason: .notConfigured, totalMs: 0)
        }
        guard !pcm16kInt16.isEmpty, pcm16kInt16.count % 2 == 0 else {
            return .miss(reason: .empty, totalMs: 0)
        }
        guard pcm16kInt16.count <= Self.maxPCMBytes else {
            return .miss(reason: .tooLong, totalMs: 0)
        }

        var headers = ["X-Afterword-Sample-Rate": String(Self.sampleRate)]
        headers["X-Afterword-Locale"] = Self.sanitizedLocale(locale)
        let answer = await post(
            "transcribe", body: pcm16kInt16, headers: headers, endpoint: endpoint, timeout: timeout,
            abortGeneration: expectedAbortGeneration
        )
        return Self.attempt(answer, started: started)
    }

    /// What a POST to the hub came back with.
    enum Answer: Sendable {
        case reply(statusCode: Int, body: Data)
        case miss(HubTranscriptionMissReason)
    }

    /// POSTs `body` to `<hub>/v1/<path>`. `abortActiveRequests()` cancels it, and stops one that would start with an
    /// `abortGeneration` from before.
    func post(
        _ path: String, body: Data, contentType: String = "application/octet-stream", headers: [String: String],
        endpoint: TrainingHubEndpoint, timeout: Duration, abortGeneration expectedAbortGeneration: UInt64?
    ) async -> Answer {
        guard let request = Self.request(path, body: body, contentType: contentType, headers: headers, endpoint: endpoint, timeout: timeout) else {
            return .miss(.notConfigured)
        }
        let token = UUID(), session = session
        do {
            let task: Task<(Data, URLResponse), any Error> = try lock.withLock {
                guard expectedAbortGeneration == nil || abortGeneration == expectedAbortGeneration else { throw CancellationError() }
                let task = Task { [request] in try await session.data(for: request) }
                activeTasks[token] = task
                return task
            }
            defer { lock.withLock { _ = activeTasks.removeValue(forKey: token) } }
            let (data, response) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            note(answered: true, by: endpoint)
            guard let http = response as? HTTPURLResponse else { return .miss(.invalidReply) }
            return .reply(statusCode: http.statusCode, body: data)
        } catch {
            let code = (error as? URLError)?.code
            let reason: HubTranscriptionMissReason = Task.isCancelled || error is CancellationError || code == .cancelled ? .cancelled
                : code == .timedOut ? .deadlineExceeded : .offline
            if reason != .cancelled { note(answered: false, by: endpoint) }
            return .miss(reason)
        }
    }

    /// Tells the hub to forget a stream. Nothing waits for it, and `abortActiveRequests()` doesn't stop it.
    func postAbort(streamID: String, endpoint: TrainingHubEndpoint) {
        guard let request = Self.request(
            "transcribe/abort", body: Data(), headers: ["X-Afterword-Stream-ID": streamID], endpoint: endpoint, timeout: .seconds(3)
        ) else { return }
        session.dataTask(with: request).resume()
    }

    private static func request(
        _ path: String, body: Data, contentType: String = "application/octet-stream", headers: [String: String],
        endpoint: TrainingHubEndpoint, timeout: Duration
    ) -> URLRequest? {
        guard endpoint.isUsable, let base = URL(string: endpoint.url) else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("v1").appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.25, timeout.seconds)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        return request
    }

    /// The transcription in `answer`, or why there's none.
    static func attempt(_ answer: Answer, started: ContinuousClock.Instant) -> HubTranscriptionAttempt {
        let totalMs = started.elapsedMilliseconds
        let statusCode: Int, body: Data
        switch answer {
        case .miss(let reason): return .miss(reason: reason, totalMs: totalMs)
        case .reply(let code, let data): (statusCode, body) = (code, data)
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: body)
        guard statusCode == 200 else {
            return .miss(reason: missReason(statusCode: statusCode, code: reply?.code), totalMs: totalMs, statusCode: statusCode)
        }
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
            totalMs: totalMs,
            cleanup: try? JSONDecoder().decode(HubPipelinedCleanup.self, from: body)
        )
    }

    /// Why the hub refused a request.
    static func missReason(statusCode: Int, body: Data) -> HubTranscriptionMissReason {
        missReason(statusCode: statusCode, code: (try? JSONDecoder().decode(Reply.self, from: body))?.code)
    }

    private static func missReason(statusCode: Int, code: String?) -> HubTranscriptionMissReason {
        switch statusCode {
        case 401: .unauthorized
        case 413: .tooLong
        case 503: code == "busy" ? .busy : .unavailable
        default: .httpError
        }
    }

    // MARK: - PCM Encoding

    /// Encodes 16 kHz mono Float32 samples into little-endian Int16 PCM bytes.
    public static func encodePCM16kInt16(fromFloatSamples samples: [Float]) -> Data {
        var pcm = Data()
        samples.withUnsafeBufferPointer { append($0, to: &pcm) }
        return pcm
    }

    /// Samples read from a 16-bit file come out as the numbers they were.
    private static func append(_ samples: UnsafeBufferPointer<Float>, to pcm: inout Data) {
        samples.map { Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded()))).littleEndian }
            .withUnsafeBytes { pcm.append(contentsOf: $0) }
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
        let reader = try Audio16kReader(url, chunkFrames: 8_192)
        let estimatedBytes = Int((reader.duration * Double(sampleRate)).rounded(.up)) * 2
        let limit = min(maxBytes, maxPCMBytes)
        // Refuse a clip that is too long before reading any of it.
        if estimatedBytes > limit + 4_096 { return .tooLong }
        var pcm = Data()
        pcm.reserveCapacity(min(limit, estimatedBytes))
        while let samples = try reader.next() {
            if Task.isCancelled { return .cancelled }
            if pcm.count + samples.count * 2 > limit { return .tooLong }
            append(samples, to: &pcm)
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
