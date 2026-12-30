#if !AFTERWORD_DISTRIBUTION
import Foundation

extension TrainingStore {
    /// Kept dictations that are good samples of the owner's voice (enough speech, nothing cut out), spread evenly over
    /// the time they are kept for.
    public func ownerVoiceClips(limit: Int = 15, retentionDays: Int? = nil, purgeBefore: Double? = nil) -> [OwnerVoiceClip] {
        let clips = liveDictations(retentionDays: retentionDays, purgeBefore: purgeBefore).compactMap { dictation -> OwnerVoiceClip? in
            guard let url = dictation.audioURL, let seconds = dictation.record.audioSeconds, seconds >= 6,
                  dictation.record.captureComplete != false,
                  dictation.record.rawText.split(whereSeparator: \.isWhitespace).count >= 10 else { return nil }
            return OwnerVoiceClip(audioURL: url, seconds: seconds)
        }
        guard clips.count > limit else { return clips }
        return (0..<limit).map { clips[$0 * clips.count / limit] }
    }
}

extension TrainingVault {
    /// The same from every device the vault holds dictations of, as many from each: the voiceprint has to know the owner
    /// through each of their microphones.
    public func ownerVoiceClips(perDevice: Int = 15) -> [OwnerVoiceClip] {
        let settings = settings()
        return deviceIDs().flatMap {
            store(deviceID: $0).ownerVoiceClips(limit: perDevice, retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore)
        }
    }
}
#endif
