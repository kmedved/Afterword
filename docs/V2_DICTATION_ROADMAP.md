# Afterword v2 Roadmap — System-Wide Dictation (Replacing Hex, Superwhisper, and Aqua Voice)

**Status:** Shipped & hardware-verified across Mac Studio, M5 Hub, iPhone Duo, and iPhone 17 Pro Max (`main` `c02dc88`, 2026-12-11). Core decisions below were locked on 2026-12-01.

**Progress:**
- v1 prerequisite (model-quality ranking so smaller iPhone models never overwrite stronger Mac transcripts): **Done.**
- **Fluid Speech Pro (CC BY 4.0)** Core ML model preset in `ParakeetModelCatalog` / `ParakeetModelStore`: **Done.**
- **`afterword` CLI** (`list`, `show`, `search`, `status`, `dictation last`, `--engine cohere` over local synced transcripts for terminal and agent workflows): **Done.**
- **v2.1 (Mac push-to-talk):** **Done & hardware-verified** on Mac Studio (`Mac17,14`) and M5 Hub (`Mac17,7`) — Right Option push-to-talk, Hold Space to Mute, HUD pill, Paste Last (`⌃⌥⌘V`), Metal 4 GPU **Cohere 2.0 (2B)** Q8/Q4 default (with unmetered fresh-Mac auto-download) + Cohere 2.0 Nano + Parakeet / Fluid Speech Pro + Apple Speech, Gate G1 idle latency `85–111 ms` p95, and 9-app insertion matrix including `Darko Viewer` remote sync; see [MAC_DICTATION.md](MAC_DICTATION.md) and [DECISIONS.md §9 & §14](DECISIONS.md).
- **v2.2 (modes, dictionary, cleanup, Edit Mode, live transcription):** **Done & hardware-verified (Phases 2, 4, & 5)** — Personal Dictionary + `SoundAlikeSpelling` + `.gitignore`-aware project symbol sync via CloudKit `Library` zone (40-prompt G2 WER `17.57% → 8.11%`, `0/8` prose false rewrites), **Fast Local** (`CleanupTaggerV3.1`) default cleanup + Apple Foundation Models + loopback Local LLM + opt-in BYOK cloud cleanup (Google Gemini, Anthropic Claude, OpenAI) with fail-closed privacy deny-list, opt-in Select-to-Rewrite Edit Mode (off by default & Terminal-blocked), live preview & live Mac recording transcription, and inline multi-engine transcript diff view. *(Phase 3 opt-in on-screen cursor-context reading remains optional/deferred.)*
- **v2.3 (`Afterword-Keyboard`):** **Done & hardware-verified** on physical iPhone Duo & iPhone 17 Pro Max — everyday QWERTY + in-keyboard dictation (`Cohere Nano` on 8 GB+ iPhones / `Parakeet V2` / `Apple Speech` fallback, `0.19 s` warm Stop→Field, `0.3 s` overnight OS cache reload, `0` Jetsam) + permanent warm-session fallback, synced to Hex `dev` `88f6e3bb` (full Duo `#3764`) + Jex `9a614b3b`/`c91ba9d3` + split/typo fallbacks + `HexTypingLM-38M` Smart context autocorrect, **Fast Local** default cleanup + Apple Foundation Models XPC + BYOK Gemini 3.5 Flash-Lite, `.clean` style & Live Word Preview ON by default on 8 GB+ iPhones, and opt-in local diagnostics; see [`Packages/AfterwordKeyboardKit/UPSTREAM.md`](../Packages/AfterwordKeyboardKit/UPSTREAM.md) and [DECISIONS.md §10–13 & §15](DECISIONS.md).

---

## Locked Decisions

1. **Mac first.** macOS has no extension memory cap, an unsandboxed Afterword can insert text into any app, and the engines already run there.
2. **Cleanup: on-device by default, cloud opt-in.** Every mode can run entirely on-device. Any mode can opt in to cloud cleanup of the transcribed **text** with the user's own API key. **Audio never leaves the device in any configuration.**
3. **iPhone: in-keyboard dictation on iOS 26+, with a warm-session fallback.** Hex ships this today, so it is proven, but it is not an Apple-documented API (see [v2.3](#v23--iphone-keyboard-hex-parity-ios-26)). Afterword is personally signed, so App Review rules don't apply; the risk is an iOS update closing the path, which is why the fallback stays permanently.
4. **No Action Button dependency.** Every iPhone flow must work from the keyboard alone. Action Button, Control Center, and Live Activity entry points are not planned.
5. **Reuse Hex where it saves time.** Hex for iPhone ([`anomalyco/hex`](https://github.com/anomalyco/hex), MIT) has already solved full everyday QWERTY typing, in-keyboard capture, keyboard memory guards, warm sessions, and deterministic text styles across many TestFlight builds. Port its approach (and code, where it fits) instead of rediscovering it, and keep its MIT notice in `THIRD_PARTY_NOTICES.md` for anything copied.
6. **Single everyday iPhone keyboard (no switching back to Apple's keyboard).** The user wants to use `Afterword-Keyboard` for both typing and dictation everywhere on iPhone (except iOS-enforced secure password/credit-card fields). Adapt Hex's MIT-licensed full QWERTY keyboard (key spacing, accents, autocorrect, swipe, emoji, and inline dictate key) rather than building a QWERTY layout from scratch.

---

## What "Replace" Means

| App | What it does well | Afterword's bar |
| --- | --- | --- |
| **Hex** (iPhone; also desktop) | Fully local keyboard dictation without leaving the app; styles (Polished / Casual / Notes / Verbatim); vocabulary and word replacements; warm sessions | v2.1 on Mac, v2.3 on iPhone |
| **Superwhisper** | Modes with custom prompts, per-app automatic modes, history, vocabulary, file transcription | v2.2 (file transcription already ships in v1) |
| **Aqua Voice** | Cleanup and formatting quality, awareness of surrounding text, text appearing as you speak | v2.2; full parity needs the opt-in cloud cleanup tier |

---

## v2.1 — Mac Push-to-Talk (Hex Parity)

**Scope**
- **Hotkey:** hold-to-talk and tap-to-toggle, default **Right Option**. Avoid `Fn`/Globe, which macOS claims for its own dictation and emoji picker. Needs Accessibility (and likely Input Monitoring) permission.
- **Hold Space to Mute (optional):** while dictating, holding Space pauses mic capture while you think and releasing Space resumes the same utterance without stopping; quick taps still type normal spaces.
- **HUD:** small floating pill with mic level, engine, and active mode (showing a muted state while Space is held).
- **Capture:** an in-memory `AVAudioEngine` session, prepared ahead and started on the key press (samples are buffered until the recognition session attaches, so the first word isn't lost); an always-running microphone is an opt-in **Keep microphone warm** setting, because it keeps the mic indicator on and holds Bluetooth headsets in their hands-free profile. When the output is Bluetooth, dictation records from the built-in mic. An adaptive tail (up to ~250 ms, ending early on quiet) keeps the last word from being clipped. Dictation audio is never written to disk and never goes through `AudioCaptureService` (v1's crash-safe recording path is for recordings, not dictation).
- **Engine:** a dedicated, permanently loaded Parakeet-family instance (**Parakeet TDT v3**, **Fluid Speech Pro** CC BY 4.0, or **Apple Speech**). Dictation **never waits in the transcription queue**, which may be busy with a multi-hour job on the hub Mac.
- **Insertion:** Accessibility insertion where it works, otherwise pasteboard → synthetic `Cmd+V` → delayed restore. Mark the temporary pasteboard item transient/concealed so clipboard managers ignore it.
- **History:** local, text-only history (on by default, auto-pruned, never synced unless the user opts in) plus a **"paste last dictation"** hotkey for when a paste lands in the wrong window.
- **Signing:** keep a stable signing identity; macOS ties Accessibility permission to the signature.

**Not in v2.1:** noise cleaning in the dictation path (it runs after capture and would blow the latency budget), live preview, modes beyond Verbatim and basic Clean.

**Proof gate:** p95 key-up → paste-posted under 300 ms for utterances up to 30 s on Apple Silicon, and correct insertion with clipboard preserved across Mail, Notes, Messages, Slack, VS Code, Google Docs in a browser, and Terminal.

---

## v2.2 — Modes, Dictionary, Context, and Cleanup (Superwhisper + Aqua Parity)

**Modes:** Verbatim, Clean, Casual, Polished/Email, Notes/Lists, plus user-defined modes with custom prompts. Per-app automatic mode selection (e.g., Casual in Messages and Slack, Polished in Mail) via the frontmost app's bundle ID.

**Cleanup engines (chosen per mode):**
1. **Rules** — deterministic filler removal, capitalization, punctuation, spoken list formatting. Always available, near-zero latency. Hex's `TranscriptFormatter` styles are a good reference.
2. **Apple Foundation Models** (on-device, macOS/iOS 26+) — verbal self-corrections ("Tuesday, actually Wednesday" → "Wednesday") and light rewriting. Gate on a measured quality bar before making it the default for any mode.
3. **Local LLM via MLX** (Mac only) — larger model for higher-quality rewriting on Macs with enough memory.
4. **Cloud (opt-in)** — see the spec below.

**Personal dictionary:** names, jargon, and replacements. Engine biasing where supported (Apple Speech contextual strings, Whisper prompt tokens) plus post-transcription replacement for every engine, including Parakeet. Syncs through the CloudKit `Library` zone as small records with their own delete handling (recording tombstones don't cover them). Never triggers audio downloads (Invariant #3).

**Context (opt-in):** read text near the cursor through Accessibility so names, spelling, and capitalization match the document. Separate toggle from cloud cleanup, because enabling both sends that surrounding text to the cloud provider.

**Select-to-Rewrite Edit Mode (Mac):** highlight text in any Mac app, invoke dictation (dedicated Edit hotkey or automatic selection-aware trigger), and speak a rewrite instruction (e.g., *"make this more concise"*, *"turn into bullet points"*, *"change Tuesday to Wednesday"*). Runs via on-device Apple Foundation Models / local MLX LLM by default, or opt-in text-only cloud cleanup, replacing the selected text in place with safe clipboard restoration and Undo. Never runs inside secure/password fields or deny-listed apps.

**Terminal / Agent CLI (`afterword`):** lightweight read-only macOS CLI reading `~/Library/Application Support/Afterword` (`afterword list`, `afterword show`, `afterword search`, `afterword status`, with `--since`, `--device`, `--format text|timestamped|markdown|srt|vtt|json`, and `--json`) so terminal workflows and coding agents can query synced Watch, iPhone, and Mac transcripts even while Afterword.app is closed.

**Live transcription & preview (Mac, Phase 5 / post-Phase 2):** Supports text-as-you-speak for both **live Mac dictation preview** and **opt-in live transcription while recording on Mac** (while keeping v1's crash-safe `.aac` capture untouched) via a shared, zero-ML `AfterwordCore` streaming state machine (30 ms adaptive-RMS VAD with cold-start floor guard, 500 ms pre-roll, serial `0.3 s` non-timestamped rolling partials, `1.0 s` pause commits retaining trailing silence, forced word-boundary commits with `2.0 s` holdback — capped at `15 s` for `Cohere 2.0 Nano` to stay inside its `5/15 s` ANE shapes, `20 s` otherwise — and `continuing`-sentence decapitalization). Runs on **Parakeet / Fluid Speech Pro** (`35–57 ms`) or **`Cohere 2.0 Nano` 8-bit Core ML** (`60–139 ms` on `<= 15 s` ANE; see [DECISIONS.md](DECISIONS.md#8-candidate-engine-cohere-transcribe-2-and-20-nano-evaluated-2026-12-07-recommended-via-direct-8-bit-core-ml)). Still lower priority than Mac coding accuracy and cursor context.

**Cohere Transcribe 2 & multi-engine diff (Mac, post-Phase 2):** Add direct 8-bit Core ML support (`cohere` engine ID: `2B` GPU hub engine + `2.0 Nano` ANE engine with `20 s` / `2 s` word-boundary holdback and native 10 ms `CohereTimingHeads`), plus an inline **multi-engine transcript diff view** in the Mac library whenever a recording has transcripts from 2+ engines (`tx-<uuid>-<engine>`).

### Cloud Cleanup Spec (Opt-In, Text Only)

- **Off by default**, enabled per mode. The HUD shows a visible cloud indicator whenever the active mode uses it.
- **Payload:** the transcribed text, the mode's instructions, dictionary terms, and (only if the separate context toggle is on) surrounding text. Never audio. Never text from secure/password fields, and never in apps on a user-editable deny list (password managers by default).
- **Provider:** Anthropic Messages API, called over HTTPS with `URLSession` (there is no official Swift SDK). BYOK: the key lives in the Keychain; iCloud Keychain sync is a user option. Keys are never stored in CloudKit records.
- **Model:** default `claude-opus-5-5` with `output_config.effort: "low"` (thinking can't be turned off on this model; low effort keeps it short). User-selectable `claude-sonnet-5-5` or `claude-haiku-5-5` for lower latency and cost. Stream the response.
- **Prompt caching:** keep the system prompt and dictionary as a stable prefix so they cache once they exceed the model's minimum cacheable length.
- **Failure handling:** check `stop_reason` before reading content; send server-side refusal fallbacks (`fallbacks: "default"`, beta `server-side-fallback-2026-07-01`). On refusal, timeout, offline, or rate limiting, insert the on-device result immediately and flag it in the HUD. Never lose or block a dictation because the cloud failed. Set the timeout from measured latency, not a guess.
- **Proof gate:** with cloud on, measured p95 end-to-end latency is acceptable to the user, and with the network disabled every mode still inserts text within the v2.1 budget.

---

## v2.3 — iPhone Keyboard (Hex Parity, iOS 26+)

**How in-keyboard dictation works (as shipped by Hex):** iOS won't let a keyboard extension record through `AVAudioSession`. On iOS 26+, the keyboard loads a hidden `WKWebView` and captures audio with `getUserMedia`; WebKit's media process records under the containing app's microphone permission. The PCM is streamed back to Swift, written to a temporary file, and transcribed with Apple `SpeechAnalyzer` inside the keyboard. Hex measured ~58 MB keyboard footprint on an iPhone 17 Pro; the keyboard limit is roughly 60–90 MB depending on the device. Requires **Allow Full Access**.

**Scope**
- **`Afterword-Keyboard`:** start with a minimal single-button capture spike to prove zero-switch audio capture + memory headroom on hardware, then ship the full everyday typing + dictation keyboard adapted from MIT-licensed `anomalyco/hex` (Apple-native QWERTY spacing, long-press accents, autocorrect, swipe, emoji search, mode switcher, and inline Dictate key that starts capture on touch-down) so you never need to switch back to Apple's keyboard.
- **Memory guard:** check `os_proc_available_memory` before starting; if headroom is short, show "Not enough memory to dictate here" with an explicit **Open Afterword** button rather than crashing.
- **Engines in the keyboard:** Apple `SpeechAnalyzer` by default. In-keyboard Parakeet only as an experiment behind a setting (Hex offers it) — never Whisper or the larger Parakeet presets.
- **Warm-session fallback (permanent):** the containing app holds an `AVAudioEngine` session for a chosen window (Off / 5 m / 15 m / 1 h). The keyboard sends commands and receives finished text over the App Group (`group.com.kmedved.afterword`). The app can run full Parakeet or Whisper. One app switch starts the session; dictations within it need none. Also the automatic path on iOS 18–25 and whenever in-keyboard capture fails.
- **Cleanup:** the same rule-based modes as v2.2 run in the keyboard; opt-in cloud cleanup works from the keyboard too (Full Access allows network). Foundation Models inside the keyboard only if testing shows it fits the memory limit.
- **Dictionary and modes** come from the same synced settings as the Mac.

**Proof gate:** on a physical iPhone with the debugger detached, type and dictate seamlessly inside Messages, WhatsApp, Notes, Mail, and Safari without switching keyboards, with zero app switches and zero keyboard memory terminations over a day of normal use; the warm-session fallback works with in-keyboard capture forcibly disabled.

---

## Deferred

- **Live streaming preview on iPhone.**

## Out of Scope

- Action Button, Control Center, and Live Activity entry points.
- Dictation on Apple Watch (the Watch stays a thin recorder).
- Subtitle Studio / burned-in video captions (v1 already exports `.srt` and `.vtt`).

---

## Invariants for v2

- **Dictation is ephemeral:** dictation audio is never written to disk, never enters the recordings library, and never uploads to CloudKit. Local text history is text-only and local unless the user opts in to syncing it. *Personal-build exception:* owner builds can opt in to Training Capture, which keeps the owner's own dictations for a configurable window (default 21 days) for the Mac Studio to collect over `devicectl`; it is compiled out of every distributed build ([TRAINING_CAPTURE.md](TRAINING_CAPTURE.md)).
- **Audio never leaves the device**, including when cloud cleanup is on (the personal-build Training Capture pull to the owner's own Mac is the one exception).
- **Small metadata only** in CloudKit (dictionary, modes, optional history); nothing that triggers iPhone audio downloads (Invariant #3).
- **No silent engine fallback** (Invariant #5) applies to speech engines. Cleanup is different by design: if the cloud tier fails, the on-device result is inserted and the HUD says so.
- **Watch stays thin:** no dictation or heavy ML dependencies on watchOS.

---

## Build Sequence

| Phase | Deliverable | Proof gate |
| --- | --- | --- |
| **v2.1** | Mac push-to-talk, HUD, dedicated warm Parakeet, safe insertion, local history + "paste last" | p95 < 300 ms key-up → paste-posted; insertion matrix passes with clipboard preserved |
| **v2.2** | Coding dictation (spoken code symbols, pinned project scanner, CTC vocabulary boosting, CloudKit `Library`-zone dictionary & profile sync), Cohere Transcribe 2 (2B GPU) & 2.0 Nano (ANE), `LiveTranscriptionSession` live preview & live Mac recording, multi-engine transcript diff view, cleanup engines (Rules → Apple Foundation Models → Local LLM → opt-in BYOK Claude Opus 5.5), custom modes, Select-to-Rewrite Edit Mode, `afterword dictation last` CLI | Gate G2 coding accuracy passes with zero prose regressions & p95 < 300 ms; on-device Foundation Models self-correction & Select-to-Rewrite verified; cloud refusal/offline falls back cleanly |
| **v2.3** | iPhone full everyday QWERTY + dictation `Afterword-Keyboard` (adapted from MIT `anomalyco/hex`) with iOS 26+ in-keyboard capture and permanent warm-session fallback | Daily typing + dictation without switching keyboards; zero app switches; zero keyboard memory terminations; fallback verified |
