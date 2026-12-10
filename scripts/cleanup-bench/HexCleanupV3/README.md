# HexCleanupV3 (bench only)

Hex's `CleanupTaggerV3.1` runtime, copied from MIT-licensed
[anomalyco/hex](https://github.com/anomalyco/hex) `ios/HEXMobile/CleanupV3/` and
`ios/HEXShared/OnceGate.swift` at `dev` `bcd2c508` (2026-12-09). Only change: the UIKit
memory-warning hook in `CleanupV3Engine.swift` is removed. `HexShims.swift` stands in for Hex's
model store and engine/style types; `HexCleanupTagger.swift` is the bench's public wrapper.

Nothing here ships in an Afterword target. The model is not in git. To fetch it:

```bash
mkdir -p ~/Library/Caches/afterword-hex-cleanup-tagger/{dl,model}
gh release download model-cleanup-tagger-3 -R anomalyco/hex -p 'HexCleanupTagger-3-macos.zip' \
  -D ~/Library/Caches/afterword-hex-cleanup-tagger/dl
shasum -a 256 ~/Library/Caches/afterword-hex-cleanup-tagger/dl/HexCleanupTagger-3-macos.zip
# expect 7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603
cd ~/Library/Caches/afterword-hex-cleanup-tagger/model && unzip -o ../dl/HexCleanupTagger-3-macos.zip
cd cleanup-v3 && xcrun coremlcompiler compile CleanupTaggerV3.mlpackage .
```

`HEX_CLEANUP_MODEL_DIR` overrides the folder. Then, from `scripts/cleanup-bench`:

```bash
swift run -c release AfterwordCleanupBench --tagger-smoke
swift run -c release AfterwordCleanupBench --stage tagger --tagger-asr qwen3 --concurrency 1
swift run -c release AfterwordCleanupBench --stage tagger --tagger-asr auto --concurrency 1 \
  --real-asr-dir <keyboard-bench run> --real-asr-engine all
```

`--stage tagger` runs it after Afterword's rules, in the cleanup-tier slot; `--stage tagger-pre`
runs it on the raw transcript first, in Hex's order.
