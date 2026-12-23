#if os(macOS)
import Foundation
import UniformTypeIdentifiers

/// Problems reading a source, reported as codes (never paths or names).
public enum ImportSourceError: Error, Equatable, LocalizedError {
    /// macOS privacy protection denied access (e.g. Voice Memos without Full Disk Access).
    case accessDenied(String)
    case notFound(String)
    case unreadable(String)
    case timedOut(String)

    public var code: String {
        switch self {
        case .accessDenied(let what): return "\(what): needs Full Disk Access or an export folder"
        case .notFound(let what): return "\(what): not found"
        case .unreadable(let what): return "\(what): unreadable"
        case .timedOut(let what): return "\(what): timed out"
        }
    }

    public var errorDescription: String? { code }
}

/// A source the planner can enumerate and the committer can ask for transcripts.
public protocol ImportSourceReader: Sendable {
    var descriptor: ImportSourceDescriptor { get }
    /// Lists items, staging audio as needed under the reader's staging directory. Never writes to the source.
    func candidates() throws -> [ImportCandidate]
    /// Transcripts for a candidate, bound to `recordingID`. Text stays in memory and goes only to the library.
    func transcripts(for candidate: ImportCandidate, recordingID: UUID) throws -> [Transcript]
    /// How many audio files the source holds that aren't among `listed` (what `candidates()` returned), or nil when
    /// the reader doesn't count them.
    func unlistedAudioFiles(listed: [ImportCandidate]) throws -> Int?
}

extension ImportSourceReader {
    public func unlistedAudioFiles(listed: [ImportCandidate]) throws -> Int? { nil }
}

final class TimeoutResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

enum ImportSourceSupport {
    /// Runs `body` on a background queue with a deadline, so a privacy prompt or a stuck network volume can never
    /// hang the importer.
    static func withTimeout<T: Sendable>(_ seconds: Double, what: String, _ body: @escaping @Sendable () throws -> T) throws -> T {
        let box = TimeoutResultBox<T>()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.result = Result { try body() }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + seconds) == .success, let result = box.result else {
            throw ImportSourceError.timedOut(what)
        }
        return try result.get()
    }

    /// Lists a directory, mapping privacy denials (EPERM/EACCES) to `.accessDenied`.
    static func listDirectory(_ url: URL, what: String) throws -> [URL] {
        try withTimeout(10, what: what) {
            do {
                return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: [])
            } catch let error as NSError {
                let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
                if error.code == NSFileReadNoPermissionError
                    || underlying?.code == Int(EPERM) || underlying?.code == Int(EACCES) {
                    throw ImportSourceError.accessDenied(what)
                }
                if error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError {
                    throw ImportSourceError.notFound(what)
                }
                throw ImportSourceError.unreadable(what)
            }
        }
    }

    static func run(_ executable: String, _ arguments: [String], timeout: Double = 3_600) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ImportSourceError.unreadable((executable as NSString).lastPathComponent)
        }
        return data
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Infers the device's UTC offset from a local wall-clock time and the true UTC instant (whole quarter hours
    /// within ±14 h), e.g. "GMT-0500".
    static func timeZoneIdentifier(localWallClock: Date, utc: Date) -> String? {
        let delta = localWallClock.timeIntervalSince(utc)
        let quarters = (delta / 900).rounded()
        guard abs(delta - quarters * 900) <= 30, abs(quarters) <= 56 else { return nil }
        let minutes = Int(quarters) * 15
        let sign = minutes < 0 ? "-" : "+"
        return String(format: "GMT%@%02d%02d", sign, abs(minutes) / 60, abs(minutes) % 60)
    }
}

// MARK: - Just Press Record

/// Just Press Record archives: a `.zip` of `YYYY-MM-DD/HH-MM-SS.m4a` folders (as JPR's iCloud export makes) or the
/// same layout unpacked. `__MACOSX/` resource forks, `.index` files and anything else are not listed; audio files
/// under any other name are only counted (`unlistedAudioFiles`). A zip is extracted (read-only) into the staging
/// directory once.
public struct JustPressRecordSource: ImportSourceReader {
    public let descriptor: ImportSourceDescriptor
    let stagingDirectory: URL

    public init(path: URL, stagingDirectory: URL) {
        self.descriptor = ImportSourceDescriptor(kind: .justPressRecord, path: path.path)
        self.stagingDirectory = stagingDirectory
    }

    static let pathPattern = #"^(\d{4})-(\d{2})-(\d{2})/(\d{2})-(\d{2})-(\d{2})\.m4a$"#

    public static func isRecordingPath(_ relative: String) -> Bool {
        relative.range(of: pathPattern, options: .regularExpression) != nil && !relative.hasPrefix("__MACOSX")
    }

    /// Directory holding the `YYYY-MM-DD/` folders.
    func contentRoot() throws -> URL {
        let source = URL(fileURLWithPath: descriptor.path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw ImportSourceError.notFound("Just Press Record archive")
        }
        if isDirectory.boolValue { return source }
        // One extraction per archive (keyed by size + modification time) is shared across batches.
        let values = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let key = "\(values?.fileSize ?? 0)-\(Int(values?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
        let destination = stagingDirectory.appendingPathComponent("jpr-\(key)", isDirectory: true)
        let marker = destination.appendingPathComponent(".extracted")
        if FileManager.default.fileExists(atPath: marker.path) { return destination }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        // Only dated recordings are extracted; resource forks and index files never leave the archive.
        _ = try ImportSourceSupport.run("/usr/bin/unzip", [
            "-qq", "-o", source.path,
            "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/[0-9][0-9]-[0-9][0-9]-[0-9][0-9].m4a",
            "-d", destination.path
        ])
        try Data().write(to: marker)
        return destination
    }

    public func candidates() throws -> [ImportCandidate] {
        let root = try contentRoot()
        var results: [ImportCandidate] = []
        let days = try ImportSourceSupport.listDirectory(root, what: "Just Press Record archive")
        for day in days.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let dayName = day.lastPathComponent
            guard dayName.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { continue }
            let files = (try? FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let relative = "\(dayName)/\(file.lastPathComponent)"
                guard Self.isRecordingPath(relative) else { continue }
                results.append(candidate(file: file, relative: relative))
            }
        }
        return results
    }

    /// Audio files the default layout doesn't cover (a renamed recording or day folder, an iCloud conflict copy, a
    /// wrapper folder). Counted from the archive itself, never from an earlier extraction of it.
    public func unlistedAudioFiles(listed: [ImportCandidate]) throws -> Int? {
        let what = "Just Press Record archive"
        let source = URL(fileURLWithPath: descriptor.path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw ImportSourceError.notFound(what)
        }
        var paths: [String] = []
        if isDirectory.boolValue {
            var complete = true
            guard let files = FileManager.default.enumerator(
                at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [.producesRelativePathURLs],
                errorHandler: { _, _ in
                    complete = false
                    return false
                }
            ) else { throw ImportSourceError.unreadable(what) }
            for case let file as URL in files where (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true {
                paths.append(file.relativePath)
            }
            guard complete else { throw ImportSourceError.unreadable(what) }
        } else {
            let names = try ImportSourceSupport.run("/usr/bin/unzip", ["-Z1", source.path])
            paths = String(decoding: names, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        let known = Set(listed.map { "\($0.sourceID).m4a" })
        return paths.filter { Self.isAudioPath($0) && !known.contains($0) }.count
    }

    /// An audio file by its extension; folders, `__MACOSX/` and AppleDouble (`._`) resource forks are not.
    static func isAudioPath(_ relative: String) -> Bool {
        let components = relative.split(separator: "/")
        guard !relative.hasSuffix("/"), !components.contains("__MACOSX"), let name = components.last, !name.hasPrefix("._") else {
            return false
        }
        return UTType(filenameExtension: (relative as NSString).pathExtension)?.conforms(to: .audio) == true
    }

    func candidate(file: URL, relative: String) -> ImportCandidate {
        let sourceID = String(relative.dropLast(4))
        let summary = try? MediaInspector.inspectMP4(file, hashPayload: false)
        let userData = summary?.jprUserData.flatMap(JustPressRecordUserData.parse)

        var dates: [RecordedAtCandidate] = []
        let wallClockAsUTC = Self.folderDate(sourceID, timeZone: TimeZone(identifier: "UTC")!)
        if let mvhd = summary?.creationTime {
            // Just Press Record stamps `mvhd` when it finalizes the file, i.e. at the END of the recording (verified on
            // the real archive: wall-clock folder time − (mvhd − duration) is a whole-hour UTC offset for every file,
            // within 4 s). The start is mvhd − duration; against the folder's wall-clock start it reveals the offset.
            let start = mvhd.addingTimeInterval(-(summary?.movieDurationSeconds ?? 0))
            let zone = wallClockAsUTC.flatMap { ImportSourceSupport.timeZoneIdentifier(localWallClock: $0, utc: start) }
            dates.append(RecordedAtCandidate(date: start, source: .mvhd, timeZoneIdentifier: zone))
        }
        if let folderDate = Self.folderDate(sourceID, timeZone: .current) {
            // Wall-clock time on the recording device, read in this Mac's time zone (a fallback only).
            dates.append(RecordedAtCandidate(date: folderDate, source: .jprFolder, timeZoneIdentifier: TimeZone.current.identifier))
        }

        var transcripts: [ImportTranscriptRef] = []
        if let userData, userData.hasTranscript {
            transcripts.append(ImportTranscriptRef(
                engineID: ImportedTranscriptEngine.engineID(source: .justPressRecord, engine: "apple-speech"),
                segmentCount: Self.segments(from: userData).count
            ))
        }
        let device: CaptureDevice
        switch userData?.recordedOnWatch {
        case true?: device = .appleWatch
        case false?: device = .iPhone
        case nil: device = .unknown
        }
        return ImportCandidate(
            sourceApp: .justPressRecord,
            sourceID: sourceID,
            descriptor: descriptor,
            stagedAudioPath: file.path,
            originalFilename: file.lastPathComponent,
            title: nil,
            captureDevice: device,
            dateCandidates: dates,
            localeIdentifier: userData?.localeIdentifier,
            transcripts: transcripts
        )
    }

    static func folderDate(_ sourceID: String, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd/HH-mm-ss"
        return formatter.date(from: sourceID)
    }

    static func segments(from userData: JustPressRecordUserData) -> [TranscriptSegment] {
        let pieces = userData.words.map {
            TimedTextPiece(
                startMs: Int(($0.startSeconds * 1_000).rounded()),
                endMs: Int((($0.startSeconds + $0.durationSeconds) * 1_000).rounded()),
                text: $0.text
            )
        }
        return TranscriptSegmentBuilder.buildSegments(from: pieces)
    }

    public func transcripts(for candidate: ImportCandidate, recordingID: UUID) throws -> [Transcript] {
        guard let path = candidate.stagedAudioPath,
              let data = try MediaInspector.inspectMP4(URL(fileURLWithPath: path), hashPayload: false).jprUserData,
              let userData = JustPressRecordUserData.parse(data), userData.hasTranscript else {
            return []
        }
        let completedAt = candidate.bestDate ?? Date(timeIntervalSince1970: 0)
        return [Transcript(
            recordingId: recordingID,
            engine: ImportedTranscriptEngine.engineID(source: .justPressRecord, engine: "apple-speech"),
            model: "apple-speech",
            localeIdentifier: userData.localeIdentifier ?? "en_US",
            completedAt: completedAt,
            segments: Self.segments(from: userData),
            provenance: TranscriptProvenance(
                importedFrom: .justPressRecord,
                originalEngine: "Apple Speech",
                originalModel: nil,
                quality: .silver
            )
        )]
    }
}

// MARK: - Afterword library (read-only)

/// The target Afterword library, read-only: its recordings take part in dedupe (and win every cluster they are in)
/// but are never re-imported or modified by planning.
public struct AfterwordLibrarySource: ImportSourceReader {
    public let descriptor: ImportSourceDescriptor

    public init(libraryRoot: URL) {
        self.descriptor = ImportSourceDescriptor(kind: .afterwordLibrary, path: libraryRoot.path)
    }

    public func candidates() throws -> [ImportCandidate] {
        let layout = RecordingStoreLayout(rootURL: URL(fileURLWithPath: descriptor.path))
        let fm = FileManager.default
        guard fm.fileExists(atPath: layout.recordingsDirectoryURL.path) else { return [] }
        let decoder = AfterwordJSONCoding.makeDecoder()
        var results: [ImportCandidate] = []
        for entry in (try? fm.contentsOfDirectory(atPath: layout.recordingsDirectoryURL.path)) ?? [] {
            guard let id = UUID(uuidString: entry),
                  let data = try? Data(contentsOf: layout.manifestURL(for: id)),
                  let manifest = try? decoder.decode(RecordingManifest.self, from: data),
                  manifest.id == id, manifest.isLive else { continue }
            let audio = manifest.hasSafeAudioFilename ? layout.audioURL(for: id, filename: manifest.audioFilename) : nil
            let hasAudio = audio.map { fm.fileExists(atPath: $0.path) } ?? false
            var candidate = ImportCandidate(
                sourceApp: manifest.originApp,
                via: manifest.origin?.via,
                sourceID: id.uuidString.lowercased(),
                sourceKey: "library:\(id.uuidString.lowercased())",
                descriptor: descriptor,
                stagedAudioPath: hasAudio ? audio?.path : nil,
                originalFilename: nil,
                title: manifest.title,
                captureDevice: manifest.captureDevice,
                dateCandidates: [RecordedAtCandidate(date: manifest.createdAt, source: manifest.recordedAt?.source ?? .capture)],
                localeIdentifier: manifest.localeIdentifier,
                existingRecordingID: id
            )
            candidate.fileSHA256 = manifest.audioSHA256
            candidate.byteCount = manifest.audioByteCount
            candidate.durationMs = manifest.durationMs
            results.append(candidate)
        }
        return results.sorted { $0.sourceKey < $1.sourceKey }
    }

    public func transcripts(for candidate: ImportCandidate, recordingID: UUID) throws -> [Transcript] {
        []
    }
}
#endif
