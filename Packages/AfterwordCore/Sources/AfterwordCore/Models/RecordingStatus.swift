import Foundation

public enum RecordingStatus: String, Codable, Sendable, Equatable, Hashable {
    case recording
    case recordingInterrupted
    case savedOnWatch
    case waitingToSync
    case waitingForMac
    case downloadingAudio
    case transcribing
    case transcriptReady
    case missingLanguageModel
    case transcriptionFailed

    public var label: String {
        switch self {
        case .recording:
            return "Recording"
        case .recordingInterrupted:
            return "Recording interrupted"
        case .savedOnWatch:
            return "Saved on Watch"
        case .waitingToSync:
            return "Waiting to sync"
        case .waitingForMac:
            return "Waiting for Mac"
        case .downloadingAudio:
            return "Downloading audio"
        case .transcribing:
            return "Transcribing"
        case .transcriptReady:
            return "Transcript ready"
        case .missingLanguageModel:
            return "Language model needed"
        case .transcriptionFailed:
            return "Transcription failed"
        }
    }
}
