# Upstream: Hex's iPhone keyboard

`Sources/AfterwordKeyboardKit/FullKeyboard/` is adapted from MIT-licensed
[anomalyco/hex](https://github.com/anomalyco/hex) (`ios/HEXShared/FullKeyboard`).

**Last synced:** Hex `dev` at `88f6e3bb` (2026-12-12). Use this as `<base-commit>` next time.

The 2026-12-12 sync (`25604a4d` → `88f6e3bb`) brought in:

- **Your own its/it's fixes lean autocorrect (#3854):** a fix, undo or keep between "its" and
  "it's" leans the choice instead of blocking the word, and one undo no longer blocks it.
- **Labs, off by default:** Hold space to dictate (#3775; the hold starts the Dictate key's own
  dictation instead of the trackpad), Punctuation on the period key (#3805; a held period offers
  `?` and `!`), No comma key (#3774), Emoji favourites (#3777) and Numbers on row 1 (#3727).
  Settings › Keyboard › Labs offers the first two (`Support/KeyboardLabsSection.swift`), with Comma
  and period keys; the other three were later left out (below).
- **The unfolded Duo's rows on Apple's lines (#3764)** in full (Afterword had ported its numbers
  before), German `ae`/`oe`/`ue` → `ä`/`ö`/`ü` (#3713), and the engine's touch bookkeeping moved to
  `Engine/FullKeyboardEngine+Touches.swift` (#3792).
- **Outside this package, ported by hand:** a Parakeet transcription that ends the keyboard counts
  like a load that does (#3708; `App/Keyboard/KeyboardParakeet.swift`, in a `KeyboardModelLoadGuard`
  of its own so the reload between two of them can't clear the count),
  and Lockdown Mode (#3765): the capture page probes `getUserMedia` and Web Audio as it loads, the
  verdict is kept per iOS version (`KeyboardCaptureAvailability` in AfterwordCore), and a Dictate tap
  says "Lockdown Mode blocks dictation in the keyboard" with Open Afterword instead of failing in the
  capture. A keyboard holding that verdict loads the page alone after its first frame
  (`probeCaptureAvailability`), so turning Lockdown Mode off lets it dictate again.

The 2026-12-09 sync (`0bc0d8db` → `25604a4d`) brought in:

- **Cross-row taps correct again (#3664):** the swipe-fitted `en.hxkg` key Gaussians no longer
  score taps (they stay for swipes). With them, a tap at the exact centre of the key one row off
  (`i`/`o` landing low on `j`/`k`) went uncorrected: "thjs", "thjnk", "everythjnf",
  "versikn", "workjng" and "mornjng" stayed as typed (17/23 before, 23/23 after;
  `TypingRegressionTests`). Also a steady suggestion strip with no flash on each key, and no
  lowercase typo rewritten into a mostly-capitalized proper noun.
- **Short words stay correctable and fairer key borders (#3626)**, **swipe fixes (#3625)**,
  and **neural typeahead (#3587):** next-word and completion slots from HexTypingLM-38M's
  already-computed odds, with no extra model calls per key.
- **Learned-typing-fix reload (#3740, keyboard half only):** the journal reloads when another
  process edits a fix (`editedAt`).

The 2026-12-08 sync brought in Hex's autocorrect work from Dec 2–8, 2026:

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

Afterword deleted Hex code its keyboard can't reach: it types English, ships for iPhone, and offers
only the switches in Settings › Keyboard. The sync script skips the files that went whole (`SKIP`)
and, where Hex edits code deleted from a file that stays, keeps the deletion and prints Hex's version
as "still dropped". Read those for English or iPhone changes, and leave the rest out:

- **Other languages and letter layouts** (English's long-press accents stay): French, German, Greek and Czech rules, Korean
  (`HangulComposer`), Dvorak, bilingual autocorrect's partner engine, learning per language, the
  space bar's language swipe. `KeyboardLanguage.swift` is Afterword's own short file.
- **iPad:** docked and floating rows, key flicks, the hide-keyboard key.
- **Switches Settings doesn't offer:** clipboard history (the Paste chip stays), two-thumb selection
  (the one-thumb trackpad and its haptics stay), the number row, numbers on row 1, no comma key, the
  joined unfolded Duo, the Dictate key on the left, key colours, quick accents, emoji shortcodes and
  favourites, hidden suggestions, swear words, haptic strength. `FullKeyboardSettings.swift` is
  Afterword's own short file: the script prints Hex's changes to it, so a new switch is noticed.
- **Word list search:** `BundledWordList` is Core's `SortedWordList` (`CommonEnglishWords.swift`), which searches the
  same files for the formatter. The script prints Hex's changes to its own copy.
- **Typing logs:** Hex's research recording. `TypingLogStub.swift` keeps the call sites compiling and
  feeds Afterword's own capture.
- **Live translation** (Afterword has its own 中 key), **in-keyboard Parakeet's model notice**, and
  snapshot, probe and motion-trace hooks.
- **Editing typing fixes from Typing insights (#3740):** Hex's app-side
  `TypingJournal.removeTypingFix` / `updateTypingFix` and `TypingJournalSnapshot.typingFixes`
  (Afterword has no Typing insights screen).

`AdaptiveTouchGeometry` writes the literal `stripTrailing` into the key of the saved touch profile,
where Hex writes the Dictate key's placement. Any other text there throws away what a phone has
learned about its owner's taps.

Afterword also keeps its own dictation recording panel.

## Afterword fixes on top of Hex

Keep these when merging Hex again (they are small edits inside upstream files):

- **Literal fields (from Jex, github.com/joelhooks/jex, MIT):** `FullKeyboardEngine.needsLiteralText`
  (in `Engine/FullKeyboardEngine+Field.swift`) asks `KeyboardFieldPolicy.keepsTextLiteral`
  (`Support/KeyboardFieldPolicy.swift`), and guards `autoCapitalizationMode`,
  `refreshSuggestions`, `acceptSuggestion`, `applyTextReplacement`, `finishWord` and `typeSpace`
  in `Engine/FullKeyboardEngine.swift`, plus `allowsSwipes` (`Engine/FullKeyboardEngine+SwipeTyping.swift`)
  and `smartQuotes` / `smartDashes` (`SmartPunctuation.swift`, which also keep a web search box's
  `"` and `-` straight). Username, email, URL, password, code and card fields type
  exactly what was tapped even when the host leaves autocorrection and capitals at Default (a web
  login form). The keyboard's dictation cleanup asks the same policy (`blocksTextCleanup`).
- **Passwords chip in email fields (from Jex, MIT):** `KeyboardClipboardTracker.expectsLogin`
  also takes `.emailAddress` content and the email keyboard, and `offer` keeps Passwords in a
  login or email field once something is typed (`KeyboardClipboard.swift`). Chip only: Jex's
  "Switch for passwords" stays out.
- **Typing model waits for the trackpad:** `refreshSuggestions` calls
  `syncTypingLMUnlessTrackpad` (`Engine/FullKeyboardEngine+Trackpad.swift`), which holds the
  boundary while `typingLMWaitsForTrackpad` (`NeuralTyping.heldForTrackpad`). The lift and a
  cancelled touch call `resumeTypingLMAfterTrackpad`, so the model reads the field once where the
  cursor stopped.
- `TypingJournal.blockedContentTypes`: also blocks every postal-address and payment-card
  content type, so the typing model and learning stay out of them as Settings promises.
- The archive writer (`PinnedModelInstaller` in AfterwordCore, which installs all three Hex models): keeps a completion that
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
  recording panel's `metrics`, `horizontalInset`, and split `column` before the
  initial `layoutIfNeeded()` and `beginReveal`, and clears the reveal mask once open so a
  mid-recording Duo fold/unfold never clips the waveform.
- **Unfolded iPhone Duo geometry (Hex PR #3764 selective port):**
  `KeyboardLayout.swift` ports Hex PR `#3764` (`unfoldedTall` 49.6 pt keycap / 14.1 pt rowGap /
  9 pt gap / 3.3 pt bottom; `unfoldedWide` 41.7 pt keycap / 13.4 pt rowGap / 4 pt bottom).
- **Held keys are layers:** `KeyboardKeyPlaneView.showHeld` tints a held key and moves the space bar's
  colour with layers, and `KeyCalloutView` is only as big as its bubble. UIKit redraws a whole view
  whatever rect is invalidated (iOS 27.2), so Hex's per-key invalidation redrew all 34 keys on every
  press and release. Shift, delete, return and the number pads still draw.
- **Names folded once:** `AutocorrectEngine.lexiconWords` / `lexiconLower` hold contact names and the
  dictionary in lowercase, which Hex lowercases on every key.
- **Emoji index off the main thread:** `EmojiLibrary.preload` as the keyboard appears; Hex loads it on
  the first word typed.
- **Fields that lag, show a window or have a selection (Hex bugs, fixed here 2026-12-23):**
  `HostShadowText.earlier` (a report more than one edit old), suffix comparisons in `isOwnEditEcho`,
  `isReport(_:of:)` and `follows(_:token:in:)` (also in `RetroactiveWordRepair` and `+NeuralLM`),
  `deleteBackward`'s selection case, `currentToken` after a closing single quote, `touchCancelled` on
  Shift, `isOrdinaryPhraseWord` (a dictionary phrase's ordinary words keep their case), and
  `LearnedWordsStore.learn` merging the stored list. `TypingRegressionTests` types the same script into a
  lagged, windowed and selecting field.
- **Dictate key back to full size:** `setRecording`'s non-travelling close resets its transform, for a
  dictation that ends while the keyboard has no window.
- **Split Duo spacebar gap hit-frame & lift-time slide-to-space:** `KeyboardLayout+Split.swift`
  populates `gapHitFrame` for both left and right split spacebars (matching portrait
  `KeyboardLayout.swift`), and `KeyboardKeyPlaneView.ended(id:sample:)` checks
  `engine.rowTwoSlideToSpace(touch, at: sample.point)` at lift so fast `b/v/n`→Space taps with no
  intermediate `touchesMoved` event still commit Space.
- **Guarded exact 2-word missed-space & short-word typo recovery (`TypingDecoder+Afterword.swift`,
  `AutocorrectEngine+AfterwordFallbacks.swift`):** 1-line hooks in `TypingDecoder.swift` and
  `AutocorrectEngine.swift` add: (a) exact 2-word missed-space recovery (`s <= 20.0` auto / `<= 24.0`
  strip with a compound/brand/dev allowlist and bigram/frequency/margin guardrails), (b) relaxed
  bottom-row `spaceCost` split (`exact: k < 3 || (n - k - 1) < 3`), (c) bounded diagonal-neighbor
  retry (`beam: 96`, `maxTapCost: 10.5`, physical neighbors `<= 1.28` pitch) when an unknown 4–12
  letter word returns zero readings (`bepow` → `below`), and (d) guarded same-length `UITextChecker`
  fallback (`pelow` → `below`, `grammer` → `grammar`).
- **Vocabulary index & no relearning on forward autocorrects (from Jex `9a614b3b`, MIT):**
  `AutocorrectEngine.VocabularyIndex` (`Autocorrect/AutocorrectEngine+Vocabulary.swift`) expands
  vocabulary phrases once per edit instead of on every suggestion refresh, and the suggestion
  search reuses its neural snapshot. `TypingJournal.record` bumps `revision` (which re-derives the
  2,000-entry learning cache) only when the correction can teach, or a full journal evicts one
  that did; `TypingLearning.derive` checks the cheap apostrophe pair before `teaches`.
- **Pull down to undo autocorrect (from Jex `c91ba9d3`, MIT; off by default in Settings ›
  Keyboard › Labs):** `StripPullUndo.swift`, the strip's pan in `KeyboardStripView.swift`
  (`canPullUndo`), and `undoCorrectionFromPull` in `Engine/FullKeyboardEngine+Revert.swift`. A pull
  right after the correcting space restores the word and keeps the space; while the revert shows it
  takes the revert. Afterword-only guards: no pull over dictation's notices (Retry, Paste
  dictation, why dictation can't start), Undo dictation, a status line, the Paste chip, or while
  the recording panel and its Live Word Preview cover the strip (`holdsStill`); the view also checks
  `showsRecording`, and the engine refuses under `needsLiteralText`.
- **Wider anchored letter odds (CBT-57 / DEC-47):** `letterReach` 12 pt and `letterOddsPerPoint` 0.5
  in `Engine/FullKeyboardEngine.swift` (Hex: 5 and 0.8), measured on the owner's real Duo taps by
  `TypingReplayBenchTests` (docs/DECISIONS.md §25). `FullKeyboardView.simulatedFoldableScreen` is
  that bench's seam for the Duo's screen.
- **Deeper decoder candidates (CBT-177, not in Distribution):** `Decision.candidates`, off unless
  `candidateDepth` is set, holds every word `decide`'s search found (`search(everyWord:)`,
  `afterwordCandidates` in `TypingDecoder+Afterword.swift`). The typing log keeps 20 for a finished
  word; the replay bench adds one wider search. Neither changes a decision.
- **Hold space to dictate waits its turn:** `mayHoldSpaceDictate` (`FullKeyboardEngine.swift`, set in
  `FullKeyboardView.swift`) leaves the hold to the trackpad while a dictation is starting, recording
  or transcribing, so a second dictation never replaces the warm job the first one's Done stops.
- **Opt-in local diagnostic capture & runtime typing-model telemetry (`Support/KeyboardDiagnosticCapture.swift`,
  `TypingLogStub.swift`):** OFF by default, 7-day auto-expiry, App Group local-only JSONL + FIFO WAV
  ring (excluded from backups, never written to `AppLog`/CloudKit, blocked in secure/credential/card/
  address/literal fields), plus always-on metadata-only `TypingModelRuntimeTelemetry` surfaced in
  Settings › Keyboard.

## Syncing again

```bash
git clone --filter=blob:none https://github.com/anomalyco/hex /tmp/hex-src
scripts/sync-hex-keyboard.py /tmp/hex-src <last-synced-commit> dev
```

The script three-way merges each upstream file. It applies Afterword's renames to both sides,
so the renames never conflict, keeps Afterword's deletions, and leaves real conflicts marked for
hand resolution. Replayed on 2026-12-23 against the slimmed tree (from Afterword's own commits before
and after them), the last two syncs left 30 and 37 conflict regions, most of them parameters or
checks of a language, layout or iPad branch that is gone here.

After it runs:

1. Read what was still dropped, what changed in Afterword's own two files, and the skipped files'
   names. Resolve the conflicts.
2. Add `import AfterwordCore` to a new file only if it doesn't compile without it.
3. Build and test the package on an iPhone 17 simulator. To run the model-backed tests, pass
   `TEST_RUNNER_HEX_TYPING_LM_ZIP=<HexTypingLM-38M-v1-fp16.zip>`.
4. Update the commit above.

## Cohere Nano dictation (outside this package)

Hex's in-keyboard **Cohere Transcribe 2.0 Nano** engine is ported into the app, not this
package, from Hex `dev` at `7736c0df` (2026-12-08). `scripts/sync-hex-keyboard.py` doesn't cover
it; merge upstream changes by hand.

| Hex | Afterword |
| --- | --- |
| `HEXShared/CohereNanoModelStore.swift` | `App/Shared/CohereNano/CohereNanoModelStore.swift` |
| `HEXShared/CohereNanoRuntime.swift` | `Packages/AfterwordCore/Sources/AfterwordCore/CohereNano/CohereNanoRunner.swift` |
| `HEXShared/CohereNanoFrontend.swift` | `Packages/AfterwordCore/Sources/AfterwordCore/CohereNano/CohereNanoFrontend.swift` |
| `HEXKeyboard/KeyboardCohereNano.swift` | `App/Keyboard/KeyboardCohereNano.swift` |
| `HEXMobile/CohereNanoInstaller.swift` | `App/iPhone/CohereNanoInstaller.swift` (a descriptor for `PinnedModelInstaller` in AfterwordCore) |
| `HEXMobile/CohereNanoDownload.swift`, `CohereNanoTranscriber.swift` | `TranscriptionCoordinator` (download state, warm-session transcription) |
| `HEXShared/ParakeetLoadGuard.swift` | `KeyboardModelLoadGuard` in AfterwordCore |

Left out on purpose: the Labs switch and keyboard-state notes, the 13 other languages and
auto-detection (Afterword dictates English, prompt token `<|en|>` 62, with `<|clean|>` 222 for
non-verbatim styles and `<|verbatim|>` 221 only when `.verbatim` is selected, matching Mac
`CohereMetalEngine`), CJK chunk joining, the Wi-Fi-only automatic download and its mobile-data
prompt, Remove, the app's compile record and load guard, and the debug URL and folder overrides.
