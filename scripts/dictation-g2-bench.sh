#!/usr/bin/env bash
set -euo pipefail

# Gate G2: coding accuracy and prose control on a fixed, checked-in reference corpus.
#
# Usage: scripts/dictation-g2-bench.sh <path-to-Debug-Afterword-Mac-binary> [options] [-- verifier args]
#
#   --out-dir DIR     Keep the synthesized fixtures, manifest, and JSON report in DIR
#                     (default: a temporary directory deleted on exit).
#   --json-out PATH   Write the JSON report to PATH as well.
#   --no-gate-fail    Report a failed gate without exiting 1 (always so with --dictation-engine all).
#   --quiet           Print only the category and summary lines.
#   --list            Print the corpus and exit (no binary needed).
#   Anything else (for example --dictation-engine all, --download-ctc, --parakeet-variant ID) is passed to
#   the verifier.
#
# The corpus (scripts/dictation-g2-corpus.tsv) is 40 synthetic prompts (no private data): 8 each of names, code symbols,
# CLI flags, amounts, and prose controls, spoken by four stock macOS voices. CLI prompts go to the
# Terminal profile and the rest to T3 Code's prompt profile, as they would be dictated. Each prompt is
# rendered with `say` and converted to 16 kHz mono WAV, so the same macOS version produces the
# same audio on any Mac. The app (Afterword-Mac --verify-dictation-g2) writes each clip's text and timings;
# scripts/dictation-g2-score.py reports overall WER against each reference, the exact dictionary/code-token hit
# rate (baseline vs. dictionary, project symbols, and coding profile), the prose false-rewrite rate, and a
# per-category breakdown, and fails the gate on any prose regression.

usage() { sed -n '4,16p' "$0" | sed 's/^# \{0,1\}//'; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BINARY=""
OUT_DIR=""
JSON_OUT=""
LIST_ONLY=0
PASSTHROUGH=()
SCORE_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir) OUT_DIR="${2:?--out-dir needs a directory}"; shift 2 ;;
    --json-out) JSON_OUT="${2:?--json-out needs a path}"; shift 2 ;;
    --no-gate-fail|--quiet) SCORE_ARGS+=("$1"); shift ;;
    --list) LIST_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; PASSTHROUGH+=("$@"); break ;;
    *)
      if [[ -z "$BINARY" && "$1" != --* ]]; then BINARY="$1"; else PASSTHROUGH+=("$1"); fi
      shift ;;
  esac
done

# scripts/dictation-g2-corpus.tsv, one prompt per line (the Training Capture nightly also reads it):
# id <TAB> kind <TAB> category <TAB> voice <TAB> spoken text <TAB> reference text
#    <TAB> expected tokens (|-separated) <TAB> forbidden tokens (|-separated, prose only)
CORPUS="$(cat "$REPO_ROOT/scripts/dictation-g2-corpus.tsv")"

if [[ "$LIST_ONLY" == 1 ]]; then
  printf '%s\n' "$CORPUS" | awk -F'\t' '{ printf "%-10s %-13s %-9s %s\n", $1, $3, $4, $6 }'
  exit 0
fi

[[ -n "$BINARY" ]] || { usage >&2; exit 2; }
[[ -x "$BINARY" ]] || { echo "Not an executable: $BINARY" >&2; exit 2; }

if [[ -z "$OUT_DIR" ]]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/afterword-g2.XXXXXX")"
  trap 'rm -rf "$OUT_DIR"' EXIT
else
  mkdir -p "$OUT_DIR"
fi
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# Stock voices; any that isn't installed falls back to Samantha (reported per clip).
INSTALLED_VOICES="$(say -v '?' | awk '{ print $1 }' | sort -u)"
resolve_voice() {
  if grep -qx "$1" <<<"$INSTALLED_VOICES"; then echo "$1"; else echo "Samantha"; fi
}

VOICE_MAP="$OUT_DIR/voices.tsv"
: > "$VOICE_MAP"
echo "[G2] Synthesizing 40 reference prompts into $OUT_DIR"
while IFS=$'\t' read -r id kind category voice spoken reference expected forbidden; do
  [[ -n "$id" ]] || continue
  used="$(resolve_voice "$voice")"
  [[ "$used" == "$voice" ]] || echo "[G2] Voice $voice is not installed; $id uses $used"
  printf '%s\t%s\n' "$id" "$used" >> "$VOICE_MAP"
  wav="$OUT_DIR/$id.wav"
  if [[ ! -s "$wav" ]]; then
    aiff="$OUT_DIR/$id.aiff"
    say -v "$used" -o "$aiff" "$spoken"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$aiff" "$wav"
    rm -f "$aiff"
  fi
done <<<"$CORPUS"

# Personal dictionary for the run: the corpus's names and product terms plus a few
# sound-alike replacements. Project symbols come from scanning this repository.
printf '%s\n' "$CORPUS" | /usr/bin/python3 -I -c '
import json, sys
repo, out_dir, voice_map = sys.argv[1], sys.argv[2], sys.argv[3]
voices = dict(line.rstrip("\n").split("\t") for line in open(voice_map) if line.strip())
clips = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    cid, kind, category, _voice, _spoken, reference, expected, forbidden = (line.split("\t") + [""] * 8)[:8]
    clip = {
        "id": cid, "file": cid + ".wav", "kind": kind, "category": category,
        "voice": voices.get(cid), "referenceText": reference,
        "expectedTokens": [t for t in expected.split("|") if t],
    }
    if kind == "prose":
        clip["forbiddenTokens"] = [t for t in forbidden.split("|") if t]
    if category == "CLI flags":
        clip["appBundleID"] = "com.apple.Terminal"  # dictated into a terminal; others target T3 Code
    clips.append(clip)
assert len(clips) == 40, len(clips)
manifest = {
    "terms": [
        "Siobhan", "Okafor", "Niamh", "Lindqvist", "Kwabena", "Mensah", "Thandiwe", "Abernathy",
        "Haugland", "Mateus", "Okonjo", "Priyanka", "Venkataraman", "Bartholomew", "Kowalczyk",
        "Oluwaseun", "Adeyemi", "PostgreSQL", "kubectl", "AfterwordCore", "Afterword",
        "WhisperKit", "CloudKit", "Parakeet", "FastAPI", "TypeScript",
    ],
    "replacements": [
        ["post gress", "PostgreSQL"], ["postgres", "PostgreSQL"], ["after word", "Afterword"],
        ["whisper kit", "WhisperKit"], ["cloud kit", "CloudKit"], ["fast api", "FastAPI"],
    ],
    "projectFolders": [repo],
    "clips": clips,
}
json.dump(manifest, open(out_dir + "/manifest.json", "w"), indent=2)
' "$REPO_ROOT" "$OUT_DIR" "$VOICE_MAP"

ROWS="$OUT_DIR/g2-rows.json"
REPORT="$OUT_DIR/g2-report.json"
rm -f "$ROWS" "$REPORT"
VERIFIER_ARGS=(--seed-demo -ApplePersistenceIgnoreState YES
  --verify-dictation-g2 "$OUT_DIR/manifest.json" --json-out "$ROWS")
# Default Parakeet variant unless the caller picked one.
if [[ " ${PASSTHROUGH[*]-} " != *" --parakeet-variant "* ]]; then
  VERIFIER_ARGS+=(--parakeet-variant fluid-speech-pro)
fi
"$BINARY" "${VERIFIER_ARGS[@]}" ${PASSTHROUGH[@]+"${PASSTHROUGH[@]}"}

STATUS=0
/usr/bin/python3 -I "$REPO_ROOT/scripts/dictation-g2-score.py" "$OUT_DIR/manifest.json" "$ROWS" "$REPORT" \
  ${SCORE_ARGS[@]+"${SCORE_ARGS[@]}"} || STATUS=$?
if [[ -n "$JSON_OUT" && -f "$REPORT" ]]; then
  cp "$REPORT" "$JSON_OUT"
  echo "[G2] Copied JSON report to $JSON_OUT"
fi
exit "$STATUS"
