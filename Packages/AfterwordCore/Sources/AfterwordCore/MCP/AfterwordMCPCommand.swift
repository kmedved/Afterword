import Darwin
import Foundation

/// `afterword mcp`: runs `AfterwordMCPServer` over stdio (newline-delimited JSON-RPC on stdin and stdout)
/// until stdin closes. Diagnostics go to stderr only.
public enum AfterwordMCPCommand {
    public static let usageText = """
    afterword mcp — read-only MCP server over the local Afterword library (stdio)

    USAGE:
      afterword mcp [--root PATH]

    Speaks the Model Context Protocol on stdin/stdout for Claude Code, Codex, Claude Desktop, and T3 Code.
    Tools: list_recordings, search, get_transcript. Read-only: Trash, deleted recordings, dictation history,
    and audio are never served. See docs/MCP.md.

    OPTIONS:
      --root PATH   Override Afterword data directory (default: ~/Library/Application Support/Afterword or $AFTERWORD_DATA_DIR)
      -h, --help    Show this help message
    """

    /// Parses `afterword mcp` arguments, then serves until stdin closes. Returns the process exit code.
    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Int32 {
        var rootURL = AfterwordCLI.defaultRootURL(environment: environment)
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "-h", "--help", "help":
                FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
                return 0
            case "--root":
                guard index + 1 < arguments.count else {
                    writeStderr("error: missing value for --root.\n")
                    return 2
                }
                index += 1
                rootURL = URL(fileURLWithPath: (arguments[index] as NSString).expandingTildeInPath, isDirectory: true)
            default:
                writeStderr("error: unknown option '\(arguments[index])' for `afterword mcp`. Run `afterword mcp --help`.\n")
                return 2
            }
            index += 1
        }

        // Replies go to a private copy of stdout; fd 1 then points at stderr, so nothing else in the process
        // (a stray print, a framework log) can ever land in the protocol stream.
        fflush(stdout)
        let protocolFD = dup(STDOUT_FILENO)
        guard protocolFD >= 0, dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
            writeStderr("error: afterword mcp could not set up stdout.\n")
            return 1
        }
        signal(SIGPIPE, SIG_IGN) // a client that hangs up ends the loop through a failed write instead

        let server = AfterwordMCPServer(rootURL: rootURL, log: { writeStderr($0 + "\n") })
        writeStderr("afterword mcp: serving \(rootURL.path) read-only on stdio\n")
        await serve(
            server: server,
            readLine: { Swift.readLine(strippingNewline: true) },
            writeLine: { writeAll(fd: protocolFD, $0 + "\n") }
        )
        close(protocolFD)
        return 0
    }

    /// Reads messages until `readLine` returns nil (EOF), writing each reply as one line. Stops early if a
    /// write fails (the client hung up).
    public static func serve(
        server: AfterwordMCPServer,
        readLine: () -> String?,
        writeLine: (String) -> Bool
    ) async {
        while let line = readLine() {
            guard let reply = await server.handle(line: line) else { continue }
            guard writeLine(reply) else { return }
        }
    }

    static func writeAll(fd: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var written = 0
        while written < bytes.count {
            let result = bytes.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress! + written, buffer.count - written)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return false
            }
            written += result
        }
        return true
    }

    private static func writeStderr(_ text: String) {
        _ = writeAll(fd: STDERR_FILENO, text)
    }
}
