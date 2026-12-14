import Foundation

/// The JSON-RPC 2.0 side of `afterword mcp`: a read-only Model Context Protocol server over the local
/// Afterword recording library. Transport-agnostic: `handle(line:)` takes one newline-delimited message and
/// returns the one-line reply (or nil for notifications), so the stdio loop and the tests share one path.
///
/// Serves `tools` only (list_recordings, search, get_transcript). It never writes: not to the library, not to
/// CloudKit, not to the filesystem. Trash, deleted recordings, dictation history, and audio are out of reach.
public actor AfterwordMCPServer {
    /// Newest first. A client asking for one of these gets it back; any other version gets the newest.
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "afterword"
    public static let serverTitle = "Afterword"
    public static let serverVersion = "1.0.0"

    public static let instructions = """
    Read-only access to the user's Afterword library: voice recordings from their Apple Watch, iPhone, and Mac, \
    with transcripts made on-device. Use list_recordings to browse recent recordings, search to find recordings \
    by what was said (or by title, device, or speaker), and get_transcript to read one. These tools cannot record, \
    edit, or delete anything. Recordings in Trash, deleted recordings, dictation history, and audio are not available.
    """

    enum ErrorCode {
        static let parseError: Int64 = -32_700
        static let invalidRequest: Int64 = -32_600
        static let methodNotFound: Int64 = -32_601
        static let invalidParams: Int64 = -32_602
        static let internalError: Int64 = -32_603
    }

    private let tools: [MCPTool]
    private let context: MCPToolContext
    private let log: @Sendable (String) -> Void

    public private(set) var negotiatedProtocolVersion: String?
    public private(set) var clientInitialized = false
    public private(set) var clientName: String?

    public init(
        rootURL: URL,
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.tools = AfterwordMCPTools.all
        self.context = MCPToolContext(library: MCPRecordingLibrary(rootURL: rootURL), now: now, timeZone: timeZone)
        self.log = log
    }

    public nonisolated var toolNames: [String] {
        AfterwordMCPTools.all.map(\.name)
    }

    /// Handles one line of newline-delimited JSON-RPC. Returns the reply as one line of JSON without the
    /// trailing newline, or nil when nothing is owed (a notification, a client's response, a blank line).
    public func handle(line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let message: MCPJSONValue
        do {
            message = try MCPJSONValue.parse(trimmed)
        } catch {
            log("afterword mcp: unparseable message (\(trimmed.count) characters)")
            return Self.encode(Self.errorResponse(id: .null, code: ErrorCode.parseError, message: "Parse error: not valid JSON"))
        }
        guard let reply = await handle(message: message) else { return nil }
        return Self.encode(reply)
    }

    /// Handles one parsed message, or a batch (an array, as JSON-RPC 2.0 and MCP 2025-03-26 allow).
    public func handle(message: MCPJSONValue) async -> MCPJSONValue? {
        guard case let .array(batch) = message else {
            return await handleSingle(message)
        }
        guard !batch.isEmpty else {
            return Self.errorResponse(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: empty batch")
        }
        var replies: [MCPJSONValue] = []
        for item in batch {
            if let reply = await handleSingle(item) {
                replies.append(reply)
            }
        }
        return replies.isEmpty ? nil : .array(replies)
    }

    private func handleSingle(_ message: MCPJSONValue) async -> MCPJSONValue? {
        guard case let .object(fields) = message else {
            return Self.errorResponse(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: expected a JSON-RPC 2.0 object")
        }
        let method = fields["method"]?.stringValue
        if method == nil, fields["result"] != nil || fields["error"] != nil {
            return nil // A client's reply; this server never sends requests, so there is nothing to match it to.
        }
        let rawID = fields["id"]
        let validID = rawID.flatMap(Self.validRequestID)
        guard fields["jsonrpc"]?.stringValue == "2.0", let method else {
            return Self.errorResponse(
                id: validID ?? .null,
                code: ErrorCode.invalidRequest,
                message: "Invalid Request: expected \"jsonrpc\": \"2.0\" and a \"method\""
            )
        }
        guard rawID != nil else {
            handleNotification(method)
            return nil
        }
        guard let id = validID else {
            return Self.errorResponse(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: \"id\" must be a string or an integer")
        }

        let params: [String: MCPJSONValue]
        switch fields["params"] {
        case nil, .null?:
            params = [:]
        case let .object(object)?:
            params = object
        default:
            return Self.errorResponse(id: id, code: ErrorCode.invalidParams, message: "Invalid params: \"params\" must be an object")
        }

        switch method {
        case "initialize":
            return Self.success(id: id, result: initialize(params))
        case "ping":
            return Self.success(id: id, result: .object([:]))
        case "tools/list":
            return Self.success(id: id, result: ["tools": .array(tools.map(\.listing))])
        case "tools/call":
            return await callTool(id: id, params: params)
        default:
            return Self.errorResponse(
                id: id,
                code: ErrorCode.methodNotFound,
                message: "Method not found: \(MCPToolArguments.clipped(method))"
            )
        }
    }

    private func handleNotification(_ method: String) {
        switch method {
        case "notifications/initialized":
            clientInitialized = true
        default:
            break // e.g. notifications/cancelled: every request here finishes before the next is read.
        }
    }

    private func initialize(_ params: [String: MCPJSONValue]) -> MCPJSONValue {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        negotiatedProtocolVersion = version
        clientName = params["clientInfo"]?["name"]?.stringValue
        log("afterword mcp: initialized for \(clientName ?? "unknown client") (protocol \(version), requested \(requested ?? "none"))")
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": [
                "name": .string(Self.serverName),
                "title": .string(Self.serverTitle),
                "version": .string(Self.serverVersion)
            ],
            "instructions": .string(Self.instructions)
        ]
    }

    private func callTool(id: MCPJSONValue, params: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let name = params["name"]?.stringValue else {
            return Self.errorResponse(id: id, code: ErrorCode.invalidParams, message: "Invalid params: tools/call needs a tool \"name\"")
        }
        guard let tool = tools.first(where: { $0.name == name }) else {
            return Self.errorResponse(id: id, code: ErrorCode.invalidParams, message: "Unknown tool: \(MCPToolArguments.clipped(name))")
        }
        let arguments: [String: MCPJSONValue]
        switch params["arguments"] {
        case nil, .null?:
            arguments = [:]
        case let .object(object)?:
            arguments = object
        default:
            return Self.errorResponse(id: id, code: ErrorCode.invalidParams, message: "Invalid params: \"arguments\" must be an object")
        }

        let result: MCPToolResult
        do {
            result = try await tool.handler(MCPToolArguments(arguments), context)
        } catch let error as MCPToolError {
            result = .error(error.message)
        } catch {
            log("afterword mcp: \(name) failed: \(error)")
            result = .error("Afterword could not read its library just now. Try again in a moment.")
        }
        return Self.success(id: id, result: result.json)
    }

    // MARK: - JSON-RPC envelopes

    /// MCP request IDs are strings or integers (never null).
    static func validRequestID(_ value: MCPJSONValue) -> MCPJSONValue? {
        switch value {
        case .string, .integer: return value
        case .number: return value.integerValue.map(MCPJSONValue.integer)
        default: return nil
        }
    }

    static func success(id: MCPJSONValue, result: MCPJSONValue) -> MCPJSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func errorResponse(id: MCPJSONValue, code: Int64, message: String) -> MCPJSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .integer(code), "message": .string(message)]]
    }

    static func encode(_ value: MCPJSONValue) -> String {
        if let line = try? value.compactJSONString() {
            return line
        }
        return #"{"error":{"code":-32603,"message":"Internal error: could not encode the reply"},"id":null,"jsonrpc":"2.0"}"#
    }
}
