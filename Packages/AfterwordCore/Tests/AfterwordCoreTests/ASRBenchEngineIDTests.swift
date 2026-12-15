import Foundation
import Testing
@testable import AfterwordCore

@Suite("ASR bench engine IDs")
struct ASRBenchEngineIDTests {
    private static let families: [(ASRBenchEngineID.Family, [String])] = [
        (.cohere, CohereModelCatalog.presets.map(\.id)),
        (.parakeet, ParakeetModelCatalog.presets.map(\.id)),
        (.whisperkit, WhisperModelCatalog.presets.map(\.id)),
    ]

    @Test("Every catalog preset resolves by its bare ID and as family:preset")
    func everyPresetResolves() {
        for (family, ids) in Self.families {
            #expect(!ids.isEmpty)
            for id in ids {
                let expected = ASRBenchEngineID(family: family, variant: id)
                #expect(ASRBenchEngineID.resolve(id) == expected)
                #expect(ASRBenchEngineID.resolve("\(family.rawValue):\(id)") == expected)
                #expect(ASRBenchEngineID.resolve(expected.canonical) == expected)
            }
        }
    }

    @Test("Preset IDs are unique across catalogs, so a bare ID names one engine")
    func presetIDsDoNotCollide() {
        let all = Self.families.flatMap(\.1)
        #expect(Set(all).count == all.count)
        #expect(!all.contains("apple-speech"))
        #expect(ASRBenchEngineID.allCanonicalIDs.count == all.count + 1)
        #expect(Set(ASRBenchEngineID.allCanonicalIDs).count == ASRBenchEngineID.allCanonicalIDs.count)
    }

    @Test("The bench's shorthands keep their meaning")
    func shorthands() {
        #expect(ASRBenchEngineID.resolve("cohere-nano") == ASRBenchEngineID(family: .cohere, variant: CohereModelCatalog.cohereNanoID))
        #expect(ASRBenchEngineID.resolve("cohere-2b") == ASRBenchEngineID(family: .cohere, variant: CohereModelCatalog.cohere2BID))
        #expect(ASRBenchEngineID.resolve("parakeet") == ASRBenchEngineID(family: .parakeet, variant: ParakeetModelCatalog.recommendedMacDefault))
        let apple = ASRBenchEngineID.resolve("apple-speech")
        #expect(apple == ASRBenchEngineID(family: .appleSpeech, variant: nil))
        #expect(apple?.canonical == "apple-speech")
        #if canImport(Speech) && canImport(AVFAudio) && canImport(CoreMedia) && !os(watchOS)
        if #available(macOS 26.0, iOS 26.0, *) {
            #expect(apple?.family.rawValue == AppleSpeechTranscriptionEngine.engineID)
        }
        #endif
        #expect(ASRBenchEngineID.Family.cohere.rawValue == CohereModelCatalog.engineID)
        #expect(ASRBenchEngineID.Family.parakeet.rawValue == ParakeetModelCatalog.engineID)
        #expect(ASRBenchEngineID.Family.whisperkit.rawValue == WhisperModelCatalog.engineID)
    }

    @Test("Unknown names, wrong families, and bare whisperkit don't resolve")
    func rejects() {
        for name in ["", "whisperkit", "cohere", "parakeet:", "cohere:fluid-speech-pro", "parakeet:cohere-2.0",
                     "whisperkit:fluid-speech-pro", "apple-speech:x", "bogus:cohere-2.0", "cohere-3", "large-v4"] {
            #expect(ASRBenchEngineID.resolve(name) == nil, "\(name) should not resolve")
        }
    }
}
