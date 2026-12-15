import Foundation

/// One tool `afterword mcp` serves. Every tool is read-only: the registry in `AfterwordMCPTools.all`
/// is the whole surface, and a new tool (e.g. a future `get_summary`) is one more entry there.
struct MCPTool: Sendable {
    typealias Handler = @Sendable (MCPToolArguments, MCPToolContext) async throws -> MCPToolResult

    let name: String
    let title: String
    let description: String
    let inputSchema: MCPJSONValue
    let handler: Handler

    /// The `tools/list` entry. The annotations tell clients the tool only reads local data.
    var listing: MCPJSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": [
                "title": .string(title),
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ]
        ]
    }
}

/// What a tool can reach: the live part of the recording library, and a clock for relative date filters.
struct MCPToolContext: Sendable {
    let library: MCPRecordingLibrary
    let now: @Sendable () -> Date
    let timeZone: TimeZone
}

/// A tool's answer: `content` blocks, plus `isError` for problems the model should see and correct
/// (bad arguments, a missing recording, a missing engine), as the MCP spec asks.
struct MCPToolResult: Sendable, Equatable {
    var content: [MCPJSONValue]
    var isError = false

    static func text(_ blocks: String...) -> MCPToolResult {
        MCPToolResult(content: blocks.map { ["type": "text", "text": .string($0)] })
    }

    static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": .string(message)]], isError: true)
    }

    var json: MCPJSONValue {
        var fields: [String: MCPJSONValue] = ["content": .array(content)]
        if isError {
            fields["isError"] = true
        }
        return .object(fields)
    }
}

/// Thrown by tool handlers; becomes an `isError` result with this message.
struct MCPToolError: Error, Sendable, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Typed, strict access to a `tools/call` `arguments` object. `null` counts as absent; unknown names are refused,
/// so there is no hidden switch (like "include trash") a caller could guess.
struct MCPToolArguments: Sendable {
    let values: [String: MCPJSONValue]

    init(_ values: [String: MCPJSONValue]) {
        self.values = values
    }

    func rejectUnknown(allowed: [String]) throws {
        let unknown = values.keys.filter { !allowed.contains($0) }.sorted()
        guard unknown.isEmpty else {
            let names = unknown.prefix(5).map { "'\(MCPToolArguments.clipped($0))'" }.joined(separator: ", ")
            throw MCPToolError("Unknown argument \(names). Allowed: \(allowed.joined(separator: ", ")).")
        }
    }

    func string(_ key: String, maxLength: Int = 256) throws -> String? {
        guard let value = values[key], !value.isNull else { return nil }
        guard let text = value.stringValue else {
            throw MCPToolError("'\(key)' must be a string.")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxLength else {
            throw MCPToolError("'\(key)' is too long (at most \(maxLength) characters).")
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Accepts JSON integers, whole-number floats, and numeric strings (some clients send `"20"`).
    func integer(_ key: String) throws -> Int? {
        guard let value = values[key], !value.isNull else { return nil }
        if let whole = value.integerValue, let int = Int(exactly: whole) {
            return int
        }
        if let text = value.stringValue, let int = Int(text.trimmingCharacters(in: .whitespaces)) {
            return int
        }
        throw MCPToolError("'\(key)' must be an integer.")
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key], !value.isNull else { return nil }
        if let flag = value.boolValue {
            return flag
        }
        switch value.stringValue?.lowercased() {
        case "true": return true
        case "false": return false
        default: throw MCPToolError("'\(key)' must be true or false.")
        }
    }

    /// Echoes caller-supplied text back in an error without letting it grow the response.
    static func clipped(_ text: String, to limit: Int = 64) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}

/// Read-only access to the recording store for `afterword mcp`. Hands out live recordings only: anything in
/// Trash (`trashedAt`) or deleted (a tombstone, `deletedAt`) is invisible, by ID too. It never writes and
/// never creates a missing library folder, and it reads nothing outside `Recordings/` (so no dictation
/// history, no audio bytes, and no other app data).
struct MCPRecordingLibrary: Sendable {
    let rootURL: URL

    /// Newest first.
    func liveRecordings() async throws -> [StoredRecording] {
        let layout = RecordingStoreLayout(rootURL: rootURL)
        guard FileManager.default.fileExists(atPath: layout.recordingsDirectoryURL.path) else {
            return []
        }
        let repository = FileRecordingRepository(rootURL: rootURL)
        return try await repository.listRecordings(includeTrashed: false, includeTombstones: false)
            .filter(\.manifest.isLive)
    }

    func liveRecording(id: UUID) async -> StoredRecording? {
        let repository = FileRecordingRepository(rootURL: rootURL)
        guard let recording = try? await repository.loadRecording(id: id), recording.manifest.isLive else {
            return nil
        }
        return recording
    }

    /// Resolves a full UUID, a unique UUID prefix (hex digits and hyphens, at least 6), or `latest`, among
    /// live recordings only. A trashed or deleted ID reads exactly like one that never existed.
    func resolve(_ rawID: String) async throws -> StoredRecording {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "latest" {
            guard let latest = try await liveRecordings().first else {
                throw MCPToolError("There are no recordings yet.")
            }
            return latest
        }
        if let uuid = UUID(uuidString: trimmed) {
            guard let recording = await liveRecording(id: uuid) else {
                throw MCPToolError("No recording with ID \(uuid.uuidString).")
            }
            return recording
        }
        let prefix = trimmed.lowercased()
        let allowed = Set("0123456789abcdef-")
        guard prefix.count >= 6, prefix.count <= 36, prefix.allSatisfy({ allowed.contains($0) }) else {
            throw MCPToolError(
                "Invalid recording ID '\(MCPToolArguments.clipped(trimmed))'. Use an `id` from list_recordings or "
                    + "search, a unique ID prefix of at least 6 characters, or \"latest\"."
            )
        }
        let matches = try await liveRecordings().filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }
        guard let first = matches.first else {
            throw MCPToolError("No recording with ID \(prefix).")
        }
        guard matches.count == 1 else {
            let ids = matches.prefix(5).map { $0.id.uuidString }.joined(separator: ", ")
            throw MCPToolError("ID prefix \(prefix) matches \(matches.count) recordings (\(ids)). Use a full ID.")
        }
        return first
    }
}
