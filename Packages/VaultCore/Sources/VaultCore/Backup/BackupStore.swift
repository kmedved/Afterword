// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Where backup files live: a folder (automatic backups) or a single archive file.
protocol BackupStore: Sendable {
    func readHeader() throws(VaultError) -> BackupHeader?
    func generations() throws(VaultError) -> [UInt64]
    func readManifest(_ generation: UInt64) throws(VaultError) -> Data
    func objectIDs() throws(VaultError) -> Set<UUID>
    func readObject(_ id: UUID) throws(VaultError) -> Data
    /// Attachment files present (including evicted ones).
    func blobIDs() throws(VaultError) -> Set<UUID>
    /// Opens an attachment file for reading in pieces.
    func openBlob(_ id: UUID) throws(VaultError) -> BlobSource
}

/// An attachment file being read in pieces, from a file or from memory.
final class BlobSource {
    private var handle: FileHandle?
    private let data: Data?
    private var offset: Int
    private var remaining: Int64

    init(handle: FileHandle, length: Int64) {
        self.handle = handle
        self.data = nil
        self.offset = 0
        self.remaining = length
    }

    init(data: Data) {
        self.handle = nil
        self.data = data
        self.offset = data.startIndex
        self.remaining = Int64(data.count)
    }

    /// Up to `count` bytes; empty at the end.
    func read(_ count: Int) throws -> Data {
        let wanted = Int(min(Int64(count), remaining))
        guard wanted > 0 else { return Data() }
        let piece: Data
        if let data {
            piece = data.subdata(in: offset ..< offset + wanted)
            offset += wanted
        } else {
            piece = try handle?.read(upToCount: wanted) ?? Data()
            guard !piece.isEmpty else { throw VaultError.corrupted("attachment file ended early") }
        }
        remaining -= Int64(piece.count)
        return piece
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    deinit { close() }
}

/// Folder layout:
///
///     darko-backup.json                 plaintext header
///     manifests/<generation>.manifest   generation as 20 zero-padded digits
///     objects/<object id>.object        32 lowercase hex digits
///
/// Object files never change once written. Every file is written to a
/// temporary name and renamed, so readers never see a partial file.
struct DirectoryBackupStore: BackupStore {
    static let headerFileName = "darko-backup.json"
    let root: URL
    /// Readers coordinate each file read so file providers such as iCloud
    /// Drive download evicted files first. The writer already holds one
    /// coordinated write on the whole folder, so it reads directly; an evicted
    /// object it can't read is simply written again.
    var coordinatedReads = false

    var headerURL: URL { root.appendingPathComponent(Self.headerFileName) }
    var manifestsURL: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    var objectsURL: URL { root.appendingPathComponent("objects", isDirectory: true) }
    var blobsURL: URL { root.appendingPathComponent("blobs", isDirectory: true) }

    func blobURL(_ id: UUID) -> URL {
        blobsURL.appendingPathComponent(id.data.hexString + ".blob")
    }

    func manifestURL(_ generation: UInt64) -> URL {
        manifestsURL.appendingPathComponent(String(format: "%020llu.manifest", generation))
    }

    func objectURL(_ id: UUID) -> URL {
        objectsURL.appendingPathComponent(id.data.hexString + ".object")
    }

    func prepareDirectories() throws(VaultError) {
        do {
            try FileManager.default.createDirectory(at: manifestsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: objectsURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: blobsURL, withIntermediateDirectories: true)
        } catch {
            throw .io("could not create backup folders: \(error.localizedDescription)")
        }
        // Temporary manifest files left by an interrupted run, older than a day.
        // Also attachment copies an interrupted run left half-written.
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for folder in [manifestsURL, blobsURL] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".tmp") {
                let url = folder.appendingPathComponent(name)
                if let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, modified < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    func readHeader() throws(VaultError) -> BackupHeader? {
        // An evicted header exists only as an iCloud placeholder; a
        // coordinated read downloads it.
        guard FileManager.default.fileExists(atPath: headerURL.path)
            || FileManager.default.fileExists(atPath: Self.placeholderURL(for: headerURL).path) else { return nil }
        return try BackupHeader.decode(try read(headerURL))
    }

    func writeHeader(_ header: BackupHeader) throws(VaultError) {
        try write(header.encoded(), to: headerURL)
    }

    func generations() throws(VaultError) -> [UInt64] {
        try list(manifestsURL, suffix: ".manifest").compactMap { UInt64($0) }.sorted()
    }

    func readManifest(_ generation: UInt64) throws(VaultError) -> Data {
        try read(manifestURL(generation))
    }

    func writeManifest(_ generation: UInt64, _ data: Data) throws(VaultError) {
        try write(data, to: manifestURL(generation))
    }

    /// Writes a manifest only if no file for that generation exists yet, so two
    /// devices writing to one folder can't silently replace each other's
    /// generation. Returns false if the generation is taken.
    func writeManifestIfAbsent(_ generation: UInt64, _ data: Data) throws(VaultError) -> Bool {
        let destination = manifestURL(generation)
        // A generation another device wrote may only be here as an iCloud placeholder.
        if FileManager.default.fileExists(atPath: Self.placeholderURL(for: destination).path) { return false }
        let temporary = manifestsURL.appendingPathComponent(".\(UUID().uuidString).tmp")
        try write(data, to: temporary)
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if FileManager.default.fileExists(atPath: destination.path) { return false }
            throw .io("could not write \(destination.lastPathComponent): \(error.localizedDescription)")
        }
    }

    func objectModificationDate(_ id: UUID) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: objectURL(id).path))?[.modificationDate] as? Date
    }

    func deleteManifest(_ generation: UInt64) throws(VaultError) {
        try remove(manifestURL(generation))
    }

    func objectIDs() throws(VaultError) -> Set<UUID> {
        Set(try list(objectsURL, suffix: ".object").compactMap { Data(hexString: $0).flatMap(UUID.init(data:)) })
    }

    func readObject(_ id: UUID) throws(VaultError) -> Data {
        try read(objectURL(id))
    }

    func writeObject(_ id: UUID, _ data: Data) throws(VaultError) {
        try write(data, to: objectURL(id))
    }

    func deleteObject(_ id: UUID) throws(VaultError) {
        try remove(objectURL(id))
    }

    func blobIDs() throws(VaultError) -> Set<UUID> {
        Set(try list(blobsURL, suffix: ".blob").compactMap { Data(hexString: $0).flatMap(UUID.init(data:)) })
    }

    /// True if only iCloud Drive's placeholder for the file is here.
    func isBlobEvicted(_ id: UUID) -> Bool {
        !FileManager.default.fileExists(atPath: blobURL(id).path)
            && FileManager.default.fileExists(atPath: Self.placeholderURL(for: blobURL(id)).path)
    }

    func blobModificationDate(_ id: UUID) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: blobURL(id).path))?[.modificationDate] as? Date
    }

    func deleteBlob(_ id: UUID) throws(VaultError) {
        try remove(blobURL(id))
    }

    /// With coordinated reads, a file provider downloads an evicted file first.
    func openBlob(_ id: UUID) throws(VaultError) -> BlobSource {
        let url = blobURL(id)
        if coordinatedReads { try coordinatedDownload(url) }
        do {
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return BlobSource(handle: try FileHandle(forReadingFrom: url), length: size)
        } catch {
            throw .io("could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func read(_ url: URL) throws(VaultError) -> Data {
        if coordinatedReads { return try coordinatedRead(url) }
        do { return try Data(contentsOf: url) } catch {
            throw .io("could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func write(_ data: Data, to url: URL) throws(VaultError) {
        do { try data.write(to: url, options: [.atomic]) } catch {
            throw .io("could not write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func remove(_ url: URL) throws(VaultError) {
        // An evicted file exists only as its iCloud placeholder; delete that too.
        try? FileManager.default.removeItem(at: Self.placeholderURL(for: url))
        do { try FileManager.default.removeItem(at: url) } catch {
            if (error as NSError).code == NSFileNoSuchFileError { return }
            throw .io("could not delete \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func list(_ directory: URL, suffix: String) throws(VaultError) -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).map(Self.realName))
                .filter { $0.hasSuffix(suffix) }
                .map { String($0.dropLast(suffix.count)) }
        } catch {
            throw .io("could not list \(directory.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

/// Single-file archive, holding exactly one generation:
///
///     "DARKOARC" || u8 version (1)
///     || u32be header_len   || header JSON
///     || u64be generation   || u32be manifest_len || sealed manifest
///     || u32be object_count || (object_id (16) || u32be len || sealed object)*
extension DirectoryBackupStore {
    /// iCloud Drive replaces evicted files with placeholders named
    /// ".<name>.icloud". List them under their real name.
    static func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    static func realName(_ name: String) -> String {
        if name.hasPrefix("."), name.hasSuffix(".icloud") {
            return String(name.dropFirst().dropLast(".icloud".count))
        }
        return name
    }
}

/// Asks NSFileCoordinator for read access, which makes a file provider such
/// as iCloud Drive download an evicted file, so it can then be read in pieces.
func coordinatedDownload(_ url: URL) throws(VaultError) {
    var coordinationError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { _ in }
    if let coordinationError {
        throw .io("could not read \(url.lastPathComponent): \(coordinationError.localizedDescription)")
    }
}

/// Reads a file through NSFileCoordinator, which makes file providers
/// download it first if it was evicted.
func coordinatedRead(_ url: URL) throws(VaultError) -> Data {
    var result: Result<Data, VaultError> = .failure(.io("file coordination did not run"))
    var coordinationError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
        do {
            result = .success(try Data(contentsOf: readURL))
        } catch {
            result = .failure(.io("could not read \(url.lastPathComponent): \(error.localizedDescription)"))
        }
    }
    if let coordinationError {
        throw .io("could not read \(url.lastPathComponent): \(coordinationError.localizedDescription)")
    }
    return try result.get()
}

/// Single-file archive, holding exactly one generation (docs/FORMAT.md §12.7):
///
///     "DARKOARC" || u8 version (2; 1 is still read)
///     || u32be header_len   || header JSON
///     || u64be generation   || u32be manifest_len || sealed manifest
///     || u32be object_count || (object_id (16) || u32be len || sealed object)*
///     || u32be blob_count   || (blob_id (16) || u64be len || encrypted file)*     (version 2)
///
/// Everything but the attachment files is small and read into memory.
/// Attachment files are only indexed, and read in pieces when needed.
struct ArchiveBackupStore: BackupStore {
    static let magic = Data("DARKOARC".utf8)
    static let version: UInt8 = 2

    struct Span: Sendable {
        let offset: Int64
        let length: Int64
    }

    enum Source: Sendable {
        case data(Data)
        case file(URL)
    }

    let header: BackupHeader
    let generation: UInt64
    let manifest: Data
    let objects: [UUID: Data]
    let blobs: [UUID: Span]
    let source: Source

    init(data: Data) throws(VaultError) {
        let input = ArchiveInput(data: Data(data))
        try self.init(input: input, source: .data(Data(data)))
    }

    /// Reads an archive file without loading its attachment files.
    init(url: URL) throws(VaultError) {
        let input: ArchiveInput
        do { input = try ArchiveInput(url: url) } catch {
            throw .io("could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        defer { input.close() }
        try self.init(input: input, source: .file(url))
    }

    private init(input: ArchiveInput, source: Source) throws(VaultError) {
        guard try input.take(Self.magic.count) == Self.magic else { throw .unsupportedFormat("not a Darko Notes archive") }
        let version = try input.take(1)[0]
        guard version == 1 || version == 2 else { throw .unsupportedFormat("archive version \(version)") }
        header = try BackupHeader.decode(try input.take(Int(try input.uint32())))
        generation = try input.uint64()
        manifest = try input.take(Int(try input.uint32()))
        let count = try input.uint32()
        var objects = [UUID: Data]()
        for _ in 0 ..< count {
            guard let id = UUID(data: try input.take(16)) else { throw .corrupted("archive object id") }
            objects[id] = try input.take(Int(try input.uint32()))
        }
        var blobs = [UUID: Span]()
        if version >= 2 {
            let blobCount = try input.uint32()
            for _ in 0 ..< blobCount {
                guard let id = UUID(data: try input.take(16)) else { throw .corrupted("archive attachment id") }
                let length = try input.uint64()
                guard length <= UInt64(Int64.max) else { throw .corrupted("archive attachment length") }
                let span = Span(offset: input.offset, length: Int64(length))
                try input.skip(Int64(length))
                guard blobs.updateValue(span, forKey: id) == nil else { throw .corrupted("archive repeats an attachment") }
            }
        }
        guard input.isAtEnd else { throw .corrupted("trailing data in archive") }
        self.objects = objects
        self.blobs = blobs
        self.source = source
    }

    /// Writes an archive piece by piece. `blobs` supplies each attachment
    /// file's bytes in pieces.
    static func write(header: BackupHeader, generation: UInt64, manifest: Data, objects: [(UUID, Data)],
                      blobs: [BlobRecord], blobBytes: (BlobRecord, (Data) throws -> Void) throws -> Void,
                      to sink: (Data) throws -> Void) throws {
        var out = magic
        out.append(version)
        let headerData = header.encoded()
        out.appendBigEndian(UInt32(headerData.count))
        out.append(headerData)
        out.appendBigEndian(generation)
        out.appendBigEndian(UInt32(manifest.count))
        out.append(manifest)
        out.appendBigEndian(UInt32(objects.count))
        for (id, data) in objects {
            out.append(id.data)
            out.appendBigEndian(UInt32(data.count))
            out.append(data)
        }
        out.appendBigEndian(UInt32(blobs.count))
        try sink(out)
        for blob in blobs {
            var prefix = blob.id.data
            prefix.appendBigEndian(UInt64(blob.byteCount))
            try sink(prefix)
            try withoutActuallyEscaping(sink) { escapable in try blobBytes(blob, escapable) }
        }
    }

    func readHeader() throws(VaultError) -> BackupHeader? { header }
    func generations() throws(VaultError) -> [UInt64] { [generation] }

    func readManifest(_ generation: UInt64) throws(VaultError) -> Data {
        guard generation == self.generation else { throw .notFound("generation \(generation)") }
        return manifest
    }

    func objectIDs() throws(VaultError) -> Set<UUID> { Set(objects.keys) }

    func readObject(_ id: UUID) throws(VaultError) -> Data {
        guard let data = objects[id] else { throw .notFound("object \(id)") }
        return data
    }

    func blobIDs() throws(VaultError) -> Set<UUID> { Set(blobs.keys) }

    func openBlob(_ id: UUID) throws(VaultError) -> BlobSource {
        guard let span = blobs[id] else { throw .notFound("attachment \(id)") }
        switch source {
        case .data(let data):
            let start = data.startIndex + Int(span.offset)
            return BlobSource(data: data.subdata(in: start ..< start + Int(span.length)))
        case .file(let url):
            do {
                let handle = try FileHandle(forReadingFrom: url)
                try handle.seek(toOffset: UInt64(span.offset))
                return BlobSource(handle: handle, length: span.length)
            } catch {
                throw .io("could not read \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }
}

/// Reads an archive front to back from memory or a file, tracking the offset.
final class ArchiveInput {
    private var reader: ByteReader?
    private var handle: FileHandle?
    private let length: Int64
    private(set) var offset: Int64 = 0

    init(data: Data) {
        reader = ByteReader(data)
        length = Int64(data.count)
    }

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        length = Int64(try handle!.seekToEnd())
        try handle!.seek(toOffset: 0)
    }

    var isAtEnd: Bool { offset == length }

    func take(_ count: Int) throws(VaultError) -> Data {
        guard count >= 0, length - offset >= Int64(count) else { throw .corrupted("unexpected end of data") }
        let data: Data
        if reader != nil {
            data = try reader!.take(count)
        } else {
            do { data = try handle?.read(upToCount: count) ?? Data() } catch { throw .io("archive read failed") }
            guard data.count == count else { throw .corrupted("unexpected end of data") }
        }
        offset += Int64(count)
        return data
    }

    func skip(_ count: Int64) throws(VaultError) {
        guard count >= 0, length - offset >= count else { throw .corrupted("unexpected end of data") }
        if reader != nil {
            _ = try reader!.take(Int(count))
        } else {
            do { try handle?.seek(toOffset: UInt64(offset + count)) } catch { throw .io("archive read failed") }
        }
        offset += count
    }

    func uint32() throws(VaultError) -> UInt32 { try take(4).readBigEndianUInt32(at: 0) }
    func uint64() throws(VaultError) -> UInt64 { try take(8).readBigEndianUInt64(at: 0) }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var isAtEnd: Bool { offset == data.endIndex }

    mutating func take(_ count: Int) throws(VaultError) -> Data {
        guard count >= 0, data.endIndex - offset >= count else { throw .corrupted("unexpected end of data") }
        defer { offset += count }
        return data.subdata(in: offset ..< offset + count)
    }

    mutating func uint32() throws(VaultError) -> UInt32 { try take(4).readBigEndianUInt32(at: 0) }
    mutating func uint64() throws(VaultError) -> UInt64 { try take(8).readBigEndianUInt64(at: 0) }
}
