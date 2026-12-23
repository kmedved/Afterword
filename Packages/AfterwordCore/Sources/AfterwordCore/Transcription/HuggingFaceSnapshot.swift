import CryptoKit
import Foundation

/// Downloads chosen files of a Hugging Face model repository, pinned to one commit and checked against the size and
/// digest the repository lists for each (never a CDN header after a redirect, which holds a different hash).
public enum HuggingFaceSnapshot {
    private struct Revision: Decodable {
        let sha: String
    }

    private struct File: Decodable {
        struct LFS: Decodable {
            let oid: String
            let size: Int64?
        }
        let type: String
        let path: String
        /// SHA-1 of the Git blob; for an LFS file, of its pointer, not its contents.
        let oid: String?
        let size: Int64?
        let lfs: LFS?

        var isSafePath: Bool {
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
        }
    }

    /// Downloads every file `isWanted` accepts into `folder`, at its path in the repository. Throws before downloading
    /// anything when a `required` file isn't there. `progress` runs from 0 to 1 by bytes.
    /// - Returns: every downloaded file's size, by path.
    @discardableResult
    public static func download(
        _ repo: String,
        into folder: URL,
        required: [String],
        where isWanted: @Sendable (String) -> Bool,
        progress: @Sendable (Double) -> Void
    ) async throws -> [String: Int64] {
        let api = "https://huggingface.co/api/models/\(repo)"
        let commit = try await get(Revision.self, "\(api)", for: repo).sha
        guard commit.count == 40, commit.allSatisfy(\.isHexDigit) else { throw failure("\(repo) has no valid commit.") }
        let files = try await get([File].self, "\(api)/tree/\(commit)?recursive=true", for: repo)
            .filter { $0.type == "file" && $0.isSafePath && isWanted($0.path) }
        if let missing = required.first(where: { path in !files.contains { $0.path == path } }) {
            throw failure("\(missing) is missing from \(repo).")
        }

        let base = URL(string: "https://huggingface.co/\(repo)/resolve/\(commit)")!
        let totalBytes = Double(files.reduce(1) { $0 + ($1.lfs?.size ?? $1.size ?? 0) })
        var sizes: [String: Int64] = [:]
        for file in files {
            try Task.checkCancellation()
            let remote = file.path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
            let (download, response) = try await URLSession.shared.download(from: remote)
            defer { try? FileManager.default.removeItem(at: download) }
            try check(response, "Downloading \(file.path)")
            sizes[file.path] = try verify(download, against: file)

            let destination = folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: download, to: destination)
            progress(Double(sizes.values.reduce(0, +)) / totalBytes)
        }
        return sizes
    }

    private static func get<Value: Decodable>(_ type: Value.Type, _ url: String, for repo: String) async throws -> Value {
        let (data, response) = try await URLSession.shared.data(from: URL(string: url)!)
        try check(response, "Listing \(repo)")
        return try JSONDecoder().decode(type, from: data)
    }

    private static func check(_ response: URLResponse, _ what: String) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw failure("\(what) from Hugging Face failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
    }

    /// The size of `download`, once its size and digest match what the repository lists.
    private static func verify(_ download: URL, against file: File) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: download.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if let expected = file.lfs?.size ?? file.size, size != expected {
            throw failure("\(file.path) is \(size) bytes, expected \(expected).")
        }
        let matches: Bool
        if let lfs = file.lfs {
            matches = try hexDigest(of: download, SHA256()) == lfs.oid.lowercased()
        } else {
            var blob = Insecure.SHA1()
            blob.update(data: Data("blob \(size)\0".utf8))
            matches = try hexDigest(of: download, blob) == file.oid?.lowercased()
        }
        guard matches else { throw failure("\(file.path) didn't match its checksum.") }
        return size
    }

    private static func hexDigest(of file: URL, _ hash: some HashFunction) throws -> String {
        var hash = hash
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func failure(_ reason: String) -> TranscriptionError {
        .failed(reason: reason)
    }
}
