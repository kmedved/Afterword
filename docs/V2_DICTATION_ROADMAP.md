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
1. **Global Activation Hotkey:** Configurable push-to-talk (hold Right Option / `Fn` / custom chord) or tap-to-toggle, plus a lightweight floating HUD pill showing live mic levels, active engine, and active formatting mode.
2. **Low-Latency Capture & Optional Denoising:** Reuses `AudioCaptureService` (with fast in-memory PCM buffer for short utterances) and optional `AudioDenoiseService` (`LocalVQE` streaming hop-by-hop) for noisy environments.
3. **Instant Local ASR:**
   - Default to **Parakeet TDT v3** (~0.14 s on Apple Silicon) or **Apple Speech `DictationTranscriber` / `SpeechTranscriber`** (macOS 26+) for near-instant turnaround, with **Whisper Large v3 Turbo** available as an engine option.
   - Explore FluidAudio streaming Parakeet (`ParakeetEOU` / `ParakeetUnified`) for live word-by-word preview as you speak.
4. **On-Device Cleanup Modes & App-Aware Formatting:**
   - Modes: **Verbatim**, **Clean** (strip filler words like *"um/uh"*, resolve verbal self-corrections like *"Tuesday, actually Wednesday"* → *"Wednesday"*, clean punctuation), **Casual** (chat/Slack/Messages), **Polished / Email**, **Notes / Bullet Lists**, and user-editable custom prompts.
   - Powered on-device via **Apple Foundation Models** (`FoundationModels` framework on macOS 26+ / Apple Silicon) or optional local GGUF/MLX model (with an opt-in BYOK cloud endpoint strictly off by default).
   - Optional macOS **Accessibility** integration to detect the frontmost app (e.g., auto-switch to *Casual* in Messages/Slack and *Polished* in Mail) and read surrounding text context for capitalization/spacing.
5. **Personal Dictionary & Vocabulary Hints:**
   - User-managed list of names, product terms, acronyms, and custom replacements synced via CloudKit `Library` zone, fed into `SpeechAnalyzer` `AnalysisContext.contextualStrings` and post-ASR cleanup.
6. **Clipboard-Safe Auto-Paste:**
   - Inserts text via Accessibility (`AXUIElement`) where supported, falling back to pasteboard-save → `Cmd+V` → restore previous clipboard contents so user clipboard history is never clobbered.

---

## Pillar 2: iPhone In-Keyboard Dictation (iOS 26+)

### Why This Works Without App Switching on iOS 26+
Earlier iOS versions (iOS 18–25) forced custom keyboards to bounce users out to the containing app to access the microphone. On **iOS 26+**, modern keyboards (such as **Hex**) run **in-keyboard on-device dictation directly inside the active app** (Messages, WhatsApp, Mail, Notes, Slack) with **zero app switching**.

### Target Capabilities
1. **`Afterword-Keyboard` (`UIInputViewController` Extension):**
   - Requires **"Allow Full Access"** (so the extension can access the microphone and shared App Group container `group.com.kmedved.afterword`).
   - **Phase 2A (Focused Dictation Keyboard — ship first):** Clean, fast voice-dictation keyboard with a large tap/hold mic trigger, live waveform, mode switcher (*Clean / Casual / Verbatim / Notes*), quick punctuation/backspace/return keys, and one-tap globe return to the system keyboard.
   - **Phase 2B (Full Familiar QWERTY Option):** Optional full Apple-spaced QWERTY keyboard with accents, emoji, and inline Hex-style dictate key so users never need to switch keyboards at all.
   - **Strict Memory Discipline (~50–70 MB iOS keyboard limit):** Run **Apple's iOS 26 `SpeechAnalyzer` / `DictationTranscriber`** + lightweight on-device cleanup directly inside the keyboard extension (fits comfortably within extension memory limits, 100% offline, zero app switching). Keep heavy 460 MB–1.5 GB Parakeet/Whisper CoreML models strictly in the main app (never load them inside the keyboard process!).
   - Graceful fallback note for secure fields (passwords/credit cards), where iOS always enforces the system keyboard.
2. **Action Button & Shortcuts (`AppIntents`) + Dynamic Island / Live Activity:**
   - Expose **Quick Dictate** and **Start Afterword Recording** `AppIntent` actions mappable to the iPhone **Action Button**, Lock Screen, and Control Center.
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
| **v2.1** | **Mac Global Push-to-Talk Hotkey + Floating HUD + Clipboard-Safe Auto-Paste** (Parakeet / Apple Speech / Whisper + optional LocalVQE denoiser) | Sub-300 ms release-to-paste on Apple Silicon across Mail, Notes, Slack, Chrome, and Terminal without losing clipboard contents. |
| **v2.2** | **On-Device Cleanup Modes + Personal Dictionary + Active-App Context (Mac & iPhone synced)** | Filler removal + verbal self-corrections running 100% offline with zero cloud calls; custom dictionary names spelled accurately. |
| **v2.3** | **iPhone `Afterword-Keyboard` (iOS 26+ In-Keyboard Dictation, Zero App Switching) + Action Button / Live Activity** | Dictate seamlessly inside Messages, WhatsApp, Notes, and Mail on physical iPhone with debugger detached and zero extension memory kills. |
| **v2.4** | **Optional Full QWERTY Keyboard Layout & Live Streaming Preview** | Everyday typing + tap-to-dictate ergonomics comparable to Hex without leaving the keyboard. |
