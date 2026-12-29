import Accelerate
import AfterwordCore
import AVFoundation
import Foundation
import UIKit

// MARK: - Runtime Smart-Context Model Status (Always-On Metadata, Never Typed Text)

/// Last-seen runtime status of `HexTypingLM-38M` inside the keyboard extension, persisted in the
/// App Group (metadata only, never text) so Settings › Keyboard can show whether the installed
/// model actually loaded and ran inside the keyboard extension.
public struct TypingModelRuntimeSnapshot: Codable, Equatable, Sendable {
    public var state: String
    public var updatedAt: TimeInterval
    public var footprintMB: Int?

    public init(state: String, updatedAt: TimeInterval = Date().timeIntervalSince1970, footprintMB: Int? = nil) {
        self.state = state
        self.updatedAt = updatedAt
        self.footprintMB = footprintMB
    }

    /// `state` is the typing model's status (`KeyboardNeuralLM.Status.logName`), or "off".
    public var displayDetail: String {
        switch KeyboardNeuralLM.Reason(rawValue: state) {
        case .notInstalled?: return "Model not installed"
        case .shortOfMemory?: return "Waiting for the keyboard to have the memory"
        case .memoryWarning?: return "Paused after memory warning"
        case .notOnNeuralEngine?: return "Not used: it didn't run on the Neural Engine"
        case .loadFailed?: return "Not used: it didn't load"
        case .loadInterrupted?: return "Paused: the keyboard closed while loading it. Turn this off and on to try again"
        case nil: break
        }
        switch state {
        case "loaded":
            if let footprintMB { return "Active in keyboard (\(footprintMB) MB)" }
            return "Active in keyboard"
        case "loading":
            return "Loading in keyboard…"
        case "yielded":
            return "Paused for dictation"
        case "off":
            return "Off"
        default:
            return "Not loaded yet (open keyboard to load)"
        }
    }
}

public enum TypingModelRuntimeTelemetry {
    private static let fileName = "typing-model-runtime.json"

    private static func fileURL(root: URL?) -> URL? {
        root?.appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    public static func record(
        state: String,
        footprintMB: Int? = nil,
        root: URL? = KeyboardKitStorage.containerURL
    ) {
        guard let url = fileURL(root: root) else { return }
        let snapshot = TypingModelRuntimeSnapshot(state: state, footprintMB: footprintMB)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    public static func read(root: URL? = KeyboardKitStorage.containerURL) -> TypingModelRuntimeSnapshot? {
        guard let url = fileURL(root: root),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TypingModelRuntimeSnapshot.self, from: data)
    }
}

// MARK: - Opt-In Local Diagnostic Capture (Typing + Dictation + Optional WAV Ring)

/// Measured level statistics for one dictation WAV (dBFS, 20 ms frames).
public struct DictationAudioLevels: Codable, Equatable, Sendable {
    public var peakDBFS: Double
    public var rmsDBFS: Double
    public var activeP90DBFS: Double
    public var noiseFloorDBFS: Double

    public init(peakDBFS: Double, rmsDBFS: Double, activeP90DBFS: Double, noiseFloorDBFS: Double) {
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.activeP90DBFS = activeP90DBFS
        self.noiseFloorDBFS = noiseFloorDBFS
    }

    /// Reads the clip a second at a time: only its loudness per 20 ms is kept, since this runs in
    /// the keyboard while the speech model needs the room.
    public static func measure(audioURL: URL) -> DictationAudioLevels? {
        guard let file = try? AVAudioFile(forReading: audioURL) else { return nil }
        var meter = Meter(sampleRate: file.processingFormat.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(meter.frame * 50)) else { return nil }
        while file.framePosition < file.length, (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] {
            meter.add(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
        }
        return meter.levels
    }

    public static func measure(samples: [Float], sampleRate: Double = 16_000) -> DictationAudioLevels? {
        var meter = Meter(sampleRate: sampleRate)
        samples.withUnsafeBufferPointer { meter.add($0) }
        return meter.levels
    }

    private struct Meter {
        /// Samples in 20 ms.
        let frame: Int
        private var peak: Float = 0
        private var squares = 0.0
        private var count = 0
        private var loudness: [Float] = []

        init(sampleRate: Double) {
            frame = max(160, Int((sampleRate * 0.02).rounded()))
        }

        /// The clip's next samples: whole 20 ms frames, but for the last.
        mutating func add(_ samples: UnsafeBufferPointer<Float>) {
            guard let base = samples.baseAddress, !samples.isEmpty else { return }
            peak = max(peak, vDSP.maximumMagnitude(samples))
            squares += Double(vDSP.sumOfSquares(samples))
            count += samples.count
            for start in stride(from: 0, through: samples.count - frame, by: frame) {
                loudness.append(vDSP.rootMeanSquare(UnsafeBufferPointer(start: base + start, count: frame)))
            }
        }

        var levels: DictationAudioLevels? {
            guard count > 0 else { return nil }
            let rms = Self.dBFS((squares / Double(count)).squareRoot())
            let sorted = loudness.sorted()
            func quantile(_ share: Double) -> Double? {
                sorted.isEmpty ? nil : Self.dBFS(Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))]))
            }
            return DictationAudioLevels(
                peakDBFS: Self.dBFS(Double(peak)), rmsDBFS: rms, activeP90DBFS: quantile(0.9) ?? rms, noiseFloorDBFS: quantile(0.1) ?? -120
            )
        }

        private static func dBFS(_ amplitude: Double) -> Double {
            guard amplitude.isFinite, amplitude > 1e-6 else { return -120 }
            return (max(-120, 20 * log10(amplitude)) * 100).rounded() / 100
        }
    }
}

/// One local opt-in dictation diagnostic record (JSONL line; never synced, never written to `AppLog`).
public struct DictationDiagnosticRecord: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var id: String
    public var timestamp: TimeInterval
    public var source: String
    public var selectedEngine: String
    public var actualEngine: String
    public var fallbackReason: String?
    public var promptMode: String?
    public var style: String
    public var audioSeconds: Double
    public var levels: DictationAudioLevels?
    public var chunks: Int?
    public var droppedChunks: Int?
    public var rawText: String
    public var formattedText: String
    public var cleanedText: String
    public var cleanupTier: String?
    public var cleanupEngine: String?
    public var cleanupStatus: String?
    public var cleanupMs: Int?
    public var cleanupReason: String?
    /// The HTTP status a cloud cleanup attempt failed with, even when Automatic then used Fast Local, and the
    /// provider asked.
    public var cleanupHTTPStatus: Int?
    public var cleanupProvider: String?
    public var delivery: String
    public var typingModelState: String?
    public var totalMs: Int?
    public var wavFile: String?

    public init(
        id: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        source: String,
        selectedEngine: String,
        actualEngine: String,
        fallbackReason: String? = nil,
        promptMode: String? = nil,
        style: String,
        audioSeconds: Double,
        levels: DictationAudioLevels? = nil,
        chunks: Int? = nil,
        droppedChunks: Int? = nil,
        rawText: String,
        formattedText: String,
        cleanedText: String,
        cleanupTier: String? = nil,
        cleanupEngine: String? = nil,
        cleanupStatus: String? = nil,
        cleanupMs: Int? = nil,
        cleanupReason: String? = nil,
        cleanupHTTPStatus: Int? = nil,
        cleanupProvider: String? = nil,
        delivery: String,
        typingModelState: String? = nil,
        totalMs: Int? = nil,
        wavFile: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.source = source
        self.selectedEngine = selectedEngine
        self.actualEngine = actualEngine
        self.fallbackReason = fallbackReason
        self.promptMode = promptMode
        self.style = style
        self.audioSeconds = audioSeconds
        self.levels = levels
        self.chunks = chunks
        self.droppedChunks = droppedChunks
        self.rawText = rawText
        self.formattedText = formattedText
        self.cleanedText = cleanedText
        self.cleanupTier = cleanupTier
        self.cleanupEngine = cleanupEngine
        self.cleanupStatus = cleanupStatus
        self.cleanupMs = cleanupMs
        self.cleanupReason = cleanupReason
        self.cleanupHTTPStatus = cleanupHTTPStatus
        self.cleanupProvider = cleanupProvider
        self.delivery = delivery
        self.typingModelState = typingModelState
        self.totalMs = totalMs
        self.wavFile = wavFile
    }
}

/// Local-only, opt-in diagnostic capture store shared between the iPhone keyboard extension and
/// containing app via the App Group container.
///
/// Privacy invariants:
/// - **OFF by default**, auto-expires after 7 days (`defaultDuration`), and then deletes
///   everything it kept (`enforceExpiry`).
/// - **Never** writes to `AppLog`, `os.Logger`, CloudKit, or the network.
/// - **Never** captures in secure, password, OTP, card, address, literal, or search fields
///   (`KeyboardCapturePolicy`).
/// - Files live under `<AppGroup>/Library/Application Support/Diagnostics/` with
///   `.completeUntilFirstUserAuthentication` protection and `isExcludedFromBackup = true`.
public final class KeyboardDiagnosticCapture: @unchecked Sendable {
    public static let shared = KeyboardDiagnosticCapture(
        rootDirectory: KeyboardKitStorage.containerURL?.appendingPathComponent("Library/Application Support/Diagnostics", isDirectory: true),
        defaults: KeyboardKitStorage.defaults
    )

    public static let defaultDuration: TimeInterval = 7 * 24 * 60 * 60
    public static let maxTypingFileBytes: Int64 = 4_000_000
    public static let maxDictationFileBytes: Int64 = 2_000_000
    public static let maxAudioFiles: Int = 30
    public static let maxAudioBytes: Int64 = 48_000_000

    private enum Key {
        static let enabled = "diagnostics.localCapture.enabled"
        static let expiresAt = "diagnostics.localCapture.expiresAt"
        static let saveAudio = "diagnostics.localCapture.saveAudio"
    }

    public struct Summary: Equatable, Sendable {
        public var isEnabled: Bool
        public var saveAudio: Bool
        public var expiresAt: Date?
        public var typingBytes: Int64
        public var dictationBytes: Int64
        public var audioFileCount: Int
        public var audioBytes: Int64

        public var totalBytes: Int64 { typingBytes + dictationBytes + audioBytes }
    }

    public let rootDirectory: URL?
    private let defaults: UserDefaults?
    private let queue = DispatchQueue(label: "afterword.keyboard.diagnostics.capture", qos: .utility)
    private let lock = NSLock()
    private var pendingTypingLines: [Data] = []
    private var pendingTypingBytes = 0
    private var lastFlushAt: TimeInterval = 0
    private var sessionID = UUID().uuidString

    public init(rootDirectory: URL?, defaults: UserDefaults?) {
        self.rootDirectory = rootDirectory
        self.defaults = defaults
    }

    // MARK: - Opt-In Controls

    /// True only while opt-in capture is enabled and within its 7-day expiry window. Past it,
    /// capture turns off and everything it kept is deleted (`enforceExpiry`).
    public var isActive: Bool {
        guard let defaults, defaults.bool(forKey: Key.enabled) else { return false }
        if enforceExpiry() { return false }
        return rootDirectory != nil
    }

    /// Past the 7-day expiry (whether or not capture is still on), turns capture off and deletes
    /// every file it kept. The keyboard and the app call this as they open, so a capture left
    /// off before it expired is deleted on time too. Returns whether it expired.
    @discardableResult
    public func enforceExpiry(now: Date = Date()) -> Bool {
        guard let defaults else { return false }
        let expires = defaults.double(forKey: Key.expiresAt)
        guard expires > 0, now.timeIntervalSince1970 > expires else { return false }
        defaults.set(false, forKey: Key.enabled)
        defaults.removeObject(forKey: Key.expiresAt)
        _ = drainPendingTyping()
        queue.async { [rootDirectory] in
            Self.removeExports()
            guard let rootDirectory else { return }
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        return true
    }

    /// True when completed dictation WAV clips should also be moved into the local FIFO ring.
    public var savesAudio: Bool {
        guard isActive, let defaults else { return false }
        if defaults.object(forKey: Key.saveAudio) == nil { return true }
        return defaults.bool(forKey: Key.saveAudio)
    }

    public var expiresAt: Date? {
        guard isActive, let defaults else { return nil }
        let raw = defaults.double(forKey: Key.expiresAt)
        return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
    }

    public func setEnabled(_ enabled: Bool, now: Date = Date()) {
        guard let defaults else { return }
        defaults.set(enabled, forKey: Key.enabled)
        if enabled {
            defaults.set(now.addingTimeInterval(Self.defaultDuration).timeIntervalSince1970, forKey: Key.expiresAt)
            if defaults.object(forKey: Key.saveAudio) == nil {
                defaults.set(true, forKey: Key.saveAudio)
            }
            sessionID = UUID().uuidString
            ensureDirectory()
        } else {
            flushSync()
        }
    }

    public func setSaveAudio(_ save: Bool) {
        defaults?.set(save, forKey: Key.saveAudio)
    }

    /// Privacy firewall: only ordinary text fields (`KeyboardCapturePolicy`), never secure,
    /// credential, OTP, card, address or literal fields, nor the keys' search fields.
    @MainActor
    static func allowsTypingCapture(field: KeyboardFieldKind, target: KeyboardTextTarget) -> Bool {
        guard field == .text else { return false }
        return KeyboardCapturePolicy.allowsCapture(KeyboardFieldTraits(target: target))
    }

    // MARK: - Typing JSONL (Buffered, Rotating 4 MB × 2)

    func appendTypingEvent(_ object: [String: Any], flushNow: Bool = false) {
        guard isActive else { return }
        var payload = object
        payload["v"] = 1
        payload["sid"] = sessionID
        payload["ts"] = (Date().timeIntervalSince1970 * 1_000).rounded() / 1_000
        guard var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let now = Date().timeIntervalSince1970
        let shouldFlush = lock.withLock {
            pendingTypingLines.append(data)
            pendingTypingBytes += data.count
            return flushNow
                || pendingTypingLines.count >= 64
                || pendingTypingBytes >= 32_768
                || (now - lastFlushAt) >= 2.0
        }
        if shouldFlush { flushAsync() }
    }

    public func flushAsync() {
        let batch = drainPendingTyping()
        guard !batch.isEmpty else { return }
        queue.async { [weak self] in
            self?.writeBatch(batch, baseName: "typing", maxBytes: Self.maxTypingFileBytes)
        }
    }

    public func flushSync() {
        let batch = drainPendingTyping()
        queue.sync {
            if !batch.isEmpty {
                self.writeBatch(batch, baseName: "typing", maxBytes: Self.maxTypingFileBytes)
            }
        }
    }

    private func drainPendingTyping() -> [Data] {
        lock.withLock {
            let batch = pendingTypingLines
            pendingTypingLines.removeAll(keepingCapacity: true)
            pendingTypingBytes = 0
            lastFlushAt = Date().timeIntervalSince1970
            return batch
        }
    }

    // MARK: - Dictation JSONL & Zero-Copy WAV Ring

    public func recordDictation(_ record: DictationDiagnosticRecord) {
        guard isActive else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record) else { return }
        let line = data + [0x0A]
        queue.async { [weak self] in
            self?.writeBatch([line], baseName: "dictations", maxBytes: Self.maxDictationFileBytes)
        }
    }

    /// Retains a completed dictation WAV inside the local FIFO ring (`Diagnostics/audio/<id>.wav`)
    /// using an O(1) rename when on the same volume (or copy + remove across volumes) and removes
    /// the source file regardless. Returns the retained filename when saved, else nil.
    @discardableResult
    public func retainCompletedWAV(from sourceURL: URL, id: String, isLiteralOrSensitiveField: Bool) -> String? {
        guard savesAudio, !isLiteralOrSensitiveField, let rootDirectory else {
            KeyboardCaptureFiles.discard(sourceURL)
            return nil
        }
        let safeID = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let fileName = "\(safeID.isEmpty ? UUID().uuidString : safeID).wav"
        let audioDir = rootDirectory.appendingPathComponent("audio", isDirectory: true)
        let destination = audioDir.appendingPathComponent(fileName)
        var saved: String?
        queue.sync {
            self.ensureDirectory(audioDir)
            let fm = FileManager.default
            guard fm.fileExists(atPath: sourceURL.path) else { return }
            try? fm.removeItem(at: destination)
            do {
                try fm.moveItem(at: sourceURL, to: destination)
                saved = fileName
            } catch {
                if (try? fm.copyItem(at: sourceURL, to: destination)) != nil {
                    saved = fileName
                }
                try? fm.removeItem(at: sourceURL)
            }
            if saved != nil {
                self.protectAndExclude(destination)
                self.pruneAudioRingLocked(in: audioDir)
            }
        }
        KeyboardCaptureFiles.discard(sourceURL)
        return saved
    }

    // MARK: - Inspection, Export & Purge

    public func summary() -> Summary {
        flushSync()
        var typingBytes: Int64 = 0
        var dictationBytes: Int64 = 0
        var audioCount = 0
        var audioBytes: Int64 = 0
        queue.sync {
            guard let rootDirectory else { return }
            let fm = FileManager.default
            for name in ["typing-0.jsonl", "typing-1.jsonl"] {
                typingBytes += Self.fileSize(rootDirectory.appendingPathComponent(name), fm: fm)
            }
            for name in ["dictations-0.jsonl", "dictations-1.jsonl"] {
                dictationBytes += Self.fileSize(rootDirectory.appendingPathComponent(name), fm: fm)
            }
            let audioDir = rootDirectory.appendingPathComponent("audio", isDirectory: true)
            if let urls = try? fm.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles) {
                for url in urls where url.pathExtension.lowercased() == "wav" {
                    audioCount += 1
                    audioBytes += Self.fileSize(url, fm: fm)
                }
            }
        }
        return Summary(
            isEnabled: isActive,
            saveAudio: savesAudio,
            expiresAt: expiresAt,
            typingBytes: typingBytes,
            dictationBytes: dictationBytes,
            audioFileCount: audioCount,
            audioBytes: audioBytes
        )
    }

    /// Packages the local Diagnostics directory into a temporary `.zip` suitable for `ShareLink`.
    public func exportZipURL() -> URL? {
        flushSync()
        guard let rootDirectory else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        Self.removeExports()
        let outZip = fm.temporaryDirectory.appendingPathComponent("\(Self.exportPrefix)\(stamp).zip")
        var coordinatedError: NSError?
        var copied = false
        queue.sync {
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(readingItemAt: rootDirectory, options: .forUploading, error: &coordinatedError) { zipURL in
                if (try? fm.copyItem(at: zipURL, to: outZip)) != nil {
                    copied = true
                }
            }
        }
        return copied ? outZip : nil
    }

    private static let exportPrefix = "Afterword-Diagnostics-"

    /// Exported archives hold the same text and audio, so they go when it does.
    private static func removeExports() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? [] where name.hasPrefix(exportPrefix) {
            try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name))
        }
    }

    public func purgeAll() {
        _ = drainPendingTyping()
        queue.sync {
            Self.removeExports()
            guard let rootDirectory else { return }
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    // MARK: - Private I/O

    private func ensureDirectory(_ dir: URL? = nil) {
        guard let target = dir ?? rootDirectory else { return }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        protectAndExclude(target)
    }

    private func protectAndExclude(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    private func writeBatch(_ batch: [Data], baseName: String, maxBytes: Int64) {
        guard let rootDirectory, !batch.isEmpty else { return }
        ensureDirectory(rootDirectory)
        let active = rootDirectory.appendingPathComponent("\(baseName)-0.jsonl")
        let rotated = rootDirectory.appendingPathComponent("\(baseName)-1.jsonl")
        let fm = FileManager.default
        let currentSize = Self.fileSize(active, fm: fm)
        let incoming = Int64(batch.reduce(0) { $0 + $1.count })
        if currentSize + incoming > maxBytes {
            try? fm.removeItem(at: rotated)
            if fm.fileExists(atPath: active.path) {
                try? fm.moveItem(at: active, to: rotated)
            }
        }
        if !fm.fileExists(atPath: active.path) {
            fm.createFile(atPath: active.path, contents: nil, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            ])
            protectAndExclude(active)
        }
        guard let handle = try? FileHandle(forWritingTo: active) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        var combined = Data()
        combined.reserveCapacity(Int(incoming))
        for item in batch { combined.append(item) }
        try? handle.write(contentsOf: combined)
    }

    private func pruneAudioRingLocked(in audioDir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return }
        var wavs: [(url: URL, date: Date, size: Int64)] = urls.compactMap { url in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url, vals?.contentModificationDate ?? .distantPast, Int64(vals?.fileSize ?? 0))
        }
        wavs.sort { $0.date < $1.date }
        var totalBytes = wavs.reduce(Int64(0)) { $0 + $1.size }
        while wavs.count > Self.maxAudioFiles || totalBytes > Self.maxAudioBytes, let oldest = wavs.first {
            try? fm.removeItem(at: oldest.url)
            totalBytes -= oldest.size
            wavs.removeFirst()
        }
    }

    private static func fileSize(_ url: URL, fm: FileManager) -> Int64 {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }
}
