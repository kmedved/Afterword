# Upstream: Hex's iPhone keyboard

`Sources/AfterwordKeyboardKit/FullKeyboard/` is adapted from MIT-licensed
[anomalyco/hex](https://github.com/anomalyco/hex) (`ios/HEXShared/FullKeyboard`).

**Last synced:** Hex `dev` at `0bc0d8db` (2026-12-08). Use this as `<base-commit>` next time.

This sync brought in Hex's autocorrect work from Dec 2–8, 2026:

- **Typing policy H1 (#3488):** leaves code and CLI tokens, URLs, paths, emails, handles,
  `camelCase` and `snake_case` as typed. It also splits a missed space before a capitalized name
  ("laterMary") and restores proper-name possessives. Hex's 215 literal traps all stay as typed,
  and its 210 missed-space cases all split (`SmartAutocorrectTests`).
- **Smart context autocorrect (#3499, #3531, #3532):** HexTypingLM-38M, a 38M-parameter
  on-device language model that reads the line before the word being typed. It corrects
  real-word typos, fixes the word before once the next one is in, and reranks swipes. It is on
  by default, like Hex 1.0.6. The Afterword app downloads the pinned release over Wi-Fi
  (`Support/TypingModelDownload.swift`). The keyboard only loads it (`KeyboardNeuralLM`, driven
  by `AfterwordKeyboardHost.syncTypingModel`).
- **Runtime and memory hardening (#3407, #3415), async suggestions and tap Gaussians (#3485),
  and your own words kept and learned (#3484).**

## Left out on purpose

These stay out and are kept compiling as inert hooks
(`TypingLogStub.swift`, `View/FullKeyboardView+AfterwordOmissions.swift`):

- **Typing logs:** Hex's research recording.
- **Live translation.**
- **In-keyboard Parakeet's model notice.**
- **Multi-language input-mode signals:** Afterword's keyboard types English only.
- **Clipboard history:** the code came along with the sync but stays off
  (`experiments.clipboardHistory`) and isn't offered in Settings.

Afterword also keeps its own dictation recording panel, with the style button that Hex removed.

## Afterword fixes on top of Hex

Keep these when merging Hex again (they are small edits inside upstream files):

- `TypingJournal.blockedContentTypes`: also blocks every postal-address and payment-card
  content type, so the typing model and learning stay out of them as Settings promises.
- `TypingLMArchiveWriter` (in `Support/TypingModelDownload.swift`): keeps a completion that
  arrives before `run` waits, so a cancel at the start can't hang the download.
- `TypingModelDownload`: a stopped run winds down before the next one starts (they share the
  `.partial` zip and unpacking folder); losing Wi-Fi while preparing no longer cancels; a
  cancelled compile stays a cancel and keeps the verified zip.
- `KeyboardNeuralLM.yieldForDictation` returns whether it stepped aside, and
  `waitForQueuedWork(timeout:)` lets the host wait (at most 50 ms) for the release before
  in-keyboard dictation's memory check.
- `UITextDocumentProxy.safeDocumentIdentifier` (in `Engine/FullKeyboardEngine+HostText.swift`):
  reads `documentIdentifier` through Objective-C `perform(_:)` so a `nil` return from UIKit
  during `viewDidLoad()` (observed on physical iOS 27.3 / iPhone Duo) returns `nil` instead of
  trapping in `UUID._unconditionallyBridgeFromObjectiveC(_:)`.
- `FullKeyboardView.applyRecordingPanelLayout(_:)` and reveal-mask cleanup on open completion
  (in `View/FullKeyboardView.swift` and `View/FullKeyboardView+Recording.swift`): syncs the
  recording panel's `metrics`, `horizontalInset`, `sideKeyWidth`, and split `column` before the
  initial `layoutIfNeeded()` and `beginReveal`, and clears the reveal mask once open so a
  mid-recording Duo fold/unfold never clips the waveform.

## Syncing again

```bash
git clone --filter=blob:none https://github.com/anomalyco/hex /tmp/hex-src
scripts/sync-hex-keyboard.py /tmp/hex-src <last-synced-commit> dev
```

The script three-way merges each upstream file. It applies Afterword's renames to both sides,
so the renames never conflict, and leaves real conflicts marked for hand resolution.

After it runs:

1. Add `import AfterwordCore` to any new file.
2. Build and test the package on an iPhone 17 simulator. To run the model-backed tests, pass
   `TEST_RUNNER_HEX_TYPING_LM_ZIP=<HexTypingLM-38M-v1-fp16.zip>`.
3. Update the commit above.

## Cohere Nano dictation (outside this package)

Hex's in-keyboard **Cohere Transcribe 2.0 Nano** engine is ported into the app, not this
package, from Hex `dev` at `7736c0df` (2026-12-08). `scripts/sync-hex-keyboard.py` doesn't cover
it; merge upstream changes by hand.

| Hex | Afterword |
| --- | --- |
| `HEXShared/CohereNanoModelStore.swift` | `App/Shared/CohereNano/CohereNanoModelStore.swift` |
| `HEXShared/CohereNanoRuntime.swift` | `App/Shared/CohereNano/CohereNanoRuntime.swift` |
| `HEXShared/CohereNanoFrontend.swift` | `App/Shared/CohereNano/CohereNanoFrontend.swift` |
| `HEXKeyboard/KeyboardCohereNano.swift` | `App/Keyboard/KeyboardCohereNano.swift` |
| `HEXMobile/CohereNanoInstaller.swift` | `App/iPhone/CohereNanoInstaller.swift` (unzips with `Support/ModelZipArchive.swift`) |
| `HEXMobile/CohereNanoDownload.swift`, `CohereNanoTranscriber.swift` | `TranscriptionCoordinator` (download state, warm-session transcription) |
| `HEXShared/ParakeetLoadGuard.swift` | `KeyboardModelLoadGuard` in AfterwordCore |

Left out on purpose: the Labs switch and keyboard-state notes, the 13 other languages and
auto-detection (Afterword dictates English, prompt token `<|en|>` 62), CJK chunk joining, the
Wi-Fi-only automatic download and its mobile-data prompt, Remove, the app's compile record and
load guard, and the debug URL and folder overrides.
