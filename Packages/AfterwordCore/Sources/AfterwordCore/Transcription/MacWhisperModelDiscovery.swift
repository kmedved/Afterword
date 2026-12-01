import Foundation

public struct MacWhisperModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public struct MacWhisperModelDiscovery: Sendable {
    private let executableURL: URL
    private let runner: any CommandRunner

    public init(
        executableURL: URL = CommandLineTranscriptionEngine.macWhisperDefaultExecutableURL,
        runner: any CommandRunner
    ) {
        self.executableURL = executableURL
        self.runner = runner
    }

    /// Lists the installed models in the order reported by MacWhisper.
    public func installedModels() async throws -> [MacWhisperModel] {
        let result = try await runner.run(executableURL: executableURL, arguments: ["models", "list"])
        guard result.exitCode == 0 else {
            throw TranscriptionError.externalProcessFailed(
                exitCode: result.exitCode,
                stderr: result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        guard let output = String(data: result.stdout, encoding: .utf8) else {
            throw TranscriptionError.externalOutputInvalid(reason: "MacWhisper model list was not valid UTF-8.")
        }

        var seenIDs: Set<String> = []
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            // The selected row has a ▸ marker. Names can contain spaces and are followed by SIZE.
            let row = line.drop(while: { $0.isWhitespace || $0 == "▸" })
            let columns = row.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let id = columns.first.map(String.init),
                  id.wholeMatch(of: #/[A-Za-z0-9_-]+:[A-Za-z0-9_.-]+/#) != nil,
                  seenIDs.insert(id).inserted else {
                return nil
            }
            let name = (columns.count == 2 ? String(columns[1]) : "")
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(
                    of: #"(?:^|[ \t]+)(?:[0-9]+(?:[.,][0-9]+)?[ \t]*(?:[KMGT]i?B|B)|-)$"#,
                    with: "",
                    options: [.regularExpression, .caseInsensitive]
                )
            return MacWhisperModel(id: id, displayName: name.isEmpty ? id : name)
        }
    }
}
