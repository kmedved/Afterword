/// What a library row says about a recording's transcript.
public enum RecordingStatus: Sendable {
    case waitingForMac
    case downloadingAudio
    case transcribing
    case transcriptReady
    case missingLanguageModel
    case transcriptionFailed

    public var label: String {
        switch self {
        case .waitingForMac: "Waiting for Mac"
        case .downloadingAudio: "Downloading audio"
        case .transcribing: "Transcribing"
        case .transcriptReady: "Transcript ready"
        case .missingLanguageModel: "Language model needed"
        case .transcriptionFailed: "Transcription failed"
        }
    }
}
