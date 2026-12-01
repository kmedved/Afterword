# Afterword v2 Roadmap — System-Wide On-Device Dictation (Hex / Superwhisper / Aqua Voice Class)

**Status:** Planned for **v2** (post-v1 hardware verification). Do not block v1 Watch/iPhone/Mac recording & transcription daily-driver rollout on v2 work.

---

## Vision

Expand Afterword from a personal recording, sync, and transcription suite (replacing MacWhisper in v1) into a **complete, 100% private, zero-subscription system-wide voice dictation tool** that replaces **Aqua Voice on Mac** and **Hex on iPhone** — powered by the on-device speech & audio stack Afterword v1 already ships (`Apple Speech`, `NVIDIA Parakeet TDT`, `CoreML Whisper`, and `LocalVQE` noise cleaning).

Unlike cloud-only dictation tools (e.g., Aqua Voice), **Afterword v2 defaults to 100% on-device processing** with zero accounts, zero servers, and zero per-minute subscriptions, while matching the everyday speed, cleanliness, and ergonomics of Aqua Voice (Mac) and Hex (iPhone).

---

## Pillar 1: Mac System-Wide Dictation (Build First in v2)

macOS imposes no extension memory cap and allows instant cursor insertion across every native and web app (Slack, Mail, Messages, Notes, Chrome, VS Code, Xcode, Terminal).

### Core Flow
1. **Global Activation Hotkey:** Configurable push-to-talk (hold Right Option / `Fn` / custom chord) or tap-to-toggle, plus a lightweight **non-activating floating HUD pill** (`NSPanel` with `.nonactivatingPanel` so the target app never loses keyboard focus) showing live mic levels, active engine, and active formatting mode.
2. **Dedicated Low-Latency Dictation Path (Never Blocked by Queue):** Uses a dedicated ephemeral short-utterance PCM capture path and its own always-loaded Parakeet instance (never waiting behind a long Mac Studio library transcription job!). Keep the Background Noise Cleaner **off by default** on short push-to-talk utterances (~5% RTF adds latency past the 300 ms release-to-paste goal; keep it opt-in per mode).
3. **Instant Local ASR:**
   - Default to **Parakeet TDT v3** (~0.14 s on Apple Silicon; same FluidAudio Parakeet foundation as open-source [`kitlangton/Hex`](https://github.com/kitlangton/Hex)) or **Apple Speech `DictationTranscriber` / `SpeechTranscriber`** (macOS 26+) for near-instant turnaround, with **Whisper Large v3 Turbo** available as an engine option.
   - Explore FluidAudio streaming Parakeet (`ParakeetEOU` / `ParakeetUnified`) for live word-by-word preview as you speak in a later iteration.
4. **Tiered Cleanup Modes & Context-Aware Formatting:**
   - Ship **Verbatim**, **Clean** (strip filler words like *"um/uh"*, resolve verbal self-corrections like *"Tuesday, actually Wednesday"* → *"Wednesday"*, clean punctuation), and **exact personal-dictionary replacements** first — rigorously tested against **names, numbers, dates, and negations** before adding **Casual**, **Polished / Email**, **Notes / Bullet Lists**, and custom prompts.
   - **Cleanup tiers (audio ALWAYS stays 100% local):**
     1. Deterministic rules + exact personal-dictionary replacements (instant, offline)
     2. **Apple Foundation Models** (`SystemLanguageModel` on macOS 26+, offline)
     3. Larger local MLX model (e.g., 8B-class on Apple Silicon Macs with ample RAM, offline)
     4. Optional, **off-by-default text-only cloud cleanup** per mode (for full Aqua Voice–grade complex rewriting, only if explicitly enabled by the user).
   - Start with frontmost-app detection (`NSWorkspace.frontmostApplication`) to auto-select a mode (e.g., *Casual* in Messages/Slack, *Polished* in Mail), then add **cursor-context reading via Accessibility** (reading text near the cursor so names, capitalization, and spacing match the active document).
5. **Personal Dictionary & Vocabulary Hints:**
   - User-managed list of names, product terms, acronyms, and exact replacements synced via CloudKit `Library` zone, fed into `SpeechAnalyzer` `AnalysisContext.contextualStrings` and post-ASR cleanup.
6. **Focus-Aware, Clipboard-Safe Auto-Paste + Dictation History:**
   - Inserts text via Accessibility (`AXUIElement`) where supported, falling back to pasteboard-save → `Cmd+V` → restore previous clipboard **only if `NSPasteboard.general.changeCount` still matches what Afterword wrote** (never clobbering a user's newer copy).
   - Keep a lightweight local **text-only dictation history** with a **"Paste Last Dictation"** hotkey so a mis-focused paste is instantly recoverable; if focus moved away from the original target app while transcribing, hold the result in the floating pill (one-click Copy / Insert).
   - Keep the app's **code-signing identity stable** across rebuilds so macOS Accessibility permissions never reset.
   - Gate v2.1 on a real-app paste reliability matrix: **Slack, VS Code, Google Docs (browser), Terminal, and Mail**.

---

## Pillar 2: iPhone In-Keyboard Dictation (iOS 26+)

### How Zero-App-Switch Dictation Actually Works on iOS 26+ (Reference: Open-Source Hex)
Earlier iOS versions (iOS 18–25) forced custom keyboards to bounce users out to the containing app to access the microphone. On **iOS 26+**, [Hex](https://github.com/anomalyco/hex/blob/dev/ios/docs/dictation.md#app-status-and-engines) achieves zero-app-switch in-keyboard dictation by capturing audio inside the keyboard extension through **`WKWebView` (`getUserMedia`) using the containing app's granted microphone permission**, then transcribing locally on-device (`SpeechAnalyzer` / `DictationTranscriber`) and inserting text straight into `textDocumentProxy`. Full Access + `SpeechAnalyzer` alone do not establish mic capture inside a keyboard extension without that capture path.

### Target Capabilities & Mandatory Hardware Spike Before UI
- **Mandatory v2.3 Hardware Proof Gate (before building full keyboard UI):** Build a minimal single-button `Afterword-Keyboard` prototype and prove on a physical iPhone (debugger detached) that it captures audio and inserts text reliably:
  1. After the main Afterword app has been force-quit,
  2. After locking and unlocking the iPhone,
  3. Fully offline once speech assets are installed, and
  4. Safely inside iOS's ~50–70 MB keyboard extension memory ceiling (measure peak RSS on hardware).
1. **`Afterword-Keyboard` (`UIInputViewController` Extension):**
   - Requires **"Allow Full Access"** (so the extension can capture audio via the containing app's mic permission and read shared dictionary/settings from `group.com.kmedved.afterword`).
   - **Phase 2A (Focused Dictation Keyboard — ship first):** Clean, fast voice-dictation keyboard with a large tap/hold mic trigger, live waveform, mode switcher (*Verbatim / Clean / Casual / Notes*), quick punctuation/backspace/return keys, and one-tap globe return to Apple's keyboard.
   - **Phase 2B (Full Familiar QWERTY Option):** Build full Apple-spaced QWERTY typing (autocorrect, accents, emoji, inline Hex-style dictate key) only if replacing Hex also means using Afterword as the everyday typing keyboard.
   - **Strict Memory Discipline (~50–70 MB iOS keyboard limit):** Run Apple's iOS 26 on-device speech + lightweight cleanup inside the keyboard extension; keep heavy 460 MB–1.5 GB Parakeet/Whisper CoreML models strictly in the main app (never load them inside the keyboard process!).
   - Graceful fallback note for secure fields (passwords/credit cards), where iOS always enforces the system keyboard.
2. **Action Button & Shortcuts (`AppIntents`) + Dynamic Island / Live Activity:**
   - Expose **Quick Dictate** and **Start Afterword Recording** `AppIntent` actions mappable to the iPhone **Action Button**, Lock Screen, and Control Center as an independent fallback path.
   - Show an active **Live Activity / Dynamic Island** pill during longer hands-free dictations or recordings; insert directly if the keyboard is active or copy to clipboard when triggered outside a text field.

---

## Pillar 3: Shared v2 Infrastructure & Invariants

To guarantee v2 **never** regresses v1's reliability:
- **Ephemeral dictation by default:** Quick cursor dictations do **not** pollute your main recordings library or upload audio blobs to CloudKit unless the user explicitly enables an opt-in **"Save dictation history"** log (text-only, small, auto-pruned).
- **Synced preferences (small metadata only):** Personal dictionary entries, custom cleanup modes, and word replacements sync via the existing CloudKit `Library` zone — never triggering audio downloads on iPhone (preserving Invariant #3).
- **Thin Apple Watch preserved:** Watch stays a lightweight, instant one-tap voice capture device with zero dictation keyboard or heavy ML dependencies.
- **No Subtitle Studio / Video Burn-in:** Karaoke video caption rendering remains intentionally out of scope (Afterword already exports `.srt` and `.vtt` subtitle files for dedicated video editors).

---

## Suggested v2 Build Sequence

| Phase | Deliverable | Key Proof Gate |
| --- | --- | --- |
| **v2.1** | **Mac Global Push-to-Talk Hotkey + Non-Activating Floating HUD + Focus-Aware / `changeCount`-Safe Auto-Paste** (one fast local engine first on an ephemeral capture path, optional LocalVQE denoiser) | Sub-300 ms release-to-paste on warm short utterances (measure cold starts & longer dictations separately) across Mail, Notes, Slack, Chrome, and Terminal; focus changes stay in the pill; clipboard only restored while Afterword owns `changeCount`. |
| **v2.2** | **Verbatim + Clean Modes + Exact Personal Dictionary + Frontmost-App Mode Selection (Mac & iPhone synced)** | Clean mode passes regression checks on names, numbers, dates, and negations 100% offline before adding Email/Notes modes; custom dictionary terms spell accurately. |
| **v2.3** | **iPhone `Afterword-Keyboard` (`WKWebView` + Containing-App Mic Capture on iOS 26+, Zero App Switching) + Action Button / Live Activity** | Single-button spike proves capture + insert on physical iPhone (debugger detached) after app force-quit, after lock/unlock, offline, and safely inside keyboard RAM cap before building full UI. |
| **v2.4** | **Optional Full QWERTY Keyboard Layout & Live Streaming Preview** | Only if replacing Hex also means using Afterword as the everyday typing keyboard. |
