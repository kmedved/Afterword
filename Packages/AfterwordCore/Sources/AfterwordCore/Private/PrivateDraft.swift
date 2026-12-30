#if canImport(AVFoundation)
import AVFoundation
import CryptoKit
import Foundation

/// A recording as it is made straight into the Private section. It is never on the disk in the clear, and never only there
/// until it is stopped: each piece of sound is sealed by itself and added to the end of the file as it comes, so what was
/// written opens however Afterword ends (Invariant 1).
///
///     Private/InProgress/<recording ID>/recording.sealed
///     magic "AWPD" · version · 3 zero bytes · key ID (8) · salt (32) · chunks
///
/// A chunk is its size (4), what is sealed, and the tag. Its number is its nonce, and it is bound to that number, the header
/// and the recording's ID. The key is this one file's own (`PrivateKey.newFileKey`), so no nonce is ever used twice with it,
/// and it is all of the key that recording needs: the section can lock meanwhile.
enum PrivateDraftFormat {
    static let filename = "recording.sealed"
    static let magic = Data("AWPD".utf8)
    static let version: UInt8 = 1
    static let headerSize = 48
    static let tagSize = 16
    /// More than ten seconds of sound. One buffer from a microphone is a fraction of a second.
    static let maximumChunkSize = 1 << 16
    static let keyPurpose = "Afterword private draft"

    /// The first byte of what a chunk holds.
    enum Chunk: UInt8 {
        /// The first chunk: `PrivateDraftDetails`, as JSON.
        case details = 0
        /// Whole ADTS packets.
        case audio = 1
        /// The last one, if there is one: why the recording ended.
        case end = 2
    }

    static func seal(_ chunk: Chunk, _ data: Data, number: UInt64, _ key: SymmetricKey, _ context: Data) throws -> Data {
        let plain = Data([chunk.rawValue]) + data
        guard plain.count <= maximumChunkSize else { throw CocoaError(.fileWriteUnknown) }
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce(number), authenticating: context + Data(bigEndian: number))
        return Data(bigEndian: UInt32(plain.count)) + box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, number: UInt64, _ key: SymmetricKey, _ context: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(nonce: nonce(number), ciphertext: sealed.dropLast(tagSize), tag: sealed.suffix(tagSize))
        return try AES.GCM.open(box, using: key, authenticating: context + Data(bigEndian: number))
    }

    private static func nonce(_ number: UInt64) throws -> AES.GCM.Nonce { try AES.GCM.Nonce(data: Data(count: 4) + Data(bigEndian: number)) }

    static func context(header: Data, id: UUID) -> Data { header + withUnsafeBytes(of: id.uuid) { Data($0) } }
}

/// What a recording says about itself from its first moment, so one that was cut off still has it.
public struct PrivateDraftDetails: Codable, Sendable, Equatable {
    public let createdAt: Date
    public let sourceDevice: SourceDevice
    public let localeIdentifier: String?
    let sampleRate: Double

    public init(createdAt: Date, sourceDevice: SourceDevice, localeIdentifier: String?, audio: AudioCaptureConfiguration = .voiceDefault) {
        (self.createdAt, self.sourceDevice, self.localeIdentifier) = (createdAt, sourceDevice, localeIdentifier)
        sampleRate = audio.sampleRateHz
    }
}

/// Writes one. Everything but `init` belongs on one queue at a time.
public final class PrivateDraftWriter: @unchecked Sendable {
    /// The file's name in `PrivateStores.draftFolder`.
    public static let filename = PrivateDraftFormat.filename

    /// What `write` takes.
    public var processingFormat: AVAudioFormat { encoder.processingFormat }

    private let encoder: ADTSEncoder
    private let file: FileHandle
    private let key: SymmetricKey
    private let context: Data
    private var number: UInt64 = 0
    /// Where the last whole chunk ends.
    private var end = 0
    /// Chunks the disk didn't take, already sealed: a chunk's number is never used for another.
    private var unwritten = Data()
    private var isTorn = false

    /// Makes the file at `url`, with what is known already in it.
    init(_ id: UUID, at url: URL, details: PrivateDraftDetails, audio: AudioCaptureConfiguration, sealedWith privateKey: PrivateKey) throws {
        encoder = try ADTSEncoder(audio)
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        key = privateKey.fileKey(PrivateDraftFormat.keyPurpose, salt: salt)
        let header = PrivateDraftFormat.magic + [PrivateDraftFormat.version, 0, 0, 0] + privateKey.id + salt
        context = PrivateDraftFormat.context(header: header, id: id)
        file = try SealedFile.newFile(url)
        unwritten = header
        try append(.details, AfterwordJSONCoding.makeEncoder().encode(details))
    }

    public func write(from buffer: AVAudioPCMBuffer) throws {
        let packets = try encoder.encode(buffer)
        if !packets.isEmpty { try append(.audio, packets) }
    }

    /// No more sound comes. Writes what the encoder still held.
    public func close() {
        guard let packets = try? encoder.finish(), !packets.isEmpty else { return }
        try? append(.audio, packets)
    }

    /// The recording is over, and why. One without this was cut off.
    public func finish(_ reason: RecordingEndReason) throws {
        try append(.end, Data(reason.rawValue.utf8))
        try file.synchronize()
        try file.close()
    }

    private func append(_ chunk: PrivateDraftFormat.Chunk, _ data: Data) throws {
        unwritten += try PrivateDraftFormat.seal(chunk, data, number: number, key, context)
        number += 1
        if isTorn {
            try file.truncate(atOffset: UInt64(end))
            isTorn = false
        }
        do {
            try file.write(contentsOf: unwritten)
        } catch {
            // Part of it may be there. Nothing after that could be read.
            isTorn = true
            throw error
        }
        end += unwritten.count
        unwritten = Data()
    }
}

/// One that is finished, or was cut off: everything in it up to where it ends, checked.
public struct PrivateDraft: Sendable {
    let id: UUID
    let details: PrivateDraftDetails
    let endReason: RecordingEndReason
    let byteCount: Int64
    let sha256: String
    let durationMs: Int
    /// Something in the middle of it doesn't open, and there is more after that.
    let isDamaged: Bool
    private let url: URL
    private let keys: PrivateKeyRing

    /// Nil when nothing was recorded in it. Throws when it can't be read (yet), or is damaged before any sound.
    init?(_ id: UUID, at url: URL, with keys: PrivateKeyRing) throws {
        (self.id, self.url, self.keys) = (id, url, keys)
        guard FileManager.default.fileExists(atPath: url.path),
              try StoreFiles.plainByteCount(at: url) > PrivateDraftFormat.headerSize else { return nil }
        let chunks = try Chunks(id, at: url, keys)
        guard let first = try chunks.next(), first.chunk == .details else {
            if chunks.isDamaged { throw SealedFileError.damaged }
            return nil
        }
        details = try AfterwordJSONCoding.makeDecoder().decode(PrivateDraftDetails.self, from: first.data)

        var (bytes, packets, hasher, reason) = (0, 0, SHA256(), RecordingEndReason.recovered)
        while let (chunk, data) = try chunks.next() {
            switch chunk {
            case .audio:
                guard let count = ADTSEncoder.packetCount(in: data) else { throw SealedFileError.damaged }
                bytes += data.count
                packets += count
                hasher.update(data: data)
            case .end: reason = RecordingEndReason(rawValue: String(decoding: data, as: UTF8.self)) ?? .recovered
            case .details: throw SealedFileError.damaged
            }
        }
        guard !CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: Int64(bytes), knownWrittenFrames: nil) else {
            if chunks.isDamaged { throw SealedFileError.damaged }
            return nil
        }
        (byteCount, endReason) = (Int64(bytes), reason)
        sha256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        durationMs = Int((Double(packets * ADTSEncoder.framesPerPacket) / details.sampleRate * 1_000).rounded())
        isDamaged = chunks.isDamaged
    }

    var manifest: RecordingManifest {
        RecordingManifest(
            id: id, createdAt: details.createdAt, sourceDevice: details.sourceDevice, audioFilename: AudioCaptureConfiguration.adtsAACFilename,
            durationMs: durationMs, audioByteCount: byteCount, audioSHA256: sha256, localeIdentifier: details.localeIdentifier, endReason: endReason
        )
    }

    /// Seals its audio as a file like any other of the section's, without ever holding more than a piece of it.
    func seal(to destination: URL, path: String) throws {
        let chunks = try Chunks(id, at: url, keys)
        var held = Data()
        try SealedFile.seal(size: UInt64(byteCount), to: destination, path: path, with: keys.sealing) { size in
            while held.count < size, let (chunk, data) = try chunks.next() {
                if chunk == .audio { held += data }
            }
            defer { held = Data(held.dropFirst(size)) }
            return Data(held.prefix(size))
        }
    }

    /// The chunks of one, in order, up to the first that isn't whole.
    private final class Chunks {
        private let file: FileHandle
        private let key: SymmetricKey
        private let context: Data
        private var number: UInt64 = 0
        /// How much is left after the last whole chunk.
        private var rest: Int
        /// A whole chunk didn't open, or can't have had the size it says.
        private var isBroken = false

        /// Asked once there is no next one: whether that is more than where it was cut off. A chunk that was being written when
        /// Afterword was killed isn't whole, and is shorter than this.
        var isDamaged: Bool { isBroken || rest > PrivateDraftFormat.maximumChunkSize + 4 + PrivateDraftFormat.tagSize }

        init(_ id: UUID, at url: URL, _ keys: PrivateKeyRing) throws {
            rest = Int(try StoreFiles.plainByteCount(at: url)) - PrivateDraftFormat.headerSize
            file = try FileHandle(forReadingFrom: url)
            let header = Data(try file.read(upToCount: PrivateDraftFormat.headerSize) ?? Data())
            guard header.count == PrivateDraftFormat.headerSize, header.starts(with: PrivateDraftFormat.magic),
                  header[4] == PrivateDraftFormat.version else { throw SealedFileError.unreadableFormat }
            key = try keys.find(header[8..<16]).fileKey(PrivateDraftFormat.keyPurpose, salt: Data(header.suffix(32)))
            context = PrivateDraftFormat.context(header: header, id: id)
        }

        deinit { try? file.close() }

        func next() throws -> (chunk: PrivateDraftFormat.Chunk, data: Data)? {
            try autoreleasepool {
                guard let start = try file.read(upToCount: 4), start.count == 4 else { return nil }
                let size = Int(start.bigEndian(UInt32.self, at: 0)) + PrivateDraftFormat.tagSize
                guard size <= PrivateDraftFormat.maximumChunkSize + PrivateDraftFormat.tagSize else {
                    isBroken = true
                    return nil
                }
                guard let sealed = try file.read(upToCount: size), sealed.count == size else { return nil }
                guard let plain = try? PrivateDraftFormat.open(sealed, number: number, key, context), let kind = plain.first else {
                    isBroken = true
                    return nil
                }
                guard let chunk = PrivateDraftFormat.Chunk(rawValue: kind) else { throw SealedFileError.unreadableFormat }
                number += 1
                rest -= 4 + size
                return (chunk, Data(plain.dropFirst()))
            }
        }
    }
}

// MARK: - In the section

extension PrivateStores {
    private var drafts: URL { replica.rootURL.appendingPathComponent("InProgress", isDirectory: true) }

    /// Where a recording that is being made is, in a folder of its own.
    public func draftFolder(for id: UUID) -> URL { drafts.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// Begins one. Its writer goes on when the section locks.
    public func makeDraft(_ id: UUID, details: PrivateDraftDetails, audio: AudioCaptureConfiguration = .voiceDefault) throws -> PrivateDraftWriter {
        let folder = draftFolder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try PrivateDraftWriter(
            id, at: folder.appendingPathComponent(PrivateDraftFormat.filename), details: details, audio: audio, sealedWith: keys.sealing
        )
    }

    /// Every one there is, those still being recorded too.
    public func draftIDs() -> [UUID] {
        ((try? FileManager.default.contentsOfDirectory(atPath: drafts.path)) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// Puts what was recorded straight into the section among its recordings, whether it was stopped or cut off. None of
    /// `ids` may still be recorded. A draft goes only when its recording is there. One that can't be read stays for the next
    /// time, and one that is damaged is kept beside them.
    public func takeInDrafts(_ ids: [UUID]) async -> (saved: [UUID], problems: [any Error]) {
        var (saved, problems): ([UUID], [any Error]) = ([], [])
        for id in ids {
            let folder = draftFolder(for: id)
            func setAside() throws { try FileManager.default.moveItem(at: folder, to: drafts.appendingPathComponent("\(id.uuidString).damaged")) }
            do {
                let draft = try PrivateDraft(id, at: folder.appendingPathComponent(PrivateDraftFormat.filename), with: keys)
                // It may be there already, and renamed or deleted since, if Afterword stopped before the draft was gone.
                if let draft, try await recordings.manifestState(id: id) == nil {
                    _ = try await recordings.saveRecording(from: draft)
                    saved.append(id)
                }
                if draft?.isDamaged == true { try setAside() } else { try FileManager.default.removeItem(at: folder) }
            } catch {
                if case SealedFileError.damaged = error { try? setAside() }
                problems.append(error)
            }
        }
        return (saved, problems)
    }
}
#endif
