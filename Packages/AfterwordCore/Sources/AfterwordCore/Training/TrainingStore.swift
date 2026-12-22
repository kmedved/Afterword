#if !AFTERWORD_DISTRIBUTION
import Darwin
import Foundation

/// One device's Training Capture folder (`docs/TRAINING_CAPTURE.md`): the iPhone's
/// `<App Group>/Library/Application Support/Training/`, or a device folder in the Mac's vault.
///
/// Every change runs under an in-process lock and an exclusive `flock` on `.lock`, which the
/// keyboard, the app, the Mac app and the Studio's pull tool all take, so no two processes
/// interleave a rewrite. JSONL rewrites are atomic renames; appends end each line in `\n` (the
/// pull ignores an unterminated line).
public final class TrainingStore: @unchecked Sendable {
    public static let deviceFileName = "device.json"
    public static let tombstonesFileName = "tombstones.jsonl"
    public static let receiptFileName = "collected.json"
    public static let dictationsFileName = "dictations.jsonl"
    public static let outcomesFileName = "outcomes.jsonl"
    public static let typingFileName = "typing.jsonl"
    public static let keystrokesFileName = "keystrokes.jsonl"
    public static let audioFolderName = "audio"
    public static let derivedFolderName = "derived"
    /// Where the hub's home pull says to send this store over the tailnet (`TrainingHubEndpoint`).
    public static let hubEndpointFileName = "hub.json"
    /// How the last tailnet upload went (`TrainingHubUploadStatus`).
    public static let uploadStatusFileName = "upload.json"
    /// Archives on their way to the hub, deleted once answered (or after `uploadKeepSeconds`).
    static let uploadFolderName = ".upload"
    /// Warm Session clips waiting for the keyboard to say whether they went into an allowed field.
    static let warmFolderName = ".warm"
    static let uploadKeepSeconds: Double = 7 * 3_600
    static let warmKeepSeconds: Double = 3_600
    static let lockFileName = ".lock"

    public struct Summary: Equatable, Sendable {
        public var dictations = 0
        public var outcomes = 0
        public var typing = 0
        public var keystrokes = 0
        public var audioFiles = 0
        public var totalBytes: Int64 = 0
        public var oldestCapture: Date?
        /// When the oldest capture expires (the next deletion), under the store's retention.
        public var nextExpiry: Date?
        public var lastCollectedAt: Date?
        public var lastDictationID: String?

        public init() {}
    }

    public struct SweepResult: Equatable, Sendable {
        public var removedDays = 0
        public var removedLines = 0
        public var removedAudio = 0
        public var collectedAudio = 0
        public var cappedBytes: Int64 = 0
    }

    public let root: URL
    private let lock = NSLock()
    private let fileManager = FileManager.default

    public init(root: URL) {
        self.root = root
    }

    // MARK: Device

    public func device() -> TrainingDeviceInfo? {
        withLock(orElse: nil) { readDevice() }
    }

    /// Creates the folder and `device.json` (a new device id) on first enrollment, or updates it.
    @discardableResult
    public func updateDevice(
        creating initial: @autoclosure () -> TrainingDeviceInfo,
        _ change: (inout TrainingDeviceInfo) -> Void,
        now: Date = Date()
    ) -> TrainingDeviceInfo? {
        withLock(orElse: nil, creating: true) {
            var info = readDevice() ?? initial()
            change(&info)
            info.retentionDays = TrainingCapture.clampedRetentionDays(info.retentionDays)
            info.updatedAt = now.timeIntervalSince1970
            return writeDevice(info) ? info : nil
        }
    }

    /// Personal builds capture by default (`docs/DECISIONS.md` §18): a device that has never had a
    /// `device.json` is enrolled, capturing, with `initial`'s settings. One that has, enrolled or
    /// not, paused or not, even unreadable, is left exactly as the owner set it, so turning capture
    /// off or pausing it sticks. Returns the device as it now stands (nil if unreadable or unwritable).
    @discardableResult
    public func enrollByDefault(_ initial: @autoclosure () -> TrainingDeviceInfo, now: Date = Date()) -> TrainingDeviceInfo? {
        withLock(orElse: nil, creating: true) {
            guard !fileManager.fileExists(atPath: root.appendingPathComponent(Self.deviceFileName).path) else {
                return readDevice()
            }
            var info = initial()
            info.enrolled = true
            info.paused = false
            info.consentedAt = info.consentedAt ?? now.timeIntervalSince1970
            info.retentionDays = TrainingCapture.clampedRetentionDays(info.retentionDays)
            info.updatedAt = now.timeIntervalSince1970
            return writeDevice(info) ? info : nil
        }
    }

    /// The hub's receipt, if it has collected from this device.
    public func receipt() -> TrainingCollectionReceipt? {
        withLock(orElse: nil) { readReceipt() }
    }

    // MARK: Handoff (a Mac's own store)

    /// Copies what the hub collects (`device.json`, `tombstones.jsonl` and each day's records
    /// and audio; never `derived/`, the receipt or the lock) into `destination`, a folder that
    /// must not exist yet, under the lock so no capture or forget is half-copied. On APFS the
    /// audio is cloned, not duplicated. With `changedSince`, a day goes only when one of its
    /// record files changed after that moment or it still holds audio (not yet collected): the
    /// hub never deletes a record because an upload left it out. Returns false (and leaves
    /// nothing) on any failure.
    public func exportSnapshot(to destination: URL, changedSince: Double? = nil) -> Bool {
        withLock(orElse: false) {
            guard readDevice() != nil, !fileManager.fileExists(atPath: destination.path),
                  (try? fileManager.createDirectory(at: destination, withIntermediateDirectories: false)) != nil else { return false }
            let recordFiles = [Self.dictationsFileName, Self.outcomesFileName, Self.typingFileName, Self.keystrokesFileName]
            do {
                for name in [Self.deviceFileName, Self.tombstonesFileName] {
                    let source = root.appendingPathComponent(name)
                    if isRegularFile(source) { try fileManager.copyItem(at: source, to: destination.appendingPathComponent(name)) }
                }
                for day in dayFolders() {
                    let audio = audioFiles(in: day).filter(isRegularFile)
                    if let changedSince, audio.isEmpty, !recordFiles.contains(where: { modified(day.appendingPathComponent($0)) > changedSince }) {
                        continue
                    }
                    let copy = destination.appendingPathComponent(day.lastPathComponent, isDirectory: true)
                    try fileManager.createDirectory(at: copy, withIntermediateDirectories: false)
                    for name in recordFiles {
                        let source = day.appendingPathComponent(name)
                        if isRegularFile(source) { try fileManager.copyItem(at: source, to: copy.appendingPathComponent(name)) }
                    }
                    if !audio.isEmpty {
                        let audioCopy = copy.appendingPathComponent(Self.audioFolderName, isDirectory: true)
                        try fileManager.createDirectory(at: audioCopy, withIntermediateDirectories: false)
                        for file in audio { try fileManager.copyItem(at: file, to: audioCopy.appendingPathComponent(file.lastPathComponent)) }
                    }
                }
                return true
            } catch {
                try? fileManager.removeItem(at: destination)
                return false
            }
        }
    }

    /// Keeps the hub's receipt for this device (`collected.json`): from then on `sweep` deletes
    /// the audio it lists and applies its window and purge. Refused for another device's receipt.
    @discardableResult
    public func saveReceipt(_ receipt: TrainingCollectionReceipt) -> Bool {
        withLock(orElse: false) {
            guard let info = readDevice(), receipt.deviceID.caseInsensitiveCompare(info.deviceID) == .orderedSame,
                  let data = try? Self.encoder.encode(receipt) else { return false }
            return write(data, to: root.appendingPathComponent(Self.receiptFileName))
        }
    }

    /// Drops the hub's receipt (a Mac that stops handing off): its window and purge no longer
    /// apply here, and nothing more is reclaimed. Returns whether no receipt is left.
    @discardableResult
    public func removeReceipt() -> Bool {
        withLock(orElse: false) {
            let url = root.appendingPathComponent(Self.receiptFileName)
            return (try? fileManager.removeItem(at: url)) != nil || !fileManager.fileExists(atPath: url.path)
        }
    }

    // MARK: Tailnet upload (DEC-44)

    /// The hub's endpoint, only when it names this device exactly.
    public func hubEndpoint() -> TrainingHubEndpoint? {
        withLock(orElse: nil) {
            guard let info = readDevice(), let endpoint: TrainingHubEndpoint = readJSON(root.appendingPathComponent(Self.hubEndpointFileName)),
                  endpoint.isUsable, endpoint.deviceID == info.deviceID else { return nil }
            return endpoint
        }
    }

    /// Saves a hub endpoint (`hub.json`, mode `0600`, created `0600` before rename) for this device only.
    @discardableResult
    public func saveHubEndpoint(_ endpoint: TrainingHubEndpoint) -> Bool {
        withLock(orElse: false) {
            guard let info = readDevice(), endpoint.isUsable,
                  endpoint.deviceID == info.deviceID,
                  let data = try? Self.encoder.encode(endpoint) else { return false }
            let url = root.appendingPathComponent(Self.hubEndpointFileName)
            let tmp = root.appendingPathComponent(".\(Self.hubEndpointFileName).\(UUID().uuidString).tmp")
            let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            let written = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += n
                }
                return true
            }
            let closed = Darwin.close(fd) == 0
            guard written, closed, Darwin.rename(tmp.path, url.path) == 0 else {
                Darwin.unlink(tmp.path)
                return false
            }
            protect(url)
            return true
        }
    }

    /// Removes `hub.json` (on Disconnect or after a `401` so the next handoff re-provisions it).
    @discardableResult
    public func removeHubEndpoint() -> Bool {
        withLock(orElse: false) {
            let url = root.appendingPathComponent(Self.hubEndpointFileName)
            return (try? fileManager.removeItem(at: url)) != nil || !fileManager.fileExists(atPath: url.path)
        }
    }

    public func uploadStatus() -> TrainingHubUploadStatus {
        withLock(orElse: TrainingHubUploadStatus()) {
            readJSON(root.appendingPathComponent(Self.uploadStatusFileName)) ?? TrainingHubUploadStatus()
        }
    }

    @discardableResult
    public func updateUploadStatus(_ change: (inout TrainingHubUploadStatus) -> Void) -> TrainingHubUploadStatus? {
        withLock(orElse: nil) {
            var status: TrainingHubUploadStatus = readJSON(root.appendingPathComponent(Self.uploadStatusFileName)) ?? TrainingHubUploadStatus()
            change(&status)
            guard let data = try? Self.encoder.encode(status), write(data, to: root.appendingPathComponent(Self.uploadStatusFileName)) else { return nil }
            return status
        }
    }

    /// The folder archives wait in on their way to the hub (created on demand).
    func uploadFolder() -> URL? {
        withLock(orElse: nil) {
            let folder = root.appendingPathComponent(Self.uploadFolderName, isDirectory: true)
            return ensureDirectory(folder) ? folder : nil
        }
    }

    // MARK: Warm Session clips

    /// Holds a finished Warm Session clip (moved, never copied) and its record until the keyboard
    /// says whether the text went into a field capture allows. Only while capturing; otherwise,
    /// or on any failure, `audio` stays the caller's. Returns whether it was staged.
    @discardableResult
    public func stageWarmDictation(_ record: TrainingDictationRecord, audio: URL, jobID: String) -> Bool {
        guard TrainingCapture.isValidID(jobID), let data = try? Self.encoder.encode(record) else { return false }
        return withLock(orElse: false) {
            guard readDevice()?.isCapturing == true, TrainingCapture.isValidID(record.id) else { return false }
            let folder = root.appendingPathComponent(Self.warmFolderName, isDirectory: true)
            let wav = folder.appendingPathComponent("\(jobID).wav")
            guard ensureDirectory(folder), (try? fileManager.moveItem(at: audio, to: wav)) != nil else { return false }
            protect(wav)
            guard write(data, to: folder.appendingPathComponent("\(jobID).json")) else {
                try? fileManager.moveItem(at: wav, to: audio)
                return false
            }
            return true
        }
    }

    /// Keeps a staged Warm Session dictation as `appendDictation` would, after `change` fills in
    /// what the keyboard knows (what went in, the field). Whatever happens, nothing stays staged.
    @discardableResult
    public func keepStagedWarm(jobID: String, _ change: (inout TrainingDictationRecord) -> Void) -> TrainingDictationRecord? {
        guard TrainingCapture.isValidID(jobID) else { return nil }
        return withLock(orElse: nil) {
            let folder = root.appendingPathComponent(Self.warmFolderName, isDirectory: true)
            let wav = folder.appendingPathComponent("\(jobID).wav")
            let json = folder.appendingPathComponent("\(jobID).json")
            defer {
                try? fileManager.removeItem(at: json)
                try? fileManager.removeItem(at: wav)
            }
            guard var record: TrainingDictationRecord = readJSON(json) else { return nil }
            change(&record)
            return appendDictationLocked(record, audio: isRegularFile(wav) ? wav : nil)
        }
    }

    /// Drops a staged Warm Session clip (it went nowhere capture allows, or the tray was tapped).
    public func discardStagedWarm(jobID: String) {
        guard TrainingCapture.isValidID(jobID) else { return }
        withLock(orElse: ()) {
            let folder = root.appendingPathComponent(Self.warmFolderName, isDirectory: true)
            try? fileManager.removeItem(at: folder.appendingPathComponent("\(jobID).json"))
            try? fileManager.removeItem(at: folder.appendingPathComponent("\(jobID).wav"))
        }
    }

    // MARK: Capture

    /// Keeps one dictation: moves `audio` (never copies it) into the record's day folder, then
    /// appends the line, stamped with the current generation. When nothing is kept (not
    /// capturing, bad id, captured before the last Delete Everything, write failure), `audio` is
    /// left for the caller to discard. Returns the kept record.
    @discardableResult
    public func appendDictation(_ record: TrainingDictationRecord, audio: URL?) -> TrainingDictationRecord? {
        withLock(orElse: nil) { appendDictationLocked(record, audio: audio) }
    }

    private func appendDictationLocked(_ record: TrainingDictationRecord, audio: URL?) -> TrainingDictationRecord? {
        guard let info = readDevice(), info.isCapturing, TrainingCapture.isValidID(record.id),
              record.capturedAt > lastDeleteEverything() else { return nil }
        var record = record
        record.generation = info.generation
        record.audioFile = nil
        let day = dayFolder(for: record.capturedAt)
        guard ensureDirectory(day) else { return nil }
        if let audio {
            let audioDir = day.appendingPathComponent(Self.audioFolderName, isDirectory: true)
            let destination = audioDir.appendingPathComponent("\(record.id).wav")
            if ensureDirectory(audioDir), (try? fileManager.moveItem(at: audio, to: destination)) != nil {
                protect(destination)
                record.audioFile = "\(Self.audioFolderName)/\(record.id).wav"
            }
        }
        guard append([record], to: day.appendingPathComponent(Self.dictationsFileName)) else {
            if let file = record.audioFile, let audio {
                try? fileManager.moveItem(at: day.appendingPathComponent(file), to: audio)
            }
            return nil
        }
        return record
    }

    /// Records a dictation's outcome in its capture-day folder, only while capturing (not paused)
    /// and while that dictation is still kept (not forgotten, deleted or expired).
    @discardableResult
    public func appendOutcome(_ record: TrainingOutcomeRecord, now: Date = Date()) -> Bool {
        withLock(orElse: false) {
            guard let info = readDevice(), info.isCapturing, TrainingCapture.isValidID(record.id) else { return false }
            let receipt = readReceipt()
            let days = effectiveRetentionDays(info: info, receipt: receipt, override: nil)
            let floor = max(TrainingCapture.cutoff(now: now, retentionDays: days).timeIntervalSince1970, receipt?.purgeBefore ?? -.infinity)
            guard record.capturedAt > floor else { return false }
            let day = dayFolder(for: record.capturedAt)
            let kept: [TrainingDictationRecord] = readLines(day.appendingPathComponent(Self.dictationsFileName))
            guard kept.contains(where: { $0.id == record.id && $0.generation == info.generation }) else { return false }
            return append([record], to: day.appendingPathComponent(Self.outcomesFileName))
        }
    }

    /// Keeps typing records, stamped with the current generation, when typing capture is on.
    /// Records captured before the last Delete Everything (a batch still buffered then) are dropped.
    @discardableResult
    public func appendTyping(_ records: [TrainingTypingRecord]) -> Bool {
        guard !records.isEmpty else { return true }
        return withLock(orElse: false) {
            guard let info = readDevice(), info.isCapturing, info.includeTyping else { return false }
            let deleted = lastDeleteEverything()
            var byDay: [String: [TrainingTypingRecord]] = [:]
            for var record in records where TrainingCapture.isValidID(record.id) && record.capturedAt > deleted {
                record.generation = info.generation
                byDay[TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: record.capturedAt)), default: []].append(record)
            }
            var ok = true
            for (name, lines) in byDay {
                let day = root.appendingPathComponent(name, isDirectory: true)
                ok = ensureDirectory(day) && append(lines, to: day.appendingPathComponent(Self.typingFileName)) && ok
            }
            return ok
        }
    }

    /// Keeps stretches of keystrokes, stamped with the current generation, when typing capture
    /// is on. Like `appendTyping`, anything captured before the last Delete Everything is dropped.
    @discardableResult
    public func appendKeystrokes(_ records: [TrainingKeystrokeRecord]) -> Bool {
        guard !records.isEmpty else { return true }
        return withLock(orElse: false) {
            guard let info = readDevice(), info.isCapturing, info.includeTyping else { return false }
            let deleted = lastDeleteEverything()
            var byDay: [String: [TrainingKeystrokeRecord]] = [:]
            for var record in records where TrainingCapture.isValidID(record.id) && record.capturedAt > deleted {
                record.generation = info.generation
                byDay[TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: record.capturedAt)), default: []].append(record)
            }
            var ok = true
            for (name, lines) in byDay {
                let day = root.appendingPathComponent(name, isDirectory: true)
                ok = ensureDirectory(day) && append(lines, to: day.appendingPathComponent(Self.keystrokesFileName)) && ok
            }
            return ok
        }
    }

    /// Every stretch of keystrokes of the current generation inside the window.
    public func liveKeystrokes(now: Date = Date(), retentionDays override: Int? = nil, purgeBefore extraPurge: Double? = nil) -> [TrainingKeystrokeRecord] {
        withLock(orElse: []) {
            let (floor, _) = windowFloor(now: now, override: override, extraPurge: extraPurge)
            let generation = readDevice()?.generation
            return dayFolders().flatMap { day -> [TrainingKeystrokeRecord] in
                let records: [TrainingKeystrokeRecord] = readLines(day.appendingPathComponent(Self.keystrokesFileName))
                return records.filter { record in record.capturedAt > floor && (generation.map { record.generation == $0 } ?? true) }
            }
        }
    }

    // MARK: Forget & Delete

    /// Forgets one dictation: its line, its outcomes, its audio and anything derived from it.
    /// The content-free tombstone for the Studio is written first; if it can't be, nothing is
    /// removed. Returns whether it was found and forgotten.
    @discardableResult
    public func forget(id: String, now: Date = Date()) -> Bool {
        withLock(orElse: false) {
            guard TrainingCapture.isValidID(id), let info = readDevice(),
                  append([TrainingTombstone(at: now.timeIntervalSince1970, id: id, generation: info.generation)],
                         to: root.appendingPathComponent(Self.tombstonesFileName)) else { return false }
            var found = false
            for day in dayFolders() {
                let removed = removeRecords(in: day) { $0 == id }
                found = found || removed > 0
            }
            return found
        }
    }

    /// Forgets the newest kept dictation; returns its id.
    @discardableResult
    public func forgetLastDictation(now: Date = Date()) -> String? {
        guard let id = summary(now: now).lastDictationID else { return nil }
        return forget(id: id, now: now) ? id : nil
    }

    /// Deletes everything captured on this device and moves to a new generation, so the Studio
    /// drops every older record at its next pull. Keeps enrollment and settings. The tombstone
    /// and the new generation are written first (a sweep finishes a deletion cut short); if they
    /// can't be, nothing is deleted. Returns whether it was done.
    @discardableResult
    public func deleteEverything(now: Date = Date()) -> Bool {
        withLock(orElse: false) {
            guard var info = readDevice(),
                  append([TrainingTombstone(at: now.timeIntervalSince1970, all: true, generation: info.generation)],
                         to: root.appendingPathComponent(Self.tombstonesFileName)) else { return false }
            info.generation += 1
            info.updatedAt = now.timeIntervalSince1970
            guard writeDevice(info) else { return false }
            for day in dayFolders() {
                try? fileManager.removeItem(at: day)
            }
            for name in [Self.warmFolderName, Self.uploadFolderName] {
                try? fileManager.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
            }
            return true
        }
    }

    // MARK: Expiry

    /// Physically deletes everything past the retention window (the shorter of this device's
    /// and the Studio's), everything at or before a Studio purge, records of an older generation
    /// (a Delete Everything cut short), audio with no dictation, and, past `storageCapBytes`, the
    /// oldest audio and then the oldest days. On the phone and on a Mac that hands off to the hub
    /// (`reclaimsCollectedAudio`) it also deletes audio the hub's receipt lists (same device and
    /// generation); the hub's copies are the ones kept.
    @discardableResult
    public func sweep(
        now: Date = Date(),
        retentionDays override: Int? = nil,
        purgeBefore extraPurge: Double? = nil,
        storageCapBytes: Int64? = TrainingCapture.defaultStorageCapBytes,
        reclaimsCollectedAudio: Bool = true
    ) -> SweepResult {
        withLock(orElse: SweepResult()) {
            var result = SweepResult()
            let info = readDevice()
            let receipt = readReceipt()
            let days = effectiveRetentionDays(info: info, receipt: receipt, override: override)
            let cutoff = TrainingCapture.cutoff(now: now, retentionDays: days).timeIntervalSince1970
            let purge = [receipt?.purgeBefore, extraPurge].compactMap { $0 }.max()
            let collected = receipt.flatMap { receipt -> Set<String>? in
                guard reclaimsCollectedAudio, let info, receipt.deviceID.caseInsensitiveCompare(info.deviceID) == .orderedSame,
                      receipt.generation == info.generation else { return nil }
                return Set(receipt.audioIDs)
            } ?? []
            let generation = info?.generation ?? 0

            for day in dayFolders() {
                guard let start = TrainingCapture.dayStart(forFolderName: day.lastPathComponent)?.timeIntervalSince1970 else { continue }
                let end = start + 86_400
                if end <= cutoff || (purge.map { end <= $0 } ?? false) {
                    try? fileManager.removeItem(at: day)
                    result.removedDays += 1
                    continue
                }
                let threshold = max(cutoff, purge.map { $0.nextUp } ?? cutoff)
                result.removedLines += removeLines(in: day, olderGenerationThan: generation) { $0 < threshold }
                result.collectedAudio += removeAudio(in: day) { collected.contains($0) }
                let dictations = Set((readLines(day.appendingPathComponent(Self.dictationsFileName)) as [TrainingDictationRecord]).map(\.id))
                result.removedAudio += removeAudio(in: day) { !dictations.contains($0) }
                removeDerived(in: day) { !dictations.contains($0) }
            }

            removeOld(in: root.appendingPathComponent(Self.warmFolderName, isDirectory: true), before: now.timeIntervalSince1970 - Self.warmKeepSeconds)
            removeOld(in: root.appendingPathComponent(Self.uploadFolderName, isDirectory: true), before: now.timeIntervalSince1970 - Self.uploadKeepSeconds)
            if let storageCapBytes {
                result.cappedBytes = enforceCap(storageCapBytes)
            }
            let tombstoneCutoff = now.timeIntervalSince1970 - Double(TrainingCapture.tombstoneRetentionDays) * 86_400
            let tombstonesURL = root.appendingPathComponent(Self.tombstonesFileName)
            let tombstones: [TrainingTombstone] = readLines(tombstonesURL)
            let keptTombstones = tombstones.filter { $0.at >= tombstoneCutoff }
            if keptTombstones.count != tombstones.count {
                _ = rewrite(keptTombstones, to: tombstonesURL)
            }
            return result
        }
    }

    // MARK: Analysis (the Studio)

    /// A kept dictation inside the window, with its latest outcome.
    public struct LiveDictation: Sendable {
        public var record: TrainingDictationRecord
        public var outcome: TrainingOutcomeRecord?
        /// The clip, when it was kept.
        public var audioURL: URL?
        /// When it expires (the window from capture).
        public var expiresAt: Double
    }

    /// The device's window in days under the vault's setting (`override`), as `sweep` applies it.
    public func retentionDays(override: Int? = nil) -> Int {
        withLock(orElse: TrainingCapture.clampedRetentionDays(override ?? TrainingCapture.defaultRetentionDays)) {
            effectiveRetentionDays(info: readDevice(), receipt: readReceipt(), override: override)
        }
    }

    /// Every kept dictation of the current generation captured after the window's start and any
    /// purge, oldest first.
    public func liveDictations(now: Date = Date(), retentionDays override: Int? = nil, purgeBefore extraPurge: Double? = nil) -> [LiveDictation] {
        withLock(orElse: []) {
            let (floor, days) = windowFloor(now: now, override: override, extraPurge: extraPurge)
            let generation = readDevice()?.generation
            var out: [LiveDictation] = []
            for day in dayFolders() {
                let records: [TrainingDictationRecord] = readLines(day.appendingPathComponent(Self.dictationsFileName))
                let outcomes: [TrainingOutcomeRecord] = readLines(day.appendingPathComponent(Self.outcomesFileName))
                var latest: [String: TrainingOutcomeRecord] = [:]
                for outcome in outcomes where outcome.capturedAt > floor {
                    if latest[outcome.id].map({ outcome.observedAt >= $0.observedAt }) ?? true { latest[outcome.id] = outcome }
                }
                for record in records where record.capturedAt > floor && TrainingCapture.isValidID(record.id)
                    && (generation.map { record.generation == $0 } ?? true) {
                    let audio = record.audioFile.flatMap { _ -> URL? in
                        let url = day.appendingPathComponent(Self.audioFolderName, isDirectory: true).appendingPathComponent("\(record.id).wav")
                        return fileManager.fileExists(atPath: url.path) ? url : nil
                    }
                    out.append(LiveDictation(
                        record: record,
                        outcome: latest[record.id],
                        audioURL: audio,
                        expiresAt: record.capturedAt + Double(days) * 86_400
                    ))
                }
            }
            return out.sorted { $0.record.capturedAt < $1.record.capturedAt }
        }
    }

    /// Every typing record of the current generation inside the window.
    public func liveTyping(now: Date = Date(), retentionDays override: Int? = nil, purgeBefore extraPurge: Double? = nil) -> [TrainingTypingRecord] {
        withLock(orElse: []) {
            let (floor, _) = windowFloor(now: now, override: override, extraPurge: extraPurge)
            let generation = readDevice()?.generation
            return dayFolders().flatMap { day -> [TrainingTypingRecord] in
                let records: [TrainingTypingRecord] = readLines(day.appendingPathComponent(Self.typingFileName))
                return records.filter { record in record.capturedAt > floor && (generation.map { record.generation == $0 } ?? true) }
            }
        }
    }

    /// `derived/<id>.<suffix>` of a kept dictation, if written.
    public func readDerived<T: Decodable>(_ type: T.Type, id: String, capturedAt: Double, suffix: String) -> T? {
        guard TrainingCapture.isValidID(id) else { return nil }
        return withLock(orElse: nil) {
            readJSON(dayFolder(for: capturedAt)
                .appendingPathComponent(Self.derivedFolderName, isDirectory: true)
                .appendingPathComponent("\(id).\(suffix)"))
        }
    }

    /// Writes `derived/<id>.<suffix>` next to a dictation, only while that dictation is still kept
    /// (same generation, not forgotten) and inside the window at `now`: a re-transcription or an
    /// attribution can never outlive, or bring back, what it was made from.
    @discardableResult
    public func writeDerived<T: Encodable>(
        _ value: T,
        id: String,
        capturedAt: Double,
        generation: Int,
        suffix: String,
        now: Date = Date(),
        retentionDays override: Int? = nil,
        purgeBefore extraPurge: Double? = nil
    ) -> Bool {
        guard TrainingCapture.isValidID(id), !suffix.contains("/"), let data = try? Self.encoder.encode(value) else { return false }
        return withLock(orElse: false) {
            guard isKeptLocked(id: id, capturedAt: capturedAt, generation: generation, now: now, override: override, extraPurge: extraPurge) else {
                return false
            }
            let dir = dayFolder(for: capturedAt).appendingPathComponent(Self.derivedFolderName, isDirectory: true)
            return ensureDirectory(dir) && write(data, to: dir.appendingPathComponent("\(id).\(suffix)"))
        }
    }

    /// Whether a dictation is still kept (same generation, not forgotten) and inside the window.
    public func isKept(
        id: String,
        capturedAt: Double,
        generation: Int,
        now: Date = Date(),
        retentionDays override: Int? = nil,
        purgeBefore extraPurge: Double? = nil
    ) -> Bool {
        guard TrainingCapture.isValidID(id) else { return false }
        return withLock(orElse: false) {
            isKeptLocked(id: id, capturedAt: capturedAt, generation: generation, now: now, override: override, extraPurge: extraPurge)
        }
    }

    private func isKeptLocked(id: String, capturedAt: Double, generation: Int, now: Date, override: Int?, extraPurge: Double?) -> Bool {
        let (floor, _) = windowFloor(now: now, override: override, extraPurge: extraPurge)
        guard capturedAt > floor, readDevice().map({ $0.generation == generation }) ?? true else { return false }
        let kept: [TrainingDictationRecord] = readLines(dayFolder(for: capturedAt).appendingPathComponent(Self.dictationsFileName))
        return kept.contains { $0.id == id && $0.generation == generation && $0.capturedAt > floor }
    }

    // MARK: Summary

    public func summary(now: Date = Date()) -> Summary {
        withLock(orElse: Summary()) {
            var summary = Summary()
            var newest: (at: Double, id: String)?
            var oldest: Double?
            let info = readDevice()
            for day in dayFolders() {
                let dictations: [TrainingDictationRecord] = readLines(day.appendingPathComponent(Self.dictationsFileName))
                summary.dictations += dictations.count
                for record in dictations {
                    if newest.map({ record.capturedAt > $0.at }) ?? true { newest = (record.capturedAt, record.id) }
                    oldest = min(oldest ?? record.capturedAt, record.capturedAt)
                }
                summary.outcomes += lineCount(day.appendingPathComponent(Self.outcomesFileName))
                let typing = lineCount(day.appendingPathComponent(Self.typingFileName))
                summary.typing += typing
                let keystrokes = lineCount(day.appendingPathComponent(Self.keystrokesFileName))
                summary.keystrokes += keystrokes
                if typing + keystrokes > 0, let start = TrainingCapture.dayStart(forFolderName: day.lastPathComponent)?.timeIntervalSince1970 {
                    oldest = min(oldest ?? start, start)
                }
                summary.audioFiles += audioFiles(in: day).count
            }
            summary.totalBytes = directorySize(root)
            summary.oldestCapture = oldest.map { Date(timeIntervalSince1970: $0) }
            let days = effectiveRetentionDays(info: info, receipt: readReceipt(), override: nil)
            summary.nextExpiry = oldest.map { Date(timeIntervalSince1970: $0 + Double(days) * 86_400) }
            summary.lastCollectedAt = readReceipt().map { Date(timeIntervalSince1970: $0.collectedAt) }
            summary.lastDictationID = newest?.id
            return summary
        }
    }

    // MARK: - Internals (call with the lock held)

    /// Runs `body` locked. Without the folder (never enrolled), returns `fallback` and creates
    /// nothing unless `creating`.
    private func withLock<T>(orElse fallback: T, creating: Bool = false, _ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        if creating {
            guard ensureDirectory(root) else { return fallback }
        } else if !fileManager.fileExists(atPath: root.path) {
            return fallback
        }
        excludeFromBackup(root)
        let descriptor = open(root.appendingPathComponent(Self.lockFileName).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return body() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0, errno == EINTR {}
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    /// The retention window in days this store keeps captures for (the device's choice, capped by
    /// the hub's Keep For).
    public func retentionDays() -> Int {
        effectiveRetentionDays(info: readDevice(), receipt: readReceipt(), override: nil)
    }

    /// Whether a capture made at `capturedAt` is still inside the window (not expired or purged).
    public func isInsideWindow(_ capturedAt: Double, now: Date = Date()) -> Bool {
        capturedAt > windowFloor(now: now, override: nil, extraPurge: nil).floor
    }

    /// Whether a capture made at `capturedAt` came after the last Delete Everything (so the store
    /// would still keep it).
    public func isAfterLastDeleteEverything(_ capturedAt: Double) -> Bool {
        capturedAt > lastDeleteEverything()
    }

    /// Anything captured at or before the returned moment is outside the window (or purged).
    private func windowFloor(now: Date, override: Int?, extraPurge: Double?) -> (floor: Double, days: Int) {
        let receipt = readReceipt()
        let days = effectiveRetentionDays(info: readDevice(), receipt: receipt, override: override)
        let floor = [TrainingCapture.cutoff(now: now, retentionDays: days).timeIntervalSince1970, receipt?.purgeBefore, extraPurge]
            .compactMap { $0 }.max() ?? -.infinity
        return (floor, days)
    }

    private func effectiveRetentionDays(info: TrainingDeviceInfo?, receipt: TrainingCollectionReceipt?, override: Int?) -> Int {
        let candidates = [info?.retentionDays, receipt?.studioRetentionDays, override].compactMap { $0 }
        return TrainingCapture.clampedRetentionDays(candidates.min() ?? TrainingCapture.defaultRetentionDays)
    }

    private func readDevice() -> TrainingDeviceInfo? {
        readJSON(root.appendingPathComponent(Self.deviceFileName))
    }

    private func readReceipt() -> TrainingCollectionReceipt? {
        readJSON(root.appendingPathComponent(Self.receiptFileName))
    }

    /// When Delete Everything last ran here: nothing captured at or before it is kept.
    private func lastDeleteEverything() -> Double {
        let tombstones: [TrainingTombstone] = readLines(root.appendingPathComponent(Self.tombstonesFileName))
        return tombstones.filter { $0.all == true }.map(\.at).max() ?? -.infinity
    }

    private func writeDevice(_ info: TrainingDeviceInfo) -> Bool {
        guard let data = try? Self.encoder.encode(info) else { return false }
        return write(data, to: root.appendingPathComponent(Self.deviceFileName))
    }

    private func dayFolder(for capturedAt: Double) -> URL {
        root.appendingPathComponent(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: capturedAt)), isDirectory: true)
    }

    /// Day folders, oldest first. Symlinks and other names are ignored.
    private func dayFolders() -> [URL] {
        let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap { name in
            guard TrainingCapture.dayStart(forFolderName: name) != nil else { return nil }
            let url = root.appendingPathComponent(name, isDirectory: true)
            let type = (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            return type == .typeDirectory ? url : nil
        }
    }

    /// A regular file itself (not a symlink, not a folder).
    private func isRegularFile(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeRegular
    }

    /// When a file last changed (`-infinity` when it isn't there).
    private func modified(_ url: URL) -> Double {
        ((try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -.infinity
    }

    /// Deletes the files in `folder` last changed before `cutoff`.
    private func removeOld(in folder: URL, before cutoff: Double) {
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appendingPathComponent(name)
            if modified(url) < cutoff { try? fileManager.removeItem(at: url) }
        }
    }

    private func audioFiles(in day: URL) -> [URL] {
        let dir = day.appendingPathComponent(Self.audioFolderName, isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".wav") }.sorted().map { dir.appendingPathComponent($0) }
    }

    /// Removes the dictations (and their outcomes, audio and derived files) whose id matches.
    private func removeRecords(in day: URL, matching: (String) -> Bool) -> Int {
        let dictationsURL = day.appendingPathComponent(Self.dictationsFileName)
        let dictations: [TrainingDictationRecord] = readLines(dictationsURL)
        let doomed = Set(dictations.map(\.id).filter(matching))
        let outcomesURL = day.appendingPathComponent(Self.outcomesFileName)
        let outcomes: [TrainingOutcomeRecord] = readLines(outcomesURL)
        let doomedOutcomes = outcomes.filter { matching($0.id) }
        if !doomed.isEmpty {
            _ = rewrite(dictations.filter { !doomed.contains($0.id) }, to: dictationsURL)
        }
        if !doomedOutcomes.isEmpty {
            _ = rewrite(outcomes.filter { !matching($0.id) }, to: outcomesURL)
        }
        _ = removeAudio(in: day) { matching($0) }
        removeDerived(in: day, ids: doomed.union(doomedOutcomes.map(\.id)))
        return doomed.count
    }

    /// Removes every line (and the audio of every dictation) captured before the threshold or
    /// stamped with a generation older than the store's.
    private func removeLines(in day: URL, olderGenerationThan generation: Int, capturedBefore expired: (Double) -> Bool) -> Int {
        var removed = 0
        let dictationsURL = day.appendingPathComponent(Self.dictationsFileName)
        let dictations: [TrainingDictationRecord] = readLines(dictationsURL)
        let doomed = Set(dictations.filter { expired($0.capturedAt) || $0.generation < generation }.map(\.id))
        if !doomed.isEmpty {
            removed += doomed.count
            _ = rewrite(dictations.filter { !doomed.contains($0.id) }, to: dictationsURL)
            _ = removeAudio(in: day) { doomed.contains($0) }
            removeDerived(in: day, ids: doomed)
        }
        let outcomesURL = day.appendingPathComponent(Self.outcomesFileName)
        let outcomes: [TrainingOutcomeRecord] = readLines(outcomesURL)
        let keptOutcomes = outcomes.filter { !expired($0.capturedAt) && !doomed.contains($0.id) }
        if keptOutcomes.count != outcomes.count {
            removed += outcomes.count - keptOutcomes.count
            _ = rewrite(keptOutcomes, to: outcomesURL)
        }
        let typingURL = day.appendingPathComponent(Self.typingFileName)
        let typing: [TrainingTypingRecord] = readLines(typingURL)
        let keptTyping = typing.filter { !expired($0.capturedAt) && $0.generation >= generation }
        if keptTyping.count != typing.count {
            removed += typing.count - keptTyping.count
            _ = rewrite(keptTyping, to: typingURL)
        }
        removed += removeStampedLines(in: day.appendingPathComponent(Self.keystrokesFileName)) {
            expired($0.capturedAt) || $0.generation < generation
        }
        return removed
    }

    /// The fields every kept line carries, read without decoding the rest of a long line.
    private struct LineStamp: Decodable {
        var capturedAt: Double
        var generation: Int
    }

    /// Drops the lines `doomed` picks (and unreadable or torn ones), keeping the rest byte for
    /// byte. Streams the file a chunk at a time, and rewrites it (through a temporary file, then
    /// a rename) only when something goes: the keyboard sweeps too, under a tight memory limit.
    private func removeStampedLines(in url: URL, doomed: (LineStamp) -> Bool) -> Int {
        let decoder = JSONDecoder()
        func keeps(_ line: Data) -> Bool {
            guard let stamp = try? decoder.decode(LineStamp.self, from: line) else { return false }
            return !doomed(stamp)
        }
        var removed = 0
        guard forEachLine(in: url, { line, _ in if !keeps(line) { removed += 1 } }), removed > 0 else { return 0 }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).sweep")
        try? fileManager.removeItem(at: temporary)
        guard fileManager.createFile(atPath: temporary.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temporary) else { return 0 }
        protect(temporary)
        var kept = 0
        var failed = false
        _ = forEachLine(in: url) { line, _ in
            guard !failed, keeps(line) else { return }
            do {
                try handle.write(contentsOf: line)
                try handle.write(contentsOf: Data([0x0A]))
                kept += 1
            } catch {
                failed = true
            }
        }
        try? handle.close()
        guard !failed else {
            try? fileManager.removeItem(at: temporary)
            return 0
        }
        if kept == 0 {
            try? fileManager.removeItem(at: temporary)
            try? fileManager.removeItem(at: url)
        } else if rename(temporary.path, url.path) != 0 {
            try? fileManager.removeItem(at: temporary)
            return 0
        }
        return removed
    }

    /// Calls `body` with each line of `url` (without its newline; `terminated` false for a torn
    /// last line), reading 256 KB at a time. False when the file can't be read.
    @discardableResult
    private func forEachLine(in url: URL, _ body: (Data, _ terminated: Bool) -> Void) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var buffer = Data()
        while let chunk = try? handle.read(upToCount: 256 * 1_024), !chunk.isEmpty {
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0A) {
                if newline > start { body(Data(buffer[start..<newline]), true) }
                start = buffer.index(after: newline)
            }
            buffer = Data(buffer[start...])
        }
        if !buffer.isEmpty { body(buffer, false) }
        return true
    }

    private func removeAudio(in day: URL, ids: (String) -> Bool) -> Int {
        var removed = 0
        for file in audioFiles(in: day) where ids(file.deletingPathExtension().lastPathComponent) {
            if (try? fileManager.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }

    private func removeDerived(in day: URL, ids: Set<String>) {
        guard !ids.isEmpty else { return }
        removeDerived(in: day) { ids.contains($0) }
    }

    /// Removes `derived/<id>.*` files whose id matches (and any file that isn't named for one).
    private func removeDerived(in day: URL, ids: (String) -> Bool) {
        let dir = day.appendingPathComponent(Self.derivedFolderName, isDirectory: true)
        for name in (try? fileManager.contentsOfDirectory(atPath: dir.path)) ?? [] {
            let stem = name.split(separator: ".").first.map(String.init) ?? name
            if !TrainingCapture.isValidID(stem) || ids(stem) { try? fileManager.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// Deletes the oldest audio (by capture time), then the oldest days, until the folder fits.
    private func enforceCap(_ cap: Int64) -> Int64 {
        var total = directorySize(root)
        guard total > cap else { return 0 }
        let start = total
        for day in dayFolders() {
            let captured = Dictionary(
                (readLines(day.appendingPathComponent(Self.dictationsFileName)) as [TrainingDictationRecord]).map { ($0.id, $0.capturedAt) },
                uniquingKeysWith: min
            )
            let oldestFirst = audioFiles(in: day).sorted {
                captured[$0.deletingPathExtension().lastPathComponent, default: 0] < captured[$1.deletingPathExtension().lastPathComponent, default: 0]
            }
            for file in oldestFirst where total > cap {
                let size = fileSize(file)
                if (try? fileManager.removeItem(at: file)) != nil { total -= size }
            }
        }
        for day in dayFolders() where total > cap {
            let size = directorySize(day)
            if (try? fileManager.removeItem(at: day)) != nil { total -= size }
        }
        return start - total
    }

    // MARK: File I/O

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private func readJSON<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Decodes every complete line; a torn last line (no `\n`) or a line that doesn't decode is skipped.
    func readLines<T: Decodable>(_ url: URL) -> [T] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if data.last != 0x0A { lines.removeLast() }
        return lines.compactMap { $0.isEmpty ? nil : try? decoder.decode(T.self, from: Data($0)) }
    }

    /// Newlines in `url`, counted a chunk at a time (a day of keystrokes can be large).
    private func lineCount(_ url: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        var count = 0
        while let chunk = try? handle.read(upToCount: 256 * 1_024), !chunk.isEmpty {
            count += chunk.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        }
        return count
    }

    private func encodeLines<T: Encodable>(_ values: [T]) -> Data? {
        var data = Data()
        for value in values {
            guard let line = try? Self.encoder.encode(value) else { return nil }
            data.append(line)
            data.append(0x0A)
        }
        return data
    }

    private func append<T: Encodable>(_ values: [T], to url: URL) -> Bool {
        guard let data = encodeLines(values) else { return false }
        if !fileManager.fileExists(atPath: url.path) {
            guard fileManager.createFile(atPath: url.path, contents: nil) else { return false }
            protect(url)
        }
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            // A torn line from an interrupted write would swallow this one; end it first.
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data([0x0A]))
                }
                try handle.seekToEnd()
            }
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func rewrite<T: Encodable>(_ values: [T], to url: URL) -> Bool {
        if values.isEmpty {
            try? fileManager.removeItem(at: url)
            return true
        }
        guard let data = encodeLines(values) else { return false }
        return write(data, to: url)
    }

    private func write(_ data: Data, to url: URL) -> Bool {
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        return (try? data.write(to: url, options: options)) != nil
    }

    private func ensureDirectory(_ url: URL) -> Bool {
        guard (try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)) != nil else { return false }
        protect(url)
        return true
    }

    private func protect(_ url: URL) {
        #if os(iOS)
        try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    private func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func directorySize(_ url: URL) -> Int64 {
        // Hidden folders (`.upload`, `.warm`) hold passing copies, not what the cap is for.
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
        }
        return total
    }
}
#endif
