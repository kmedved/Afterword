import Foundation

/// Parses standard timestamped SRT and WebVTT subtitle files into canonical `TranscriptSegment` arrays.
public enum SubtitleTranscriptParser {
    public static func parseSRT(_ content: String) throws -> [TranscriptSegment] {
        try parseCueBlocks(content, isWebVTT: false)
    }

    public static func parseVTT(_ content: String) throws -> [TranscriptSegment] {
        try parseCueBlocks(content, isWebVTT: true)
    }

    /// Parses either SRT or WebVTT based on file extension or header.
    public static func parse(_ content: String, fileExtension: String? = nil) throws -> [TranscriptSegment] {
        let normalizedExt = fileExtension?.lowercased()
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedExt == "vtt" || trimmed.hasPrefix("WEBVTT") {
            return try parseVTT(content)
        }
        return try parseSRT(content)
    }

    private static func parseCueBlocks(_ content: String, isWebVTT: Bool) throws -> [TranscriptSegment] {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Group lines into blocks separated by empty OR whitespace-only lines.
        var blocks: [[String]] = []
        var currentBlock: [String] = []
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !currentBlock.isEmpty {
                    blocks.append(currentBlock)
                    currentBlock = []
                }
            } else {
                currentBlock.append(trimmed)
            }
        }
        if !currentBlock.isEmpty {
            blocks.append(currentBlock)
        }

        var segments: [TranscriptSegment] = []

        for lines in blocks {
            if isWebVTT, isWebVTTNonCueBlock(lines[0]) {
                continue
            }

            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }

            let timingLine = lines[timingIndex]
            let parts = timingLine.components(separatedBy: "-->")
            guard parts.count == 2 else {
                throw TranscriptionError.externalOutputInvalid(reason: "Malformed cue timing line: \(timingLine)")
            }

            let startToken = parts[0].trimmingCharacters(in: .whitespaces)
            // WebVTT cues may include settings after the end timestamp, separated by spaces or tabs.
            let endToken = parts[1]
                .trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .first
                .map(String.init) ?? ""

            guard let startMs = parseTimestampMs(startToken),
                  let endMs = parseTimestampMs(endToken) else {
                throw TranscriptionError.externalOutputInvalid(reason: "Invalid cue timestamps in: \(timingLine)")
            }

            let bodyLines = lines[(timingIndex + 1)...]
            let rawText = bodyLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }

            var (speaker, text) = extractSpeakerIfPresent(from: rawText, isWebVTT: isWebVTT)
            if isWebVTT {
                // Raw `<` only starts markup in WebVTT (literal ones are escaped), so drop remaining tags
                // such as <i> or <c.loud>, then decode the character references.
                text = decodeWebVTTEntities(stripWebVTTTags(text)).trimmingCharacters(in: .whitespaces)
                speaker = speaker.map { decodeWebVTTEntities($0) }
            }
            guard !text.isEmpty else { continue }

            segments.append(
                TranscriptSegment(
                    index: segments.count,
                    startMs: startMs,
                    endMs: endMs,
                    text: text,
                    speaker: speaker
                )
            )
        }

        return segments
    }

    /// `NOTE`, `STYLE`, `REGION` and the `WEBVTT` header only count as whole words, so a cue identifier such
    /// as `NOTEBOOK-1` is not mistaken for a comment block.
    private static func isWebVTTNonCueBlock(_ firstLine: String) -> Bool {
        for keyword in ["WEBVTT", "NOTE", "STYLE", "REGION"] where firstLine.hasPrefix(keyword) {
            let rest = firstLine.dropFirst(keyword.count)
            if rest.isEmpty || rest.first == " " || rest.first == "\t" {
                return true
            }
        }
        return false
    }

    private static func stripWebVTTTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
    }

    private static func decodeWebVTTEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lrm;", with: "\u{200E}")
            .replacingOccurrences(of: "&rlm;", with: "\u{200F}")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    public static func parseTimestampMs(_ token: String) -> Int? {
        let cleaned = token
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty else { return nil }

        let timeAndFraction = cleaned.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let hmsPart = timeAndFraction.first, !hmsPart.isEmpty else {
            return nil
        }

        let hmsParts = hmsPart.split(separator: ":", omittingEmptySubsequences: false)
        let hours: Int
        let minutes: Int
        let seconds: Int

        switch hmsParts.count {
        case 3:
            guard let h = Int(hmsParts[0]),
                  let m = Int(hmsParts[1]),
                  let s = Int(hmsParts[2]) else { return nil }
            hours = h
            minutes = m
            seconds = s
        case 2:
            guard let m = Int(hmsParts[0]),
                  let s = Int(hmsParts[1]) else { return nil }
            hours = 0
            minutes = m
            seconds = s
        default:
            return nil
        }

        guard hours >= 0, (0..<60).contains(minutes), (0..<60).contains(seconds) else {
            return nil
        }

        var milliseconds = 0
        if timeAndFraction.count == 2 {
            let rawFrac = String(timeAndFraction[1])
            guard !rawFrac.isEmpty, rawFrac.allSatisfy(\.isNumber) else { return nil }
            let padded = String((rawFrac + "000").prefix(3))
            guard let ms = Int(padded) else { return nil }
            milliseconds = ms
        }

        return ((hours * 3600) + (minutes * 60) + seconds) * 1000 + milliseconds
    }

    private static func extractSpeakerIfPresent(from text: String, isWebVTT: Bool) -> (speaker: String?, text: String) {
        // WebVTT voice span: "<v Speaker 1>Hello world</v>"
        if isWebVTT, text.hasPrefix("<v ") {
            if let closingBracket = text.firstIndex(of: ">") {
                let speakerStart = text.index(text.startIndex, offsetBy: 3)
                let speaker = String(text[speakerStart..<closingBracket]).trimmingCharacters(in: .whitespaces)
                var remainder = String(text[text.index(after: closingBracket)...])
                if remainder.hasSuffix("</v>") {
                    remainder.removeLast(4)
                }
                let cleanedText = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
                return (speaker.isEmpty ? nil : speaker, cleanedText)
            }
        }

        // Only treat bracketed prefixes with a trailing colon (`[Speaker 1]: Hello`) as speaker labels,
        // so non-speech captions like `[laughs] Hello` or `[music]` remain part of the text.
        if text.hasPrefix("["), let closeBracket = text.firstIndex(of: "]") {
            let afterBracket = text.index(after: closeBracket)
            if afterBracket < text.endIndex, text[afterBracket] == ":" {
                let speaker = String(text[text.index(after: text.startIndex)..<closeBracket])
                    .trimmingCharacters(in: .whitespaces)
                let remainder = String(text[text.index(after: afterBracket)...])
                    .trimmingCharacters(in: .whitespaces)
                if !speaker.isEmpty, !remainder.isEmpty {
                    return (speaker, remainder)
                }
            }
        }

        return (nil, text)
    }
}
