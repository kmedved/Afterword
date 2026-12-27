import AfterwordCore
import Foundation

/// The keyboard's latest in-keyboard dictation as Settings › Keyboard shows it ("Last dictation"):
/// which engine transcribed it, why another engine took it when the chosen one didn't, and Stop to
/// text in the field. Never the dictated text.
public struct KeyboardLastDictation: Codable, Equatable, Sendable {
    public enum Result: String, Codable, Sendable {
        /// Typed into its field.
        case typed
        /// Held for the next keyboard, or offered as Paste dictation.
        case held
        case nothingHeard
        /// No engine could transcribe it: kept for the next keyboard to try again.
        case kept
        case failed
    }

    /// The engine whose text it is ("cohere-nano", a Parakeet variant, "apple-speech", or "none").
    public var engineID: String
    /// Its name as Settings shows it ("Cohere Nano", "Parakeet V2", "Apple Speech").
    public var engineLabel: String
    /// The engine chosen in Settings, when another one took the dictation.
    public var selectedEngineLabel: String?
    /// Why the chosen engine didn't take it ("longer than 35 s", "still loading"...).
    public var fallbackReason: String?
    /// Stop to text in the field, in milliseconds (nil when it didn't go into a field).
    public var stopToFieldMs: Int?
    public var audioSeconds: Double?
    public var result: Result?
    /// A recording an earlier keyboard left, transcribed again.
    public var retried: Bool?
    /// PCM chunks the capture lost (0 for a complete one).
    public var droppedChunks: Int?
    /// The capture lost audio (an interruption of 100 ms or more, or a write that failed): the
    /// text may miss words.
    public var captureIncomplete: Bool?
    /// Seconds of exact zeros inside the capture, and of capture time that never arrived, when
    /// an interruption took any.
    public var zeroSeconds: Double?
    public var missingSeconds: Double?
    /// Active microphone/port label (e.g. "AirPods Pro", "iPhone Microphone"), when known.
    public var microphoneName: String?
    /// What cleaned the text up (a cloud model, "fast-local", "apple-fm"), how it went ("applied", "skipped"...) and
    /// why it didn't ("http_402", "deadline"). Nil when no cleanup was chosen.
    public var cleanupEngine: String?
    public var cleanupStatus: String?
    public var cleanupReason: String?
    /// Why no cloud model cleaned it up, when one was asked for (even when the iPhone then did).
    public var cloudFailure: CloudFailure?
    public var at: TimeInterval

    public init(
        engineID: String,
        engineLabel: String,
        selectedEngineLabel: String? = nil,
        fallbackReason: String? = nil,
        stopToFieldMs: Int? = nil,
        audioSeconds: Double? = nil,
        result: Result? = nil,
        retried: Bool? = nil,
        droppedChunks: Int? = nil,
        microphoneName: String? = nil,
        cleanupEngine: String? = nil,
        cleanupStatus: String? = nil,
        cleanupReason: String? = nil,
        cloudFailure: CloudFailure? = nil,
        at: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.engineID = engineID
        self.engineLabel = engineLabel
        self.selectedEngineLabel = selectedEngineLabel
        self.fallbackReason = fallbackReason
        self.stopToFieldMs = stopToFieldMs
        self.audioSeconds = audioSeconds
        self.result = result
        self.retried = retried
        self.droppedChunks = droppedChunks
        self.microphoneName = AudioRouteDiagnostics.sanitize(microphoneName)
        self.cleanupEngine = cleanupEngine
        self.cleanupStatus = cleanupStatus
        self.cleanupReason = cleanupReason
        self.cloudFailure = cloudFailure
        self.at = at
    }

    /// One line: "Cohere Nano · 280 ms", "Cohere Nano · AirPods Pro · 340 ms", "Apple Speech · recording exceeded 35 s".
    public var summary: String {
        var parts = [engineLabel]
        if let microphoneName, !microphoneName.isEmpty {
            parts.append(microphoneName)
        }
        if let fallbackReason {
            parts.append(Self.describe(fallback: fallbackReason, selected: selectedEngineLabel))
        }
        switch result {
        case .nothingHeard?: parts.append("nothing heard")
        case .kept?: parts.append("kept to try again")
        case .failed?: parts.append("failed")
        case .held?, .typed?, nil: break
        }
        if let stopToFieldMs, fallbackReason == nil {
            parts.append(Self.describe(milliseconds: stopToFieldMs))
        }
        if retried == true { parts.append("retried") }
        if (droppedChunks ?? 0) > 0 || captureIncomplete == true { parts.append("audio incomplete") }
        return parts.joined(separator: " · ")
    }

    /// What became of cleanup, in one line: "Cleaned up with Gemini 3.5 Flash-Lite", "Not cleaned up · Anthropic key is
    /// out of credit (HTTP 402)". Nil when no cleanup was chosen.
    public var cleanupSummary: String? {
        guard let cleanupStatus else { return nil }
        let model = cleanupEngine.flatMap(CloudTextModel.init(rawValue:))
        // One written before `cloudFailure` has only the reason.
        let failure = cloudFailure ?? model.flatMap { CloudFailure(label: cleanupReason, provider: $0.provider) }
        switch cleanupStatus {
        case "applied":
            let name = switch cleanupEngine {
            case "fast-local": "Fast Local"
            case "apple-fm": "Apple Foundation Models"
            case let engine?: model?.shortName ?? engine
            case nil: "the on-device rules"
            }
            return ["Cleaned up with \(name)", model == nil ? failure?.diagnostic : nil].compactMap(\.self).joined(separator: " · ")
        case "skipped" where cleanupReason == "short_clean": return "Too short to need cleanup"
        case "skipped" where cleanupReason == "search_or_url_field" || cleanupReason == "verbatim": return "Kept as said"
        default: return "Not cleaned up · \(failure?.diagnostic ?? Self.describe(cleanup: cleanupReason))"
        }
    }

    private static func describe(cleanup reason: String?) -> String {
        guard let reason else { return "cleanup unavailable" }
        switch reason {
        case "deadline", "timeout": return "too slow"
        case "hidden": return "the keyboard closed first"
        case "loading": return "Fast Local still loading"
        case "not_installed": return "Fast Local not downloaded"
        case "low_memory", "device_memory": return "short of memory"
        default: return reason.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// A fallback reason in plain words.
    public static func describe(fallback reason: String, selected: String?) -> String {
        let engine = selected ?? "the chosen engine"
        if reason.hasPrefix("longer than ") {
            return "recording exceeded " + reason.dropFirst("longer than ".count)
        }
        if reason.hasPrefix("short of memory") { return "short of memory" }
        switch reason {
        case "still loading": return "\(engine) still loading"
        case "not loaded": return "\(engine) not loaded"
        case "not downloaded": return "\(engine) not downloaded"
        case "memory warning": return "after a memory warning"
        case "another transcription running": return "\(engine) busy"
        default: return reason
        }
    }

    static func describe(milliseconds: Int) -> String {
        milliseconds < 1000
            ? "\(milliseconds) ms"
            : String(format: "%.1f s", Double(milliseconds) / 1000)
    }
}

/// `last-dictation.json` in the keyboard bridge's folder (the App Group), written by the keyboard
/// as each dictation finishes and read by Settings. Owner-only, and never holds text.
public enum KeyboardLastDictationTelemetry {
    public static let fileName = "last-dictation.json"

    public static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Writes `entry` (replacing the last). Returns whether it's on disk.
    @discardableResult
    public static func record(_ entry: KeyboardLastDictation, in directory: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entry) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = url(in: directory)
            try data.write(to: target, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            return true
        } catch {
            return false
        }
    }

    public static func read(from directory: URL) -> KeyboardLastDictation? {
        guard let data = try? Data(contentsOf: url(in: directory)) else { return nil }
        return try? JSONDecoder().decode(KeyboardLastDictation.self, from: data)
    }

    @discardableResult
    public static func record(_ entry: KeyboardLastDictation, bridge: KeyboardBridge?) -> Bool {
        guard let bridge else { return false }
        return record(entry, in: bridge.directory)
    }

    public static func read(bridge: KeyboardBridge?) -> KeyboardLastDictation? {
        bridge.flatMap { read(from: $0.directory) }
    }
}
