# Fast Local (Hex's CleanupTaggerV3.1) in the cleanup bench

The bench scores the shipping runtime in `AfterwordCore` (`Dictation/CleanupTagger/`): Hex's
MIT-licensed `CleanupV3` Swift runtime (anomalyco/hex `ios/HEXMobile/CleanupV3`, `dev`
`bcd2c508`), plus Hex #3701 (span-posterior gate, closed code grammar, sentence capitals after a
deleted opener) and Afterword's guards (lone ordinals stay as spoken, no mid-sentence capitals, a
self-correction whose deletion would contradict the model's own sentence start stays as spoken).

On first use the bench installs the pinned model through `CleanupTaggerModel.install` (about
30 MB from GitHub, SHA-256 `7fe0c6d2…1f603`) into `AFTERWORD_CLEANUP_TAGGER_ROOT`, by default
`~/Library/Caches/afterword-hex-cleanup-tagger/root`. From `scripts/cleanup-bench`:

```bash
swift run -c release AfterwordCleanupBench --tagger-smoke
# The shipping stage (CleanupTaggerStage), 205 synthetic pairs:
swift run -c release AfterwordCleanupBench --stage tagger-prod --concurrency 1
# ... and 540 real phone transcripts per engine:
swift run -c release AfterwordCleanupBench --stage tagger-prod --concurrency 1 \
  --real-asr-dir <keyboard-bench run> --real-asr-engine all
```

`--stage tagger` runs the tagger after Afterword's rules with a chosen ASR policy
(`--tagger-asr qwen3|parakeet|apple|auto`); `--stage tagger-pre` runs it on the raw transcript
first, in Hex's order. `--tagger-file <jsonl>` prints the tagger's output for `{"id","ref","text"}`
lines.

The package's opt-in real-model test runs the whole install path from the release zip:

```bash
cd Packages/AfterwordCore
AFTERWORD_CLEANUP_TAGGER_ZIP=<HexCleanupTagger-3-macos.zip> swift test --filter CleanupTaggerTests
```
