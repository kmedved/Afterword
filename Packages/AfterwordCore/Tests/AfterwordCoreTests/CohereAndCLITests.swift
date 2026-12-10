import Foundation
import Testing
@testable import AfterwordCore

@Suite("Cohere Model Catalog, Quality Ranking, and CLI Extensions")
struct CohereAndCLITests {
    @Test("Cohere catalog defines 2B GPU and 2.0 Nano ANE presets and 14 supported languages")
    func catalogPresetsAndLanguages() {
        #expect(CohereModelCatalog.engineID == "cohere")
        #expect(CohereModelCatalog.presets.count == 2)
        #expect(CohereModelCatalog.preset(for: CohereModelCatalog.cohere2BID)?.isNano == false)
        #expect(CohereModelCatalog.preset(for: CohereModelCatalog.cohereNanoID)?.isNano == true)
        #expect(CohereModelCatalog.supportedLanguageCodes.count == 14)

        #expect(CohereModelCatalog.supportsLocale(nil))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "en_US")))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "ja_JP")))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "ar_SA")))
        #expect(!CohereModelCatalog.supportsLocale(Locale(identifier: "sv_SE")))

        #expect(CohereModelCatalog.languageKey(for: nil) == "auto")
        #expect(CohereModelCatalog.languageKey(for: Locale(identifier: "fr_CA")) == "fr")
        #expect(CohereModelCatalog.languageKey(for: Locale(identifier: "sv_SE")) == "auto")
    }

    @Test("SHA256SUMS parser validates digests and rejects path traversal")
    func sha256SumsParser() throws {
        let validDigestA = String(repeating: "a", count: 64)
        let validDigestB = String(repeating: "0123456789abcdef", count: 4)
        let manifest = """
        # comment line
        \(validDigestA)  cohere_v2.json
        \(validDigestB)  CohereEncoder1.mlmodelc/weights/weight.bin
        """
        let entries = try CohereModelCatalog.parseSHA256Sums(manifest)
        #expect(entries.count == 2)
        #expect(entries[0] == .init(sha256: validDigestA, relativePath: "cohere_v2.json"))
        #expect(entries[1] == .init(sha256: validDigestB, relativePath: "CohereEncoder1.mlmodelc/weights/weight.bin"))

        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("\(validDigestA)  ../escape.bin")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("\(validDigestA)  /etc/passwd")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("not-a-sha256  cohere_v2.json")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("   \n# only comment\n")
        }
    }

    @Test("TranscriptModelQuality ranks Cohere 2B above Cohere 2.0 Nano")
    func qualityRanking() {
        let twoB = TranscriptModelQuality.rank(engine: CohereModelCatalog.engineID, model: CohereModelCatalog.cohere2BID)
        let nano = TranscriptModelQuality.rank(engine: CohereModelCatalog.engineID, model: CohereModelCatalog.cohereNanoID)
        #expect(twoB != nil && nano != nil && twoB! > nano!)
        #expect(TranscriptModelQuality.isLower(CohereModelCatalog.cohereNanoID, than: CohereModelCatalog.cohere2BID, engine: CohereModelCatalog.engineID))
    }

    @Test("AfterwordCLI supports --engine cohere and `dictation last`")
    func cliCohereAndDictationLast() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-cli-cohere-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = FileRecordingRepository(rootURL: root)
        let id = UUID()
        let created = Date(timeIntervalSince1970: 1_760_000_000)
        let audioTmp = root.appendingPathComponent("clip.aac")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sampleBytes = Data([0xFF, 0xF1, 0x50, 0x80])
        try sampleBytes.write(to: audioTmp)
        let digest = AudioDigest.sha256Hex(data: sampleBytes)
        let manifest = RecordingManifest(
            id: id,
            createdAt: created,
            sourceDevice: .mac,
            audioFilename: "audio.aac",
            durationMs: 4_000,
            audioByteCount: 4,
            audioSHA256: digest,
            title: "Architecture Chat"
        )
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: audioTmp)
        let transcript = Transcript(
            recordingId: id,
            engine: CohereModelCatalog.engineID,
            model: CohereModelCatalog.cohere2BID,
            localeIdentifier: "en_US",
            completedAt: created.addingTimeInterval(5),
            segments: [TranscriptSegment(startMs: 0, endMs: 4_000, text: "Cohere Transcribe two works offline.")]
        )
        try await repo.saveTranscript(transcript)

        let showOut = await AfterwordCLI.run(
            arguments: ["show", "latest", "--engine", "cohere", "--format", "markdown", "--root", root.path]
        )
        #expect(showOut.exitCode == 0)
        #expect(showOut.stdout.contains("Cohere (Transcribe 2 (2B))"))
        #expect(showOut.stdout.contains("Cohere Transcribe two works offline."))

        // Dictation history read-only CLI
        var history = DictationHistory()
        history.add(
            DictationHistoryEntry(
                createdAt: created,
                text: "First dictation",
                rawText: "first dictation",
                engineID: ParakeetModelCatalog.engineID,
                model: ParakeetModelCatalog.fluidSpeechProID,
                style: .clean,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                audioDurationMs: 1_200,
                insertion: .accessibility,
                timings: DictationStageTimings()
            ),
            now: created,
            retention: 86_400 * 30
        )
        history.add(
            DictationHistoryEntry(
                createdAt: created.addingTimeInterval(60),
                text: "Run swift test --verbose",
                rawText: "run swift test dash dash verbose",
                engineID: CohereModelCatalog.engineID,
                model: CohereModelCatalog.cohereNanoID,
                style: .clean,
                appBundleID: "com.t3tools.t3code",
                appName: "T3 Code",
                audioDurationMs: 1_800,
                insertion: .paste,
                timings: DictationStageTimings()
            ),
            now: created.addingTimeInterval(60),
            retention: 86_400 * 30
        )
        let historyURL = root.appendingPathComponent("Dictation", isDirectory: true).appendingPathComponent("History.json")
        try history.save(to: historyURL)

        let lastText = await AfterwordCLI.run(arguments: ["dictation", "last", "--root", root.path])
        #expect(lastText.exitCode == 0)
        #expect(lastText.stdout == "Run swift test --verbose\n")

        let lastJSON = await AfterwordCLI.run(arguments: ["dictation", "last", "--json", "--root", root.path])
        #expect(lastJSON.exitCode == 0)
        #expect(lastJSON.stdout.contains("\"engine\" : \"cohere\""))
        #expect(lastJSON.stdout.contains("Run swift test --verbose"))

        let listOut = await AfterwordCLI.run(arguments: ["dictation", "last", "--limit", "2", "--root", root.path])
        #expect(listOut.exitCode == 0)
        #expect(listOut.stdout.contains("Run swift test --verbose"))
        #expect(listOut.stdout.contains("First dictation"))
    }

    @Test("CohereMetal catalog metadata, dictation choice, and live session configuration")
    func metalCatalogAndDictationChoice() throws {
        let twoB = try #require(CohereModelCatalog.preset(for: CohereModelCatalog.cohere2BID))
        let nano = try #require(CohereModelCatalog.preset(for: CohereModelCatalog.cohereNanoID))
        #expect(twoB.hfRepoID == "CohereLabs/cohere-transcribe-2.0")
        #expect(nano.hfRepoID == "CohereLabs/cohere-transcribe-2.0-nano")
        #expect(CohereRuntimeBackend.metal4.displayName == "Metal 4 GPU")
        #expect(CohereRuntimeBackend.coreML.displayName == "Core ML")

        #expect(MacDictationEngineChoice.cohere2B.engineID == CohereModelCatalog.engineID)
        #expect(MacDictationEngineChoice.cohere2B.cohereVariantID == CohereModelCatalog.cohere2BID)
        #expect(MacDictationEngineChoice.cohereNano.cohereVariantID == CohereModelCatalog.cohereNanoID)
        #expect(MacDictationEngineChoice.parakeet.cohereVariantID == nil)

        var prefs = MacDictationPreferences()
        prefs.engine = .cohere2B
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(MacDictationPreferences.self, from: encoded)
        #expect(decoded.engine == .cohere2B)
        #expect(LiveTranscriptionSession.Configuration.cohere2BDictation.maxSegmentSeconds == 20.0)
        #expect(!LiveTranscriptionSession.Configuration.cohere2BDictation.emitTimingsOnFinalCommit)
    }

    @Test("Slaney mel filterbank and Hann window match HuggingFace CohereAsrFeatureExtractor reference")
    func slaneyMelAndHannWindow() {
        let fb = CohereMelFilterbank.slaney(sampleRate: 16_000, nFFT: 512, numMels: 128)
        #expect(fb.count == 128 * 257)
        let minVal = fb.min() ?? -1
        let maxVal = fb.max() ?? -1
        let sumVal = fb.reduce(0, +)
        #expect(minVal == 0)
        #expect(abs(maxVal - 0.042366076) < 1e-5)
        #expect(abs(sumVal - 4.0904875) < 1e-3)

        let win = CohereMelFilterbank.hannWindow(length: 400)
        #expect(win.count == 400)
        #expect(abs(win[0]) < 1e-6)
        #expect(abs(win[399]) < 1e-6)
        #expect(abs(win[199] - 1.0) < 1e-4)
    }

    @Test("Pure-Swift SafetensorsFile and CohereMetalModelConverter convert mini checkpoint with BatchNorm fold and alignment heads")
    func safetensorsAndMetalConverterRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-cohere-metal-conv-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tmp.appendingPathComponent("src", isDirectory: true)
        let outDir = tmp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(
            at: srcDir.appendingPathComponent("alignment_tokenizer", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Mini Cohere-like config (D=8, F=16, heads=2, decDim=8, kvHeads=1, headDim=4, decFFN=16, vocab=16, ctc=8, bndH=4)
        let D = 8, F = 16, DD = 8, decFFN = 16, vocab = 16, ctc = 8, bh = 4, bk = 5, ks = 3
        let configJSON = """
        {
          "encoder_config": {
            "hidden_size": \(D),
            "num_hidden_layers": 1,
            "num_attention_heads": 2,
            "intermediate_size": \(F),
            "conv_kernel_size": \(ks),
            "rms_norm_eps": 1e-6,
            "rope_parameters": { "rope_theta": 10000.0 }
          },
          "decoder_config": {
            "vocab_size": \(vocab),
            "hidden_size": \(DD),
            "num_hidden_layers": 1,
            "num_attention_heads": 2,
            "num_key_value_heads": 1,
            "head_dim": 4,
            "intermediate_size": \(decFFN),
            "rms_norm_eps": 1e-6,
            "rope_parameters": { "rope_theta": 10000.0 },
            "max_position_embeddings": 128
          },
          "alignment_head_config": {
            "word_timestamp_layer": 0,
            "vocab_size": \(ctc),
            "word_boundary_layer": 0,
            "hidden_size": \(bh),
            "kernel_size": \(bk),
            "word_boundary_dilations": [1]
          },
          "eos_token_id": 3
        }
        """
        try Data(configJSON.utf8).write(to: srcDir.appendingPathComponent("config.json"))
        try Data("{\"feature_size\":128,\"n_fft\":512,\"hop_length\":160,\"win_length\":400}".utf8)
            .write(to: srcDir.appendingPathComponent("processor_config.json"))
        try Data("{\"max_length\":128}".utf8)
            .write(to: srcDir.appendingPathComponent("generation_config.json"))

        let tokJSON = """
        {
          "model": { "vocab": { "▁": 13, "<|en|>": 6, "<|fr|>": 7, "<|unklang|>": 5, "<|verbatim|>": 8, "<|clean|>": 9, "▁hi": 10 } },
          "added_tokens": [
            { "id": 3, "content": "<|endoftext|>" },
            { "id": 4, "content": "<|startoftranscript|>" },
            { "id": 5, "content": "<|unklang|>" },
            { "id": 6, "content": "<|en|>" },
            { "id": 7, "content": "<|fr|>" },
            { "id": 8, "content": "<|verbatim|>" },
            { "id": 9, "content": "<|clean|>" }
          ]
        }
        """
        try Data(tokJSON.utf8).write(to: srcDir.appendingPathComponent("tokenizer.json"))
        // Use a non-fallback blank ID (3 != ctc - 1) so alignment_tokenizer lookup is genuinely exercised.
        let alignTokJSON = """
        { "model": { "vocab": { "▁hi": 1, "▁": 3 } }, "added_tokens": [] }
        """
        try Data(alignTokJSON.utf8).write(
            to: srcDir.appendingPathComponent("alignment_tokenizer/tokenizer.json")
        )

        // Build synthetic BF16 safetensors file with known values to test BatchNorm fold and bridge matmul.
        var payload = Data()
        var header: [String: Any] = [:]
        func addBF16(_ name: String, shape: [Int], values: [Float]) {
            let start = payload.count
            for v in values {
                let u = v.bitPattern >> 16
                var le = UInt16(u & 0xFFFF).littleEndian
                withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
            }
            header[name] = ["dtype": "BF16", "shape": shape, "data_offsets": [start, payload.count]]
        }
        func zeros(_ n: Int) -> [Float] { [Float](repeating: 0, count: n) }
        func ones(_ n: Int) -> [Float] { [Float](repeating: 1, count: n) }

        addBF16("encoder.pre_encode.conv.0.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addBF16("encoder.pre_encode.conv.0.bias", shape: [256], values: zeros(256))
        addBF16("encoder.pre_encode.conv.2.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addBF16("encoder.pre_encode.conv.2.bias", shape: [256], values: zeros(256))
        addBF16("encoder.pre_encode.conv.3.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        addBF16("encoder.pre_encode.conv.3.bias", shape: [256], values: zeros(256))
        addBF16("encoder.pre_encode.conv.5.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addBF16("encoder.pre_encode.conv.5.bias", shape: [256], values: zeros(256))
        addBF16("encoder.pre_encode.conv.6.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        addBF16("encoder.pre_encode.conv.6.bias", shape: [256], values: zeros(256))
        addBF16("encoder.pre_encode.out.weight", shape: [D, 4096], values: zeros(D * 4096))
        addBF16("encoder.pre_encode.out.bias", shape: [D], values: zeros(D))

        for ff in ["feed_forward1", "feed_forward2"] {
            addBF16("encoder.layers.0.\(ff).gate_proj.weight", shape: [F, D], values: zeros(F * D))
            addBF16("encoder.layers.0.\(ff).gate_proj.bias", shape: [F], values: zeros(F))
            addBF16("encoder.layers.0.\(ff).up_proj.weight", shape: [F, D], values: zeros(F * D))
            addBF16("encoder.layers.0.\(ff).up_proj.bias", shape: [F], values: zeros(F))
            addBF16("encoder.layers.0.\(ff).down_proj.weight", shape: [D, F], values: zeros(D * F))
            addBF16("encoder.layers.0.\(ff).down_proj.bias", shape: [D], values: zeros(D))
        }
        addBF16("encoder.layers.0.self_attn.linear_q.weight", shape: [D, D], values: zeros(D * D))
        addBF16("encoder.layers.0.self_attn.linear_k.weight", shape: [D, D], values: zeros(D * D))
        addBF16("encoder.layers.0.self_attn.linear_v.weight", shape: [D, D], values: zeros(D * D))
        addBF16("encoder.layers.0.self_attn.linear_out.weight", shape: [D, D], values: zeros(D * D))
        addBF16("encoder.layers.0.self_attn.linear_out.bias", shape: [D], values: zeros(D))
        addBF16("encoder.layers.0.self_attn.q_norm.weight", shape: [D / 2], values: ones(D / 2))
        addBF16("encoder.layers.0.self_attn.k_norm.weight", shape: [D / 2], values: ones(D / 2))
        addBF16("encoder.layers.0.conv.pointwise_conv1.weight", shape: [2 * D, D, 1], values: zeros(2 * D * D))
        addBF16("encoder.layers.0.conv.pointwise_conv1.bias", shape: [2 * D], values: zeros(2 * D))
        // Distinct per-channel BatchNorm fold values: verify every channel & kernel tap.
        var dwW = [Float](repeating: 0, count: D * ks)
        var dwB = [Float](repeating: 0, count: D)
        var bnW = [Float](repeating: 0, count: D)
        var bnB = [Float](repeating: 0, count: D)
        var bnMean = [Float](repeating: 0, count: D)
        var bnVar = [Float](repeating: 0, count: D)
        for ch in 0..<D {
            for k in 0..<ks {
                dwW[ch * ks + k] = Float(ch + 1) * 0.5 + Float(k) * 0.25
            }
            dwB[ch] = Float(ch) * 0.25 + 0.5
            bnW[ch] = Float(ch + 2)
            bnB[ch] = Float(ch) * 0.125 - 0.5
            bnMean[ch] = Float(ch) * 0.5
            bnVar[ch] = Float((ch + 1) * (ch + 1)) // exact integer sqrt
        }
        addBF16("encoder.layers.0.conv.depthwise_conv.weight", shape: [D, 1, ks], values: dwW)
        addBF16("encoder.layers.0.conv.depthwise_conv.bias", shape: [D], values: dwB)
        addBF16("encoder.layers.0.conv.batch_norm.weight", shape: [D], values: bnW)
        addBF16("encoder.layers.0.conv.batch_norm.bias", shape: [D], values: bnB)
        addBF16("encoder.layers.0.conv.batch_norm.running_mean", shape: [D], values: bnMean)
        addBF16("encoder.layers.0.conv.batch_norm.running_var", shape: [D], values: bnVar)
        addBF16("encoder.layers.0.conv.pointwise_conv2.weight", shape: [D, D, 1], values: zeros(D * D))
        addBF16("encoder.layers.0.conv.pointwise_conv2.bias", shape: [D], values: zeros(D))
        for n in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
            addBF16("encoder.layers.0.\(n).weight", shape: [D], values: ones(D))
        }
        addBF16("encoder.final_norm.weight", shape: [D], values: ones(D))

        addBF16("transf_decoder._decoder.embedding.token_embedding.weight", shape: [vocab, DD], values: zeros(vocab * DD))
        // Non-symmetric, non-commuting matrices so transpose or swapped order (`bridge @ crossK`) fails.
        var bridge = zeros(DD * D)
        var crossK = zeros(DD * DD)
        for r in 0..<DD {
            for c in 0..<D {
                bridge[r * D + c] = Float(((r + 1) * 3 + c) % 7) * 0.25 - 0.5
            }
            for c in 0..<DD {
                crossK[r * DD + c] = Float(((r * 2 + c * 5 + 1) % 9)) * 0.25 - 1.0
            }
        }
        addBF16("transf_decoder._decoder.encoder_bridge.weight", shape: [DD, D], values: bridge)
        addBF16("transf_decoder._decoder.final_norm.weight", shape: [DD], values: ones(DD))
        addBF16("transf_decoder._decoder.layers.0.self_attention.q_proj.weight", shape: [DD, DD], values: zeros(DD * DD))
        addBF16("transf_decoder._decoder.layers.0.self_attention.k_proj.weight", shape: [4, DD], values: zeros(4 * DD))
        addBF16("transf_decoder._decoder.layers.0.self_attention.v_proj.weight", shape: [4, DD], values: zeros(4 * DD))
        addBF16("transf_decoder._decoder.layers.0.self_attention.o_proj.weight", shape: [DD, DD], values: zeros(DD * DD))
        addBF16("transf_decoder._decoder.layers.0.self_attention.q_norm.weight", shape: [4], values: ones(4))
        addBF16("transf_decoder._decoder.layers.0.self_attention.k_norm.weight", shape: [4], values: ones(4))
        addBF16("transf_decoder._decoder.layers.0.cross_attention.q_proj.weight", shape: [DD, DD], values: zeros(DD * DD))
        addBF16("transf_decoder._decoder.layers.0.cross_attention.k_proj.weight", shape: [DD, DD], values: crossK)
        addBF16("transf_decoder._decoder.layers.0.cross_attention.v_proj.weight", shape: [DD, DD], values: zeros(DD * DD))
        addBF16("transf_decoder._decoder.layers.0.cross_attention.o_proj.weight", shape: [DD, DD], values: zeros(DD * DD))
        addBF16("transf_decoder._decoder.layers.0.cross_attention.q_norm.weight", shape: [4], values: ones(4))
        addBF16("transf_decoder._decoder.layers.0.cross_attention.k_norm.weight", shape: [4], values: ones(4))
        addBF16("transf_decoder._decoder.layers.0.ffn.gate_proj.weight", shape: [decFFN, DD], values: zeros(decFFN * DD))
        addBF16("transf_decoder._decoder.layers.0.ffn.up_proj.weight", shape: [decFFN, DD], values: zeros(decFFN * DD))
        addBF16("transf_decoder._decoder.layers.0.ffn.down_proj.weight", shape: [DD, decFFN], values: zeros(DD * decFFN))
        addBF16("transf_decoder._decoder.layers.0.self_norm.weight", shape: [DD], values: ones(DD))
        addBF16("transf_decoder._decoder.layers.0.cross_norm.weight", shape: [DD], values: ones(DD))
        addBF16("transf_decoder._decoder.layers.0.ffn_norm.weight", shape: [DD], values: ones(DD))

        // Alignment head tensors
        addBF16("aux_ctc.heads.0.net.1.weight", shape: [ctc, D, 1], values: zeros(ctc * D))
        addBF16("aux_ctc.heads.0.net.1.bias", shape: [ctc], values: zeros(ctc))
        addBF16("aux_ctc.boundary_head.enc_proj.weight", shape: [bh, D], values: zeros(bh * D))
        addBF16("aux_ctc.boundary_head.enc_proj.bias", shape: [bh], values: zeros(bh))
        addBF16("aux_ctc.boundary_head.sub", shape: [8, bh], values: zeros(8 * bh))
        addBF16("aux_ctc.boundary_head.mel_proj.weight", shape: [bh, 128, bk], values: zeros(bh * 128 * bk))
        addBF16("aux_ctc.boundary_head.mel_proj.bias", shape: [bh], values: zeros(bh))
        addBF16("aux_ctc.boundary_head.blocks.0.norm.weight", shape: [bh], values: ones(bh))
        addBF16("aux_ctc.boundary_head.blocks.0.norm.bias", shape: [bh], values: zeros(bh))
        addBF16("aux_ctc.boundary_head.blocks.0.conv.weight", shape: [bh, bh, bk], values: zeros(bh * bh * bk))
        addBF16("aux_ctc.boundary_head.blocks.0.conv.bias", shape: [bh], values: zeros(bh))
        addBF16("aux_ctc.boundary_head.blocks.0.pw.weight", shape: [bh, bh, 1], values: zeros(bh * bh))
        addBF16("aux_ctc.boundary_head.blocks.0.pw.bias", shape: [bh], values: zeros(bh))
        addBF16("aux_ctc.boundary_head.out.weight", shape: [2, bh, 1], values: zeros(2 * bh))
        addBF16("aux_ctc.boundary_head.out.bias", shape: [2], values: zeros(2))

        let headerBytes = try JSONSerialization.data(withJSONObject: header)
        var sfData = Data()
        var headerLenLE = UInt64(headerBytes.count).littleEndian
        withUnsafeBytes(of: &headerLenLE) { sfData.append(contentsOf: $0) }
        sfData.append(headerBytes)
        sfData.append(payload)
        try sfData.write(to: srcDir.appendingPathComponent("model.safetensors"))

        let index = try CohereMetalModelConverter.convert(
            sourceDirectory: srcDir,
            outputDirectory: outDir,
            modelID: "CohereLabs/cohere-transcribe-test"
        )
        #expect(index.format_version == CohereMetalModelConverter.currentFormatVersion)
        #expect(index.config.alignment?.ctc_classes == ctc)
        #expect(index.config.alignment?.blank == 3)
        #expect(index.config.tokens.languages["en"] == 6)
        #expect(index.config.tokens.languages["fr"] == 7)
        #expect(index.config.tokens.languages["auto"] == 5)
        #expect(index.config.tokens.modes["verbatim"] == 8)
        #expect(index.config.tokens.modes["clean"] == 9)

        let weightsData = try Data(contentsOf: outDir.appendingPathComponent("weights.bin"))
        #expect(weightsData.count % CohereMetalModelConverter.pageAlignment == 0)
        for (_, entry) in index.tensors {
            #expect(entry.offset % CohereMetalModelConverter.pageAlignment == 0)
        }

        // Verify per-channel BatchNorm fold across every channel and kernel tap.
        let dwWEntry = try #require(index.tensors["enc.0.conv.dw.w"])
        let dwBEntry = try #require(index.tensors["enc.0.conv.dw.b"])
        let bnEps: Float = 1e-5
        for ch in 0..<D {
            let scale = bnW[ch] / sqrt(bnVar[ch] + bnEps)
            let expectedB = (dwB[ch] - bnMean[ch]) * scale + bnB[ch]
            let actualB = weightsData.withUnsafeBytes { raw in
                raw.baseAddress!.advanced(by: dwBEntry.offset).assumingMemoryBound(to: Float.self)[ch]
            }
            #expect(abs(actualB - expectedB) < 2e-2)
            for k in 0..<ks {
                let expectedW = dwW[ch * ks + k] * scale
                let actualW = weightsData.withUnsafeBytes { raw in
                    raw.baseAddress!.advanced(by: dwWEntry.offset).assumingMemoryBound(to: Float.self)[ch * ks + k]
                }
                #expect(abs(actualW - expectedW) < 2e-2)
            }
        }

        // Verify every element of non-commuting `crossK @ bridge` in `dec.0.cross.kv.w`.
        let crossEntry = try #require(index.tensors["dec.0.cross.kv.w"])
        for r in 0..<DD {
            for c in 0..<D {
                var expected: Float = 0
                for p in 0..<DD {
                    expected += crossK[r * DD + p] * bridge[p * D + c]
                }
                let bits = weightsData.withUnsafeBytes { raw in
                    raw.baseAddress!.advanced(by: crossEntry.offset).assumingMemoryBound(to: UInt16.self)[r * D + c]
                }
                let actual = CohereMetalModelConverter.float16BitsToFloat(bits)
                #expect(abs(actual - expected) < 5e-2)
            }
        }
    }

    @Test("SafetensorsFile throws cleanly on malformed headers, negative/overflowing shapes, bounds, and dtypes")
    func safetensorsErrorPaths() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-sf-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func writeRaw(_ name: String, headerLen: UInt64, body: Data = Data()) throws -> URL {
            let url = tmp.appendingPathComponent(name)
            var data = Data()
            var le = headerLen.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            data.append(body)
            try data.write(to: url)
            return url
        }

        func writeJSON(_ name: String, json: String, payload: Data = Data()) throws -> URL {
            let hdr = Data(json.utf8)
            var body = hdr
            body.append(payload)
            return try writeRaw(name, headerLen: UInt64(hdr.count), body: body)
        }

        // 1. Truncated (< 8 bytes)
        let truncURL = tmp.appendingPathComponent("trunc.safetensors")
        try Data([1, 2, 3]).write(to: truncURL)
        #expect(throws: SafetensorsFile.SafetensorsError.truncatedHeader) {
            _ = try SafetensorsFile(url: truncURL)
        }

        // 2. Oversized header length (> 64 MiB)
        let hugeLen: UInt64 = SafetensorsFile.maxHeaderBytes + 1
        let hugeURL = try writeRaw("huge.safetensors", headerLen: hugeLen)
        #expect(throws: SafetensorsFile.SafetensorsError.headerTooLarge(hugeLen)) {
            _ = try SafetensorsFile(url: hugeURL)
        }

        // 3. Negative dimension in shape
        let negURL = try writeJSON("neg.safetensors", json: #"{"t":{"dtype":"F32","shape":[-2,4],"data_offsets":[0,0]}}"#)
        #expect(throws: SafetensorsFile.SafetensorsError.invalidHeaderJSON("negative dimension in 't'")) {
            _ = try SafetensorsFile(url: negURL)
        }

        // 4. Shape element count overflow
        let ovfURL = try writeJSON(
            "ovf.safetensors",
            json: #"{"t":{"dtype":"F32","shape":[1073741824,1073741824,16],"data_offsets":[0,0]}}"#
        )
        #expect(throws: SafetensorsFile.SafetensorsError.invalidHeaderJSON("shape element count overflow in 't'")) {
            _ = try SafetensorsFile(url: ovfURL)
        }

        // 5. Out-of-bounds data_offsets
        let oobURL = try writeJSON("oob.safetensors", json: #"{"t":{"dtype":"F32","shape":[2],"data_offsets":[0,16]}}"#, payload: Data(count: 8))
        #expect(throws: SafetensorsFile.SafetensorsError.outOfBounds("t")) {
            _ = try SafetensorsFile(url: oobURL)
        }

        // 6. Unsupported dtype
        let badDtypeURL = try writeJSON("dtype.safetensors", json: #"{"t":{"dtype":"I64","shape":[1],"data_offsets":[0,8]}}"#, payload: Data(count: 8))
        let badDtypeSF = try SafetensorsFile(url: badDtypeURL)
        #expect(throws: SafetensorsFile.SafetensorsError.unsupportedDType("t", "I64")) {
            _ = try badDtypeSF.readFloats("t")
        }

        // 7. Byte count mismatch vs declared shape
        let mismatchURL = try writeJSON("mismatch.safetensors", json: #"{"t":{"dtype":"F32","shape":[4],"data_offsets":[0,8]}}"#, payload: Data(count: 8))
        let mismatchSF = try SafetensorsFile(url: mismatchURL)
        #expect(throws: SafetensorsFile.SafetensorsError.outOfBounds("t")) {
            _ = try mismatchSF.readFloats("t")
        }
    }

    @Test("Per-row INT8 and group-32 Q4 quantizers match Metal 4 layouts and upgrade FP16 checkpoints atomically")
    func q8q4QuantizationAndInPlaceUpgrade() throws {
        // 1. Per-row symmetric INT8: normal row + all-zero row
        let rows = 2, cols = 4
        let i8Input: [Float] = [
            -2.54, 0.0, 1.27, 2.54,
             0.0,  0.0, 0.0,  0.0,
        ]
        let (q8, s8) = CohereMetalModelConverter.quantizeInt8PerRow(i8Input, rows: rows, cols: cols)
        #expect(q8 == [-127, 0, 64, 127, 0, 0, 0, 0])
        #expect(abs(s8[0] - 0.02) < 1e-6)
        #expect(s8[1] == 0)

        // 2. Group-32 asymmetric Q4 nibble layout (low nibble = j in 0..15, high nibble = j + 16)
        let q4Cols = 32
        var q4Input = [Float](repeating: 0, count: 2 * q4Cols)
        for j in 0..<q4Cols {
            q4Input[j] = Float(j) * 0.5 - 8.0 // range [-8.0, 7.5], step 0.5
        }
        // Row 1: constant values (zero range)
        for j in 0..<q4Cols { q4Input[q4Cols + j] = 1.5 }
        let (packed, sm) = try CohereMetalModelConverter.quantizeQ4Group32(q4Input, rows: 2, cols: q4Cols)
        #expect(packed.count == 2 * 16)
        #expect(sm.count == 2 * 2)
        let scale0 = CohereMetalModelConverter.float16BitsToFloat(sm[0])
        let off0 = CohereMetalModelConverter.float16BitsToFloat(sm[1])
        for j in 0..<16 {
            let byte = packed[j]
            let lo = Float(byte & 0x0F) * scale0 + off0
            let hi = Float(byte >> 4) * scale0 + off0
            #expect(abs(lo - q4Input[j]) <= scale0 * 0.55)
            #expect(abs(hi - q4Input[j + 16]) <= scale0 * 0.55)
        }
        // Constant row: scale == 0, offset == 1.5, all nibbles == 0
        #expect(CohereMetalModelConverter.float16BitsToFloat(sm[2]) == 0)
        #expect(abs(CohereMetalModelConverter.float16BitsToFloat(sm[3]) - 1.5) < 1e-3)
        for j in 0..<16 { #expect(packed[16 + j] == 0) }

        // 3. Full FP16 -> Q8/Q4 atomic directory upgrade (DD = 32 so Q4 decoder + dec.head.w are exercised)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-cohere-q8q4-upgrade-\(UUID().uuidString)", isDirectory: true)
        let srcDir = tmp.appendingPathComponent("src", isDirectory: true)
        let fp16Dir = tmp.appendingPathComponent("fp16", isDirectory: true)
        try FileManager.default.createDirectory(
            at: srcDir.appendingPathComponent("alignment_tokenizer", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tmp) }

        let D = 32, F = 64, DD = 32, decFFN = 64, vocab = 16, ctc = 8, bh = 4, bk = 5, ks = 3
        let configJSON = """
        {
          "encoder_config": {
            "hidden_size": \(D), "num_hidden_layers": 1, "num_attention_heads": 2,
            "intermediate_size": \(F), "conv_kernel_size": \(ks), "rms_norm_eps": 1e-6,
            "rope_parameters": { "rope_theta": 10000.0 }
          },
          "decoder_config": {
            "vocab_size": \(vocab), "hidden_size": \(DD), "num_hidden_layers": 1,
            "num_attention_heads": 2, "num_key_value_heads": 1, "head_dim": 16,
            "intermediate_size": \(decFFN), "rms_norm_eps": 1e-6,
            "rope_parameters": { "rope_theta": 10000.0 }, "max_position_embeddings": 128
          },
          "alignment_head_config": {
            "word_timestamp_layer": 0, "vocab_size": \(ctc), "word_boundary_layer": 0,
            "hidden_size": \(bh), "kernel_size": \(bk), "word_boundary_dilations": [1]
          },
          "eos_token_id": 3
        }
        """
        try Data(configJSON.utf8).write(to: srcDir.appendingPathComponent("config.json"))
        try Data("{\"feature_size\":128,\"n_fft\":512,\"hop_length\":160,\"win_length\":400}".utf8)
            .write(to: srcDir.appendingPathComponent("processor_config.json"))
        try Data("{\"max_length\":128}".utf8).write(to: srcDir.appendingPathComponent("generation_config.json"))
        try Data("""
        {"model":{"vocab":{"▁":13,"<|en|>":6,"<|unklang|>":5,"<|verbatim|>":8,"<|clean|>":9}},"added_tokens":[{"id":3,"content":"<|endoftext|>"},{"id":4,"content":"<|startoftranscript|>"},{"id":5,"content":"<|unklang|>"},{"id":6,"content":"<|en|>"},{"id":8,"content":"<|verbatim|>"},{"id":9,"content":"<|clean|>"}]}
        """.utf8).write(to: srcDir.appendingPathComponent("tokenizer.json"))
        try Data(#"{"model":{"vocab":{"▁":3}},"added_tokens":[]}"#.utf8)
            .write(to: srcDir.appendingPathComponent("alignment_tokenizer/tokenizer.json"))

        var payload = Data()
        var header: [String: Any] = [:]
        func addF32(_ name: String, shape: [Int], values: [Float]) {
            let start = payload.count
            values.withUnsafeBytes { payload.append(contentsOf: $0) }
            header[name] = ["dtype": "F32", "shape": shape, "data_offsets": [start, payload.count]]
        }
        func ramp(_ n: Int) -> [Float] { (0..<n).map { Float(($0 % 31) - 15) * 0.1 } }
        func zeros(_ n: Int) -> [Float] { [Float](repeating: 0, count: n) }
        func ones(_ n: Int) -> [Float] { [Float](repeating: 1, count: n) }

        addF32("encoder.pre_encode.conv.0.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addF32("encoder.pre_encode.conv.0.bias", shape: [256], values: zeros(256))
        addF32("encoder.pre_encode.conv.2.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addF32("encoder.pre_encode.conv.2.bias", shape: [256], values: zeros(256))
        addF32("encoder.pre_encode.conv.3.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        addF32("encoder.pre_encode.conv.3.bias", shape: [256], values: zeros(256))
        addF32("encoder.pre_encode.conv.5.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        addF32("encoder.pre_encode.conv.5.bias", shape: [256], values: zeros(256))
        addF32("encoder.pre_encode.conv.6.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        addF32("encoder.pre_encode.conv.6.bias", shape: [256], values: zeros(256))
        addF32("encoder.pre_encode.out.weight", shape: [D, 4096], values: zeros(D * 4096))
        addF32("encoder.pre_encode.out.bias", shape: [D], values: zeros(D))
        for ff in ["feed_forward1", "feed_forward2"] {
            addF32("encoder.layers.0.\(ff).gate_proj.weight", shape: [F, D], values: ramp(F * D))
            addF32("encoder.layers.0.\(ff).gate_proj.bias", shape: [F], values: zeros(F))
            addF32("encoder.layers.0.\(ff).up_proj.weight", shape: [F, D], values: ramp(F * D))
            addF32("encoder.layers.0.\(ff).up_proj.bias", shape: [F], values: zeros(F))
            addF32("encoder.layers.0.\(ff).down_proj.weight", shape: [D, F], values: ramp(D * F))
            addF32("encoder.layers.0.\(ff).down_proj.bias", shape: [D], values: zeros(D))
        }
        addF32("encoder.layers.0.self_attn.linear_q.weight", shape: [D, D], values: ramp(D * D))
        addF32("encoder.layers.0.self_attn.linear_k.weight", shape: [D, D], values: ramp(D * D))
        addF32("encoder.layers.0.self_attn.linear_v.weight", shape: [D, D], values: ramp(D * D))
        addF32("encoder.layers.0.self_attn.linear_out.weight", shape: [D, D], values: ramp(D * D))
        addF32("encoder.layers.0.self_attn.linear_out.bias", shape: [D], values: zeros(D))
        addF32("encoder.layers.0.self_attn.q_norm.weight", shape: [D / 2], values: ones(D / 2))
        addF32("encoder.layers.0.self_attn.k_norm.weight", shape: [D / 2], values: ones(D / 2))
        addF32("encoder.layers.0.conv.pointwise_conv1.weight", shape: [2 * D, D, 1], values: ramp(2 * D * D))
        addF32("encoder.layers.0.conv.pointwise_conv1.bias", shape: [2 * D], values: zeros(2 * D))
        addF32("encoder.layers.0.conv.depthwise_conv.weight", shape: [D, 1, ks], values: ones(D * ks))
        addF32("encoder.layers.0.conv.depthwise_conv.bias", shape: [D], values: zeros(D))
        addF32("encoder.layers.0.conv.batch_norm.weight", shape: [D], values: ones(D))
        addF32("encoder.layers.0.conv.batch_norm.bias", shape: [D], values: zeros(D))
        addF32("encoder.layers.0.conv.batch_norm.running_mean", shape: [D], values: zeros(D))
        addF32("encoder.layers.0.conv.batch_norm.running_var", shape: [D], values: ones(D))
        addF32("encoder.layers.0.conv.pointwise_conv2.weight", shape: [D, D, 1], values: ramp(D * D))
        addF32("encoder.layers.0.conv.pointwise_conv2.bias", shape: [D], values: zeros(D))
        for n in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
            addF32("encoder.layers.0.\(n).weight", shape: [D], values: ones(D))
        }
        addF32("encoder.final_norm.weight", shape: [D], values: ones(D))
        addF32("transf_decoder._decoder.embedding.token_embedding.weight", shape: [vocab, DD], values: ramp(vocab * DD))
        addF32("transf_decoder._decoder.encoder_bridge.weight", shape: [DD, D], values: ramp(DD * D))
        addF32("transf_decoder._decoder.final_norm.weight", shape: [DD], values: ones(DD))
        addF32("transf_decoder._decoder.layers.0.self_attention.q_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.self_attention.k_proj.weight", shape: [16, DD], values: ramp(16 * DD))
        addF32("transf_decoder._decoder.layers.0.self_attention.v_proj.weight", shape: [16, DD], values: ramp(16 * DD))
        addF32("transf_decoder._decoder.layers.0.self_attention.o_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.self_attention.q_norm.weight", shape: [16], values: ones(16))
        addF32("transf_decoder._decoder.layers.0.self_attention.k_norm.weight", shape: [16], values: ones(16))
        addF32("transf_decoder._decoder.layers.0.cross_attention.q_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.cross_attention.k_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.cross_attention.v_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.cross_attention.o_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        addF32("transf_decoder._decoder.layers.0.cross_attention.q_norm.weight", shape: [16], values: ones(16))
        addF32("transf_decoder._decoder.layers.0.cross_attention.k_norm.weight", shape: [16], values: ones(16))
        addF32("transf_decoder._decoder.layers.0.ffn.gate_proj.weight", shape: [decFFN, DD], values: ramp(decFFN * DD))
        addF32("transf_decoder._decoder.layers.0.ffn.up_proj.weight", shape: [decFFN, DD], values: ramp(decFFN * DD))
        addF32("transf_decoder._decoder.layers.0.ffn.down_proj.weight", shape: [DD, decFFN], values: ramp(DD * decFFN))
        addF32("transf_decoder._decoder.layers.0.self_norm.weight", shape: [DD], values: ones(DD))
        addF32("transf_decoder._decoder.layers.0.cross_norm.weight", shape: [DD], values: ones(DD))
        addF32("transf_decoder._decoder.layers.0.ffn_norm.weight", shape: [DD], values: ones(DD))
        addF32("aux_ctc.heads.0.net.1.weight", shape: [ctc, D, 1], values: ramp(ctc * D))
        addF32("aux_ctc.heads.0.net.1.bias", shape: [ctc], values: zeros(ctc))
        addF32("aux_ctc.boundary_head.enc_proj.weight", shape: [bh, D], values: zeros(bh * D))
        addF32("aux_ctc.boundary_head.enc_proj.bias", shape: [bh], values: zeros(bh))
        addF32("aux_ctc.boundary_head.sub", shape: [8, bh], values: zeros(8 * bh))
        addF32("aux_ctc.boundary_head.mel_proj.weight", shape: [bh, 128, bk], values: zeros(bh * 128 * bk))
        addF32("aux_ctc.boundary_head.mel_proj.bias", shape: [bh], values: zeros(bh))
        addF32("aux_ctc.boundary_head.blocks.0.norm.weight", shape: [bh], values: ones(bh))
        addF32("aux_ctc.boundary_head.blocks.0.norm.bias", shape: [bh], values: zeros(bh))
        addF32("aux_ctc.boundary_head.blocks.0.conv.weight", shape: [bh, bh, bk], values: zeros(bh * bh * bk))
        addF32("aux_ctc.boundary_head.blocks.0.conv.bias", shape: [bh], values: zeros(bh))
        addF32("aux_ctc.boundary_head.blocks.0.pw.weight", shape: [bh, bh, 1], values: zeros(bh * bh))
        addF32("aux_ctc.boundary_head.blocks.0.pw.bias", shape: [bh], values: zeros(bh))
        addF32("aux_ctc.boundary_head.out.weight", shape: [2, bh, 1], values: zeros(2 * bh))
        addF32("aux_ctc.boundary_head.out.bias", shape: [2], values: zeros(2))

        let hdrBytes = try JSONSerialization.data(withJSONObject: header)
        var sfData = Data()
        var hdrLenLE = UInt64(hdrBytes.count).littleEndian
        withUnsafeBytes(of: &hdrLenLE) { sfData.append(contentsOf: $0) }
        sfData.append(hdrBytes)
        sfData.append(payload)
        try sfData.write(to: srcDir.appendingPathComponent("model.safetensors"))

        let fp16Index = try CohereMetalModelConverter.convert(
            sourceDirectory: srcDir,
            outputDirectory: fp16Dir,
            modelID: "CohereLabs/cohere-transcribe-test",
            quantization: .fp16
        )
        #expect(!CohereMetalModelConverter.isQuantizedQ8Q4(fp16Index))
        #expect(fp16Index.tensors["enc.0.ff1.gu.w"]?.dtype == "f16")
        #expect(fp16Index.tensors["dec.head.w"] == nil)

        // Atomic in-place upgrade
        #expect(try CohereMetalModelConverter.quantizeInstalledDirectoryIfFP16(fp16Dir) == true)
        // Second call is an idempotent no-op
        #expect(try CohereMetalModelConverter.quantizeInstalledDirectoryIfFP16(fp16Dir) == false)

        let upgraded = try JSONDecoder().decode(
            CohereMetalIndex.self,
            from: Data(contentsOf: fp16Dir.appendingPathComponent("index.json"))
        )
        #expect(CohereMetalModelConverter.isQuantizedQ8Q4(upgraded))
        #expect(upgraded.tensors["enc.0.ff1.gu.w"]?.dtype == "i8")
        #expect(upgraded.tensors["enc.0.ff1.gu.w.s"]?.dtype == "f32")
        #expect(upgraded.tensors["dec.0.self.qkv.w"]?.dtype == "q4")
        #expect(upgraded.tensors["dec.0.self.qkv.w.s"]?.dtype == "f16")
        #expect(upgraded.tensors["dec.head.w"]?.dtype == "q4")
        #expect(upgraded.tensors["dec.head.w.s"]?.dtype == "f16")
        #expect(upgraded.tensors["dec.embed"]?.dtype == "f16")
        #expect(upgraded.tensors["dec.0.cross.kv.w"]?.dtype == "f16")
        #expect(upgraded.tensors["align.ctc.w"]?.dtype == "f16")

        let upgradedBytes = try Data(contentsOf: fp16Dir.appendingPathComponent("weights.bin"))
        #expect(upgradedBytes.count % CohereMetalModelConverter.pageAlignment == 0)
        for (_, entry) in upgraded.tensors {
            let nBytes = try #require(CohereMetalModelConverter.byteCount(for: entry))
            #expect(entry.offset % CohereMetalModelConverter.pageAlignment == 0)
            #expect(entry.offset + nBytes <= upgradedBytes.count)
        }
    }
}
