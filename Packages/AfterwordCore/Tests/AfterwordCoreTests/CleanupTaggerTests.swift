import CryptoKit
import XCTest
import zlib
@testable import AfterwordCore

#if canImport(CoreML) && !os(watchOS)
/// Hex's `CleanupV3Tests` runtime sections (MIT, anomalyco/hex `ios/HEXMobileTests`), plus
/// Afterword's: Hex #3701's span gate, code grammar and sentence-capital cases, the ordinal
/// guard, the model store, the Fast Local stage, and an opt-in real-model install.
final class CleanupTaggerTests: XCTestCase {
    // MARK: - Fixtures & Helpers

    private static func fixtureJSON(
        prefixTokens: Bool = false,
        deleteOpeners: Bool = true,
        minPunctEditProb: Double = 0.5
    ) -> String {
        let zeros15 = "[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]"
        let trans15 = "[" + Array(repeating: zeros15, count: 15).joined(separator: ",") + "]"
        let zeros131 = "[" + Array(repeating: "0", count: 131).joined(separator: ",") + "]"
        let weight9x131 = "[" + Array(repeating: zeros131, count: 9).joined(separator: ",") + "]"
        return """
        {
          "schema_version": 3,
          "max_seq_len": 512,
          "expected_folded_matmuls": 45,
          "prefix_tokens": \(prefixTokens ? "true" : "false"),
          "action_crf": {"start": \(zeros15), "end": \(zeros15), "trans": \(trans15)},
          "punct_pair": {"weight": \(weight9x131), "bias": [0,0,0,0,0,0,0,0,0]},
          "decode": {"delete_openers": \(deleteOpeners ? "true" : "false"), "min_punct_edit_prob": \(minPunctEditProb)},
          "schema": {
            "heads": {
              "action": ["KEEP","B_OPENER","I_OPENER","S_FILLER","B_FILLER","I_FILLER","E_FILLER","S_RESTART","B_RESTART","I_RESTART","E_RESTART","B_REPARANDUM","I_REPARANDUM","B_CUE","I_CUE"],
              "punct_edit": ["KEEP_RAW","STRIP_PUNCT","SET_COMMA","SET_PERIOD","SET_QUESTION","SET_EXCLAMATION","SET_COLON","SET_NEWLINE","SET_BULLET"],
              "case_edit": ["KEEP_RAW","CAP_FIRST","LOWER_FIRST","ALL_CAPS"],
              "span": ["O","B_NUMBER","I_NUMBER","B_EMAIL","I_EMAIL","B_URL","I_URL","B_CODE","I_CODE","B_UNIT","I_UNIT"]
            }
          }
        }
        """
    }

    private static func testConfig(prefixTokens: Bool = false) throws -> CleanupV3Config {
        try CleanupV3Config.parse(fixtureJSON(prefixTokens: prefixTokens))
    }

    private static func keepLogits(count: Int) -> [CleanupV3Logits] {
        (0..<count).map { _ in
            var row = CleanupV3Logits()
            row.action[0] = 20
            row.casing[0] = 20
            row.span[0] = 20
            return row
        }
    }

    private static func tinyTokenizerJSON(prefixSpace: Bool = false, includePrefixTokens: Bool = true) throws -> String {
        var vocab: [String: Int] = [:]
        for (id, scalar) in BpeTokenizer.byteChars.enumerated() {
            vocab[String(scalar)] = id
        }
        var addedTokens: [[String: Any]] = []
        var nextID = 256
        for token in ["he", "hel", "lo", "hello"] {
            vocab[token] = nextID
            nextID += 1
        }
        for special in ["[CLS]", "[SEP]", "[MASK]"] {
            vocab[special] = nextID
            addedTokens.append(["id": nextID, "content": special])
            nextID += 1
        }
        if includePrefixTokens {
            for prefix in CleanupV3Config.requiredPrefixTokens {
                vocab[prefix] = nextID
                addedTokens.append(["id": nextID, "content": prefix])
                nextID += 1
            }
        }
        let payload: [String: Any] = [
            "added_tokens": addedTokens,
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": [
                "type": "ByteLevel",
                "add_prefix_space": prefixSpace,
                "use_regex": true,
            ],
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": [["h", "e"], "he l", ["l", "o"], ["hel", "lo"]],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    /// A new empty folder, deleted when the test ends.
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hex-cleanup-v3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - 1. Lossless Atomizer (`CleanupV3Atoms`)

    func testAtomsSplitLosslesslyAcrossCJKUrlsEmailsFlagsAndDashes() {
        let cjk = CleanupV3Atoms("  你好，world—um  ")
        XCTAssertEqual(cjk.leading, "  ")
        XCTAssertEqual(cjk.items.map(\.core), ["你", "好", "，", "world", "um"])
        XCTAssertEqual(cjk.items.map(\.trailingSep), ["", "", "", "—", "  "])
        XCTAssertEqual(cjk.modelWords(), ["你", "好", "，", "world—", "um"])

        let opaque = CleanupV3Atoms("--no-verify https://x.test/a--b a@b--c.io word--next")
        XCTAssertEqual(
            opaque.items.map(\.core),
            ["--no-verify", "https://x.test/a--b", "a@b--c.io", "word", "next"]
        )
        XCTAssertEqual(opaque.items[3].trailingSep, "--")

        for sample in [
            "",
            "   \t  ",
            "  So—um—the “useState”\t",
            "中文 and English。",
            "--no-verify  https://x.test/a--b",
            "“hi,” she said.",
        ] {
            let atoms = CleanupV3Atoms(sample)
            let rebuilt = atoms.leading + atoms.items.map { $0.core + $0.trailingSep }.joined()
            XCTAssertEqual(rebuilt, sample)
        }
    }

    // MARK: - 2. Byte-Level BPE, Prefix Tokens & Central-Margin Window Stitching

    func testBpeTokenizerPrefixTokensAndOverlappingCentralStitching() throws {
        let bpe = try BpeTokenizer.fromJSON(Self.tinyTokenizerJSON())
        XCTAssertEqual(bpe.encodeWord("hello"), [259])
        XCTAssertEqual(bpe.encodeWord("helo"), [257, UInt32(UInt8(ascii: "o"))])
        XCTAssertEqual(
            bpe.encodeWord("hello's,"),
            [259, UInt32(UInt8(ascii: "'")), UInt32(UInt8(ascii: "s")), UInt32(UInt8(ascii: ","))]
        )
        XCTAssertEqual(bpe.encodeWord("e\u{301}"), [0xC3, 0xA9])
        XCTAssertEqual(bpe.encodeWord("hello[MASK]lo"), [259, 262, 258])

        XCTAssertThrowsError(try BpeTokenizer.fromJSON(Self.tinyTokenizerJSON(prefixSpace: true)))
        XCTAssertThrowsError(try BpeTokenizer.fromJSON("{}"))

        let config = try CleanupV3Config.parse(Self.fixtureJSON(prefixTokens: true))
        var smallMaxConfig = config
        smallMaxConfig.maxSeqLen = 36

        let words = Array(repeating: "hello", count: 64)
        var windowRuns = 0
        var seenFirstWindowPrefix: [Int32] = []
        let stitched = try CleanupV3Engine.scoreWords(
            words,
            tokenizer: bpe,
            config: smallMaxConfig,
            asr: .apple,
            casual: true
        ) { ids in
            if windowRuns == 0 {
                seenFirstWindowPrefix = Array(ids.prefix(3))
            }
            windowRuns += 1
            return CleanupV3Config.widths.enumerated().map { headIdx, width in
                var flat = [Float](repeating: 0, count: ids.count * width)
                if headIdx == 0 {
                    for pos in 0..<ids.count {
                        flat[pos * width] = Float(pos)
                    }
                }
                return flat
            }
        }

        let appleID = try bpe.prefixID("<asr:apple>")
        let casualID = try bpe.prefixID("<style:casual>")
        XCTAssertEqual(seenFirstWindowPrefix, [Int32(bpe.clsID), appleID, casualID])
        XCTAssertEqual(windowRuns, 3)
        XCTAssertEqual(stitched.count, 64)
        // With 2 prefix tokens + CLS + SEP inside maxSeqLen=36 (room=32), local index i maps to token pos i+3.
        XCTAssertEqual(stitched[23].action[0], 26)
        XCTAssertEqual(stitched[24].action[0], 11)
        XCTAssertEqual(stitched[40].action[0], 11)
    }

    // MARK: - 3. Schema-3 Config, Head Validation & Span-CRF Posterior Gating

    func testSchema3ConfigAndSpanCRFGating() throws {
        XCTAssertNoThrow(try Self.testConfig())
        XCTAssertEqual(CleanupTagger.Policy.punctuated.asr, .qwen3)
        XCTAssertEqual(CleanupTagger.Policy.parakeet.asr, .parakeet)
        XCTAssertEqual(CleanupTagger.Policy.apple.asr, .apple)
        XCTAssertFalse(CleanupV3Asr.parakeet.punctuated)
        XCTAssertTrue(CleanupV3Asr.apple.punctuated)
        XCTAssertTrue(CleanupV3Asr.qwen3.punctuated)

        for (from, to) in [
            ("\"schema_version\": 3", "\"schema_version\": 4"),
            ("B_OPENER", "DELETE_OPENER"),
            ("\"max_seq_len\": 512", "\"max_seq_len\": 2"),
        ] {
            XCTAssertThrowsError(try CleanupV3Config.parse(Self.fixtureJSON().replacingOccurrences(of: from, with: to)))
        }
        XCTAssertThrowsError(try CleanupV3Logits.fromHeads([[Float](repeating: 0, count: 15)], count: 1))
        let validHeads = CleanupV3Config.widths.map { [Float](repeating: 0, count: 2 * $0) }
        XCTAssertEqual(try CleanupV3Logits.fromHeads(validHeads, count: 2).count, 2)
        var nanHeads = validHeads
        nanHeads[0][0] = .nan
        XCTAssertThrowsError(try CleanupV3Logits.fromHeads(nanHeads, count: 2))

        // Span-CRF gates whole contiguous non-KEEP spans by exact forward-backward posterior mass.
        let crf = CleanupV3CRF.actionCRF(CleanupV3CRF.zeros(size: 15), keepBias: 0)
        var e1 = [Float](repeating: -20, count: 15)
        var e2 = [Float](repeating: -20, count: 15)
        e1[0] = 0
        e1[4] = 0.2   // B_FILLER
        e2[0] = 0
        e2[6] = 0.2   // E_FILLER
        XCTAssertEqual(crf.viterbi([e1, e2]), [4, 6])
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.70), [0, 0], "below joint posterior floor reverts whole span")
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.55), [4, 6], "above joint posterior floor keeps whole span")
    }

    // MARK: - 4. Pure Safety Kernel & Surviving-Pair Delta Renderer

    func testAllKeepByteIdentitySafetyVetoesAndSurvivingPairReadout() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20

        for text in [
            "  So—um—the “useState”\t",
            "中文 and English。",
            "--no-verify  https://x.test/a--b",
            "“hi,” she said.",
        ] {
            let atoms = CleanupV3Atoms(text)
            let logits = Self.keepLogits(count: atoms.items.count)
            for asr in [CleanupV3Asr.qwen3, .apple] {
                let decoded = try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: config,
                    asr: asr,
                    protectedTerms: CleanupV3ProtectedTerms()
                )
                XCTAssertEqual(decoded.rendered, text)
            }
        }

        // Surviving pair strips comma at deletion seam while locking camelCase identifier case/punct.
        do {
            let atoms = CleanupV3Atoms("We can, uh, ship")
            var logits = Self.keepLogits(count: 4)
            logits[2].action[0] = 0
            logits[2].action[3] = 20
            var c = try Self.testConfig()
            c.punctPair.bias[1] = 20
            let result = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: c,
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(result.rendered, "We can ship")
            XCTAssertEqual(result.states, [0, 0, 3, 0])

            let codeAtoms = CleanupV3Atoms("useState uh, works")
            var codeLogits = Self.keepLogits(count: 3)
            codeLogits[1].action[0] = 0
            codeLogits[1].action[3] = 20
            codeLogits[0].casing[0] = 0
            codeLogits[0].casing[3] = 20
            c.punctPair.bias[1] = 0
            c.punctPair.bias[3] = 20
            let codeResult = try CleanupV3Decoder.decode(
                atoms: codeAtoms,
                logits: codeLogits,
                config: c,
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(codeResult.rendered, "useState works")
        }

        // Protected atom inside an unpaired restart restores the entire structural span.
        do {
            let atoms = CleanupV3Atoms("I useState now")
            var logits = Self.keepLogits(count: 3)
            logits[0].action = [Float](repeating: 0, count: 15)
            logits[0].action[8] = 20
            logits[1].action = [Float](repeating: 0, count: 15)
            logits[1].action[10] = 20
            let result = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: try Self.testConfig(),
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(result.rendered, "I useState now")
            XCTAssertEqual(result.states, [0, 0, 0])
            XCTAssertEqual(result.restored, 2)
        }

        // Tail terminal migration, Parakeet unpunctuated gap edits, and intact-only ITN spans.
        do {
            let atoms = CleanupV3Atoms("two hundred uh.")
            var logits = Self.keepLogits(count: 3)
            logits[0].span[0] = 0
            logits[0].span[1] = 20
            logits[1].span[0] = 0
            logits[1].span[2] = 20
            logits[2].action = [Float](repeating: 0, count: 15)
            logits[2].action[3] = 20
            var c = try Self.testConfig()
            c.punctPair.bias[3] = 20
            XCTAssertEqual(
                try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: c,
                    asr: .qwen3,
                    protectedTerms: CleanupV3ProtectedTerms()
                ).rendered,
                "200."
            )

            // Deleting half of the BIO run cancels ITN formatting for the remainder.
            logits[1].action = [Float](repeating: 0, count: 15)
            logits[1].action[3] = 20
            c.punctPair.bias[3] = 0
            c.punctPair.bias[0] = 20
            XCTAssertEqual(
                try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: c,
                    asr: .qwen3,
                    protectedTerms: CleanupV3ProtectedTerms()
                ).rendered,
                "two"
            )
        }
    }

    // MARK: - 5. ITN, 24-Hour Clocks, Split Ranges & Post Passes

    func testITN24HourClocksSplitRangesAndDeveloperPostPasses() {
        for (words, expected) in [
            (["twenty", "thirty", "hours"], "20:30"),
            (["twenty", "three", "thirty"], "23:30"),
            (["23", "59"], "23:59"),
            (["zero", "30"], "0:30"),
            (["18", "05"], "18:05"),
            (["18", "00"], "18:00"),
            (["seven", "thirty", "a.m."], "7:30 am"),
            (["seven", "thirty", "p.m."], "7:30 pm"),
        ] {
            XCTAssertEqual(CleanupV3ITN.number(words), expected, "\(words)")
        }
        XCTAssertEqual(CleanupV3ITN.number(["twenty", "one"]), "21")
        XCTAssertNil(CleanupV3ITN.number(["twenty", "thirty", "pm"]))
        for yearWords in [["twenty", "twenty", "six"], ["nineteen", "forty", "five"], ["twenty", "twenty"]] {
            XCTAssertFalse(CleanupV3ITN.number(yearWords)?.contains(":") ?? false)
        }

        for (heard, want) in [
            ("Let's meet on Thursday at 2.30.", "Let's meet on Thursday at 2:30."),
            ("from 09 to\t08,  30", "from 09:00 to\t08:30"),
            ("from 10 to 12, 15 to 17, 30 local", "from 10:00 to 12:15 to 17, 30 local"),
            ("at 0000", "at 00:00"),
            ("before 1800?", "before 18:00?"),
            ("around 1200 local", "around 12:00 local"),
            ("2030 your time", "20:30 your time"),
            ("between 0 through 23, 05 utc", "between 0:00 through 23:05 utc"),
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(heard), want, heard)
        }
        for kept in [
            "in 2026",
            "by 2030",
            "since 1800",
            "around 1200",
            "between 1000 and 1200",
            "from 1500",
            "port 1800",
            "at 1800 ms",
            "trading at 2.30 today",
            "Upgrade to version 2.30 today",
            "from 18 to 20, 30 people",
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(kept), kept, kept)
        }

        let vocab = CleanupV3Post.CompoundVocabulary(terms: [
            "CloudSync", "stream-kit", "NaN", "gRPC", "GPT4", "iOS", "InAn", "OnA",
        ])
        XCTAssertEqual(
            vocab.join("Handle n a n in g rpc on i os with gpt 4 and Cloud sync on stream kit."),
            "Handle NaN in gRPC on iOS with GPT4 and CloudSync on stream-kit."
        )
        XCTAssertEqual(
            vocab.join("Wait in an hour and put it on a shelf."),
            "Wait in an hour and put it on a shelf."
        )

        XCTAssertEqual(
            CleanupV3Post.finish("Hi Elena Morales, edit `src/rune_hud dot wgsl` on v two dot one and email Elena.morals at example dot com."),
            "Hi Elena Morales, edit `src/rune_hud.wgsl` on v2.1 and email elena.morales@example.com."
        )
        for proseTrap in ["put a dot on it", "section two dot one of the doc", "Check billing.ts at github.com"] {
            XCTAssertEqual(CleanupV3Post.finish(proseTrap), proseTrap, proseTrap)
        }
    }

    // MARK: - 6. Safe Zip Unpacker & Resumable Pinned Model Store

    private struct PackedEntry {
        var name: Data
        var contents: Data
        var deflate: Bool = true
        var mode: UInt32 = ModelZipArchive.regularFileMode | 0o644
        var declaredSize: UInt32?
        var crcOverride: UInt32?
        var flags: UInt16 = 0
    }

    private static func rawDeflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initRes = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        XCTAssertEqual(initRes, Z_OK)
        defer { deflateEnd(&stream) }

        var out = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        data.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(rawIn.count)
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                var produced = 0
                buffer.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.deflate(&stream, Z_FINISH)
                    produced = chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    out.append(contentsOf: buffer[0..<produced])
                }
            }
        }
        return out
    }

    private static func buildZip(_ entries: [PackedEntry]) throws -> Data {
        func appendLE16(_ v: UInt16, to d: inout Data) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
        }
        func appendLE32(_ v: UInt32, to d: inout Data) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
            d.append(UInt8(truncatingIfNeeded: v >> 16))
            d.append(UInt8(truncatingIfNeeded: v >> 24))
        }

        var out = Data()
        var directory = Data()
        for entry in entries {
            let packed = entry.deflate ? try rawDeflate(entry.contents) : entry.contents
            let crc = entry.crcOverride ?? ModelZipArchive.computeCRC32(entry.contents)
            let size = entry.declaredSize ?? UInt32(entry.contents.count)
            let method = entry.deflate ? ModelZipArchive.deflated : ModelZipArchive.stored
            let offset = UInt32(out.count)

            var shared = Data()
            appendLE16(20, to: &shared)
            appendLE16(entry.flags, to: &shared)
            appendLE16(method, to: &shared)
            appendLE32(0, to: &shared)
            appendLE32(crc, to: &shared)
            appendLE32(UInt32(packed.count), to: &shared)
            appendLE32(size, to: &shared)
            appendLE16(UInt16(entry.name.count), to: &shared)
            appendLE16(0, to: &shared)

            appendLE32(ModelZipArchive.localHeader, to: &out)
            out.append(shared)
            out.append(entry.name)
            out.append(packed)

            appendLE32(ModelZipArchive.centralHeader, to: &directory)
            appendLE16((ModelZipArchive.unixCreator << 8) | 20, to: &directory)
            directory.append(shared)
            appendLE16(0, to: &directory)
            appendLE16(0, to: &directory)
            appendLE16(0, to: &directory)
            appendLE32(entry.mode << 16, to: &directory)
            appendLE32(offset, to: &directory)
            directory.append(entry.name)
        }

        let cdStart = UInt32(out.count)
        out.append(directory)
        appendLE32(ModelZipArchive.endOfCentral, to: &out)
        appendLE16(0, to: &out)
        appendLE16(0, to: &out)
        appendLE16(UInt16(entries.count), to: &out)
        appendLE16(UInt16(entries.count), to: &out)
        appendLE32(UInt32(directory.count), to: &out)
        appendLE32(cdStart, to: &out)
        appendLE16(0, to: &out)
        return out
    }
    // MARK: - 6. Hex #3701: BIO span gate, prose-safe CODE grammar, sentence capitals

    func testBioSpanGateRejectsLowPosteriorSpansIndependently() {
        let span = CleanupV3CRF.spanCRF()
        var row0 = [Float](repeating: -20, count: 11)
        row0[0] = 1.0
        row0[7] = 0.8
        var row1 = [Float](repeating: -20, count: 11)
        row1[0] = 0.8
        row1[8] = 1.1
        // Viterbi picks [B_CODE, I_CODE] (1.9 > 1.8), though its marginal posterior is ~0.378.
        XCTAssertEqual(span.viterbi([row0, row1]), [7, 8])
        XCTAssertEqual(span.gatedBio([row0, row1], floor: 0.5), [0, 0])
        XCTAssertEqual(span.gatedBio([row0, row1], floor: 0.35), [7, 8])

        // A high-posterior NUMBER span survives beside a suppressed low-posterior CODE span.
        var numB = [Float](repeating: -20, count: 11)
        numB[1] = 8
        var numI = [Float](repeating: -20, count: 11)
        numI[2] = 8
        XCTAssertEqual(span.gatedBio([numB, numI, row0, row1], floor: 0.5), [1, 2, 0, 0])
    }

    func testCodeTablesStaySortedAndRejectPlainEnglishProseSpans() {
        for table in [
            CleanupV3ITNCode.symbolMetaNouns,
            CleanupV3ITNCode.slashProseModifiers,
            CleanupV3ITNCode.proseCamelBlocklist,
            CleanupV3ITNCode.explicitCamelHeadBlocklist,
            CleanupV3ITNCode.reactHookStems,
        ] {
            for index in 1..<table.count {
                XCTAssertLessThan(table[index - 1], table[index], "unsorted code table")
            }
        }
        func words(_ text: String) -> [String] { text.split(separator: " ").map(String.init) }

        for prose in [
            "blank fill blank file", "blank fill blank file rule", "tuple variant",
            "tuple variant would be great", "tokens rose", "token count", "why did tokens rose rise",
            "why did token count rise", "extra slash icon", "weird extra slash icon", "slash icon",
            "extra slash", "slash", "slash command", "forward slash key", "plus button", "look at main",
            "camel case", "camel case identifier", "camel case in typescript", "camel case or snake case",
            "use camel case", "use tuple variant", "on hover",
        ] {
            XCTAssertNil(CleanupV3ITN.code(words(prose)), prose)
        }

        for (spoken, written) in [
            ("foo slash bar", "foo/bar"),
            ("src slash main dot rs", "src/main.rs"),
            ("api underscore key", "api_key"),
            ("camel case foo bar", "fooBar"),
            ("camel case tuple variant", "tupleVariant"),
            ("camelCase blank fill", "blankFill"),
            ("lower camel case token count", "tokenCount"),
            ("set state", "setState"),
            ("on key down", "onKeyDown"),
            ("get userId", "getUserId"),
        ] {
            XCTAssertEqual(CleanupV3ITN.code(words(spoken)), written, spoken)
        }
    }

    func testPrefixDeletionPromotesSentenceStartWithoutBreakingLowercaseOrLockedSurfaces() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        for (raw, deletedPrefix, expected) in [
            ("Like look at the diff.", 1, "Look at the diff."),
            ("I mean, you should check that.", 2, "You should check that."),
            ("Like if I want to run it.", 1, "If I want to run it."),
            ("Let's wait, let's go ahead.", 2, "Let's go ahead."),
            ("like look at the diff.", 1, "look at the diff."),
            ("Like useState is better.", 1, "useState is better."),
            ("Like iPhone builds pass.", 1, "iPhone builds pass."),
            ("Like macOS runners pass.", 1, "macOS runners pass."),
            ("Like src/main.rs failed.", 1, "src/main.rs failed."),
            ("Like https://example.com loaded.", 1, "https://example.com loaded."),
            ("Like foo_bar works.", 1, "foo_bar works."),
        ] {
            let atoms = CleanupV3Atoms(raw)
            var logits = Self.keepLogits(count: atoms.items.count)
            let zeros = [Float](repeating: 0, count: 15)
            if deletedPrefix == 1 {
                logits[0].action = zeros
                logits[0].action[3] = 20
            } else {
                logits[0].action = zeros
                logits[0].action[8] = 20
                for index in 1..<(deletedPrefix - 1) {
                    logits[index].action = zeros
                    logits[index].action[9] = 20
                }
                logits[deletedPrefix - 1].action = zeros
                logits[deletedPrefix - 1].action[10] = 20
            }
            let rendered = try CleanupV3Decoder.decode(
                atoms: atoms, logits: logits, config: config, asr: .qwen3, protectedTerms: CleanupV3ProtectedTerms()
            ).rendered
            XCTAssertEqual(rendered, expected, raw)
        }
    }

    func testProseFalseCodeSpansStayAsHeardWhileRealCodeAndGatedSpansWork() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        func decoded(_ raw: String, span: Range<Int>) throws -> String {
            let atoms = CleanupV3Atoms(raw)
            var logits = Self.keepLogits(count: atoms.items.count)
            for index in span {
                logits[index].span = [Float](repeating: 0, count: 11)
                logits[index].span[index == span.lowerBound ? 7 : 8] = 20
            }
            return try CleanupV3Decoder.decode(
                atoms: atoms, logits: logits, config: config, asr: .qwen3, protectedTerms: CleanupV3ProtectedTerms()
            ).rendered
        }
        for (raw, span) in [
            ("blank fill blank file rule", 0..<4),
            ("tuple variant would be great", 0..<2),
            ("why did tokens rose rise?", 2..<4),
            ("why did token count rise?", 2..<4),
            ("weird extra slash icon", 1..<4),
        ] {
            XCTAssertEqual(try decoded(raw, span: span), raw, raw)
        }
        for (raw, span, expected) in [
            ("open foo slash bar now", 1..<4, "open foo/bar now"),
            ("edit src slash main dot rs", 1..<6, "edit src/main.rs"),
            ("call camel case tuple variant", 1..<5, "call tupleVariant"),
            ("call use state here", 1..<3, "call useState here"),
        ] {
            XCTAssertEqual(try decoded(raw, span: span), expected, raw)
        }

        // Even a valid grammar span ("use state") stays literal below `min_span_prob`.
        let atoms = CleanupV3Atoms("call use state")
        var logits = Self.keepLogits(count: 3)
        logits[1].span = [Float](repeating: -20, count: 11)
        logits[1].span[0] = 1.0
        logits[1].span[7] = 0.8
        logits[2].span = [Float](repeating: -20, count: 11)
        logits[2].span[0] = 0.8
        logits[2].span[8] = 1.1
        XCTAssertEqual(
            try CleanupV3Decoder.decode(
                atoms: atoms, logits: logits, config: config, asr: .qwen3, protectedTerms: CleanupV3ProtectedTerms()
            ).rendered,
            "call use state"
        )
    }

    // MARK: - 7. Afterword: ordinal guard, engine budget, Fast Local stage

    func testLoneOrdinalWordsStayAsSpokenButCompoundOrdinalsFormat() {
        XCTAssertNil(CleanupV3ITN.number(["third"]))
        XCTAssertNil(CleanupV3ITN.number(["first"]))
        XCTAssertEqual(CleanupV3ITN.number(["twenty", "first"]), "21st")
    }

    /// Logits that delete `states` (atom index -> action state) and set CAP_FIRST at `capitals`.
    private static func decoded(_ raw: String, states: [Int: Int], capitals: Set<Int> = []) throws -> String {
        var config = try testConfig()
        config.punctPair.bias[0] = 20
        let atoms = CleanupV3Atoms(raw)
        var logits = keepLogits(count: atoms.items.count)
        for (index, state) in states {
            logits[index].action = [Float](repeating: 0, count: 15)
            logits[index].action[state] = 20
        }
        for index in capitals {
            logits[index].casing = [0, 20, 0, 0]
        }
        return try CleanupV3Decoder.decode(
            atoms: atoms, logits: logits, config: config, asr: .qwen3, protectedTerms: CleanupV3ProtectedTerms()
        ).rendered
    }

    func testMisboundedCorrectionStaysAsSpokenButAWellBoundedOneResolves() throws {
        // Real Cohere Nano output (tts-19): the model retracts only "flag," and starts a sentence
        // at "leave", which would leave "Turn off the feature Leave it on".
        let raw = "Turn off the feature flag, wait, no, leave it on but lower the rollout to 10%."
        XCTAssertEqual(try Self.decoded(raw, states: [4: 11, 5: 13, 6: 14], capitals: [7]), raw)

        // "Tuesday, actually Wednesday": the kept word continues the sentence, so it resolves.
        XCTAssertEqual(
            try Self.decoded("Tell Maya I will arrive Tuesday, actually Wednesday, and bring it.", states: [5: 11, 6: 13]),
            "Tell Maya I will arrive Wednesday, and bring it."
        )
    }

    func testCapitalsOnlyStartSentences() throws {
        // Real Cohere Nano output (tts-16): "So Maybe we could" becomes "So maybe we could".
        XCTAssertEqual(
            try Self.decoded("So I was thinking, maybe we could move the launch.", states: [1: 8, 2: 9, 3: 10], capitals: [4]),
            "So maybe we could move the launch."
        )
        // After a full stop the model's capital stands.
        XCTAssertEqual(try Self.decoded("We ship today. maybe later too.", states: [:], capitals: [3]), "We ship today. Maybe later too.")
    }

    func testEngineBudgetFailsOpenAndKeepsEveryLine() async throws {
        XCTAssertEqual(CleanupV3Budget.forText("um so we ship", loaded: false), .loading)
        XCTAssertEqual(CleanupV3Budget.forText("um so we ship", loaded: true), .warm(0.350))
        let twoWindows = Array(repeating: "word", count: 301).joined(separator: " ")
        XCTAssertEqual(CleanupV3Budget.forText(twoWindows, loaded: true), .warm(0.600))

        let slow = CleanupV3Engine(
            scorer: { words, _, _ in
                Thread.sleep(forTimeInterval: 0.080)
                return (Self.keepLogits(count: words.count), try Self.testConfig())
            },
            budget: 0.005
        )
        let timedOut = await slow.clean("Um, so we ship.", asr: .qwen3, casual: false, protectedTerms: [])
        XCTAssertNil(timedOut, "an expired budget fails open")

        let keepAll = CleanupV3Engine(scorer: { words, _, _ in
            (Self.keepLogits(count: words.count), try Self.testConfig())
        })
        let multiline = "First line stays.\n\nSecond line too."
        let kept = await keepAll.clean(multiline, asr: .qwen3, casual: false, protectedTerms: [])
        XCTAssertEqual(kept, multiline)
    }

    /// A scorer that marks every "uh" (with or without its comma) as a single filler.
    private static func fillerScorer() -> CleanupV3Engine.LineScorer {
        { words, _, _ in
            var logits = keepLogits(count: words.count)
            for (index, word) in words.enumerated() where word.lowercased().hasPrefix("uh") {
                logits[index].action = [Float](repeating: 0, count: 15)
                logits[index].action[3] = 20
            }
            var config = try testConfig()
            config.punctPair.bias[0] = 20
            return (logits, config)
        }
    }

    func testFastLocalStageCleansFailsOpenAndStaysOutOfSelectionsSecureAndVerbatim() async throws {
        let tagger = CleanupTagger(engine: CleanupV3Engine(scorer: Self.fillerScorer()))
        let stage = CleanupTaggerStage(tagger: tagger)
        func request(_ text: String, style: DictationStyle = .clean, selected: String? = nil, secure: Bool = false) -> DictationCleanupRequest {
            DictationCleanupRequest(
                text: text, style: style, appBundleID: "com.apple.Notes", vocabulary: DictationVocabulary(),
                selectedText: selected, isSecureTarget: secure
            )
        }
        let cleaned = try await stage.cleanup(request("We can, uh, ship today."))
        XCTAssertEqual(cleaned, "We can, ship today.")

        for blocked in [
            request("We can, uh, ship today.", style: .verbatim),
            request("We can, uh, ship today.", selected: "old text"),
            request("We can, uh, ship today.", secure: true),
        ] {
            do {
                _ = try await stage.cleanup(blocked)
                XCTFail("Fast Local must not run here")
            } catch {
                XCTAssertEqual(error as? CleanupTaggerStage.Failure, .notApplicable)
            }
        }

        // No model on disk: the stage fails at once and the pipeline keeps the formatter's text.
        let missing = CleanupTaggerStage(tagger: CleanupTagger(modelRoot: try temporaryFolder()))
        do {
            _ = try await missing.cleanup(request("We can, uh, ship today."))
            XCTFail("an uninstalled tagger must fail open")
        } catch {
            XCTAssertEqual(error as? CleanupTaggerStage.Failure, .notReady)
        }
        var prefs = MacDictationPreferences()
        prefs.perAppProfiles = false
        prefs.style = .clean
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "We can uh ship today", appBundleID: "com.apple.Notes", textBefore: nil, textAfter: nil,
                preferences: prefs, applyCleanupGuards: true
            ),
            cleanup: missing,
            cleanupDeadline: CleanupTaggerStage.deadline
        )
        XCTAssertEqual(output.cleanup, .failed)
        XCTAssertEqual(output.cleanedText, output.formattedText)
    }

    // MARK: - 8. Model store

    /// Serves fixed bytes for any URL, so installs run without the network.
    final class StubDownload: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var payload = Data()
        nonisolated(unsafe) static var status = 200

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.payload)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}

        static func session(serving data: Data, status: Int = 200) -> URLSession {
            payload = data
            self.status = status
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubDownload.self]
            return URLSession(configuration: configuration)
        }
    }

    private static func release(for data: Data, sha256: String? = nil) -> CleanupTaggerModel.Release {
        CleanupTaggerModel.Release(
            tag: "model-cleanup-tagger-test",
            asset: "HexCleanupTagger-test.zip",
            bytes: Int64(data.count),
            sha256: sha256 ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        )
    }

    func testModelStoreVerifiesBeforeUnpackingAndNeverMarksAFailedInstallComplete() async throws {
        let archive = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/runtime.json".utf8), contents: Data(Self.fixtureJSON().utf8)),
            PackedEntry(name: Data("cleanup-v3/tokenizer.json".utf8), contents: Data(try Self.tinyTokenizerJSON().utf8)),
            PackedEntry(name: Data("cleanup-v3/CleanupTaggerV3.mlpackage/Manifest.json".utf8), contents: Data("{}".utf8)),
        ])
        let root = try temporaryFolder()
        let target = CleanupTaggerModel.directory(in: root)
        func assertNothingInstalled(_ message: String) {
            XCTAssertNil(CleanupTaggerModel.installed(in: target), message)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(".complete").path), message)
        }

        let wrongSize = CleanupTaggerModel.Release(
            tag: "t", asset: "a.zip", bytes: Int64(archive.count) + 1, sha256: Self.release(for: archive).sha256
        )
        do {
            try await CleanupTaggerModel.install(root: root, release: wrongSize, session: StubDownload.session(serving: archive))
            XCTFail("size mismatch must fail")
        } catch {
            XCTAssertEqual((error as? PinnedModelInstaller.InstallError)?.reason, .sizeMismatch(got: Int64(archive.count), expected: Int64(archive.count) + 1))
        }
        assertNothingInstalled("size mismatch")

        do {
            try await CleanupTaggerModel.install(
                root: root, release: Self.release(for: archive, sha256: String(repeating: "0", count: 64)),
                session: StubDownload.session(serving: archive)
            )
            XCTFail("checksum mismatch must fail")
        } catch {
            XCTAssertEqual((error as? PinnedModelInstaller.InstallError)?.reason, .checksumMismatch)
        }
        assertNothingInstalled("checksum mismatch")

        do {
            try await CleanupTaggerModel.install(root: root, release: Self.release(for: archive), session: StubDownload.session(serving: archive, status: 404))
            XCTFail("HTTP error must fail")
        } catch {
            XCTAssertEqual((error as? PinnedModelInstaller.InstallError)?.reason, .badStatus(404))
        }
        assertNothingInstalled("HTTP 404")

        // Verified, but the bundle lacks its tokenizer: refused before anything compiles (only
        // the SHA-256-pinned package ever reaches Core ML's compiler), and nothing is marked.
        let incomplete = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/runtime.json".utf8), contents: Data(Self.fixtureJSON().utf8)),
            PackedEntry(name: Data("cleanup-v3/CleanupTaggerV3.mlpackage/Manifest.json".utf8), contents: Data("{}".utf8)),
        ])
        do {
            try await CleanupTaggerModel.install(root: root, release: Self.release(for: incomplete), session: StubDownload.session(serving: incomplete))
            XCTFail("a bundle missing files must fail")
        } catch {
            XCTAssertEqual((error as? PinnedModelInstaller.InstallError)?.reason, .invalidBundle)
        }
        assertNothingInstalled("missing tokenizer")

        // A download that stopped halfway goes on from there: its checksum matches, so only the
        // missing file stops it.
        let half = incomplete.count / 2
        try incomplete.prefix(half).write(to: CleanupTaggerModel.model(Self.release(for: incomplete)).partialURL(in: root))
        do {
            try await CleanupTaggerModel.install(
                root: root, release: Self.release(for: incomplete),
                session: StubDownload.session(serving: Data(incomplete.dropFirst(half)), status: 206)
            )
            XCTFail("a bundle missing files must fail")
        } catch {
            XCTAssertEqual((error as? PinnedModelInstaller.InstallError)?.reason, .invalidBundle)
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(leftovers, [], "no partial zip or staging folder is left behind")

        // An entry outside `cleanup-v3/` fails the whole archive.
        let stray = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/runtime.json".utf8), contents: Data(Self.fixtureJSON().utf8)),
            PackedEntry(name: Data("elsewhere.txt".utf8), contents: Data("x".utf8)),
        ])
        do {
            try await CleanupTaggerModel.install(root: root, release: Self.release(for: stray), session: StubDownload.session(serving: stray))
            XCTFail("an entry outside the root must fail")
        } catch {}
        assertNothingInstalled("stray entry")
    }

    /// Opt-in: `AFTERWORD_CLEANUP_TAGGER_ZIP=<HexCleanupTagger-3-macos.zip> swift test`.
    func testRealModelInstallsFromItsPinnedZipAndCleans() async throws {
        guard let path = ProcessInfo.processInfo.environment["AFTERWORD_CLEANUP_TAGGER_ZIP"] else {
            throw XCTSkip("set AFTERWORD_CLEANUP_TAGGER_ZIP to the release's zip")
        }
        let archive = try Data(contentsOf: URL(fileURLWithPath: path))
        let root = try temporaryFolder()
        let installed = try await CleanupTaggerModel.install(root: root, session: StubDownload.session(serving: archive))
        XCTAssertNotNil(CleanupTaggerModel.installed(in: installed))

        let tagger = CleanupTagger(modelRoot: root)
        let cold = await tagger.cleanIfLoaded("We can, uh, ship today.", casual: false, protectedTerms: [])
        XCTAssertNil(cold, "a cold model never makes a dictation wait")
        let loaded = await tagger.warm()
        XCTAssertTrue(loaded)
        for (text, expected) in [
            ("We can, uh, ship today.", "We can ship today."),
            ("Send the report on Tuesday, no wait, Wednesday.", "Send the report on Wednesday."),
            ("Keep useState and --no-verify unchanged.", "Keep useState and --no-verify unchanged."),
            ("The third attempt failed with status code 503.", "The third attempt failed with status code 503."),
            ("Let's meet at 1830.", "Let's meet at 18:30."),
        ] {
            let cleaned = await tagger.cleanIfLoaded(text, casual: false, protectedTerms: ["useState"])
            XCTAssertEqual(cleaned, expected, text)
        }
        let stage = CleanupTaggerStage(tagger: tagger)
        var prefs = MacDictationPreferences()
        prefs.perAppProfiles = false
        prefs.style = .clean
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "Push the build to staging, no wait, production.", appBundleID: "com.apple.Notes",
                textBefore: nil, textAfter: nil, preferences: prefs, applyCleanupGuards: true
            ),
            cleanup: stage,
            cleanupDeadline: CleanupTaggerStage.deadline
        )
        XCTAssertEqual(output.cleanup, .applied)
        XCTAssertEqual(output.insertionText, "Push the build to production.")
    }
}
#endif
