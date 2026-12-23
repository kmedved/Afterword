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
# The shipping stage (CleanupTaggerStage), 205 synthetic pairs:
swift run -c release AfterwordCleanupBench --stage tagger-prod
```

Running it on 540 real phone transcripts, before Afterword's rules, and with other ASR policies was tried in December:
the results are in [DECISIONS.md](../../docs/DECISIONS.md) sections 11 and 13.

The package's opt-in real-model test runs the whole install path from the release zip:

```bash
cd Packages/AfterwordCore
AFTERWORD_CLEANUP_TAGGER_ZIP=<HexCleanupTagger-3-macos.zip> swift test --filter CleanupTaggerTests
```
