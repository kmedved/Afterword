import Foundation

/// Byte-level wire contract v1 for Afterword's Mac shared-speech Unix-domain socket
/// (`~/Library/Application Support/Afterword/shared-speech/engine.sock`).
///
/// Framing:
/// - Every control message (both directions) is a single UTF-8 JSON line terminated by `\n` (`0x0A`),
///   at most `maxJSONLineBytes` (64 KiB).
/// - Client→Server audio sends a header line `{"type":"audio","id":"<id>","bytes":<N>}\n` immediately
///   followed by exactly `<N>` raw bytes of little-endian IEEE-754 `Float32` mono 16 kHz PCM
///   (no trailing newline after the binary bytes; the next JSON line starts at byte `<N>`).
public enum SharedSpeechIPCProtocol {
    public static let version = 1
    public static let defaultTeamIdentifier = "KBUDR4AV98"
    public static let defaultAllowedClientBundleIDs: Set<String> = ["local.t3tabs.desktop"]
    public static let expectedSampleRate = 16_000
    public static let maxJSONLineBytes = 65_536
    /// 256 KiB = 65,536 Float32 samples (~4.096 s at 16 kHz).
    public static let maxAudioChunkBytes = 262_144
    /// Matches `MacDictationPreferences.maxUtteranceSeconds` (300 s at 16 kHz).
    public static let maxSessionSamples = Int(MacDictationPreferences.maxUtteranceSeconds) * expectedSampleRate
    public static let maxHintsCount = 256
    public static let maxDraftContextChars = 4_000
    public static let maxSessionIDLength = 128
}

public enum SharedSpeechIPCErrorCode: String, Codable, Equatable, Sendable {
    case unauthorized
    case unsupportedVersion = "unsupported_version"
    case protocolError = "protocol_error"
    case busy
    case engineUnavailable = "engine_unavailable"
    case limitExceeded = "limit_exceeded"
    case transcriptionFailed = "transcription_failed"
}

public struct SharedSpeechIPCDraftContext: Codable, Equatable, Sendable {
    public var textBefore: String?
    public var textAfter: String?

    public init(textBefore: String? = nil, textAfter: String? = nil) {
        self.textBefore = textBefore
        self.textAfter = textAfter
    }

    /// Bounded copy keeping the characters nearest the cursor (suffix of `textBefore`, prefix of `textAfter`).
    public func bounded(maxChars: Int = SharedSpeechIPCProtocol.maxDraftContextChars) -> SharedSpeechIPCDraftContext {
        let boundedBefore = textBefore.map { value -> String in
            value.count > maxChars ? String(value.suffix(maxChars)) : value
        }
        let boundedAfter = textAfter.map { value -> String in
            value.count > maxChars ? String(value.prefix(maxChars)) : value
        }
        return SharedSpeechIPCDraftContext(textBefore: boundedBefore, textAfter: boundedAfter)
    }
}

/// Canonical pipeline stages reported in `final.applied` so clients skip duplicate post-processing.
public enum SharedSpeechIPCAppliedStage: String, Codable, Equatable, Sendable {
    case vocab
    case fillers
    case punctuation
    case cleanup

    public static func appliedStages(
        runPipeline: Bool,
        style: DictationStyle,
        cleanupOutcome: DictationCleanupOutcome
    ) -> [String] {
        guard runPipeline else { return [] }
        var stages: [SharedSpeechIPCAppliedStage]
        if style == .verbatim {
            stages = [.vocab]
        } else {
            stages = [.vocab, .fillers, .punctuation]
        }
        if cleanupOutcome == .applied {
            stages.append(.cleanup)
        }
        return stages.map(\.rawValue)
    }
}

public struct SharedSpeechIPCBeginRequest: Equatable, Sendable {
    public var id: String
    public var sampleRate: Int
    public var locale: String?
    public var appBundleId: String?
    public var hints: [String]
    public var draftContext: SharedSpeechIPCDraftContext?
    public var runPipeline: Bool
    public var captureHistory: Bool

    public init(
        id: String,
        sampleRate: Int = SharedSpeechIPCProtocol.expectedSampleRate,
        locale: String? = nil,
        appBundleId: String? = nil,
        hints: [String] = [],
        draftContext: SharedSpeechIPCDraftContext? = nil,
        runPipeline: Bool = true,
        captureHistory: Bool = true
    ) {
        self.id = id
        self.sampleRate = sampleRate
        self.locale = locale
        self.appBundleId = appBundleId
        self.hints = hints
        self.draftContext = draftContext
        self.runPipeline = runPipeline
        self.captureHistory = captureHistory
    }
}

public enum SharedSpeechIPCClientMessage: Equatable, Sendable {
    case hello(v: Int, client: String?, clientVersion: String?)
    case begin(SharedSpeechIPCBeginRequest)
    case audioHeader(id: String, bytes: Int)
    case finish(id: String)
    case cancel(id: String)
}

public struct SharedSpeechIPCEngineInfo: Equatable, Sendable {
    public var engine: String
    public var engineID: String
    public var engineDisplayName: String
    public var ready: Bool
    public var capabilities: [String]

    public init(
        engine: String,
        engineID: String,
        engineDisplayName: String,
        ready: Bool,
        capabilities: [String]
    ) {
        self.engine = engine
        self.engineID = engineID
        self.engineDisplayName = engineDisplayName
        self.ready = ready
        self.capabilities = capabilities
    }
}

public struct SharedSpeechIPCFinalResponse: Equatable, Sendable {
    public var id: String
    public var text: String
    public var rawText: String
    public var engine: String
    public var engineID: String
    public var applied: [String]
    public var audioDurationMs: Int
    public var asrMs: Int
    public var pipelineMs: Int

    public init(
        id: String,
        text: String,
        rawText: String,
        engine: String,
        engineID: String,
        applied: [String],
        audioDurationMs: Int,
        asrMs: Int,
        pipelineMs: Int
    ) {
        self.id = id
        self.text = text
        self.rawText = rawText
        self.engine = engine
        self.engineID = engineID
        self.applied = applied
        self.audioDurationMs = audioDurationMs
        self.asrMs = asrMs
        self.pipelineMs = pipelineMs
    }
}

public enum SharedSpeechIPCServerMessage: Equatable, Sendable {
    case helloOK(v: Int, info: SharedSpeechIPCEngineInfo)
    case beginOK(id: String, engine: String, engineID: String)
    case partial(id: String, text: String)
    case final(SharedSpeechIPCFinalResponse)
    case cancelled(id: String)
    case error(id: String?, code: SharedSpeechIPCErrorCode, message: String, fatal: Bool)

    /// Encodes as a single compact UTF-8 JSON line terminated with `\n`.
    public func encodeLine() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload: Data
        switch self {
        case let .helloOK(v, info):
            payload = try encoder.encode(HelloOKWire(
                type: "hello_ok",
                v: v,
                engine: info.engine,
                engineID: info.engineID,
                engineDisplayName: info.engineDisplayName,
                ready: info.ready,
                capabilities: info.capabilities
            ))
        case let .beginOK(id, engine, engineID):
            payload = try encoder.encode(BeginOKWire(
                type: "begin_ok",
                id: id,
                engine: engine,
                engineID: engineID
            ))
        case let .partial(id, text):
            payload = try encoder.encode(PartialWire(type: "partial", id: id, text: text))
        case let .final(response):
            payload = try encoder.encode(FinalWire(
                type: "final",
                id: response.id,
                text: response.text,
                rawText: response.rawText,
                engine: response.engine,
                engineID: response.engineID,
                applied: response.applied,
                audioDurationMs: response.audioDurationMs,
                asrMs: response.asrMs,
                pipelineMs: response.pipelineMs
            ))
        case let .cancelled(id):
            payload = try encoder.encode(CancelledWire(type: "cancelled", id: id))
        case let .error(id, code, message, fatal):
            payload = try encoder.encode(ErrorWire(
                type: "error",
                id: id,
                code: code.rawValue,
                message: message,
                fatal: fatal
            ))
        }
        var line = payload
        line.append(0x0A)
        return line
    }

    private struct HelloOKWire: Encodable {
        let type: String
        let v: Int
        let engine: String
        let engineID: String
        let engineDisplayName: String
        let ready: Bool
        let capabilities: [String]
    }

    private struct BeginOKWire: Encodable {
        let type: String
        let id: String
        let engine: String
        let engineID: String
    }

    private struct PartialWire: Encodable {
        let type: String
        let id: String
        let text: String
    }

    private struct FinalWire: Encodable {
        let type: String
        let id: String
        let text: String
        let rawText: String
        let engine: String
        let engineID: String
        let applied: [String]
        let audioDurationMs: Int
        let asrMs: Int
        let pipelineMs: Int
    }

    private struct CancelledWire: Encodable {
        let type: String
        let id: String
    }

    private struct ErrorWire: Encodable {
        let type: String
        let id: String?
        let code: String
        let message: String
        let fatal: Bool
    }
}

public enum SharedSpeechIPCParseError: Error, Equatable, Sendable {
    case lineTooLong
    case malformedJSON(String)
    case unknownMessageType(String)
    case invalidField(String)
    case invalidAudioByteCount(Int)
}

public enum SharedSpeechIPCStreamEvent: Equatable, Sendable {
    case message(SharedSpeechIPCClientMessage)
    case audioChunk(id: String, samples: [Float])
}

/// Incremental parser for the v1 NDJSON + exact-length binary Float32LE PCM stream.
///
/// Handles arbitrary chunk boundaries (including 1-byte reads and coalesced control + binary frames).
public struct SharedSpeechIPCStreamParser: Sendable {
    private enum Mode: Sendable {
        case readingLine
        case readingAudio(id: String, expectedBytes: Int)
    }

    private let maxLineBytes: Int
    private let maxAudioChunkBytes: Int
    private var buffer = Data()
    private var mode: Mode = .readingLine

    public init(
        maxLineBytes: Int = SharedSpeechIPCProtocol.maxJSONLineBytes,
        maxAudioChunkBytes: Int = SharedSpeechIPCProtocol.maxAudioChunkBytes
    ) {
        self.maxLineBytes = max(128, maxLineBytes)
        self.maxAudioChunkBytes = max(4, maxAudioChunkBytes)
    }

    /// True if partial framing bytes remain buffered when the peer reaches EOF.
    public var hasIncompleteFrame: Bool {
        switch mode {
        case .readingLine:
            return !buffer.isEmpty
        case .readingAudio:
            return true
        }
    }

    public mutating func feed(_ data: Data) throws -> [SharedSpeechIPCStreamEvent] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var events: [SharedSpeechIPCStreamEvent] = []

        while true {
            switch mode {
            case .readingLine:
                if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineLength = buffer.distance(from: buffer.startIndex, to: newlineIndex)
                    if lineLength > maxLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        throw SharedSpeechIPCParseError.lineTooLong
                    }
                    var lineData = Data(buffer[buffer.startIndex..<newlineIndex])
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    // Tolerate optional CRLF line endings cleanly.
                    if lineData.last == 0x0D {
                        lineData.removeLast()
                    }
                    if lineData.isEmpty {
                        continue
                    }
                    let message = try Self.decodeClientMessage(lineData, maxAudioChunkBytes: maxAudioChunkBytes)
                    switch message {
                    case let .audioHeader(id, bytes):
                        mode = .readingAudio(id: id, expectedBytes: bytes)
                    default:
                        events.append(.message(message))
                    }
                } else {
                    if buffer.count > maxLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        throw SharedSpeechIPCParseError.lineTooLong
                    }
                    return events
                }

            case let .readingAudio(id, expectedBytes):
                guard buffer.count >= expectedBytes else {
                    return events
                }
                let endIndex = buffer.index(buffer.startIndex, offsetBy: expectedBytes)
                let pcmSlice = buffer[buffer.startIndex..<endIndex]
                let samples = Self.decodeFloat32LE(pcmSlice)
                buffer.removeSubrange(buffer.startIndex..<endIndex)
                mode = .readingLine
                events.append(.audioChunk(id: id, samples: samples))
            }
        }
    }

    /// Decodes raw little-endian IEEE-754 Float32 bytes, sanitizing non-finite values to `0`.
    public static func decodeFloat32LE(_ data: Data) -> [Float] {
        let sampleCount = data.count / 4
        guard sampleCount > 0 else { return [] }
        var samples = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<sampleCount {
                let offset = i * 4
                let b0 = UInt32(base.load(fromByteOffset: offset, as: UInt8.self))
                let b1 = UInt32(base.load(fromByteOffset: offset + 1, as: UInt8.self)) << 8
                let b2 = UInt32(base.load(fromByteOffset: offset + 2, as: UInt8.self)) << 16
                let b3 = UInt32(base.load(fromByteOffset: offset + 3, as: UInt8.self)) << 24
                let value = Float(bitPattern: b0 | b1 | b2 | b3)
                samples[i] = value.isFinite ? value : 0
            }
        }
        return samples
    }

    /// Encodes `[Float]` into little-endian IEEE-754 Float32 bytes (helper for clients and tests).
    public static func encodeFloat32LE(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 4)
        for sample in samples {
            var le = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private struct TypeEnvelope: Decodable {
        let type: String
    }

    private struct HelloWire: Decodable {
        let v: Int
        let client: String?
        let clientVersion: String?
    }

    private struct BeginWire: Decodable {
        let id: String
        let sampleRate: Int?
        let locale: String?
        let appBundleId: String?
        let hints: [String]?
        let draftContext: SharedSpeechIPCDraftContext?
        let runPipeline: Bool?
        let captureHistory: Bool?
    }

    private struct AudioWire: Decodable {
        let id: String
        let bytes: Int
    }

    private struct SessionIDWire: Decodable {
        let id: String
    }

    private static func validateSessionID(_ id: String) throws -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == id, trimmed.count <= SharedSpeechIPCProtocol.maxSessionIDLength else {
            throw SharedSpeechIPCParseError.invalidField("id")
        }
        return trimmed
    }

    private static func normalizedOptionalString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func decodeClientMessage(
        _ lineData: Data,
        maxAudioChunkBytes: Int
    ) throws -> SharedSpeechIPCClientMessage {
        let decoder = JSONDecoder()
        let envelope: TypeEnvelope
        do {
            envelope = try decoder.decode(TypeEnvelope.self, from: lineData)
        } catch {
            throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
        }

        switch envelope.type {
        case "hello":
            let msg: HelloWire
            do {
                msg = try decoder.decode(HelloWire.self, from: lineData)
            } catch {
                throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
            }
            return .hello(
                v: msg.v,
                client: normalizedOptionalString(msg.client),
                clientVersion: normalizedOptionalString(msg.clientVersion)
            )

        case "begin":
            let msg: BeginWire
            do {
                msg = try decoder.decode(BeginWire.self, from: lineData)
            } catch {
                throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
            }
            let id = try validateSessionID(msg.id)
            let sampleRate = msg.sampleRate ?? SharedSpeechIPCProtocol.expectedSampleRate
            let cleanedHints = Array(
                (msg.hints ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(SharedSpeechIPCProtocol.maxHintsCount)
            )
            return .begin(SharedSpeechIPCBeginRequest(
                id: id,
                sampleRate: sampleRate,
                locale: normalizedOptionalString(msg.locale),
                appBundleId: normalizedOptionalString(msg.appBundleId),
                hints: cleanedHints,
                draftContext: msg.draftContext?.bounded(),
                runPipeline: msg.runPipeline ?? true,
                captureHistory: msg.captureHistory ?? true
            ))

        case "audio":
            let msg: AudioWire
            do {
                msg = try decoder.decode(AudioWire.self, from: lineData)
            } catch {
                throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
            }
            let id = try validateSessionID(msg.id)
            guard msg.bytes > 0, msg.bytes % 4 == 0, msg.bytes <= maxAudioChunkBytes else {
                throw SharedSpeechIPCParseError.invalidAudioByteCount(msg.bytes)
            }
            return .audioHeader(id: id, bytes: msg.bytes)

        case "finish":
            let msg: SessionIDWire
            do {
                msg = try decoder.decode(SessionIDWire.self, from: lineData)
            } catch {
                throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
            }
            return .finish(id: try validateSessionID(msg.id))

        case "cancel":
            let msg: SessionIDWire
            do {
                msg = try decoder.decode(SessionIDWire.self, from: lineData)
            } catch {
                throw SharedSpeechIPCParseError.malformedJSON(error.localizedDescription)
            }
            return .cancel(id: try validateSessionID(msg.id))

        default:
            throw SharedSpeechIPCParseError.unknownMessageType(envelope.type)
        }
    }
}
