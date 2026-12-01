import Foundation

/// Pure decision rules for the live capture health monitor and for finalizing drafts, kept free of
/// AVFoundation so they can be unit tested.
public enum CaptureHealthPolicy {
    public enum Decision: Sendable, Equatable {
        /// Audio is still arriving.
        case keepRecording
        /// The backend never captured anything: replace it with the next backend in place.
        case failOver
        /// Audio was captured but has stopped (or can't be safely restarted): save what exists as interrupted.
        case finalizePrefix
    }

    /// Progress measurements for one check window.
    public struct Sample: Sendable, Equatable {
        public var writtenFrames: Int64
        public var fileBytes: Int64
        public var droppedFrames: Int64

        public init(writtenFrames: Int64 = 0, fileBytes: Int64 = 0, droppedFrames: Int64 = 0) {
            self.writtenFrames = writtenFrames
            self.fileBytes = fileBytes
            self.droppedFrames = droppedFrames
        }
    }

    /// Whether anything has been captured since the backend started: frames written by the engine writer, or
    /// file growth beyond the size right after start (so a `.caf` header alone never counts).
    public static func hasCapturedAudio(current: Sample, baseline: Sample) -> Bool {
        current.writtenFrames > 0 || current.fileBytes > baseline.fileBytes
    }

    /// Decides what to do after a check window.
    /// - `alive`: the backend reports itself running.
    /// - `consecutiveDropWindows`: windows in a row (including this one) in which audio had to be dropped.
    public static func decide(
        previous: Sample,
        current: Sample,
        baseline: Sample,
        alive: Bool,
        isAppInForeground: Bool,
        consecutiveDropWindows: Int
    ) -> Decision {
        let captured = hasCapturedAudio(current: current, baseline: baseline)
        // Sustained overflow means speech is being silently omitted: stop and keep what was written.
        if consecutiveDropWindows >= 2 {
            return captured ? .finalizePrefix : .failOver
        }
        let progressed = current.writtenFrames > previous.writtenFrames || current.fileBytes > previous.fileBytes
        if progressed && alive {
            return .keepRecording
        }
        // Never fail over on top of audio that exists, and never start a new backend from the background.
        if captured || !isAppInForeground {
            return .finalizePrefix
        }
        return .failOver
    }

    /// An ADTS file this small is the encoder's priming flush with no captured input (seen on physical
    /// iPhones), not a recording. Anything larger is kept, including short crash-recovered drafts.
    public static let maximumEmptyADTSBytes: Int64 = 33

    /// Whether a finished draft should be discarded as containing no audio.
    /// `knownWrittenFrames` is the engine writer's count when it is known (live stops); crash recovery passes nil.
    public static func isEmptyDraft(isADTS: Bool, byteCount: Int64, knownWrittenFrames: Int64?) -> Bool {
        if byteCount <= 0 { return true }
        if let knownWrittenFrames, knownWrittenFrames == 0, isADTS {
            return true
        }
        return isADTS && byteCount <= maximumEmptyADTSBytes
    }
}
