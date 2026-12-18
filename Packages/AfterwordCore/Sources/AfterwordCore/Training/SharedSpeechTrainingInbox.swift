import Foundation
#if !AFTERWORD_DISTRIBUTION
import AVFoundation
#endif

/// The Training Capture inbox in the shared-speech App Group (DEC-72): another app (T3 Tabs on the
/// iPhone) leaves its dictation clips in `Library/Application Support/training-inbox/`, and the
/// Afterword app files them into its own Training Capture store (source `ios-t3`) the next time it
/// runs, from where the hub upload takes them like any other clip.
///
/// - `status.json` (`Status`), written by Afterword: the other app writes clips only while
///   `enabled` is true. A missing file means don't (a store build, or capture never ran).
/// - One clip: `<id>.wav` (16 kHz mono 16-bit PCM), then `<id>.json` (`Clip`) written last by an
///   atomic rename, so a clip whose JSON is there is complete. `deliver(_:samples:to:)` does both.
/// - Afterword moves the WAV into its store and deletes the JSON; it deletes clips past the
///   retention window, and clips that arrive while capture is off or paused. Clips wait in the
///   inbox until Afterword runs, so none is lost inside the window.
public enum SharedSpeechTrainingInbox {
    public static let relativePath = "Library/Application Support/training-inbox"

    public static func directory(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(relativePath, isDirectory: true)
    }
}

#if !AFTERWORD_DISTRIBUTION
// Training Capture is personal-build only: a Distribution build keeps just the folder's path (to
// delete what a personal build left there).
extension SharedSpeechTrainingInbox {
    public static let statusFileName = "status.json"
    public static let sampleRate: Double = 16_000
    /// A WAV whose JSON never came (the writer stopped) is removed after this long.
    static let orphanSeconds: Double = 24 * 3_600

    /// `status.json`: whether Training Capture takes clips now, and for how long it keeps them.
    public struct Status: Codable, Equatable, Sendable {
        public static let schemaName = "afterword.shared-speech.training-status"

        public var schema = Status.schemaName
        public var v = 1
        public var enabled: Bool
        public var retentionDays: Int
        public var updatedAt: Double

        public init(enabled: Bool, retentionDays: Int, updatedAt: Double = Date().timeIntervalSince1970) {
            self.enabled = enabled
            self.retentionDays = retentionDays
            self.updatedAt = updatedAt
        }
    }

    /// `<id>.json`: one dictation another app made.
    public struct Clip: Codable, Equatable, Sendable {
        public static let schemaName = "afterword.shared-speech.training-clip"

        public var schema = Clip.schemaName
        public var v = 1
        /// A UUID string (letters, digits and `-`).
        public var id: String
        /// When the recording ended, in seconds since 1970 (as the keyboard's clips are stamped).
        public var capturedAt: Double
        /// `<id>.wav` beside this file.
        public var audioFile: String
        public var audioSeconds: Double?
        /// The app that dictated (T3 Tabs' bundle id).
        public var appBundleID: String?
        /// `cohereNano` or `parakeet`.
        public var selectedEngine: String?
        public var actualEngine: String?
        public var fallbackReason: String?
        /// The engine's words.
        public var rawText: String
        /// After `DictationFormatter`.
        public var formattedText: String?
        /// What went into the composer.
        public var insertedText: String?
        /// `DictationStyle` raw value.
        public var style: String?
        /// Release to text in the composer.
        public var totalMs: Int?

        public init(id: String = UUID().uuidString, capturedAt: Double, rawText: String) {
            self.id = id
            self.capturedAt = capturedAt
            self.audioFile = "\(id).wav"
            self.rawText = rawText
        }
    }

    // MARK: - The other app's side

    /// The status Afterword last wrote, or nil (then write no clips).
    public static func readStatus(in inbox: URL) -> Status? {
        guard let data = try? Data(contentsOf: inbox.appendingPathComponent(statusFileName)),
              let status = try? JSONDecoder().decode(Status.self, from: data),
              status.schema == Status.schemaName else { return nil }
        return status
    }

    /// Leaves one clip in `inbox`: writes `samples` (16 kHz mono) as `<id>.wav`, then `<id>.json`
    /// last. Returns false (writing nothing) when Afterword's status doesn't take clips now.
    @discardableResult
    public static func deliver(_ clip: Clip, samples: [Float], to inbox: URL, fileManager: FileManager = .default) throws -> Bool {
        guard readStatus(in: inbox)?.enabled == true else { return false }
        guard TrainingCapture.isValidID(clip.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        var clip = clip
        clip.audioFile = "\(clip.id).wav"
        if clip.audioSeconds == nil { clip.audioSeconds = Double(samples.count) / sampleRate }
        try fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
        // Already delivered (a retry): leave the first, complete copy alone.
        if fileManager.fileExists(atPath: inbox.appendingPathComponent("\(clip.id).json").path) { return true }
        let wav = inbox.appendingPathComponent(clip.audioFile)
        do {
            try writeWAV(samples, to: wav)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let temporary = inbox.appendingPathComponent(".\(clip.id).json.tmp")
            try encoder.encode(clip).write(to: temporary, options: [.atomic])
            try fileManager.moveItem(at: temporary, to: inbox.appendingPathComponent("\(clip.id).json"))
        } catch {
            try? fileManager.removeItem(at: wav)
            throw error
        }
        return true
    }

    static func writeWAV(_ samples: [Float], to url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count))) else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0], !samples.isEmpty {
            samples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress { channel.update(from: base, count: samples.count) }
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        if samples.count > 0 { try file.write(from: buffer) }
    }

    // MARK: - Afterword's side

    public struct ImportResult: Equatable, Sendable {
        public var imported = 0
        public var expired = 0
        public var notCapturing = 0
        public var unreadable = 0
        public var failed = 0
        public var orphans = 0

        public init() {}
    }

    /// Writes `status.json` from `store`'s current settings (and creates the inbox). Returns
    /// whether it wrote.
    @discardableResult
    public static func publishStatus(of store: TrainingStore, to inbox: URL, now: Date = Date(), fileManager: FileManager = .default) -> Bool {
        let status = Status(
            enabled: store.device()?.isCapturing == true,
            retentionDays: store.retentionDays(),
            updatedAt: now.timeIntervalSince1970
        )
        if let current = readStatus(in: inbox), current.enabled == status.enabled, current.retentionDays == status.retentionDays {
            return false
        }
        guard (try? fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)) != nil else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(status) else { return false }
        return (try? data.write(to: inbox.appendingPathComponent(statusFileName), options: [.atomic])) != nil
    }

    /// Files every complete clip in `inbox` into `store` (source `ios-t3`, the WAV moved, never
    /// copied) and empties the inbox of what it handled: kept clips, clips past the window, clips
    /// that came while capture was off or paused, unreadable ones, and WAVs whose JSON never came.
    public static func importClips(from inbox: URL, into store: TrainingStore, now: Date = Date(), fileManager: FileManager = .default) -> ImportResult {
        var result = ImportResult()
        guard let names = try? fileManager.contentsOfDirectory(atPath: inbox.path) else { return result }
        let capturing = store.device()?.isCapturing == true
        var handledWAVs: Set<String> = []
        for name in names.sorted() where name.hasSuffix(".json") && name != statusFileName && !name.hasPrefix(".") {
            let json = inbox.appendingPathComponent(name)
            let id = String(name.dropLast(".json".count))
            let wavName = "\(id).wav"
            let wav = inbox.appendingPathComponent(wavName)
            handledWAVs.insert(wavName)
            func discard() {
                try? fileManager.removeItem(at: wav)
                try? fileManager.removeItem(at: json)
            }
            guard TrainingCapture.isValidID(id),
                  let data = try? Data(contentsOf: json),
                  let clip = try? JSONDecoder().decode(Clip.self, from: data),
                  clip.schema == Clip.schemaName, clip.id == id else {
                result.unreadable += 1
                discard()
                continue
            }
            guard capturing else {
                result.notCapturing += 1
                discard()
                continue
            }
            guard store.isInsideWindow(clip.capturedAt, now: now) else {
                result.expired += 1
                discard()
                continue
            }
            var record = TrainingDictationRecord(id: clip.id, capturedAt: clip.capturedAt, source: .iosT3, rawText: clip.rawText)
            record.selectedEngine = clip.selectedEngine
            record.actualEngine = clip.actualEngine
            record.fallbackReason = clip.fallbackReason
            record.style = clip.style
            record.audioSeconds = clip.audioSeconds
            record.sampleRate = Int(sampleRate)
            record.formattedText = clip.formattedText
            record.insertedText = clip.insertedText
            record.appBundleID = clip.appBundleID
            record.totalMs = clip.totalMs
            record.delivery = "t3-inbox"
            let audio = fileManager.fileExists(atPath: wav.path) ? wav : nil
            if store.appendDictation(record, audio: audio) != nil {
                result.imported += 1
                try? fileManager.removeItem(at: json)
            } else if store.isAfterLastDeleteEverything(clip.capturedAt) {
                // The write failed (a full disk): the store put the WAV back, so try again next time.
                result.failed += 1
            } else {
                // Captured before the last Delete Everything: never kept.
                result.failed += 1
                discard()
            }
        }
        // WAVs whose JSON never came: the writer stopped part-way.
        for name in names where name.hasSuffix(".wav") && !handledWAVs.contains(name) {
            let wav = inbox.appendingPathComponent(name)
            let modified = (try? fileManager.attributesOfItem(atPath: wav.path)[.modificationDate] as? Date) ?? now
            if now.timeIntervalSince(modified) > orphanSeconds {
                try? fileManager.removeItem(at: wav)
                result.orphans += 1
            }
        }
        return result
    }
}
#endif
