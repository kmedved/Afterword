import Foundation

/// One speaker found in a recording: how they sound (the diarizer's average voice embedding) and how often they spoke.
public struct SpeakerVoice: Sendable, Equatable {
    public let speakerId: String
    public let embedding: [Float]
    public let turnCount: Int

    public init(speakerId: String, embedding: [Float], turnCount: Int) {
        self.speakerId = speakerId
        self.embedding = embedding
        self.turnCount = turnCount
    }
}

/// How the owner of this device sounds, to tell which speaker of a recording is Me (docs/DECISIONS.md §49). Made and kept
/// on the device, out of backups and never synced. It holds an average of voice embeddings, no audio.
public struct OwnerVoiceprint: Codable, Sendable, Equatable {
    /// A speaker is Me only when all three hold (measured in CBT-191).
    public static let minimumSimilarity = 0.45
    public static let minimumMargin = 0.10
    public static let minimumTurns = 3
    /// The fewest clips to learn a voice from.
    public static let minimumClips = 5
    /// The length of a WeSpeaker embedding.
    public static let dimension = 256

    public let embedding: [Float]
    public let clipCount: Int
    public let learnedAt: Date

    /// The average voice of `clips` (an embedding each), without those that sound like someone else. Nil when too few
    /// are left, or most of them were left out.
    public init?(clips: [[Float]], learnedAt: Date = Date()) {
        let voices = clips.compactMap(Self.unit)
        guard let everyone = Self.average(voices) else { return nil }
        let alike = voices.filter { Self.dot($0, everyone) >= Self.minimumSimilarity }
        guard alike.count >= Self.minimumClips, alike.count * 2 > voices.count, let owner = Self.average(alike) else { return nil }
        embedding = owner
        clipCount = alike.count
        self.learnedAt = learnedAt
    }

    /// Cosine similarity, or nil for an embedding that isn't one.
    public func similarity(to voice: [Float]) -> Double? {
        Self.unit(voice).map { Self.dot($0, embedding) }
    }

    /// The speaker who is clearly the owner: similar enough, more so than anyone else in the recording by a margin, and
    /// heard often enough. Nil when that isn't certain, so the user decides.
    public func owner(among voices: [SpeakerVoice]) -> String? {
        let scored = voices.compactMap { voice in similarity(to: voice.embedding).map { (voice, similarity: $0) } }
            .sorted { $0.similarity > $1.similarity }
        // With a speaker that can't be compared there is no telling the margin.
        guard scored.count == voices.count, let best = scored.first,
              best.similarity >= Self.minimumSimilarity, best.0.turnCount >= Self.minimumTurns else { return nil }
        if scored.count > 1, best.similarity - scored[1].similarity < Self.minimumMargin { return nil }
        return best.0.speakerId
    }

    // MARK: - File

    public static func load(from url: URL) -> OwnerVoiceprint? {
        guard let data = try? Data(contentsOf: url),
              let voiceprint = try? AfterwordJSONCoding.makeDecoder().decode(OwnerVoiceprint.self, from: data),
              unit(voiceprint.embedding) != nil else { return nil }
        return voiceprint
    }

    /// Readable by its owner only, and kept out of backups.
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AfterwordJSONCoding.makeEncoder().encode(self).writePrivately(to: url)
        url.excludeFromBackup()
    }

    // MARK: - Vectors

    /// `vector` with length 1 (L2), or nil when it isn't a voice embedding.
    private static func unit(_ vector: [Float]) -> [Float]? {
        let length = dot(vector, vector).squareRoot()
        guard vector.count == dimension, length.isFinite, length > 0 else { return nil }
        return vector.map { Float(Double($0) / length) }
    }

    private static func average(_ vectors: [[Float]]) -> [Float]? {
        var sum = [Float](repeating: 0, count: dimension)
        for vector in vectors {
            for index in sum.indices { sum[index] += vector[index] }
        }
        return unit(sum)
    }

    private static func dot(_ lhs: [Float], _ rhs: [Float]) -> Double {
        zip(lhs, rhs).reduce(0) { $0 + Double($1.0) * Double($1.1) }
    }
}
