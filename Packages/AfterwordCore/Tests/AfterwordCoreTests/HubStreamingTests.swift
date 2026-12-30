#if !AFTERWORD_DISTRIBUTION
import AVFoundation
#if os(macOS)
import Darwin
#endif
import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

/// CBT-119: a dictation's audio goes to the hub while it's spoken, and the hub's text comes back cleaned up.
@Suite("Hub streaming and pipelined cleanup")
struct HubStreamingTests {
    // MARK: Stand-ins

    /// The hub's listener for one test, told apart by host name.
    final class StubHub: Sendable {
        struct Sent: Sendable {
            var step: String
            var headers: [String: String]
            var body: Data
            var seq: Int? { headers["X-Afterword-Seq"].flatMap(Int.init) }
        }

        typealias Answer = @Sendable (Sent) -> (status: Int, json: String, delay: TimeInterval)
        private static let hubs = Mutex<[String: StubHub]>([:])
        static func at(_ host: String?) -> StubHub? { hubs.withLock { $0[host ?? ""] } }

        let endpoint: TrainingHubEndpoint
        let client: HubTranscriptionClient
        let answer: Answer
        private let received = Mutex<[Sent]>([])

        init(_ answer: @escaping Answer = { _ in (200, #"{"ok":true,"text":"heard","engine":"cohere-2.0","asrMs":30}"#, 0) }) {
            let host = "\(UUID().uuidString.lowercased()).example.ts.net"
            endpoint = TrainingHubEndpoint(url: "https://\(host):10000", token: "secret", deviceID: UUID().uuidString)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubProtocol.self]
            client = HubTranscriptionClient(configuration: configuration)
            self.answer = answer
            Self.hubs.withLock { $0[host] = self }
        }

        func receive(_ request: Sent) { received.withLock { $0.append(request) } }
        var sent: [Sent] { received.withLock { $0 } }
        func sent(_ step: String) -> [Sent] { sent.filter { $0.step == step } }

        func wait(for step: String, count: Int = 1) async throws {
            for _ in 0..<500 where sent(step).count < count { try await Task.sleep(for: .milliseconds(10)) }
            #expect(sent(step).count >= count, "\(step)")
        }
    }

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        private let isStopped = Mutex(false)
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() { isStopped.withLock { $0 = true } }
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var bytes = [UInt8](repeating: 0, count: 65_536)
                while case let count = stream.read(&bytes, maxLength: bytes.count), count > 0 { body.append(contentsOf: bytes[..<count]) }
                stream.close()
            }
            let sent = StubHub.Sent(step: request.url!.lastPathComponent, headers: request.allHTTPHeaderFields ?? [:], body: body)
            guard let hub = StubHub.at(request.url?.host) else { return }
            hub.receive(sent)
            let (status, json, delay) = hub.answer(sent)
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
                guard !isStopped.withLock({ $0 }) else { return }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    /// (metadata, last PCM) of a finish body.
    private func split(_ body: Data) throws -> (HubFinishMetadata, Data) {
        let size = body.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        return (try JSONDecoder().decode(HubFinishMetadata.self, from: body.dropFirst(4).prefix(size)), Data(body.dropFirst(4 + size)))
    }

    /// `seconds` of speech-band tones that never repeat, so a lost or doubled sample shows.
    private func samples(_ seconds: Double, rate: Double) -> [Float] {
        (0..<Int(seconds * rate)).map { index in
            let t = Double(index) / rate
            return Float(0.4 * sin(2 * .pi * (180 + 300 * t) * t) + 0.2 * sin(2 * .pi * 2_300 * t))
        }
    }

    private func pcm(_ samples: [Float]) -> Data { HubTranscriptionClient.encodePCM16kInt16(fromFloatSamples: samples) }

    private func int16(_ data: Data) -> [Int] {
        data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Int(Int16(littleEndian: $0)) } }
    }

    // MARK: Resampler

    @Test("Resampled in chunks of any size, audio comes out as Audio16kReader reads the whole file", arguments: [16_000.0, 24_000, 44_100, 48_000])
    func resamplerContinuity(rate: Double) throws {
        let folder = TemporaryFolder()
        let source = pcm(samples(1.5, rate: rate)) // Int16 at `rate`: the same encoding
        let url = folder.url.appendingPathComponent("a.wav")
        do {
            let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(source.count / 2))!
            buffer.frameLength = buffer.frameCapacity
            _ = source.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer.int16ChannelData![0], count: source.count))
            try file.write(from: buffer)
        }
        let whole = int16(pcm(try Audio16kReader.load(url)))

        let fromInt16 = try #require(StreamingPCM16kResampler(sampleRate: rate))
        let fromFloat = try #require(StreamingPCM16kResampler(sampleRate: rate))
        var streamed = Data(), streamedFloat = Data(), offset = 0
        var sizes = [2, 318, 4_096, 14, 9_600, 1_022]
        while offset < source.count {
            let chunk = source.dropFirst(offset).prefix(sizes[0])
            sizes.append(sizes.removeFirst())
            offset += chunk.count
            streamed.append(fromInt16.append(int16: Data(chunk)))
            streamedFloat.append(fromFloat.append(int16(Data(chunk)).map { Float($0) / 32_768 }))
        }
        streamed.append(fromInt16.finish())
        streamedFloat.append(fromFloat.finish())

        #expect(streamed == streamedFloat)
        let chunked = int16(streamed)
        #expect(abs(chunked.count - whole.count) <= 1 && abs(whole.count - 24_000) <= 2)
        let worst = zip(chunked, whole).map { abs($0 - $1) }.max() ?? .max
        #expect(worst <= 2, "off by \(worst) of 32768")
        if rate == 16_000 { #expect(streamed == source) }
    }

    @Test("A rate nothing records at has no resampler")
    func resamplerRates() {
        #expect(StreamingPCM16kResampler(sampleRate: 0) == nil)
        #expect(StreamingPCM16kResampler(sampleRate: .nan) == nil)
    }

    // MARK: Session

    @Test("Audio goes up in numbered chunks as it's spoken; Stop sends only what's left, with the metadata")
    func streamsInOrder() async throws {
        let hub = StubHub { sent in
            sent.step == "finish"
                ? (200, #"{"ok":true,"text":" shock walk ","engine":"cohere-2.0","asrMs":31,"audioMs":1500,"formattedText":"Shock walk.","cleanedText":"Shot clock.","cleanupStatus":"applied","cleanupEngine":"gemini-3.5-flash-lite","cleanupMs":420,"cleanupProvider":"google"}"#, 0)
                : (200, #"{"ok":true}"#, 0.03)
        }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        let audio = pcm(samples(1.5, rate: 16_000))
        // 10 ms at a time, about eight times as fast as speech.
        for start in stride(from: 0, to: audio.count, by: 320) {
            session.appendInt16(Data(audio.dropFirst(start).prefix(320)), sampleRate: 16_000)
            if start % 3_200 == 0 { try await Task.sleep(for: .milliseconds(12)) }
        }
        var cleanup = HubCleanupRequest()
        cleanup.textBefore = "The "
        cleanup.wantsCleanup = true
        let metadata = HubFinishMetadata(locale: "en-US", cleanup: cleanup)
        let attempt = await session.finish(metadata: metadata)

        let chunks = hub.sent("chunk"), finish = try #require(hub.sent("finish").first)
        #expect(chunks.count >= 2 && chunks.map(\.seq) == Array(0..<chunks.count))
        #expect(chunks.count <= 15) // of 150 appended pieces
        #expect(finish.seq == chunks.count && hub.sent("finish").count == 1 && hub.sent("abort").isEmpty)
        let (sentMetadata, tail) = try split(finish.body)
        #expect(sentMetadata == metadata)
        #expect(session.stopTailBytes == tail.count)
        #expect(chunks.reduce(Data()) { $0 + $1.body } + tail == audio)
        for sent in hub.sent {
            #expect(sent.headers["X-Afterword-Stream-ID"] == session.streamID && sent.headers["X-Afterword-Sample-Rate"] == "16000")
            #expect(sent.headers["Authorization"] == "Bearer secret")
        }
        #expect(finish.headers["Content-Type"] == "application/vnd.afterword.finish")
        guard case .hit(let text, _, let asrMs, _, let cleaned) = attempt else { Issue.record("\(attempt)"); return }
        #expect(text == "shock walk" && asrMs == 31)
        #expect(cleaned == HubPipelinedCleanup(
            formattedText: "Shock walk.", cleanedText: "Shot clock.", engine: "gemini-3.5-flash-lite", status: .applied, ms: 420, provider: .google
        ))
        #expect(cleaned?.finalText == "Shot clock.")
        #expect(hub.client.isAnswering(hub.endpoint))
    }

    @Test("A pause in the audio still sends what there is, so the tail at Stop is under 150 ms of audio")
    func flushesOnTime() async throws {
        let hub = StubHub()
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        let audio = pcm(samples(0.1, rate: 48_000))
        session.appendInt16(audio, sampleRate: 48_000)
        try await hub.wait(for: "chunk")
        #expect(try #require(hub.sent("chunk").first).body.count < 3_300)
        #expect(await session.finish(metadata: HubFinishMetadata()).isHit)
        let tail = try split(try #require(hub.sent("finish").first).body).1
        #expect(tail.count < 1_000) // only the milliseconds the resampler held back
        #expect(abs(hub.sent("chunk")[0].body.count + tail.count - 3_200) <= 4)
    }

    @Test("A dictation too short for a chunk is one request; one with no audio is none")
    func singleShot() async throws {
        let hub = StubHub()
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        let audio = samples(0.12, rate: 16_000)
        session.appendFloat(audio)
        #expect(await session.finish(metadata: HubFinishMetadata()).isHit)
        #expect(hub.sent.map(\.step) == ["finish"] && hub.sent[0].seq == 0)
        #expect(try split(hub.sent[0].body).1 == pcm(audio))
        #expect(await session.finish(metadata: HubFinishMetadata()).missReason == .cancelled) // only once

        let empty = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        #expect(await empty.finish(metadata: HubFinishMetadata()).missReason == .empty)
        #expect(hub.sent.count == 1)
    }

    @Test("A discarded dictation stops at once and the hub is told; so does a keyboard that hides")
    func aborts() async throws {
        let hub = StubHub { _ in (200, #"{"ok":true}"#, 0.02) }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        try await hub.wait(for: "chunk")
        session.abort()
        session.appendInt16(Data(count: 60_000), sampleRate: 16_000)
        try await hub.wait(for: "abort")
        #expect(hub.sent("abort")[0].headers["X-Afterword-Stream-ID"] == session.streamID)
        #expect(await session.finish(metadata: HubFinishMetadata()).missReason == .cancelled)
        #expect(hub.sent("chunk").count == 1 && hub.sent("finish").isEmpty)

        // `abortActiveRequests` (the keyboard hid): no request starts for a stream from before it.
        let hidden = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        hub.client.abortActiveRequests()
        hidden.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        #expect(await hidden.finish(metadata: HubFinishMetadata()).missReason == .cancelled)
        #expect(hub.sent("chunk").count == 1 && hub.sent("finish").isEmpty)
    }

    @Test("A network slower than the speaker ends the upload at 256 KiB, and Stop hears so at once")
    func bufferCap() async throws {
        let hub = StubHub { _ in (200, #"{"ok":true}"#, 30) }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        try await hub.wait(for: "chunk")
        for _ in 0..<9 { session.appendInt16(Data(count: 32_000), sampleRate: 16_000) }
        let attempt = await session.finish(metadata: HubFinishMetadata())
        #expect(attempt.missReason == .slowUpload && attempt.totalMs < 1_000)
        try await hub.wait(for: "abort")
        #expect(hub.sent("chunk").count == 1 && hub.sent("finish").isEmpty)
    }

    @Test("A chunk the hub refuses ends the upload", arguments: [
        (409, #"{"ok":false,"code":"out-of-order"}"#, HubTranscriptionMissReason.httpError),
        (401, #"{"ok":false}"#, .unauthorized),
        (503, #"{"ok":false,"code":"busy"}"#, .busy),
    ])
    func refusedChunk(status: Int, reply: String, reason: HubTranscriptionMissReason) async throws {
        let hub = StubHub { sent in sent.seq == 1 ? (status, reply, 0) : (200, #"{"ok":true}"#, 0) }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        for count in 1...2 {
            session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
            try await hub.wait(for: "chunk", count: count)
        }
        try await Task.sleep(for: .milliseconds(50))
        session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        guard case .miss(let missed, _, let code) = await session.finish(metadata: HubFinishMetadata()) else { Issue.record("Expected a miss"); return }
        #expect(missed == reason && code == status)
        #expect(hub.sent.map(\.step) == ["chunk", "chunk"]) // the hub dropped the stream itself
    }

    @Test("Stop waits for the chunk on its way, but only as long as it may")
    func finishTimeout() async throws {
        let hub = StubHub { sent in (200, #"{"ok":true,"text":"late"}"#, sent.step == "chunk" ? 5 : 0) }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        try await hub.wait(for: "chunk")
        let attempt = await session.finish(metadata: HubFinishMetadata(), timeout: .milliseconds(200))
        #expect(attempt.missReason == .deadlineExceeded && attempt.totalMs < 1_500)
        #expect(hub.sent("finish").isEmpty)
    }

    @Test("Metadata over the hub's 64 KiB goes without its cleanup, never without the audio")
    func metadataLimit() throws {
        var cleanup = HubCleanupRequest()
        cleanup.vocabulary = DictationVocabulary(terms: (0..<6_000).map { "LongDictionaryTerm\($0)" })
        let (metadata, tail) = try split(HubFinishMetadata(locale: "en-US", cleanup: cleanup).envelope(tail: Data([1, 2])))
        #expect(metadata == HubFinishMetadata(locale: "en-US") && tail == Data([1, 2]))
    }

    // MARK: Pipelined cleanup

    private func gemini(_ text: String) -> String {
        #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"\#(text)"}]}}]}"#
    }

    private func openAI(_ text: String) -> String {
        #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"\#(text)"}]}]}"#
    }

    /// The providers' requests, in order.
    final class Asked: Sendable {
        private let requests = Mutex<[(provider: String, body: String)]>([])
        func append(_ provider: String, _ body: String) { requests.withLock { $0.append((provider, body)) } }
        var providers: [String] { requests.withLock { $0.map(\.provider) } }
        var bodies: [String] { requests.withLock { $0.map(\.body) } }
    }

    private func failureStore() -> CloudCleanupFailureStore {
        CloudCleanupFailureStore(defaults: UserDefaults(suiteName: "hub-streaming-tests-\(UUID().uuidString)"))
    }

    /// The hub's cleanup, with `reply` standing in for the providers ("google", "openai", "anthropic").
    private func pipeline(
        recents: RecentDictationContextStore = RecentDictationContextStore(),
        failures: CloudCleanupFailureStore? = nil,
        apiKeys: @escaping @Sendable (DictationCloudProvider) -> [CloudAPIKey] = { [CloudAPIKey("key", for: $0)] },
        asked: Asked = Asked(),
        reply: @escaping @Sendable (_ provider: String) async throws -> (Int, String)
    ) -> HubCleanupPipeline {
        HubCleanupPipeline(
            projectSymbols: { ["ShotClockParser"] },
            recentDictations: recents,
            failures: failures ?? failureStore(),
            apiKeys: apiKeys,
            client: CloudTextClient { request in
                let provider = request.url!.host!.contains("google") ? "google" : request.url!.host!.contains("openai") ? "openai" : "anthropic"
                asked.append(provider, String(decoding: request.httpBody ?? Data(), as: UTF8.self))
                let (status, body) = try await reply(provider)
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        )
    }

    private func request(tier: DictationCleanupTier = .automatic, model: CloudTextModel = .gemini35FlashLite) -> HubCleanupRequest {
        var request = HubCleanupRequest()
        request.wantsCleanup = true
        request.cleanupTier = tier
        request.cloudModel = model
        return request
    }

    @Test("The device uses the hub's cleaned text as it is, and otherwise runs only the cleanup the hub couldn't")
    func prepared() {
        func hub(_ status: DictationCleanupOutcome, _ text: String? = nil, reason: String? = nil) -> HubPipelinedCleanup {
            HubPipelinedCleanup(formattedText: "Formatted.", cleanedText: text, status: status, ms: 90, reason: reason)
        }
        for tier in [DictationCleanupTier.automatic, .anthropicCloud] {
            #expect(hub(.applied, "Cleaned.").prepared(for: tier, deviceHasKey: true)?.cleaned.text == "Cleaned.")
            #expect(hub(.skipped, "Sounds good.").prepared(for: tier, deviceHasKey: true)?.cleaned.text == "Sounds good.")
            // No key on the hub: the device asks its own cloud model.
            let unkeyed = hub(.failed, reason: CloudTextError.label(for: CloudTextError.missingAPIKey))
            #expect(!unkeyed.triedCloud(deviceHasKey: true) && unkeyed.prepared(for: tier, deviceHasKey: true) == nil)
            // Its keys are paused: a device with one of its own asks. Without one, the hub's pause stands.
            let paused = HubPipelinedCleanup(formattedText: "Formatted.", status: .failed, reason: "backed_off_google", isPaused: true)
            #expect(!paused.triedCloud(deviceHasKey: true) && paused.prepared(for: tier, deviceHasKey: true) == nil)
            #expect(paused.triedCloud(deviceHasKey: false))
            #expect((paused.prepared(for: tier, deviceHasKey: false) == nil) == (tier == .automatic))
        }
        // Late or unavailable provider: Automatic goes on to Fast Local; a model asked for by name isn't asked twice.
        #expect(hub(.timedOut).triedCloud(deviceHasKey: true) && hub(.timedOut).prepared(for: .automatic, deviceHasKey: true) == nil)
        let billed = HubPipelinedCleanup(formattedText: "Formatted.", status: .failed, ms: 90, reason: "http_402", httpStatus: 402, fallbackToLocal: true)
        #expect(billed.triedCloud(deviceHasKey: true) && billed.prepared(for: .automatic, deviceHasKey: true) == nil)
        // Guard rejection / refusal: cloud answered, so Automatic keeps the deterministic formatter instead of a second rewrite.
        let guardRejected = hub(.failed, reason: "negation_dropped")
        #expect(guardRejected.triedCloud(deviceHasKey: true) && !guardRejected.fallbackToLocal)
        #expect(guardRejected.prepared(for: .automatic, deviceHasKey: true)?.cleaned.text == "Formatted.")
        let named = hub(.timedOut).prepared(for: .anthropicCloud, deviceHasKey: true)
        #expect(named?.cleaned.text == "Formatted." && named?.cleaned.outcome == .timedOut)
    }

    @Test("The hub formats and cleans up as the device would, with both sides' background, and remembers the text")
    func pipelineContext() async throws {
        let asked = Asked(), recents = RecentDictationContextStore()
        recents.record("Said on the hub.", isSecureTarget: false)
        let good = gemini("I built a shot clock parser into pbpstats.")
        let hub = pipeline(recents: recents, asked: asked) { _ in (200, good) }
        var wanted = request()
        wanted.vocabulary = DictationVocabulary(terms: ["pbpstats"], replacements: [DictationReplacement(from: "gonna", to: "going to")])
        wanted.appName = "T3 Code"
        wanted.windowTitle = "Research"
        wanted.textBefore = "Earlier text"
        wanted.windowContext = "Visible ShotClock window text"
        wanted.clipboardContext = "PR #1470"
        wanted.ignoredTerms = ["ignoredterm"]
        wanted.projectSymbols = ["DeviceSymbol"]
        wanted.recentDictations = ["Said on the phone."]
        wanted.hubContext = HubContextSnapshot(
            activeT3: [.init(project: "nba_darko", title: "Shot Clock")],
            activeT3Snippet: "nba_darko — Shot Clock | User: Check Collatz",
            recentDictations: [RecentDictation(text: "Said on the laptop."), RecentDictation(text: "Said on the phone.")],
            domainPhrases: ["shot clock", "IgnoredTerm"],
            autoDomainTerms: ["Collatz", "IgnoredTerm", "pbpstats"]
        )
        let cleaned = try #require(await hub.run("i built a shock walk parser into PvP stats", for: wanted))
        #expect(cleaned.status == .applied && cleaned.finalText == "I built a shot clock parser into pbpstats.")
        #expect(cleaned.formattedText == "I built a shock walk parser into pbpstats.")
        #expect(cleaned.engine == "gemini-3.5-flash-lite" && cleaned.provider == .google && cleaned.httpStatus == nil && !cleaned.isPaused)
        let prompt = try #require(asked.bodies.first)
        for part in ["T3 Code", "Research", "Earlier text", "DeviceSymbol", "ShotClockParser", "Said on the hub.", "Said on the laptop.",
                     "Active T3 threads: nba_darko", "active thread: nba_darko — Shot Clock | User: Check Collatz",
                     "on screen: Visible ShotClock window text", "copied: PR #1470",
                     "domain phrases: shot clock, Collatz"] {
            #expect(prompt.contains(part), "\(part)")
        }
        #expect(!prompt.contains("IgnoredTerm"))
        #expect(prompt.components(separatedBy: "Said on the phone.").count == 2) // once
        #expect(recents.recent().last == "I built a shot clock parser into pbpstats.")
    }

    @Test("Automatic goes on to the next provider and pauses the one that refused; a model asked for by name is that one or none")
    func namedModelIsNeverSwapped() async throws {
        let failures = failureStore(), good = openAI("Fix the shot clock.")
        let automatic = Asked()
        let first = pipeline(failures: failures, asked: automatic) { $0 == "google" ? (401, "{}") : (200, good) }
        let cleaned = try #require(await first.run("fix the shock walk", for: request()))
        #expect(automatic.providers == ["google", "openai"])
        #expect(cleaned.finalText == "Fix the shot clock." && cleaned.engine == "gpt-6.2-sol")
        #expect(cleaned.provider == .google && cleaned.httpStatus == 401 && !cleaned.isPaused)
        #expect(failures.isBackedOff(CloudAPIKey("key", for: .google)))

        // By name: Gemini is paused, and nobody else is asked.
        let named = Asked()
        let paused = try #require(await pipeline(failures: failures, asked: named) { _ in (200, good) }
            .run("fix the shock walk", for: request(tier: .anthropicCloud)))
        #expect(named.providers.isEmpty && paused.status == .failed && paused.isPaused && paused.finalText == nil)
        #expect(!paused.triedCloud(deviceHasKey: true))
        // Why it's paused goes back to the device.
        #expect(paused.failure?.message == "Google rejected the API key" && cleaned.failure == nil)
        #expect(try JSONDecoder().decode(HubPipelinedCleanup.self, from: JSONEncoder().encode(paused)) == paused)
        #expect(paused.formattedText == "Fix the shock walk." && paused.engine == "gemini-3.5-flash-lite")
        // Refused just now: the same.
        let refused = try #require(await pipeline(asked: named) { _ in (403, "{}") }
            .run("fix the shock walk", for: request(tier: .anthropicCloud, model: .sonnet55)))
        #expect(named.providers == ["anthropic"] && refused.provider == .anthropic && refused.httpStatus == 403 && refused.finalText == nil)
        // One this hub doesn't know: the device's to ask.
        var unknown = request(tier: .anthropicCloud)
        unknown.cloudModel = nil
        #expect(await pipeline(asked: named) { _ in (200, good) }.run("fix the shock walk", for: unknown) == nil)
        #expect(named.providers == ["anthropic"])
    }

    @Test("A key replaced on another device is asked on the next dictation, without waiting out the old one's backoff")
    func replacedKeyIsUsedAtOnce() async throws {
        let failures = failureStore(), good = gemini("Fix the shot clock.")
        // As `MacKeychainKeyCache` holds them: this hub's own key, from its login keychain.
        let slots = Mutex(ProviderKeyStore.Slots(local: [0: "AIza-dead"]))
        let asked = Asked(), refuses = Mutex(true)
        let hub = pipeline(failures: failures, apiKeys: { provider in
            provider == .google ? slots.withLock { $0.keys(for: provider) } : []
        }, asked: asked) { _ in refuses.withLock { $0 } ? (402, "{}") : (200, good) }

        let refused = try #require(await hub.run("fix the shock walk", for: request()))
        #expect(refused.finalText == nil && refused.httpStatus == 402 && refused.isPaused)
        // The hub keeps its own record of refused keys, so that's where Retry Now has to be tapped.
        #expect(refused.failure?.cleanupFix == "Add credit, Retry on hub")
        refuses.withLock { $0 = false }
        #expect(await hub.run("fix the shock walk", for: request())?.isPaused == true)
        #expect(asked.providers == ["google"])

        // iCloud Keychain brings the iPhone's replacement; the old key is still paused, and still in the login keychain.
        slots.withLock { $0.synced = [0: "AIza-new"] }
        let cleaned = try #require(await hub.run("fix the shock walk", for: request()))
        #expect(cleaned.finalText == "Fix the shot clock." && !cleaned.isPaused && cleaned.httpStatus == nil)
        #expect(asked.providers == ["google", "google"])
        #expect(failures.isBackedOff(CloudAPIKey("AIza-dead", for: .google)))
    }

    @Test("No model for a verbatim, secure or password manager's text, or one whose cleanup stays on the device")
    func notForTheHub() async {
        let asked = Asked(), recents = RecentDictationContextStore()
        let hub = pipeline(recents: recents, asked: asked) { _ in (500, "") }
        var requests = [request(tier: .foundationModels), request(tier: .localTagger), request(), request(), request(), request(), request()]
        requests[2].style = .verbatim
        requests[3].blocksCleanup = true
        requests[4].appBundleID = "com.1password.1password"
        requests[5].wantsCleanup = false
        requests[6].useCloudInAutomatic = false
        for request in requests { #expect(await hub.run("fix the shock walk", for: request) == nil) }
        #expect(asked.providers.isEmpty && recents.recent().isEmpty)
    }

    @Test("What needs no model comes back final; what goes into a terminal comes back on one line")
    func skippedAndFlattened() async throws {
        let asked = Asked(), twoLines = gemini("Fix the shot clock.\\nThen ship it.")
        let hub = pipeline(asked: asked) { _ in (200, twoLines) }
        let short = try #require(await hub.run("sounds good", for: request()))
        #expect(short.status == .skipped && short.finalText == "Sounds good." && short.engine == nil && !short.isPaused)
        var search = request()
        search.isSearchOrURLField = true
        #expect(await hub.run("shot clock parser", for: search)?.reason == "search_or_url_field")
        #expect(asked.providers.isEmpty)

        let said = "fix the shock walk then ship it"
        var target = request()
        #expect(await hub.run(said, for: target)?.finalText?.contains("\n") == true)
        target.appBundleID = "com.apple.ScreenSharing"
        #expect(await hub.run(said, for: target)?.finalText == "Fix the shot clock. Then ship it.")
        target.appBundleID = "com.example.editor"
        target.flattensNewlines = true
        #expect(await hub.run(said, for: target)?.finalText == "Fix the shot clock. Then ship it.")
    }

    @Test("The request's settings survive the wire, and one with a setting this hub can't read asks for less")
    func requestCoding() throws {
        var full = request(tier: .anthropicCloud, model: .sonnet55)
        full.options.numbersAsDigits = false
        full.options.language = "en-US"
        full.customMode = DictationCustomMode.starterModes[0]
        full.cleanupTimeoutMs = 900
        #expect(try JSONDecoder().decode(HubCleanupRequest.self, from: JSONEncoder().encode(full)) == full)
        let newer = #"{"wantsCleanup":true,"cleanupTier":"telepathy","cloudModel":"gemini-9","textBefore":"x"}"#
        let read = try JSONDecoder().decode(HubCleanupRequest.self, from: Data(newer.utf8))
        #expect(read.cleanupTier == .rulesOnly && read.cloudModel == nil && read.textBefore == "x" && read.options == .standard)
    }

    #if os(macOS)
    @Test("The recognizer is free while a dictation is cleaned up; a slow provider still leaves the raw text")
    func socketPipeline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afterword-hubpipe-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("hub.sock")
        let decodes = Mutex<(running: Int, done: Int)>((0, 0)), overlapped = Mutex(false)
        let good = gemini("Fix the shot clock.")
        let hub = pipeline { _ in
            // The provider answers only once another dictation has been through the recognizer.
            if decodes.withLock({ $0.running }) > 0 { overlapped.withLock { $0 = true } }
            for _ in 0..<300 where decodes.withLock({ $0.done }) < 2 { try await Task.sleep(for: .milliseconds(5)) }
            return (200, good)
        }
        let server = HubTranscribeSocketServer(
            socketURL: socket,
            onTranscribe: { samples, _ in
                decodes.withLock { $0.running += 1 }
                defer { decodes.withLock { $0 = ($0.running - 1, $0.done + 1) } }
                return .ok(text: "fix the shock walk", engine: "cohere-2.0", asrMs: 12, audioMs: samples.count / 16)
            },
            onCleanup: { await hub.run($0, for: $1) }
        )
        try server.start()
        defer { server.stop() }

        func ask(_ cleanup: String?) async throws -> [String: Any] {
            let header = #"{"v":1,"sampleRate":16000,"bytes":3200\#(cleanup.map { #","cleanup":\#($0)"# } ?? "")}"#
            let line = try await Task.detached { try TrainingHubUploadTests.sendUnixRequest(to: socket, header: header, payload: Data(count: 3_200)) }.value
            return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        var wanted = request()
        wanted.cleanupTimeoutMs = 2_000
        wanted.textBefore = String(repeating: "é", count: 20_000) // well past the 4 KiB header this once took
        let wantedJSON = String(decoding: try JSONEncoder().encode(wanted), as: UTF8.self)
        async let first = ask(wantedJSON)
        for _ in 0..<400 where decodes.withLock({ $0.done }) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(decodes.withLock { $0.done } == 1, "First socket request never decoded")
        let plain = try await ask(nil)
        #expect(Set(plain.keys) == ["ok", "text", "engine", "asrMs", "audioMs"])
        let cleaned = try await first
        #expect(cleaned["text"] as? String == "fix the shock walk" && cleaned["cleanedText"] as? String == "Fix the shot clock.")
        #expect(cleaned["cleanupStatus"] as? String == "applied" && cleaned["cleanupEngine"] as? String == "gemini-3.5-flash-lite")
        #expect(!overlapped.withLock { $0 })

        // An unreadable `cleanup` costs nothing but the cleanup.
        #expect(try await ask("7")["text"] as? String == "fix the shock walk")
    }

    @Test("The recognizer leans towards the device's words and what the hub learned, less what was ignored")
    func socketTerms() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hub-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("hub.sock")
        let heard = Mutex<[([String]?, [String]?)]>([])
        let server = HubTranscribeSocketServer(socketURL: socket, onBiasedTranscribe: { _, _, terms, learned in
            heard.withLock { $0.append((terms, learned)) }
            return .ok(text: "ask Kalshi", engine: "cohere-2.0", asrMs: 12, audioMs: 100)
        })
        try server.start()
        defer { server.stop() }

        var asked = HubCleanupRequest()
        asked.vocabulary = DictationVocabulary(terms: ["shot clock"])
        asked.ignoredTerms = ["pressed twice"]
        asked.hubContext = HubContextSnapshot(autoDomainTerms: ["Kalshi", "Pressed Twice"])
        let cleanup = String(decoding: try JSONEncoder().encode(asked), as: UTF8.self)
        for field in [#","cleanup":\#(cleanup)"#, #","learnedTerms":["Kalshi"]"#, ""] {
            let header = #"{"v":1,"sampleRate":16000,"bytes":3200\#(field)}"#
            _ = try await Task.detached {
                try TrainingHubUploadTests.sendUnixRequest(to: socket, header: header, payload: Data(count: 3_200))
            }.value
        }
        let received = heard.withLock { $0 }
        #expect(received.count == 3)
        #expect(received[0].0 == ["shot clock", "Kalshi"] && received[0].1 == nil)
        #expect(received[1].0 == nil && received[1].1 == ["Kalshi"])
        #expect(received[2].0 == nil && received[2].1 == nil)
    }

    @Test("A disconnected relay cancels an in-flight hub cleanup")
    func disconnectCancelsCleanup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hub-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("hub.sock")
        let started = DispatchSemaphore(value: 0)
        let cancelled = Mutex(false)
        let server = HubTranscribeSocketServer(
            socketURL: socket,
            onTranscribe: { _, _ in .ok(text: "check the shot clock", engine: "cohere-2.0", asrMs: 12, audioMs: 100) },
            onCleanup: { _, _ in
                started.signal()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelled.withLock { $0 = Task.isCancelled }
                }
                return nil
            }
        )
        try server.start()
        defer { server.stop() }

        let header = #"{"v":1,"sampleRate":16000,"bytes":3200,"cleanup":{"wantsCleanup":true}}"#
        _ = try await Task.detached {
            try TrainingHubUploadTests.sendUnixRequest(to: socket, header: header, payload: Data(count: 3_200)) { fd in
                #expect(started.wait(timeout: .now() + 2) == .success)
                shutdown(fd, SHUT_RDWR)
            }
        }.value
        for _ in 0..<100 where !cancelled.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(cancelled.withLock { $0 })
    }

    @Test("A provider that stalls is given up in time, and the reply has the raw and formatted text")
    func stalledProvider() async throws {
        let hub = pipeline { _ in
            try await Task.sleep(for: .seconds(30))
            return (200, "")
        }
        var wanted = request()
        wanted.cleanupTimeoutMs = 150
        let started = ContinuousClock.now
        let late = try #require(await hub.run("fix the shock walk", for: wanted))
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(late.status == .timedOut && late.reason == "deadline" && late.finalText == nil && late.formattedText == "Fix the shock walk.")
    }
    #endif

    // MARK: Racing

    @Test("An empty local transcript keeps waiting for the hub past the local deadline")
    func emptyLocalLetsHubRescue() async throws {
        struct NoSpeech: Error {}
        let result = try await HubTranscriptionRacer.race(
            hubDeadline: .milliseconds(10),
            hub: {
                try? await Task.sleep(for: .milliseconds(40))
                return .hit(text: "Recover this speech.", engine: "cohere-2.0", asrMs: 20, totalMs: 40)
            },
            local: {
                let text = " \n"
                try HubTranscriptionRacer.requireSpeech(in: text, orThrow: NoSpeech())
                return text
            }
        )
        guard case .hub(let text, _, _, _, _) = result else {
            Issue.record("The empty local result won instead of the hub")
            return
        }
        #expect(text == "Recover this speech.")
    }

    @Test("Deadlines leave room for the hub's cleanup, and the hub's cleanup room for its raw text")
    func pipelinedDeadlines() {
        #expect(HubTranscriptionClient.phonePipelinedDeadline(audioSeconds: 0) == .milliseconds(1_400))
        #expect(HubTranscriptionClient.phonePipelinedDeadline(audioSeconds: 60) == .milliseconds(1_700))
        #expect(HubTranscriptionClient.phonePipelinedDeadline(audioSeconds: 600) == .milliseconds(2_000))
        #expect(HubTranscriptionClient.macPipelinedDeadline == .milliseconds(1_200))
        #expect(HubTranscriptionClient.phoneDeadline(audioSeconds: 0) == .milliseconds(1_000))
        #expect(HubTranscriptionClient.defaultMacDeadline == .milliseconds(350))
        #expect(HubTranscriptionClient.pipelinedCleanupTimeoutMs(within: .milliseconds(1_200)) == 900)
    }

    @Test("A Mac's dictation, a T3 Tabs session included, races the hub only when Automatic leaves the engine open", arguments: [
        "local.t3tabs.desktop", "com.apple.TextEdit",
    ])
    func macMayRaceHub(bundleID: String) {
        var preferences = MacDictationPreferences()
        preferences.engine = .automatic
        #expect(preferences.mayRaceHub(runsCohere2B: false, bundleID: bundleID))
        // This Mac has the better model itself.
        #expect(!preferences.mayRaceHub(runsCohere2B: true, bundleID: bundleID))
        // The hub leaves out the fillers Verbatim keeps.
        preferences.appProfiles = DictationAppProfiles(overrides: [bundleID: DictationAppProfile(style: .verbatim)])
        #expect(!preferences.mayRaceHub(runsCohere2B: false, bundleID: bundleID))
        preferences.appProfiles = DictationAppProfiles()
        #expect(!preferences.mayRaceHub(runsCohere2B: false, bundleID: "com.1password.1password"))
        #expect(!preferences.mayRaceHub(runsCohere2B: false, bundleID: nil))
        // An engine asked for by name is never swapped (Invariant 5).
        for engine in MacDictationEngineChoice.allCases where engine != .automatic {
            preferences.engine = engine
            #expect(!preferences.mayRaceHub(runsCohere2B: false, bundleID: bundleID), "\(engine)")
        }
    }

    @Test("The hub is asked to clean up as the Mac is set to, and only for a cloud model's work")
    func macCleanupRequest() throws {
        let bundleID = "local.t3tabs.desktop"
        var preferences = MacDictationPreferences()
        preferences.cleanupTier = .automatic
        preferences.vocabulary = DictationVocabulary(terms: ["shot clock"])
        preferences.appProfiles = DictationAppProfiles(overrides: [bundleID: DictationAppProfile(style: .casual, endsWithPeriod: false)])
        let asked = try #require(HubCleanupRequest(preferences, bundleID: bundleID))
        #expect(asked.wantsCleanup && !asked.blocksCleanup && asked.appBundleID == bundleID)
        #expect(asked.style == .casual && !asked.endsWithPeriod && asked.vocabulary.terms == ["shot clock"])
        #expect(asked.cleanupTier == .automatic && asked.cloudModel == preferences.cloudCleanup.model)
        #expect(asked.cleanupTimeoutMs == 900)

        for tier in [DictationCleanupTier.rulesOnly, .foundationModels, .localTagger, .localLLM] {
            preferences.cleanupTier = tier
            #expect(HubCleanupRequest(preferences, bundleID: bundleID) == nil, "\(tier)")
        }
        preferences.cleanupTier = .automatic
        preferences.cloudCleanup.useCloudInAutomatic = false
        #expect(HubCleanupRequest(preferences, bundleID: bundleID) == nil)
        preferences.cloudCleanup.useCloudInAutomatic = true
        #expect(HubCleanupRequest(preferences, bundleID: "com.1password.1password") == nil)
        preferences.appProfiles = DictationAppProfiles(overrides: [bundleID: DictationAppProfile(style: .verbatim)])
        #expect(HubCleanupRequest(preferences, bundleID: bundleID) == nil)
    }

    @Test("The race carries the hub's cleanup, and a stream that failed leaves the dictation to the device")
    func racesTheStream() async throws {
        let hub = StubHub { sent in
            (200, sent.step == "finish" ? #"{"ok":true,"text":"shock walk","cleanedText":"Shot clock.","cleanupStatus":"applied"}"# : #"{"ok":true}"#, 0.05)
        }
        let session = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        session.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        let won = try await HubTranscriptionRacer.race(
            hubDeadline: .seconds(5), hub: { await session.finish(metadata: HubFinishMetadata()) }, local: { "local" }
        )
        guard case .hub("shock walk", _, _, _, let cleanup) = won else { Issue.record("Expected the hub"); return }
        #expect(cleanup?.finalText == "Shot clock.")

        let refusing = StubHub { _ in (409, #"{"ok":false,"code":"out-of-order"}"#, 0) }
        let broken = HubStreamingSession(endpoint: refusing.endpoint, client: refusing.client)
        broken.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        let started = ContinuousClock.now
        let lost = try await HubTranscriptionRacer.race(
            hubDeadline: .seconds(5), hub: { await broken.finish(metadata: HubFinishMetadata()) }, local: { "local" }
        )
        guard case .local("local", .miss(.httpError, _, 409)) = lost else { Issue.record("Expected the local text"); return }
        #expect(started.duration(to: .now) < .seconds(2)) // not the deadline
    }

    private func fallbackCloud(asked: Asked, corrected: String, isMac: Bool) -> CloudFailoverCleanupStage {
        let reply = gemini(corrected)
        return CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(),
            isAutomatic: true,
            extraDeniedBundleIDs: isMac ? [] : nil,
            apiKeys: { $0 == .google ? [CloudAPIKey("key", for: .google)] : [] },
            failures: failureStore(),
            client: CloudTextClient { request in
                asked.append("google", String(decoding: request.httpBody ?? Data(), as: UTF8.self))
                return (Data(reply.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
    }

    @Test("A Mac push-to-talk release after a refused chunk produces one local insertion payload and one cloud request")
    func macReleaseWithBrokenStream() async throws {
        var machine = PushToTalkMachine()
        let press = machine.handle(.hotkeyDown(at: 10))
        #expect(press == [.startCapture])
        let hub = StubHub { sent in
            sent.step == "chunk" ? (409, #"{"ok":false,"code":"out-of-order"}"#, 0) : (200, #"{"ok":true}"#, 0)
        }
        let stream = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        stream.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        try await hub.wait(for: "chunk")
        let releases = machine.handle(.hotkeyUp(at: 11)) + machine.handle(.hotkeyUp(at: 11.1))
        let raw = "fix the shock walk parser before the next release"
        let corrected = "Fix the shot clock parser before the next release."
        var preferences = MacDictationPreferences()
        preferences.vocabulary = DictationVocabulary(terms: ["shot clock"])
        let metadata = HubFinishMetadata(cleanup: request())
        let asked = Asked()
        var payloads: [String] = []
        for effect in releases where effect == .finishCapture {
            let result = try await HubTranscriptionRacer.race(
                hubDeadline: HubTranscriptionClient.macPipelinedDeadline,
                hub: { await stream.finish(metadata: metadata) },
                local: { raw }
            )
            guard case .local(let text, .miss(.httpError, _, 409)) = result else {
                Issue.record("Expected local text after the hub refused audio")
                return
            }
            let output = await DictationPipeline.process(
                .init(
                    rawText: text, appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil,
                    preferences: preferences, applyCleanupGuards: true
                ),
                cleanup: fallbackCloud(asked: asked, corrected: corrected, isMac: true),
                cleanupDeadline: .seconds(2)
            )
            #expect(output.cleanup == .applied)
            payloads.append(output.insertionText)
        }
        #expect(payloads == [corrected])
        #expect(asked.providers == ["google"])
        #expect(hub.sent("finish").isEmpty)
    }

    @Test("A warm-session stream refused at Stop makes one cloud request and gives one keyboard the insertion claim")
    func warmSessionDeliveryWithBrokenStream() async throws {
        let hub = StubHub { sent in
            sent.step == "finish" ? (503, #"{"ok":false,"code":"busy"}"#, 0) : (200, #"{"ok":true}"#, 0)
        }
        let stream = HubStreamingSession(endpoint: hub.endpoint, client: hub.client)
        stream.appendInt16(Data(count: 6_000), sampleRate: 16_000)
        try await hub.wait(for: "chunk")
        let raw = "fix the shock walk parser before the next release"
        let corrected = "Fix the shot clock parser before the next release."
        let metadata = HubFinishMetadata(cleanup: request())
        let result = try await HubTranscriptionRacer.race(
            hubDeadline: HubTranscriptionClient.phonePipelinedDeadline(audioSeconds: 1),
            hub: { await stream.finish(metadata: metadata) },
            local: { raw }
        )
        guard case .local(let text, .miss(.busy, _, 503)) = result else {
            Issue.record("Expected local text after the hub was busy at Stop")
            return
        }
        let vocabulary = DictationVocabulary(terms: ["shot clock"])
        let formatted = DictationFormatter.format(text, style: .clean, vocabulary: vocabulary)
        let cleanup = DictationCleanup(.init(text: formatted, style: .clean, appBundleID: nil, vocabulary: vocabulary))
        let asked = Asked()
        let cleaned = await cleanup.run(fallbackCloud(asked: asked, corrected: corrected, isMac: false), deadline: .seconds(2))
        #expect(cleaned.outcome == .applied)
        #expect(asked.providers == ["google"])
        #expect(hub.sent("finish").count == 1)

        let folder = TemporaryFolder()
        let phone = KeyboardBridge(directory: folder.url)
        let keyboards = [KeyboardBridge(directory: folder.url), KeyboardBridge(directory: folder.url)]
        let delivery = KeyboardResult(jobID: UUID().uuidString, text: cleaned.text, style: .clean, document: UUID())
        try #require(phone.publishResult(delivery))
        // Both readers saw the offer before either tried to claim it for insertion.
        let pending = try keyboards.map { try #require($0.pendingResult()) }
        let insertions = zip(keyboards, pending).compactMap { reader, offer in
            reader.claimResult(offer.id) ? offer.text : nil
        }
        #expect(insertions == [corrected])
        #expect(phone.pendingResult() == nil)
    }
}
#endif
