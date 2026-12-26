#if !AFTERWORD_DISTRIBUTION
import Accelerate
import Foundation

// Measuring on what was actually said (DEC-51): a flagged clip's own audio, heard blind by an
// audio-capable agent (`scripts/training-pull.py listen`), becomes the reference; engines are
// scored only on the words it heard reliably, and lost audio is told apart from mishearing.

/// `derived/<id>.listen.json`: what a listener heard in a kept clip, written before it saw any
/// engine's text, the owner's edit or what they remember. Expires and is forgotten with the
/// dictation (it holds the dictation's words).
public struct TrainingListening: Codable, Equatable, Sendable {
    public static let fileSuffix = "listen.json"

    public var schema = "afterword.training.listen"
    public var v = 1
    public var id: String
    public var capturedAt: Double
    public var generation: Int
    public var at: Double
    /// Who listened (a model name).
    public var listener: String
    /// Verbatim, as heard. `[word]` is a word heard but not for certain; `[...]` is speech that
    /// couldn't be made out (any length). Both are left out of scoring.
    public var transcript: String
    /// What's wrong with the audio itself ("cuts out at 0.8 s", "muffled", "wind").
    public var defects: [String]
    public var notes: String?
    /// Why this clip was sent (`"flagged"` or `"unflagged"`); nil in older records means flagged.
    public var selection: String? = nil
}

/// One reference word from a listener's transcript.
public enum TrainingHeardWord: Equatable, Sendable {
    case certain(String)
    /// Heard, but not for certain.
    case uncertain(String)
    /// Speech that couldn't be made out: matches any run of words.
    case inaudible
}

/// An engine's text scored against what a listener heard, on the words heard for certain only.
public struct TrainingAudibleScore: Codable, Equatable, Sendable {
    /// Edits needed on the certain words (substitutions, deletions, and insertions outside an
    /// inaudible stretch).
    public var errors: Int
    /// Words heard for certain.
    public var words: Int
    /// Breakdown of `errors` into substitutions, deletions, and insertions (nil in older reports).
    public var substitutions: Int? = nil
    public var deletions: Int? = nil
    public var insertions: Int? = nil
    /// Filler-stripped edits and certain words (nil in older reports), so clean-mode engines like
    /// Cohere aren't penalized for intentionally omitting spoken fillers ("um", "uh").
    public var cleanErrors: Int? = nil
    public var cleanWords: Int? = nil

    public init(
        errors: Int,
        words: Int,
        substitutions: Int? = nil,
        deletions: Int? = nil,
        insertions: Int? = nil,
        cleanErrors: Int? = nil,
        cleanWords: Int? = nil
    ) {
        self.errors = errors
        self.words = words
        self.substitutions = substitutions
        self.deletions = deletions
        self.insertions = insertions
        self.cleanErrors = cleanErrors
        self.cleanWords = cleanWords
    }

    public var rate: Double? { words > 0 ? Double(errors) / Double(words) : nil }

    /// Wrong or hallucinated word rate (`(substitutions + insertions) / words`), separating real
    /// mishearings from clean-mode omissions/filler drops.
    public var subInsRate: Double? {
        guard words > 0, let substitutions, let insertions else { return nil }
        return Double(substitutions + insertions) / Double(words)
    }

    /// Filler-stripped word error rate.
    public var cleanRate: Double? {
        guard let cleanErrors, let cleanWords, cleanWords > 0 else { return nil }
        return Double(cleanErrors) / Double(cleanWords)
    }
}

public enum TrainingAudible {
    /// Spoken disfluency fillers omitted by clean-mode ASR models (`<|clean|>`).
    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "hmm", "mm", "ah", "ahh"]

    /// The listener's transcript as reference words.
    public static func words(_ transcript: String) -> [TrainingHeardWord] {
        var out: [TrainingHeardWord] = []
        var rest = Substring(transcript)
        while let open = rest.firstIndex(of: "[") {
            out += TrainingText.words(String(rest[..<open])).map(TrainingHeardWord.certain)
            guard let close = rest[open...].firstIndex(of: "]") else {
                rest = rest[rest.index(after: open)...]
                continue
            }
            let inside = rest[rest.index(after: open)..<close]
            let heard = TrainingText.words(String(inside))
            if heard.isEmpty {
                if out.last != .inaudible { out.append(.inaudible) }
            } else {
                out += heard.map(TrainingHeardWord.uncertain)
            }
            rest = rest[rest.index(after: close)...]
        }
        out += TrainingText.words(String(rest)).map(TrainingHeardWord.certain)
        return out
    }

    /// Scores `text` against `heard`: an uncertain word costs nothing whatever the engine wrote
    /// for it (or if it wrote nothing), and an inaudible stretch takes any run of words for free.
    public static func score(_ text: String, heard: [TrainingHeardWord]) -> TrainingAudibleScore {
        let hyp = TrainingText.words(text)
        let verbatim = align(heard: heard, hyp: hyp)
        let cleanHeard = heard.filter { word in
            if case .certain(let w) = word { return !fillers.contains(w) }
            return true
        }
        let cleanHyp = hyp.filter { !fillers.contains($0) }
        let clean = align(heard: cleanHeard, hyp: cleanHyp)
        return TrainingAudibleScore(
            errors: verbatim.errors,
            words: verbatim.words,
            substitutions: verbatim.substitutions,
            deletions: verbatim.deletions,
            insertions: verbatim.insertions,
            cleanErrors: clean.errors,
            cleanWords: clean.words
        )
    }

    private static func align(
        heard: [TrainingHeardWord], hyp: [String]
    ) -> (errors: Int, substitutions: Int, deletions: Int, insertions: Int, words: Int) {
        let words = heard.filter(\.isCertain).count
        // Nothing heard for certain: nothing to score (extra words alone are no evidence).
        guard words > 0 else { return (0, 0, 0, 0, 0) }
        let n = heard.count, m = hyp.count
        // cost[i][j]: the first i reference words against the first j engine words.
        var cost = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for j in 0...m { cost[0][j] = j }
        if n > 0 {
            for i in 1...n {
                let word = heard[i - 1]
                cost[i][0] = cost[i - 1][0] + (word.isCertain ? 1 : 0)
                if m == 0 { continue }
                for j in 1...m {
                    switch word {
                    case .certain(let w):
                        cost[i][j] = min(
                            cost[i - 1][j - 1] + (w == hyp[j - 1] ? 0 : 1),
                            cost[i - 1][j] + 1,
                            cost[i][j - 1] + 1
                        )
                    case .uncertain:
                        cost[i][j] = min(cost[i - 1][j - 1], cost[i - 1][j], cost[i][j - 1] + 1)
                    case .inaudible:
                        cost[i][j] = min(cost[i - 1][j], cost[i][j - 1])
                    }
                }
            }
        }
        var i = n, j = m
        var sub = 0, del = 0, ins = 0
        while i > 0 || j > 0 {
            if i == 0 {
                ins += 1; j -= 1
            } else {
                switch heard[i - 1] {
                case .certain(let w):
                    let step = j > 0 && w == hyp[j - 1] ? 0 : 1
                    if j > 0 && cost[i][j] == cost[i - 1][j - 1] + step {
                        if step == 1 { sub += 1 }
                        i -= 1; j -= 1
                    } else if cost[i][j] == cost[i - 1][j] + 1 {
                        del += 1; i -= 1
                    } else {
                        ins += 1; j -= 1
                    }
                case .uncertain:
                    if j > 0 && cost[i][j] == cost[i - 1][j - 1] {
                        i -= 1; j -= 1
                    } else if cost[i][j] == cost[i - 1][j] {
                        i -= 1
                    } else {
                        ins += 1; j -= 1
                    }
                case .inaudible:
                    if cost[i][j] == cost[i - 1][j] {
                        i -= 1
                    } else {
                        j -= 1
                    }
                }
            }
        }
        return (cost[n][m], sub, del, ins, words)
    }
}

extension TrainingHeardWord {
    var isCertain: Bool { if case .certain = self { true } else { false } }
}

/// A listened clip in the report: how each engine did on what was audible, and what kind of
/// trouble it was. Quotes nothing but the listener's own defect notes.
public struct TrainingListenedClip: Codable, Equatable, Sendable {
    public var ref: TrainingSourceRef
    public var source: String
    public var listener: String
    /// The engine that ran, and why the chosen one didn't, if it didn't.
    public var engine: String?
    public var fallbackReason: String?
    /// Words heard for certain; words heard uncertainly; stretches that couldn't be made out.
    public var audibleWords: Int
    public var uncertainWords: Int
    public var inaudibleStretches: Int
    /// `used` (the engine that ran, before formatting and cleanup), `inserted` (what went into
    /// the field), and each of the Studio's engines.
    public var scores: [String: TrainingAudibleScore]
    public var defects: [String]
    /// Seconds of digital silence inside the clip (`TrainingClipHealth.internalSilence`).
    public var gapSeconds: Double?
    /// The clip's 10.7 kHz cliff (dB), speech over noise floor (dB), and whether voice processing
    /// was requested for it (CBT-103); nil when not measured or not recorded.
    public var callBandDropDB: Double?
    public var snrDB: Double?
    public var voiceProcessingRequested: Bool?
    /// `capture` (audio measurably lost: digital silence inside, time never recorded, or captured
    /// short; noise the listener heard is in `defects`, not here), `fallback`, `recognition`, `cleanup`.
    public var kinds: [String]
    /// `"flagged"` or `"unflagged"` (nil in older reports means flagged).
    public var selection: String? = nil

    public var isUnflagged: Bool { selection == "unflagged" }

    public static func make(_ item: TrainingAnalyzedDictation, listening: TrainingListening) -> TrainingListenedClip {
        let heard = TrainingAudible.words(listening.transcript)
        var scores: [String: TrainingAudibleScore] = [:]
        let used = TrainingAudible.score(item.record.rawText, heard: heard)
        scores["used"] = used
        let inserted = TrainingAudible.score(item.inserted, heard: heard)
        scores["inserted"] = inserted
        for ref in item.references?.texts ?? [] {
            scores[ref.engine] = TrainingAudible.score(ref.text, heard: heard)
        }
        let fallback = TrainingClipHealth.fallbackReason(item.record)
        var kinds: [String] = []
        if item.gapSeconds != nil || TrainingClipHealth.measuredLoss(item.record) != nil
            || TrainingClipHealth.isIncomplete(item.record) { kinds.append("capture") }
        if fallback != nil { kinds.append("fallback") }
        if used.errors > 0 { kinds.append("recognition") }
        if inserted.errors > used.errors { kinds.append("cleanup") }
        return TrainingListenedClip(
            ref: item.ref,
            source: item.record.source.rawValue,
            listener: listening.listener,
            engine: item.record.actualEngine,
            fallbackReason: fallback,
            audibleWords: used.words,
            uncertainWords: heard.filter { if case .uncertain = $0 { true } else { false } }.count,
            inaudibleStretches: heard.filter { $0 == .inaudible }.count,
            scores: scores,
            defects: listening.defects,
            gapSeconds: item.gapSeconds,
            callBandDropDB: item.callBandDropDB,
            snrDB: TrainingClipHealth.snrDB(item.record),
            voiceProcessingRequested: item.record.voiceProcessingRequested,
            kinds: kinds,
            selection: listening.selection
        )
    }
}

extension TrainingClipHealth {
    /// Digital silence this long inside a clip is lost audio: a live microphone never gives
    /// 100 ms of exact zeros (DF23: speech, 1.725 s of zeros, then a fade-in: the mic was
    /// suspended upstream, most likely by a Bluetooth route change).
    public static let gapSeconds = 0.1
    /// A Bluetooth headset's call link cuts the sound off near 10.7 kHz: 11–11.9 kHz sits this many
    /// dB or more below 9.3–10.3 kHz. A phone's own microphone measures −7 to +2 dB; AirPods clips
    /// −28 to −51 dB (the keyboard's own microphone label can't be trusted: WebKit called AirPods
    /// "iPhone Microphone").
    public static let bluetoothCliffDB = -15.0

    /// A noisy clip whose speech sits no more than this many dB over its noise floor is low SNR
    /// (`MicCalibrationSoundProfile.noisyMaxSNRDB`, CBT-103).
    public static let noisyMaxSNRDB = 22.0

    /// Which microphone the clip sounds like it came from, from its spectrum: `bluetooth` (a
    /// headset's call link) or `built-in`; nil when the clip is too short or too quiet to tell,
    /// or sampled below 24 kHz.
    public static func microphone(wav url: URL) -> String? {
        microphone(callBandDropDB: callBandDropDB(wav: url))
    }

    /// The microphone a measured 10.7 kHz cliff points to (`microphone(wav:)`).
    public static func microphone(callBandDropDB: Double?) -> String? {
        callBandDropDB.map { $0 < bluetoothCliffDB ? "bluetooth" : "built-in" }
    }

    /// The clip's 10.7 kHz cliff: 11–11.9 kHz against 9.3–10.3 kHz over its speech frames, in dB
    /// (a headset's call link sits far below zero); nil when the clip is too short or too quiet to
    /// tell, or sampled below 24 kHz.
    public static func callBandDropDB(wav url: URL) -> Double? {
        guard let (rate, samples) = pcm16Mono(url), rate >= 24_000 else { return nil }
        let n = 1024, log2n = vDSP_Length(10)
        guard samples.count >= n, let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        let starts = Array(stride(from: 0, through: samples.count - n, by: n / 2))
        let levels: [Float] = starts.map { start in
            var rms: Float = 0
            samples.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + start, 1, &rms, vDSP_Length(n)) }
            return rms
        }
        // Speech only: frames within 20 dB of the loudest.
        let gate = (levels.max() ?? 0) * 0.1
        var power = [Double](repeating: 0, count: n / 2)
        var frames = 0
        var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
        var segment = [Float](repeating: 0, count: n)
        for (k, start) in starts.enumerated() where levels[k] > gate && levels[k] > 0 {
            samples.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + start, 1, window, 1, &segment, 1, vDSP_Length(n)) }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    segment.withUnsafeBufferPointer { sp in
                        sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            for bin in 1..<(n / 2) { power[bin] += Double(real[bin] * real[bin] + imag[bin] * imag[bin]) }
            frames += 1
        }
        guard frames >= 20 else { return nil }
        func band(_ low: Double, _ high: Double) -> Double {
            let hz = Double(rate) / Double(n)
            let bins = (1..<(n / 2)).filter { Double($0) * hz >= low && Double($0) * hz < high }
            return bins.isEmpty ? 0 : bins.reduce(0) { $0 + power[$1] } / Double(bins.count)
        }
        let below = band(9_300, 10_300), above = band(11_000, 11_900)
        guard below > 0 else { return nil }
        return 10 * log10(max(above, .leastNonzeroMagnitude) / below)
    }

    /// Speech (active P90) over the noise floor the capture measured, in dB.
    public static func snrDB(_ record: TrainingDictationRecord) -> Double? {
        record.levels?.snrDB
    }

    /// A loud noise floor with the speech no more than `noisyMaxSNRDB` over it.
    public static func isLowSNR(_ record: TrainingDictationRecord) -> Bool {
        guard let floor = record.levels?.noiseFloorDBFS, let snr = snrDB(record) else { return false }
        return floor > noisyFloorDBFS && snr <= noisyMaxSNRDB
    }

    /// On a headset's call link (its 10.7 kHz cliff, or the hub's own read of the microphone) with
    /// no audio lost mid-clip: whatever went wrong, it wasn't a dropout to digital silence.
    public static func isNonZeroHFP(_ item: TrainingAnalyzedDictation) -> Bool {
        let callLink = (item.callBandDropDB.map { $0 < bluetoothCliffDB } ?? false) || item.microphone == "bluetooth"
        return callLink && item.gapSeconds == nil && measuredLoss(item.record) == nil
    }

    /// Suspected non-zero HFP garble (CBT-103): a call-link clip with no audio lost, captured in
    /// noise at low SNR. Passive: nothing routes on it.
    public static func isSuspectedHFPGarble(_ item: TrainingAnalyzedDictation) -> Bool {
        isNonZeroHFP(item) && isLowSNR(item.record)
    }

    /// A 16-bit PCM WAV's sample rate, channel count and samples; nil for anything else.
    private static func pcm16(_ url: URL) -> (rate: Int, channels: Int, samples: Data)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 44,
              data.prefix(4) == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) else { return nil }
        func u16(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        var offset = 12, format: (rate: Int, channels: Int)?
        while offset + 8 <= data.count {
            let id = data[offset..<(offset + 4)], size = u32(offset + 4), body = offset + 8
            if id == Data("fmt ".utf8), body + 16 <= data.count {
                guard u16(body) == 1, u16(body + 14) == 16, u16(body + 2) > 0, u32(body + 4) > 0 else { return nil }
                format = (u32(body + 4), u16(body + 2))
            } else if id == Data("data".utf8) {
                return format.map { ($0.rate, $0.channels, data[body..<min(body + size, data.count)]) }
            }
            offset = body + size + (size & 1)
        }
        return nil
    }

    /// A 16-bit PCM WAV's sample rate and first channel, as floats.
    static func pcm16Mono(_ url: URL) -> (Int, [Float])? {
        guard let (rate, channels, samples) = pcm16(url) else { return nil }
        let count = samples.count / 2 / channels
        var out = [Float](repeating: 0, count: count)
        samples.withUnsafeBytes { raw in
            for i in 0..<count { out[i] = Float(raw.loadUnaligned(fromByteOffset: 2 * channels * i, as: Int16.self)) / 32_768 }
        }
        return (rate, out)
    }

    /// Zeros starting this early are the microphone starting up, not lost audio (CBT-87).
    static let startupSeconds = 0.25

    /// The longest run of exact-zero samples inside a 16-bit PCM WAV (not at its start or end),
    /// in seconds, when it is at least `gapSeconds`: audio lost mid-capture even when no chunk
    /// was reported dropped. Nil when there is none, or the file isn't 16-bit PCM.
    public static func internalSilence(wav url: URL) -> Double? {
        guard let (rate, channels, samples) = pcm16(url) else { return nil }
        let frame = 2 * channels, need = Int(gapSeconds * Double(rate)), startup = Int(startupSeconds * Double(rate))
        let longest = samples.withUnsafeBytes { raw -> Int in
            let count = raw.count / frame
            var longest = 0, at = 0
            // A run at least `need` long covers a multiple of `need`: only there is every frame looked at.
            while at < count {
                func silent(_ i: Int) -> Bool { raw[(i * frame)..<((i + 1) * frame)].allSatisfy { $0 == 0 } }
                guard silent(at) else { at += need; continue }
                var start = at, end = at
                while start > 0, silent(start - 1) { start -= 1 }
                while end < count, silent(end) { end += 1 }
                if start >= startup, end < count { longest = max(longest, end - start) }
                at = (end / need + 1) * need
            }
            return longest
        }
        return longest >= max(1, need) ? Double(longest) / Double(rate) : nil
    }
}
#endif
