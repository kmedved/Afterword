#!/usr/bin/env bash
set -euo pipefail

# Dry-run import plan on the hub, read-only to every source and to the live Afterword library (docs/IMPORT.md).
#
# Usage: scripts/import-dry-run.sh [--jpr ZIP|DIR] [--macwhisper SNAPSHOT_DIR] [--voice-memos default|DIR]
#                                  [--include-podcasts] [--keep-temp-library]
#
# 1. Builds `afterword-import` (release, -O).
# 2. Seeds a TEMPORARY library root with read-only copies of the live library's recordings (manifests, transcripts,
#    audio) and of its permanent import ledger, so dedupe and suppression see them; the live library is only read.
# 3. Plans against the sources: writes ImportStaging/<batch>/plan.json (private, titles included for a future review
#    UI) and summary.txt / summary.json (counts only), and prints the counts-only summary.
# Nothing is committed, uploaded, or queued for transcription.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIVE="${AFTERWORD_DATA_DIR:-$HOME/Library/Application Support/Afterword}"
STAGING="$LIVE/ImportStaging"
ARGS=()
KEEP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jpr|--macwhisper|--voice-memos) ARGS+=("$1" "${2:?$1 needs a value}"); shift 2 ;;
    --include-podcasts) ARGS+=("$1"); shift ;;
    --keep-temp-library) KEEP=1; shift ;;
    -h|--help) sed -n '4,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

swift build -c release --package-path "$REPO_ROOT/Packages/AfterwordCore" --product afterword-import >/dev/null
BIN="$(swift build -c release --package-path "$REPO_ROOT/Packages/AfterwordCore" --show-bin-path)/afterword-import"

TEMP_LIBRARY="$(mktemp -d /tmp/afterword-import-dryrun.XXXXXX)"
cleanup() { [[ $KEEP -eq 1 ]] || rm -rf "$TEMP_LIBRARY"; }
trap cleanup EXIT
if [[ -d "$LIVE/Recordings" ]]; then
  # Read-only copy of the live recordings; the temp library is the only thing the planner reads as "the library".
  cp -R "$LIVE/Recordings" "$TEMP_LIBRARY/Recordings"
fi
if [[ -f "$LIVE/Imports/ledger.jsonl" ]]; then
  # A copy of the permanent ledger, so the plan already suppresses anything imported and deleted before.
  mkdir -p "$TEMP_LIBRARY/Imports"
  cp "$LIVE/Imports/ledger.jsonl" "$TEMP_LIBRARY/Imports/ledger.jsonl"
fi
echo "Seeded temporary library: $(find "$TEMP_LIBRARY/Recordings" -name manifest.json 2>/dev/null | wc -l | tr -d ' ') recordings"

# The live library root is passed only as the staging parent (ImportStaging/ sits beside Recordings/, which no
# component scans); the planner's library is the temporary copy.
AFTERWORD_DATA_DIR="$LIVE" "$BIN" plan --library-root "$TEMP_LIBRARY" --staging "$STAGING" ${ARGS[@]+"${ARGS[@]}"}
