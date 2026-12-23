import Foundation
@testable import AfterwordCore

/// A tiny synthetic Cohere Transcribe 2.0 HuggingFace snapshot (1 encoder + 1 decoder layer, `width` wide) that
/// `CohereMetalModelConverter.convert` turns into a real Metal 4 folder, so Q8/Q4 export, upgrade, and
/// fail-closed tests run without downloading the 2B or Nano weights.
enum CohereMiniSnapshot {
    static let kernel = 3

    /// `values` replaces the filler in the named tensors.
    static func write(to srcDir: URL, width D: Int = 32, bf16: Bool = false, values: [String: [Float]] = [:]) throws {
        try FileManager.default.createDirectory(
            at: srcDir.appendingPathComponent("alignment_tokenizer", isDirectory: true),
            withIntermediateDirectories: true
        )
        let F = 2 * D, DD = D, decFFN = 2 * D, headDim = D / 2, vocab = 16, ctc = 8, bh = 4, bk = 5, ks = kernel
        let configJSON = """
        {
          "encoder_config": {
            "hidden_size": \(D), "num_hidden_layers": 1, "num_attention_heads": 2,
            "intermediate_size": \(F), "conv_kernel_size": \(ks), "rms_norm_eps": 1e-6,
            "rope_parameters": { "rope_theta": 10000.0 }
          },
          "decoder_config": {
            "vocab_size": \(vocab), "hidden_size": \(DD), "num_hidden_layers": 1,
            "num_attention_heads": 2, "num_key_value_heads": 1, "head_dim": \(headDim),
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
        {"model":{"vocab":{"▁":13,"<|en|>":6,"<|fr|>":7,"<|unklang|>":5,"<|verbatim|>":8,"<|clean|>":9}},"added_tokens":[{"id":3,"content":"<|endoftext|>"},{"id":4,"content":"<|startoftranscript|>"},{"id":5,"content":"<|unklang|>"},{"id":6,"content":"<|en|>"},{"id":7,"content":"<|fr|>"},{"id":8,"content":"<|verbatim|>"},{"id":9,"content":"<|clean|>"}]}
        """.utf8).write(to: srcDir.appendingPathComponent("tokenizer.json"))
        try Data(#"{"model":{"vocab":{"▁":3}},"added_tokens":[]}"#.utf8)
            .write(to: srcDir.appendingPathComponent("alignment_tokenizer/tokenizer.json"))

        var payload = Data()
        var header: [String: Any] = [:]
        let known = values
        func add(_ name: String, shape: [Int], values: [Float]) {
            let start = payload.count
            let values = known[name] ?? values
            if bf16 {
                values.map { UInt16($0.bitPattern >> 16) }.withUnsafeBytes { payload.append(contentsOf: $0) }
            } else {
                values.withUnsafeBytes { payload.append(contentsOf: $0) }
            }
            header[name] = ["dtype": bf16 ? "BF16" : "F32", "shape": shape, "data_offsets": [start, payload.count]]
        }
        func ramp(_ n: Int) -> [Float] { (0..<n).map { Float(($0 % 31) - 15) * 0.1 } }
        func zeros(_ n: Int) -> [Float] { [Float](repeating: 0, count: n) }
        func ones(_ n: Int) -> [Float] { [Float](repeating: 1, count: n) }

        add("encoder.pre_encode.conv.0.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        add("encoder.pre_encode.conv.0.bias", shape: [256], values: zeros(256))
        add("encoder.pre_encode.conv.2.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        add("encoder.pre_encode.conv.2.bias", shape: [256], values: zeros(256))
        add("encoder.pre_encode.conv.3.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        add("encoder.pre_encode.conv.3.bias", shape: [256], values: zeros(256))
        add("encoder.pre_encode.conv.5.weight", shape: [256, 1, 3, 3], values: zeros(256 * 9))
        add("encoder.pre_encode.conv.5.bias", shape: [256], values: zeros(256))
        add("encoder.pre_encode.conv.6.weight", shape: [256, 256, 1, 1], values: zeros(256 * 256))
        add("encoder.pre_encode.conv.6.bias", shape: [256], values: zeros(256))
        add("encoder.pre_encode.out.weight", shape: [D, 4096], values: zeros(D * 4096))
        add("encoder.pre_encode.out.bias", shape: [D], values: zeros(D))
        for ff in ["feed_forward1", "feed_forward2"] {
            add("encoder.layers.0.\(ff).gate_proj.weight", shape: [F, D], values: ramp(F * D))
            add("encoder.layers.0.\(ff).gate_proj.bias", shape: [F], values: zeros(F))
            add("encoder.layers.0.\(ff).up_proj.weight", shape: [F, D], values: ramp(F * D))
            add("encoder.layers.0.\(ff).up_proj.bias", shape: [F], values: zeros(F))
            add("encoder.layers.0.\(ff).down_proj.weight", shape: [D, F], values: ramp(D * F))
            add("encoder.layers.0.\(ff).down_proj.bias", shape: [D], values: zeros(D))
        }
        add("encoder.layers.0.self_attn.linear_q.weight", shape: [D, D], values: ramp(D * D))
        add("encoder.layers.0.self_attn.linear_k.weight", shape: [D, D], values: ramp(D * D))
        add("encoder.layers.0.self_attn.linear_v.weight", shape: [D, D], values: ramp(D * D))
        add("encoder.layers.0.self_attn.linear_out.weight", shape: [D, D], values: ramp(D * D))
        add("encoder.layers.0.self_attn.linear_out.bias", shape: [D], values: zeros(D))
        add("encoder.layers.0.self_attn.q_norm.weight", shape: [D / 2], values: ones(D / 2))
        add("encoder.layers.0.self_attn.k_norm.weight", shape: [D / 2], values: ones(D / 2))
        add("encoder.layers.0.conv.pointwise_conv1.weight", shape: [2 * D, D, 1], values: ramp(2 * D * D))
        add("encoder.layers.0.conv.pointwise_conv1.bias", shape: [2 * D], values: zeros(2 * D))
        add("encoder.layers.0.conv.depthwise_conv.weight", shape: [D, 1, ks], values: ones(D * ks))
        add("encoder.layers.0.conv.depthwise_conv.bias", shape: [D], values: zeros(D))
        add("encoder.layers.0.conv.batch_norm.weight", shape: [D], values: ones(D))
        add("encoder.layers.0.conv.batch_norm.bias", shape: [D], values: zeros(D))
        add("encoder.layers.0.conv.batch_norm.running_mean", shape: [D], values: zeros(D))
        add("encoder.layers.0.conv.batch_norm.running_var", shape: [D], values: ones(D))
        add("encoder.layers.0.conv.pointwise_conv2.weight", shape: [D, D, 1], values: ramp(D * D))
        add("encoder.layers.0.conv.pointwise_conv2.bias", shape: [D], values: zeros(D))
        for n in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
            add("encoder.layers.0.\(n).weight", shape: [D], values: ones(D))
        }
        add("encoder.final_norm.weight", shape: [D], values: ones(D))
        add("transf_decoder._decoder.embedding.token_embedding.weight", shape: [vocab, DD], values: ramp(vocab * DD))
        add("transf_decoder._decoder.encoder_bridge.weight", shape: [DD, D], values: ramp(DD * D))
        add("transf_decoder._decoder.final_norm.weight", shape: [DD], values: ones(DD))
        add("transf_decoder._decoder.layers.0.self_attention.q_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.self_attention.k_proj.weight", shape: [headDim, DD], values: ramp(headDim * DD))
        add("transf_decoder._decoder.layers.0.self_attention.v_proj.weight", shape: [headDim, DD], values: ramp(headDim * DD))
        add("transf_decoder._decoder.layers.0.self_attention.o_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.self_attention.q_norm.weight", shape: [headDim], values: ones(headDim))
        add("transf_decoder._decoder.layers.0.self_attention.k_norm.weight", shape: [headDim], values: ones(headDim))
        add("transf_decoder._decoder.layers.0.cross_attention.q_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.cross_attention.k_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.cross_attention.v_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.cross_attention.o_proj.weight", shape: [DD, DD], values: ramp(DD * DD))
        add("transf_decoder._decoder.layers.0.cross_attention.q_norm.weight", shape: [headDim], values: ones(headDim))
        add("transf_decoder._decoder.layers.0.cross_attention.k_norm.weight", shape: [headDim], values: ones(headDim))
        add("transf_decoder._decoder.layers.0.ffn.gate_proj.weight", shape: [decFFN, DD], values: ramp(decFFN * DD))
        add("transf_decoder._decoder.layers.0.ffn.up_proj.weight", shape: [decFFN, DD], values: ramp(decFFN * DD))
        add("transf_decoder._decoder.layers.0.ffn.down_proj.weight", shape: [DD, decFFN], values: ramp(DD * decFFN))
        add("transf_decoder._decoder.layers.0.self_norm.weight", shape: [DD], values: ones(DD))
        add("transf_decoder._decoder.layers.0.cross_norm.weight", shape: [DD], values: ones(DD))
        add("transf_decoder._decoder.layers.0.ffn_norm.weight", shape: [DD], values: ones(DD))
        add("aux_ctc.heads.0.net.1.weight", shape: [ctc, D, 1], values: ramp(ctc * D))
        add("aux_ctc.heads.0.net.1.bias", shape: [ctc], values: zeros(ctc))
        add("aux_ctc.boundary_head.enc_proj.weight", shape: [bh, D], values: zeros(bh * D))
        add("aux_ctc.boundary_head.enc_proj.bias", shape: [bh], values: zeros(bh))
        add("aux_ctc.boundary_head.sub", shape: [8, bh], values: zeros(8 * bh))
        add("aux_ctc.boundary_head.mel_proj.weight", shape: [bh, 128, bk], values: zeros(bh * 128 * bk))
        add("aux_ctc.boundary_head.mel_proj.bias", shape: [bh], values: zeros(bh))
        add("aux_ctc.boundary_head.blocks.0.norm.weight", shape: [bh], values: ones(bh))
        add("aux_ctc.boundary_head.blocks.0.norm.bias", shape: [bh], values: zeros(bh))
        add("aux_ctc.boundary_head.blocks.0.conv.weight", shape: [bh, bh, bk], values: zeros(bh * bh * bk))
        add("aux_ctc.boundary_head.blocks.0.conv.bias", shape: [bh], values: zeros(bh))
        add("aux_ctc.boundary_head.blocks.0.pw.weight", shape: [bh, bh, 1], values: zeros(bh * bh))
        add("aux_ctc.boundary_head.blocks.0.pw.bias", shape: [bh], values: zeros(bh))
        add("aux_ctc.boundary_head.out.weight", shape: [2, bh, 1], values: zeros(2 * bh))
        add("aux_ctc.boundary_head.out.bias", shape: [2], values: zeros(2))

        let hdrBytes = try JSONSerialization.data(withJSONObject: header)
        var sfData = Data()
        var hdrLenLE = UInt64(hdrBytes.count).littleEndian
        withUnsafeBytes(of: &hdrLenLE) { sfData.append(contentsOf: $0) }
        sfData.append(hdrBytes)
        sfData.append(payload)
        try sfData.write(to: srcDir.appendingPathComponent("model.safetensors"))
    }

    /// Converts the mini snapshot into `outDir` with `quantization`.
    @discardableResult
    static func convert(
        into outDir: URL,
        scratch: URL,
        quantization: CohereMetalModelConverter.QuantizationMode
    ) throws -> CohereMetalIndex {
        let src = scratch.appendingPathComponent("src-\(UUID().uuidString)", isDirectory: true)
        try write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        return try CohereMetalModelConverter.convert(
            sourceDirectory: src,
            outputDirectory: outDir,
            modelID: "CohereLabs/cohere-transcribe-test",
            quantization: quantization
        )
    }
}
