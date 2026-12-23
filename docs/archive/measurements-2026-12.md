# Measurements, December 2026

Tables and verification logs behind [DECISIONS.md](../DECISIONS.md), moved here unchanged. Section numbers are that
document's. They were measured with builds and scripts of their day; some of both are gone since.

## 8. Cohere Transcribe 2 and 2.0 Nano, Core ML (2026-12-07)

**1. LibriSpeech head-to-head on M5 Max (same harness and WER normalizer; "long" = 6 whole chapters per subset, 85–516 s each):**

| Benchmark (WER %) | FV 2B 8-bit (GPU) | FA 2B FP16 (ANE) | FV Nano 8-bit (ANE) | FA Nano q8 (ANE) | Fluid Speech Pro | Parakeet TDT v3 | Whisper Large v3 Turbo |
|---|---:|---:|---:|---:|---:|---:|---:|
| test-clean short (400) | **1.72** | — | 1.91 | **1.90** | 2.06 | 2.35 | 2.51 |
| test-other short (400) | **2.71** | **2.71** | 3.45 | 3.41 | 3.61 | 3.76 | 4.31 |
| test-clean long (989 s) | **1.60** (VAD 20 s) / 1.90 | **1.60** (VAD) / 1.87 | **2.17** (VAD 20 s) / 2.70 | 2.17 (VAD 20 s) / 2.36 (30 s) | 2.48 | 2.97 | 2.97 |
| test-other long (1,472 s) | **2.12** (VAD 20 s) / 2.35 | 2.33 / 2.43 (VAD) | 2.53 (VAD 20 s) / 2.66 | 2.40 (30 s) / 2.58 (20 s) | 3.36 | 3.77 | 2.76 |

**2. Throughput, short-clip latency, and memory (M5 Max idle, `test-clean-short` buckets p50 / p95 ms):**

| Engine | Long RTFx (min/hr) | `<5 s` | `5–10 s` | `10–20 s` | `>=20 s` | Peak RAM | Download |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Fluid Speech Pro** | 308–395× (~0.2) | **35 / 39** | **43 / 49** | **57 / 94** | **88 / 107** | 85–149 MB | ~650 MB |
| **FV Nano 8-bit (ANE)** | **110–117× (~0.5)** *(87–88× VAD+tim)* | **60 / 83** | **95 / 132** | **139 / 213** | **225 / 283** | 231–403 MB | **508 MB** |
| **FA Nano q8 (ANE)** | 45–71× (~1.0) | 95 / 118 | 140 / 171 | 215 / 281 | 285 / 366 | 66–160 MB | ~530 MB |
| **FV 2B 8-bit (GPU)** | **29–33× (~2.0)** *(incl. timing)* | 229 / 313 | 338 / 475 | 531 / 735 | 653 / 957 | 4.3–5.3 GB | **2.1 GB** |
| **FA 2B FP16 (ANE)** | 8.6–11.5× (~5–7) | — | — | — | 789 / 2935 *(other)* | 209–262 MB | ~4.3 GB |
| **Whisper Large v3 Turbo** | 20–24× (~2.5–3) | 609 / 755 | 733 / 933 | 943 / 1183 | 1156 / 1356 | 245–619 MB | ~1.5 GB |

*(Adding `CohereTimingHeads` to `FV Nano` adds ~15–50 ms on short clips and ~31 ms on a 30 s clip, so dictation skips the timing head while batch recordings enable it.)*

**3. Real-world Afterword mini-suite (noisy 24 kHz ADTS `.aac` + `LocalVQE` 85/15, multi-speaker diarization, technical/ITN, fillers, fast speech):**
- **Noisy Watch/cafe speech (6–10 dB SNR, 24 kHz ADTS `.aac`):** `Cohere 2B` (both FA FP16 and FV 8-bit identical) achieved **1.75% WER** overall (**0.00%** on both 6 dB clips, raw and `LocalVQE`-denoised), vs. `Fluid Speech Pro` (`5.26%` raw → `4.39%` denoised), `Parakeet TDT v3` (`6.14%`), `Cohere Nano` (`7.02%` raw → `8.77%` denoised), and `Whisper Large v3 Turbo` (`8.77%` raw → `11.40%` denoised).
- **Silence / noise hallucination:** All Cohere and Parakeet builds emitted empty text on 30 s digital silence, `-45 dBFS` room tone, and `-30 dBFS` fan noise; `Whisper Large v3 Turbo` hallucinated `"Thank you."` on both silence and room tone plus a stray `"."` on trailing noise.
- **Multi-speaker diarization alignment (`OfflineDiarizerManager` + `SpeakerAlignment`):**
  - **Pause-chunked FluidAudio Cohere collapsed:** greedy Silero VAD chunking (20 s or 30 s cap) merged consecutive speakers across gaps and dropped speaker attribution to **51.8%–52.7% (`1/6–2/6` turns)** on normal 0.70 s-gap dialogue and **53.8% (`1/8` turns)** on rapid 0.15 s-gap dialogue.
  - **Native `CohereTimingHeads` (FV 8-bit + CTC Viterbi + 10 ms boundary refinement) fully solved it:** **100.0% (`6/6` turns)** on normal dialogue (`0.00%` WER for 2B) and **98.8% (`8/8` turns)** on rapid 0.15 s dialogue — matching `Fluid Speech Pro` (`100.0%` / `98.7%`) and `Whisper Large v3 Turbo` (`100.0%` / `98.7%`).
- **Modern technical / AI-coding & ITN (unassisted, no custom dictionary):** `Cohere 2B` led at **17.81% WER (14/22 exact-case terms)** — nailing `PostgreSQL`, `FastAPI`, `HTTP 200`, `v0.18.5`, `WhisperKit`, `Parakeet`, `CloudKit`, `$1,250.50`, `December 7, 2026` — ahead of `Cohere Nano` (`20.55%`, 13/22), `Whisper Turbo` (`27.40%`, 10/22), `Fluid Speech Pro` (`30.14%`, 9/22), and `Parakeet TDT v3` (`49.32%`, 6/22).
- **Fast continuous speech KV-cache truncation (`315 wpm` nonstop 42.7 s clip):** FluidAudio's 256-slot decoder hit **`cappedWindows = 1`** on 35 s sliding windows (eliminated by `20 s`/`30 s` VAD caps), while `FluidVoice-Labs`'s 352-slot decoder had **`cappedWindows = 0`** across every run (and `9.38%`–`9.82%` WER vs. Parakeet's `18.30%`–`19.20%`). Note: the initial eval harness hardcoded `"cappedWindows": 0` in VAD mode; fixed and re-verified on LibriSpeech long (`0` capped windows across both 20 s and 30 s caps).
- **Language detection & `clean` mode:** Explicit vs. `auto` matched on English (1.90% on LibriSpeech; 0.00% on 1.2–2.5 s English command clips), though Cohere's model card warns `auto` degrades under 3–4 s on multilingual sets, so pass explicit locale when configured and merge VAD chunks `< 4 s`. `clean` mode strips conversational fillers *and* discourse markers (`"Um, so wait, you know, Captain Lake?"` → `"So wait, Captain Lake?"`; `"Ah, very well"` → `"Very well"`), so recordings should default to `verbatim`.

## 9. Metal 4 Cohere backend (2026-12-08)

| Metric (M5 Max, same audio & WER normalizer) | `cohere-metal` 2B (Metal 4 GPU) | Core ML 2B 8-bit (GPU) | `cohere-metal` Nano (Metal 4 GPU) | Core ML Nano 8-bit (ANE) | Fluid Speech Pro (ANE) |
|---|---:|---:|---:|---:|---:|
| `test-clean-short` WER (400) | **1.66%** | 1.72% | 1.93% | 1.91% | 2.06% |
| `test-other-short` WER (400) | **2.64%** | 2.71% | 3.40% | 3.45% | 3.61% |
| Noisy Watch `.aac` 6–10 dB WER | **1.75%** | **1.75%** | 7.02% | 7.02% | 5.26% |
| Technical / AI-coding WER (exact terms) | **17.81%** (14/22) | **17.81%** (14/22) | 20.55% (13/22) | 20.55% (13/22) | 30.14% (9/22) |
| Long-form throughput (`clean` / `other` avg) | **269×** (13 s/hr) | 29× (2.1 min/hr) | **870×** (4 s/hr) | 88× (VAD+tim) | 352× (10 s/hr) |
| Short-clip latency `<5 s` / `5–10 s` / `>=20 s` (p50 ms) | **29 / 36 / 68** | 229 / 338 / 653 | **10 / 13 / 26** | 60 / 95 / 225 | 35 / 43 / 88 |
| 8 s dictation under heavy ANE load (p50 ms) | **39.3 ms** | — | **13.3 ms** | 350.7 ms | 70.7 ms |
| Dirty peak RAM (+ read-only evictable `mmap`) | **400–460 MB** (+4.0 GB) | 4.3–5.3 GB | **330–385 MB** (+0.85 GB) | 231–403 MB | 85–149 MB |


- **In-app M5 Max hardware verification (`Afterword-Mac`):**
  - `--verify-cohere --with-diarize`: both Nano (`658` tensors) and 2B (`1266` tensors) ran `[Metal 4 GPU]` with exact **6/6 turns** on `conv_normal.wav` (`41.8 s`, cold 1.11 s 2B / 1.57 s Nano) and **8/8 rapid turns** on `conv_rapid.wav` (`30.2 s`, cold 0.79 s 2B / 0.48 s Nano).
  - `--verify-dictation --dictation-via-capture` (Gate G1 `< 300 ms` p95, `0` empty runs): **Nano** `20–42 ms` p50 (`28–66 ms` p95 idle; `33–40 ms` p95 ANE-contended across `08s`/`30s`, `97 ms` warm-up); **2B** `45–65 ms` p50 (`46–67 ms` p95 idle; `55–71 ms` p95 ANE-contended across `08s`/`30s`, `302 ms` warm-up).

## 10. In-keyboard engines on the iPhone Duo (2026-12-08)

**Method (fully automated, `scripts/keyboard-bench`; its on-phone runner has since been removed):** a bench build (`AFTERWORD_BENCH`) runs each engine over fixture WAVs inside the real keyboard process, launched through Afterword's bench host with `devicectl`; the Mac scores the output with one text normalizer for every engine. Fixtures (545 clips, 66 min, references fixed in advance): LibriSpeech test-clean / test-other (100 each), FLEURS en_us (100, levelled to -26 dBFS), LibriSpeech-clean mixed with six-speaker café babble at 10 dB and 5 dB SNR and pink noise at 10 dB (40 each), dictation-style TTS sentences with names, numbers and coding terms in four voices (120; synthetic, so for comparing engines only), two long clips (42 s, 82 s), and three silence/noise clips. iPhone Duo (iPhone19,4), iOS 27.3, keyboard memory limit 177 MB.

| WER % (lower is better) | Apple Speech | **Cohere Nano** | **Parakeet V2** | Fluid Speech Pro | Parakeet Ultra | Parakeet v3 | Parakeet Redux |
|---|---:|---:|---:|---:|---:|---:|---:|
| LibriSpeech clean | **2.00** | 2.25 | 2.30 | 2.35 | 2.54 | 2.98 | 2.83 |
| LibriSpeech other | 5.17 | 3.72 | **3.37** | 4.53 | 4.07 | 5.00 | 5.87 |
| Babble 10 dB | 5.58 | **2.85** | 3.21 | **2.85** | 3.33 | 3.56 | 4.63 |
| Babble 5 dB | 19.12 | 6.18 | 9.03 | **6.06** | 6.41 | 8.43 | 8.91 |
| Pink noise 10 dB | 3.09 | **2.26** | 2.49 | 2.97 | 3.09 | 3.33 | 3.80 |
| FLEURS | 7.46 | 5.05 | **4.69** | 5.19 | 4.92 | 5.37 | 6.33 |
| Dictation TTS (exact terms /108) | 8.84 (77) | **4.07 (94)** | 5.52 (90) | 5.32 (85) | 5.46 (87) | 4.63 (86) | 7.80 (63) |
| Long 42 s + 82 s | **0.59** | over 35 s → Apple | 1.18 | 1.18 | 1.18 | 1.18 | 1.18 |
| **All (excluding long for Nano)** | 6.40 | **3.77** | 4.05 | 4.10 | 4.10 | 4.52 | 5.46 |
| Text on silence (3 clips) | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| Recognition p50 / p95 ms | 89–112 / 183–232 | 81 / 120 | **53–59 / 101–108** | 81 / 219 | 76 / 210 | 81 / 220 | 199 / 436 |
| Keyboard peak footprint MB (limit 177) | 30–39 | 79 | 50–52 | 72 | 50 | 56 | 53 |
| First load (compiles) / cached reload | — | 26.4 s / 0.2 s | 11.8–13.7 s / 0.3 s | 9.2 s / 0.2 s | 11.3 s / 0.3 s | 15.5 s / 0.2 s | 5.4 s / 0.5 s |

Two runs on the same fixtures (`apple-speech` and `parakeet-tdt-v2` ran in both; their WER matched exactly, latency within run-to-run noise). No fixture ended the keyboard process.


## 11. Duo hardware passes and cleanup-model comparison (2026-12-09)

  - **Cohere Nano restart-without-reinstall cache proof (physical iPhone Duo `iPhone19,4`, iOS 27.3, 2026-12-09):** Measured across two separate extension process restarts with **zero reinstall** (an 80-minute restart and an **11.5-hour overnight eviction** with `0` running `Afterword-Keyboard` processes before launch): `HexTypingLM-38M` reloaded in `0.09–0.14 s (compiled before)` (`28–30 MB`), `assets:` ran non-blocking (`checked=background`), and **Cohere Nano reloaded in `0.3 s (cached)`** (`24.2–36.0 MB / 177 MB`, `neural rise 426 MB`). The very first dictation after overnight eviction ran directly on `cohere-nano` (`typingReady=true`, `0.14 s` transcription, `flush=0.06 s`, `footprintMB=51.9`, plus live `checkpoint=hide` verification). The 26–35 s Core ML compile occurs only after an app install/update, never on routine iOS keyboard eviction.
  - **Full `--lane automatic` + opt-in Live Word Preview hardware pass (physical iPhone Duo `iPhone19,4`, iOS 27.3, 2026-12-09):** Verified with zero reinstall after a fresh keyboard process (`0` background transitions, `0` Jetsam):
    - `--lane automatic --require-typing-ready` (`109.1 s`): Clip 1 (`quick-message`, `5.8 s`) ran `cohere-nano` at `0.00%` WER (`0/9`, `transcribe=0.31 s`, `stopToField=0.32 s`, `56.2 MB / 177 MB`, `checked=background`); Clip 2 (`keyboard-long`, `52.1 s`, `610` chunks `capture=complete`) routed to `apple-speech` (`fallback="longer than 35 s"`) at `1.29%` WER (`2/155`, passing the `<= 3.0%` gate, `stopToField=0.66 s`, `57.1 MB`); Clip 3 (`Draft ` + `quick-message`, `6.1 s`) ran `cohere-nano` at `0.00%` WER (`0/10`, `transcribe=0.16 s`, `stopToField=0.19 s`, `typingReady=true`, `57.5 MB`); and Settings live-displayed `"Last dictation, Cohere Nano · 194 ms"`.
    - `--lane live-preview`: with **Live Word Preview** enabled concurrently alongside `Cohere Nano` + `HexTypingLM-38M`, `preview: result=on` peaked at **`62.5 MB / 177.0 MB`** (`114.5 MB` available headroom — well above the `64 MB` stop guard), and final dictation completed on `cohere-nano` at `0.00%` WER (`transcribe=0.11 s`, `stopToField=0.20 s`, `typingReady=true`, `58.2 MB`), with Live Preview cleanly restored to OFF afterward.

  - **205-pair synthetic bench (`rulesOnly` vs `Automatic` vs all-apps FM):**
    - **`rulesOnly`:** `136/205` (`66.3%`) overall, `30/30` Controls (`0` drifts), `24/25` Code & CLI (`1/3 ms`), `0/25` Self-corrections, `0/25` ASR & homophones, `13/25` WhatsApp texting, at `1 ms` p50 / `2 ms` p95.
    - **`Automatic` (allowlist per-app FM):** **`178/205` (`86.8%`) overall**, **`30/30` Controls (`0` drifts, including `5/5` casual profanity preserved verbatim with zero censoring/euphemisms)**, `0` preambles/fences, `0` em-dashes, **`24/25` Code & CLI at `1 ms` p50 / `3 ms` p95**, `21/25` Self-corrections, `24/25` Fillers & stutters, `24/25` Spoken lists (`ls_08` rewrote `iPhone Duo` → `iPhone Pro`), `25/25` Names & amounts, `19/25` WhatsApp texting (**0 dropped clauses** and `wa_08` prompt-injection fixed!), and **`11/25` (`44%`) out-of-sample ASR & homophones**, at `538 ms` p50 / `733 ms` p95 (`max 800 ms`).
  - **13-Configuration Head-to-Head Benchmark (205 synthetic pairs + 540 real physical-iPhone Cohere Nano clips, M5 Max, 2026-12-09):** Evaluated all contenders through the exact production `DictationPipeline` + `DictationCleanupGuard` + uncontaminated V1 prompt (`OPENAI_API_KEY` hit its `2026-12-09` grant expiry with HTTP 429 `credit_balance_exhausted`, so `gpt-6.1-terra` and `gpt-6-luna` were measured single-utterance-per-call via signed-in Codex CLI for exact accuracy; live Anthropic probing also fixed `AnthropicCleanupClient` `max_tokens` `256 → 1,024`, `thinking.type=between_tools` on Sonnet 5.5, and `thinking.type=disabled` on Haiku 5.5):
    - **`Claude Sonnet 5.5` (`between_tools`, BYOK Anthropic — #1 real WER):** `197/205` (`96.1%`, `28/30` ctrl, `24/25` homophones, `22/25` WhatsApp, `750 ms` p50) · 540 real clips: **`5.05% → 4.56%` (`-0.48 pp`, `54` imp / `27` hurt, `667 / 1,146 ms`)**.
    - **`Gemini 3.5 Flash-Lite` (`thinkingLevel=MINIMAL`, BYOK Google — #1 speed/accuracy Pareto winner):** **`199/205` (`97.1%`)** (**`30/30` ctrl**, `25/25` code, **`24/25` homophones** incl. `"Iranian in Spain"`, `22/25` WhatsApp, **`460 / 609 ms`**) · 540 real clips: **`5.05% → 4.69%` (`-0.35 pp`, `44` imp / `23` hurt, `462 / 611 ms` — faster than on-device Apple FM!)**.
    - **`Gemini 3.5 Flash` (`tb=0`, BYOK Google):** `199/205` (`97.1%`, `30/30` ctrl, `25/25` code, `23/25` homophones, `22/25` WhatsApp, `885 ms`) · 540 real clips: **`5.05% → 4.80%` (`-0.24 pp`, `50` imp / `28` hurt, `931 / 1,341 ms`)**.
    - **`Gemini 4 Hydrogen` (`thinkingLevel=LOW`, BYOK Google — lowest regression count):** `198/205` (`96.6%`, `30/30` ctrl, **`25/25` homophones** incl. `"Iranian in Spain"`, `21/25` WhatsApp, `1,209 ms`) · 540 real clips: **`5.05% → 4.81%` (`-0.23 pp`, `32` imp / ONLY `15` hurt, `1,156 / 2,058 ms`)**.
    - **`Gemini 3.6 Flash` (`tb=0`, BYOK Google — #1 synthetic):** **`200/205` (`97.6%`)** (`30/30` ctrl, `25/25` self-corr, `25/25` code, `23/25` homophones, **`23/25` WhatsApp**, `921 ms`) · 540 real clips: **`5.05% → 4.86%` (`-0.18 pp`, `48` imp / `27` hurt, `940 / 1,256 ms`)**.
    - **`GPT-6.1 Terra` (`effort=none`, OpenAI — accuracy via Codex CLI):** **`199/205` (`97.1%`)** (`30/30` ctrl, `25/25` self-corr, `25/25` lists, `24/25` homophones incl. `"Iranian in Spain"`, `21/25` WhatsApp, `63` wins / `0` regressions) · 540 real clips: **`5.05% → 5.04%` (`-0.01 pp`, `37` imp / `28` hurt; FLEURS `5.85% → 5.20%`, LibriSpeech Clean/Other improved; `+15` on `dictation-tts` from resolving `tts-19`/`tts-02` self-corrections against verbatim refs)**.
    - **`Rules Only` (baseline):** `136/205` (`66.3%`, `30/30` ctrl, `0/25` homophones, `13/25` WhatsApp, `1/2 ms`) · 540 real clips: **`5.05%` (`0.00 pp`)**.
    - **`Claude Haiku 5.5` (`thinking=disabled`, BYOK Anthropic):** **`197/205` (`96.1%`)** (`30/30` ctrl, `25/25` code, `21/25` homophones, `21/25` WhatsApp, **`623 / 834 ms`**) · 540 real clips: **`5.05% → 5.13%` (`+0.08 pp`, `28` imp / `28` hurt, `616 / 1,047 ms`; FLEURS `-14` words, `+15` on `dictation-tts` self-corrections)** — strictly faster & better than `Haiku 5.5 (effort=low)` (`193/205`, `5.18%`, `715 / 1,618 ms`).
    - **`Gemini 3.1 Flash-Lite` (`tb=0`):** `197/205` (`96.1%`, `25/25` homophones, `28/30` ctrl) · 540 real clips: `5.05% → 5.81%` (`+0.77 pp`, `44` imp / `84` hurt, `731 / 1,009 ms`) — superseded completely by `Gemini 3.5 Flash-Lite (MINIMAL)`.
    - **`Apple Foundation Models` (`~3B`, on-device free):** `175/205` (`85.4%`, `178/205` under `Automatic`, `30/30` ctrl incl. `5/5` profanity, `11/25` homophones, `19/25` WhatsApp) · 540 real clips: `5.05% → 6.36%` (`+1.31 pp`, `15` imp / `105` hurt, `560 / 911 ms`).
    - **`GPT-6 Luna` (`effort=none`, OpenAI — accuracy via Codex CLI):** `195/205` (`95.1%`, `30/30` ctrl, `22/25` homophones) · 540 real clips: `5.05% → 6.41%` (`+1.36 pp`, `38` imp / `84` hurt) — paraphrases clean prose.
    - **`Qwen2.5-14B-Instruct-4bit` (local MLX on M5 Max, 8.3 GB):** `193/205` (`94.1%`, `29/30` ctrl, `25/25` code, `19/25` homophones) · 540 real clips: `5.05% → 7.95%` (`+2.91 pp`, `25` imp / `178` hurt, `861 / 2,026 ms`).

  - **205 synthetic pairs (`--stage tagger`, after Afterword's rules, `qwen3` policy):** `166/205` (`81.0%`) against `136/205` for Rules Only and `175/205` for Apple Foundation Models. Latency is `3 ms` p50 and `7 ms` p95, it applied to 198 cases, and nothing failed or timed out. It won 32 cases and lost 2. Self-corrections went `0/25 → 17/25`, fillers and stutters `19 → 25/25`, WhatsApp texting `13 → 22/25`, and ASR homophones stayed at `0/25`, since a tagger can only delete or reformat. The 2 losses were `git commit -m` losing `commit`, so it must stay out of code and terminal apps as the LLM tiers do, and a control sentence's "third" becoming "3rd". Running it on the raw transcript first, in Hex's order (`--stage tagger-pre`), scored `162/205` with 7 losses, because it fights `SpokenCodeSymbols` ("dash dash build" became "-- build").
  - **540 real phone clips × 3 engines (`--tagger-asr auto`):** On LibriSpeech, FLEURS and the noisy sets it changed at most 2 words per set. WER moved `5.05% → 5.30%` on Cohere Nano, `5.34% → 5.47%` on Parakeet V2 and `8.01% → 8.32%` on Apple Speech, almost all of it in `dictation-tts`, whose references are verbatim. Per prompt on Cohere Nano, it left the 27 fluent prompts' words alone, apart from 2 correct format fixes (`6.15 → 6:15`) and one unit abbreviation (`gigabytes → GB`). On the 3 prompts with disfluencies it got one right (`tts-02`: "Tuesday, actually Wednesday" → "Wednesday") and damaged two. `tts-16`: "So I was thinking, maybe we could…" became "So Maybe we could…". `tts-19`: "Turn off the feature flag, wait, no, leave it on…" became "Turn off the feature Leave it on…". The model marked only "flag," as the retracted words, so half of the retracted instruction survived, and Hex's safety layer, which restores whole spans only, did not catch it. The BYOK LLM tiers resolve `tts-19` correctly.
  - **Memory:** loading and running it adds about `33 MB` peak memory footprint (`2.2 → 35.2 MB`; `95 MB` RSS including mapped weights). That fits the Mac and the iPhone host app's warm session. Inside the keyboard it would sit on top of the `62.5 MB` measured peak (`Cohere Nano` + `HexTypingLM-38M` + Live Word Preview), which is unverified on device.

## 13. Fast Local (2026-12-09/10)

- **Benchmarks (`scripts/cleanup-bench`, `--stage tagger-prod` = the shipping stage, M5 Max):**
  - 205 synthetic pairs: `167/205` (`81.5%`) against `136/205` for Rules Only, with `30/30` controls (the ordinal guard fixed `ct_17`). It has 32 wins and 1 regression: `git commit -m` loses "commit", a terminal case the routing never sends to Fast Local. Under the allowlist it scores `168/205` with 0 regressions. Latency is `3–4 ms` p50 and `7 ms` p95.
  - 540 real phone transcripts: Cohere Nano `5.05% → 5.18%` (`+0.13 pp`; it was `+0.25 pp` before the guards), Parakeet V2 `5.34% → 5.34%` (`0.00 pp`), Apple Speech `8.01% → 8.29%`. LibriSpeech, FLEURS and the noisy sets change by at most 2 words. Almost all of the rest is `dictation-tts`, whose references are verbatim, so correct cleanups count against it ("Tuesday, actually Wednesday" becomes "Wednesday").
- **Mac, signed Debug app (`--verify-cleanup`) on M5 Max & Mac Studio (`Mac17,14`):**
  - **M5 Max:** routing passes. Real GitHub install took `2.75 s`, load `245 ms` (`+36.0 MB` footprint), dictation `4 ms` end to end.
  - **Mac Studio (`Mac17,14`, 2026-12-10):** full `--verify-cleanup` passed end to end:
    - **Fast Local:** real GitHub download + SHA-256 + unpack `1,946 ms`, load `303 ms` (`304.6 → 343.5 MB`, `+38.9 MB`), inference `4–8 ms` (`"Send the report on Wednesday."`, misbounded `"Turn off the feature flag, wait, no, leave it on..."` guard held).
    - **Apple Foundation Models:** `Ready (On-Device)` — self-correction `1,506 ms` (`"Let's ship Afterword on Wednesday at three."`), Select-to-Rewrite `423 ms` (`applied`).
    - **Automatic + BYOK Cloud (`Gemini 3.5 Flash-Lite`) & legacy reconciliation:** live HTTPS cleanup applied in `731 ms` (`"um let's ship Afterword on Tuesday, actually make that Wednesday and double check their coming too"` → `"Let's ship Afterword on Wednesday and double check they're coming too."`); Terminal, T3 Code, Darko Viewer, and Chrome Remote Desktop stay `Rules Only`; legacy `claude-opus-5-5` reconciles to `gemini-3.5-flash-lite` when Google is configured.
- **Tests:** `CleanupTaggerTests` holds Hex's runtime suites, #3701's cases, the Afterword guards, the model store (size, checksum, HTTP and missing-file failures never marked complete) and the stage; all 3 opt-in real-model tests (`AFTERWORD_CLEANUP_TAGGER_ZIP` `16/16` + `TEST_RUNNER_HEX_TYPING_LM_ZIP` `54/54`, `0` skipped) re-verified on merged `main`. `Phase4CleanupTests` covers `fastLocalCleanupRouting`, `automaticBYOKCloudAllowlistAndModelReconciliation`, and `deadlineGateHideAbortAndOutcomes` (`DictationCleanupDeadlineGate.abortActiveForHide()` immediate wake), and `KeyboardBridgeTests` covers `blocksCleanup`.
- **Physical iPhone Duo (`iPhone19,4`), signed Release build, 2026-12-09/10 (`scripts/duo-dictation-bench.py`):**
  - **`--lane fast-local` (solo):** picking Fast Local in Settings downloaded the model from GitHub, checked it, compiled it (`CleanupTaggerV3.7fe0c6d2d0330ad0.mlmodelc`, 30.9 MB of weights) and marked it complete on device. In-keyboard load `203–344 ms`; self-correction clip (`"Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder."`) ran on Cohere Nano + typing model with Fast Local `cleanup=applied` in `8 ms` (`0.29 s` Stop→Field, `0.00%` WER); peak footprint `67.9 MB / 177 MB` (`109 MB` free, `+9.5 MB` over baseline). All gates held (`other_model_loading` while Nano compiled, then `loading`, then `applied`).
  - **All three in-keyboard cleanup modes head-to-head on physical iPhone Duo (2026-12-10, `Cohere Nano` + `HexTypingLM-38M` resident, `177.0 MB` extension limit, `0` Jetsam, `0` background transitions):**

    | Duo Lane | Cleanup Time | Stop → Field | Peak Footprint / 177 MB | `"Tuesday, actually Wednesday"` Output |
    |---|---:|---:|---:|---|
    | `--lane fast-local-live-preview` (Fast Local + Live Word Preview concurrently, `5` preview events, load `239 ms`) | **`21 ms`** | **`0.36 s`** | **`65.6 MB`** (`111.5 MB` free) | `"Tell Maya I will arrive Wednesday, and bring the blue folder."` (**exact, `0.00%` WER**) |
    | `--lane cloud-gemini` (live BYOK `Gemini 3.5 Flash-Lite` via shared Keychain `KBUDR4AV98.com.kmedved.afterword`) | **`412 ms`** warm (`559 ms` cold TLS) | **`0.71 s`** (`0.84 s` cold) | **`69.3 MB`** (`107.7 MB` free) | `"Tell Maya I will arrive Wednesday and bring the blue folder."` (**exact, `0.00%` WER**) |
    | `--lane apple-fm` (live on-device `Apple Foundation Models` XPC, host app `Ready (On-Device)`) | `960 ms` warm (`814 ms` cold) | `1.26 s` (`1.16 s` cold) | **`69.2 MB`** (`107.9 MB` free) | `"Tell Maya I will arrive Tuesday and bring the blue folder."` (`cleanup=applied`, but 3B model kept wrong day) |


## 14. Mac ASR shootout (2026-12-09/10)

**Method (fully automated; `scripts/asr-shootout/run.sh`, scored by `scripts/asr-shootout/score.py` with the keyboard bench's normalizer):**
- **Hardware:**
  - **Accuracy, coding terms, and determinism:** the M5 Max hub (`Mac17,7`, macOS 27.3). Other agents' simulators and screen capture kept its GPU 45–60% busy, which changes timing but not transcripts.
  - **Latency:** the Mac Studio (`Mac17,14`, M5 Max, macOS 27.3), idle. The Debug builds were signed with the two-Mac development profile. The installed `/Applications/Afterword.app` was left untouched; the bench read an APFS clone of its Cohere models (`--cohere-models-root`).
- **Clips:**
  - accuracy: the keyboard bench's 545 fixed-reference clips (66 min, §10);
  - coding terms: the 40-prompt G2 corpus, with every engine's raw text sent through Afterword's own dictionary pipeline via `--verify-dictation-g2 --g2-raw-jsonl`;
  - latency: 2/8/15/30 s clips, warm, timed by wall clock around each transcription, with one protocol for every engine (below).
- **Contenders:**
  - **Afterword:** `--verify-asr-bench`, before (A) and after (A′) the fixes.
  - **Upstream `cohere-metal`:** `03ee5b8`, its own export and `eval`, with the default INT4 decoder.
  - **`nanoattention`:** `v0.3.80` prebuilt `nano`, which ran its Metal 4 `metal4+mpp` path on M5, with its Q8 checkpoints.
  - **TheWhisper large-v3-turbo:** HF snapshot `2b945f9`, CC BY 4.0, converted with `whisperkittools` `84f77a8`. Run in WhisperKit 1.1.1 on the Neural Engine, plain and with the G2 dictionary as a prompt.
  - **Control:** Afterword's stock WhisperKit `large-v3-v20240930_turbo`.

| WER % (lower is better) | LS clean | LS other | FLEURS | Babble 10 | Babble 5 | Pink 10 | Dictation TTS (terms /108) | Long | Text on silence | **All** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Afterword Nano, before / **fixed** | 2.25 | 3.78 | 5.01 | 2.97 | 6.29 | 2.26 | 3.94 (94) | 1.18 | 1/3 → **0/3** | **3.69** |
| `cohere-metal` Nano default (INT4 decoder) / 8-bit / 200 MB | 2.25 | 3.72–3.78 | 5.01–5.10 | 2.97 | 6.18–6.89 | 2.26–2.61 | 3.11–3.94 (92–94) | 0.59 | 0/3 | 3.64–3.67 |
| `nanoattention` Nano Q8 | 2.25 | 3.78 | 5.01 | 2.97 | 6.18 | 2.26 | 4.35 (94) | 0.59 | 1/3 | 3.72 |
| Afterword 2B, before / fixed; `cohere-metal` 2.15B | 1.91 | 3.08 | 4.23 | 2.49 | 4.04 | 2.26 | 3.18 (99) | 0.59 | 0/3 | **2.99** |
| `nanoattention` 2B Q8 | 2.00 | 3.02 | 4.23 | 2.49 | 3.92 | 2.26 | 3.18 (99) | 0.59 | 0/3 | **2.99** |
| TheWhisper turbo | 2.54 | 4.24 | 4.19 | 4.04 | 7.01 | 3.33 | **2.56** (94) | 0.88 | 0/3 | 3.68 |
| Stock Whisper turbo | 2.93 | 5.93 | 5.01 | 3.80 | 8.67 | 3.09 | 3.38 (99) | 8.24 | 1/3 | 4.67 |

| G2 coding corpus (58 exact terms, 8 prose controls) | Raw terms | After Afterword's dictionary pipeline | WER after pipeline | Prose regressions | Per-clip ASR p50 |
|---|---:|---:|---:|---:|---:|
| Cohere 2B (Afterword, `cohere-metal`, `nanoattention` identical) | 23 | 39 | **5.07%** | 0 | 32 ms |
| Cohere Nano | 20 | 38 | 6.08% | 0 | 13 ms |
| TheWhisper, plain | 31 | 42 | 7.09% | 0 | 380 ms |
| TheWhisper, dictionary as prompt | 35 | **43** | 5.74% | 0 | **1,099 ms** |
| Stock Whisper turbo, plain / prompted | 22 / 28 | 34 / 39 | 9.12% / 8.45% | 0 | ~380 ms / ~1.1 s |

The per-clip p50 is on the busy hub, so it only shows the order of magnitude. The stock-turbo rows are a rerun: in the first pass the process ended early, after 33 and 6 clips, and the rerun finished all 40 cleanly. The Afterword Cohere rows were rerun after a fix: the G2 verifier warmed Cohere with 1 s of silence, which the new silence gate skips, so its first clip ran cold. It now warms up on the first clip; terms and WER came out identical.

**Warm latency (Mac Studio, idle):** every engine got the same protocol.
- **Warm-up:** one process per engine run. It loads, runs its harness's own untimed warm-up, then runs the 30 s clip 11 times, untimed.
- **Timed runs:** the 2/8/15/30 s clips, each 11 times back to back. The first run of each is dropped and the median of the other 10 kept.
- **Rounds:** three, with the engine order rotated each round. Each cell is the median of the three rounds. In every Cohere cell the rounds agree within 2.5 ms (ranges in `latency.md`).
- **No `--bench-wake`:** no other engine has a key-down wake.
- **`nanoattention`:** it runs one clip per process and times only its last run. Its value is its own time for run 11, after an 11-run warm-up process on the 30 s clip.
- **Load:** the GPU read 0–5% busy in the samples taken before each round. The first read of each set showed 96–97%, a stale counter.

An earlier version of this table mixed hub runs with different warm-ups and GPU loads, and it overstated Afterword's lead. This table replaces it.

| Warm latency, median ms | 2 s | 8 s | 15 s | 30 s |
|---|---:|---:|---:|---:|
| Afterword Nano, before / fixed | 10.1 / 10.2 | 14.7 / 14.4 | 21.6 / 21.2 | 38.9 / 39.3 |
| `cohere-metal` Nano, default (INT4 decoder) | 8.6 | 12.9 | 18.5 | 38.6 |
| `cohere-metal` Nano, INT8 decoder (`COHERE_METAL_INT4=none`) | 9.9 | 15.6 | 23.4 | 48.9 |
| `cohere-metal` Nano, 8-bit export (`q8q4`) | **7.2** | **11.6** | **17.7** | **37.3** |
| `cohere-metal` Nano, 200 MB compact | 8.7 | 13.0 | 19.4 | 39.7 |
| `nanoattention` Nano Q8 | 10.7 | 15.4 | 22.7 | 45.9 |
| Afterword 2B, before / fixed | 29.1 / 29.0 | **38.2 / 38.2** | **55.4 / 55.5** | **99.6 / 100.0** |
| `cohere-metal` 2.15B | **27.6** | 43.6 | 60.7 | 113.2 |
| `nanoattention` 2B Q8 | 31.8 | 46.4 | 67.5 | 133.8 |
| TheWhisper turbo (WhisperKit, Neural Engine) | 367 | 461 | 605 | 896 |

The INT8-decoder row (`COHERE_METAL_INT4=none`) comes from a second three-round pass of the fixed Afterword Nano against both upstream Nano decoders. Afterword's numbers repeated within 0.2 ms (10.0 / 14.4 / 21.0 / 39.2), and upstream's default repeated exactly.


     - **Measured Afterword Q8/Q4 verification:**
       - **545 clips (M5 Hub):** **2B Q8/Q4** **`2.99%` WER** (identical on every subset to FP16 `2.99%`, `2/545` minor diffs, `0/3` silence, `191.9×` vs `117.4×` RTFx, `28.5 / 40.1 ms` vs `49.2 / 74.9 ms` `≤10 s` p50/p95); **Nano Q8/Q4** **`3.67%` WER** (vs FP16 `3.69%`, `0/3` silence, `471.9×` vs `335.7×` RTFx).
       - **Determinism & 10 ms alignment & G2:** `0/24` nondeterministic clips across 20 repeats on both 2B and Nano; `--verify-cohere` verified `1,700` tensors + 10 ms GPU alignment heads (`31.0×` RT incl. cold load); G2 2B Q8/Q4 exact match **`39/58` (`5.07%` WER, `0/8` prose, PASS)**.
       - **Idle Mac Studio (`Mac17,14`, `-O`, 3 rotated rounds, GPU `0–6%` busy, same binary FP16 vs Q8/Q4):**
         | Engine (idle Mac Studio, median ms) | Size (incl. align) | Cold Load | Peak RAM | 2 s | 8 s | 15 s | 30 s |
         |---|---:|---:|---:|---:|---:|---:|---:|
         | **Afterword 2B Q8/Q4** | **`2.1 GiB`** (`-49%`) | **`0.07–0.10 s`** | **`342 MB`** | **`21.1`** (`20.9–21.2`) | **`33.7`** (`33.6–34.1`) | **`51.1`** (`51.0–51.1`) | **`97.5`** (`97.5–97.5`) |
         | Afterword 2B FP16 (same rounds) | `4.0 GiB` | `1.31–1.91 s` | `424 MB` | `29.2` (`28.8–30.5`) | `38.1` (`38.0–39.2`) | `55.6` (`55.4–56.7`) | `100.0` (`99.5–101.7`) |
         | **Afterword Nano Q8/Q4** | **`470 MiB`** (`-46%`) | **`0.10 s`** | **`299 MB`** | **`8.3`** (`8.3–8.4`) | **`12.7`** (`12.7–13.1`) | **`18.9`** (`18.9–19.2`) | **`38.4`** (`38.4–39.2`) |
       - **Caveats on the numbers above:** the 545-clip, determinism, and G2 runs (10:27–10:28) predate the `0a2d1c2` commit, came from an unoptimized build (`load_s` 267 s), and measured only the in-place upgrade path; the Nano Q8/Q4 row had no FP16 Nano in the same rounds. The re-verification below replaces them.

     - **Final-binary re-verification (hub `Mac17,7`, `-O`, one binary, isolated `--cohere-models-root` APFS clones; FP16 = installed models; upgraded = in-place FP16 → Q8/Q4; fresh = BF16 HF snapshot → Q8/Q4):**
       | Model | WER FP16 | WER upgraded | WER fresh | Transcripts ≠ FP16 (upgraded / fresh) | 95% CI Δ (fresh) | Silence | Determinism (24 × 20) | Word boundaries identical / ≤ 10 ms / ≤ 50 ms | Max shift |
       |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
       | Cohere 2B | `2.987%` | `2.987%` | `2.987%` | `0 / 0` of 545 | `[0.000, 0.000]` | `0/3` | `0/24` (FP16, upgraded, fresh) | `99.1% / 99.6% / 99.7%` | `250 ms` (long clips `80 ms`) |
       | Cohere Nano | `3.687%` | `3.668%` | `3.668%` | `2 / 2` of 545 (both better) | `[-0.050, 0.000]` | `0/3` | `0/24` (FP16, upgraded, fresh) | `99.2% / 99.6% / 99.7%` | `290 ms` (long clips `110 ms`) |
       - Fresh and upgraded Q8/Q4 differ in only `24` of `2,033,188,864` quantized bytes for 2B (`4` of `391,643,136` for Nano), because BF16 → FP16 is exact for almost every weight. Every pass-through tensor in the fresh export is byte-identical to the installed FP16 model.
       - **Word timings** compare every word matched in order between the FP16 and Q8/Q4 runs (`--bench-timing`: 10 ms alignment heads on all 545 clips, including both long clips). The rare large shifts are short function words (`never`, `had`, `is`) whose start moves into an adjacent pause (2B: `61` of `20,298` boundaries over 50 ms, in `26` clips; Nano: `72` of `20,290`, in `25` clips; the two long clips keep `99.4%` (2B) and `97.6%` (Nano) of boundaries identical).
       - **Same-run Nano FP16 vs Q8/Q4 (Mac Studio, GPU `0–5%` busy before each round apart from the first sample, which still reads the previous run; same `-O` binary, `run.sh latency` protocol: 11 runs per clip, first dropped, 3 rotated rounds; median of round medians, range):**
         | Engine | 2 s | 8 s | 15 s | 30 s |
         |---|---:|---:|---:|---:|
         | Afterword Nano FP16 | `10.0` (`10.0–10.0`) | `14.2` (`14.2–14.5`) | `20.9` (`20.9–21.3`) | `39.2` (`39.0–39.7`) |
         | **Afterword Nano Q8/Q4** | **`8.3`** (`8.3–8.8`) | **`12.8`** (`12.8–13.3`) | **`19.1`** (`19.0–20.0`) | **`38.6`** (`38.5–40.8`) |
         Q8/Q4 is `17% / 10% / 9% / 2%` faster at 2 / 8 / 15 / 30 s. The same test on the hub is not reported: another agent's build plus screen sharing kept its GPU `30–44%` busy throughout, so ranges spanned up to `9.6–83.0 ms`. The 545-clip throughput figures above come from that busy hub too, so they are not a latency comparison.

   - **Screen (`Ap-2b-g2rows.jsonl`, 40 G2 clips, 26 dictionary terms, 200 project symbols — `Rules Only` remains default):**
     - **Coding (`com.t3tools.t3code` / `com.apple.Terminal`):** `Rules Only` `39/58` (`11/18` names, `5.07%` WER, `0/8` prose); `Fast Local` `39/58` (`0` applied — properly suppressed in coding apps); `Apple FM` `45/58` (pre-fix `43/58`, `16/18` names, `3.38%` WER, `480 / 544 ms` — tightened guard rejected FM's wrong-person swap on `names_03` while rescuing `names_08`, though FM still had `1/8` prose regression on `prose_01` `"camel case" → "camelCase"` and dropped `--delete` on `cli_07`); `Gemini 3.5 Flash-Lite` **`50/58`** (pre-fix `48/58`), **`18/18` proper names (100%!)**, `14/15` code, `10/16` CLI, **`0/8` prose**, **`1.69%` WER** (`527 / 764 ms` p50/p95 — guard fix rescued `names_08` `"Aluwasun Adayemi" → "Oluwaseun Adeyemi"`).
     - **Messages (`com.apple.MobileSMS`) / Notes (`com.apple.Notes`):** `Fast Local` runs in `2–3 ms` with `0/8` prose regressions (`+3` tokens on code/clock formatting, `15.54% → 14.19%` WER); `Apple FM` reaches `15–16/18` names (`guardRej 2→1` on Notes blocking the wrong-name swap, `1` prose paraphrase miss on Messages `prose_05`); `Gemini 3.5 Flash-Lite` reaches `16–17/18` names (vs `14–15/18` pre-fix, rescuing `names_08`), `0/8` prose regressions (`528–540 ms` p50).
