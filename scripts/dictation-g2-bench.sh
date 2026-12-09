#!/usr/bin/env bash
set -euo pipefail

# Gate G2: coding accuracy and prose control on a fixed, checked-in reference corpus.
#
# Usage: scripts/dictation-g2-bench.sh <path-to-Debug-Afterword-Mac-binary> [options] [-- verifier args]
#
#   --out-dir DIR     Keep the synthesized fixtures, manifest, and JSON report in DIR
#                     (default: a temporary directory deleted on exit).
#   --json-out PATH   Write the verifier's JSON report to PATH as well.
#   --list            Print the corpus and exit (no binary needed).
#   Anything else (for example --dictation-engine all, --download-ctc, --no-gate-fail, --quiet,
#   --parakeet-variant ID) is passed to the verifier.
#
# The corpus below is 40 synthetic prompts (no private data): 8 each of names, code symbols,
# CLI flags, amounts, and prose controls, spoken by four stock macOS voices. CLI prompts go to the
# Terminal profile and the rest to T3 Code's prompt profile, as they would be dictated. Each prompt is
# rendered with `say` and converted to 16 kHz mono WAV, so the same macOS version produces the
# same audio on any Mac. The verifier (Afterword-Mac --verify-dictation-g2) reports overall WER
# against each reference, the exact dictionary/code-token hit rate (baseline vs. dictionary,
# project symbols, and coding profile), the prose false-rewrite rate, and a per-category
# breakdown, and fails the gate on any prose regression.

usage() { sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//'; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BINARY=""
OUT_DIR=""
JSON_OUT=""
LIST_ONLY=0
PASSTHROUGH=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir) OUT_DIR="${2:?--out-dir needs a directory}"; shift 2 ;;
    --json-out) JSON_OUT="${2:?--json-out needs a path}"; shift 2 ;;
    --list) LIST_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; PASSTHROUGH+=("$@"); break ;;
    *)
      if [[ -z "$BINARY" && "$1" != --* ]]; then BINARY="$1"; else PASSTHROUGH+=("$1"); fi
      shift ;;
  esac
done

# id <TAB> kind <TAB> category <TAB> voice <TAB> spoken text <TAB> reference text
#    <TAB> expected tokens (|-separated) <TAB> forbidden tokens (|-separated, prose only)
CORPUS="$(cat <<'TSV'
names_01	code	names	Samantha	Please forward the draft to Siobhan Okafor before Friday.	Please forward the draft to Siobhan Okafor before Friday.	Siobhan|Okafor
names_02	code	names	Daniel	Ask Niamh Lindqvist to review the onboarding checklist.	Ask Niamh Lindqvist to review the onboarding checklist.	Niamh|Lindqvist
names_03	code	names	Karen	Kwabena Mensah joined the platform team today.	Kwabena Mensah joined the platform team today.	Kwabena|Mensah
names_04	code	names	Moira	Loop in Thandiwe Abernathy about the vendor contract.	Loop in Thandiwe Abernathy about the vendor contract.	Thandiwe|Abernathy
names_05	code	names	Samantha	Ingrid Haugland and Mateus Okonjo will present the roadmap.	Ingrid Haugland and Mateus Okonjo will present the roadmap.	Haugland|Mateus|Okonjo
names_06	code	names	Daniel	Send the meeting notes to Priyanka Venkataraman.	Send the meeting notes to Priyanka Venkataraman.	Priyanka|Venkataraman
names_07	code	names	Karen	Tell Bartholomew Kowalczyk the build is green.	Tell Bartholomew Kowalczyk the build is green.	Bartholomew|Kowalczyk
names_08	code	names	Moira	Open the post gress dashboard and ping Oluwaseun Adeyemi.	Open the PostgreSQL dashboard and ping Oluwaseun Adeyemi.	PostgreSQL|Oluwaseun|Adeyemi
code_01	code	code symbols	Samantha	rename camel case max retry count to camel case retry limit	rename maxRetryCount to retryLimit	maxRetryCount|retryLimit
code_02	code	code symbols	Daniel	update snake case user id in models dot py	update user_id in models.py	user_id|models.py
code_03	code	code symbols	Karen	refactor DictationPipeline and CloudSyncEngine in AfterwordCore	refactor DictationPipeline and CloudSyncEngine in AfterwordCore	DictationPipeline|CloudSyncEngine|AfterwordCore
code_04	code	code symbols	Moira	open docs slash decisions dot md and read the gate section	open docs/decisions.md and read the gate section	docs/decisions.md
code_05	code	code symbols	Samantha	add pascal case transcript segment view to main dot swift	add TranscriptSegmentView to main.swift	TranscriptSegmentView|main.swift
code_06	code	code symbols	Daniel	set screaming snake case max upload bytes in config dot json	set MAX_UPLOAD_BYTES in config.json	MAX_UPLOAD_BYTES|config.json
code_07	code	code symbols	Karen	add the build folder to dot gitignore	add the build folder to .gitignore	.gitignore
code_08	code	code symbols	Moira	move kebab case user settings panel into app slash mac slash dictation	move user-settings-panel into app/mac/dictation	user-settings-panel|app/mac/dictation
cli_01	code	CLI flags	Samantha	run swift test dash dash parallel	run swift test --parallel	swift test|--parallel
cli_02	code	CLI flags	Daniel	kubectl apply dash f deployment dot yaml	kubectl apply -f deployment.yaml	kubectl|-f|deployment.yaml
cli_03	code	CLI flags	Karen	git commit dash m fix the parser	git commit -m fix the parser	git commit -m
cli_04	code	CLI flags	Moira	npm install dash dash save dev typescript	npm install --save-dev typescript	npm install|--save-dev
cli_05	code	CLI flags	Samantha	docker compose up dash dash build	docker compose up --build	docker compose up|--build
cli_06	code	CLI flags	Daniel	pip install dash dash upgrade requests	pip install --upgrade requests	pip install|--upgrade
cli_07	code	CLI flags	Karen	rsync dash dash dry run dash dash delete	rsync --dry-run --delete	--dry-run|--delete
cli_08	code	CLI flags	Moira	brew upgrade dash dash greedy	brew upgrade --greedy	brew upgrade|--greedy
amount_01	code	amounts	Samantha	The invoice comes to fifteen dollars and forty cents.	The invoice comes to $15.40.	$15.40
amount_02	code	amounts	Daniel	We raised twelve thousand five hundred dollars last quarter.	We raised $12,500 last quarter.	$12,500
amount_03	code	amounts	Karen	The conversion rate improved by twenty percent.	The conversion rate improved by 20%.	20%
amount_04	code	amounts	Moira	Budget three hundred and twelve dollars for the offsite.	Budget $312 for the offsite.	$312
amount_05	code	amounts	Samantha	The build takes five point five minutes on the hub.	The build takes 5.5 minutes on the hub.	5.5
amount_06	code	amounts	Daniel	Refund forty nine dollars and ninety nine cents to the customer.	Refund $49.99 to the customer.	$49.99
amount_07	code	amounts	Karen	The meeting moved to seven fifteen pm.	The meeting moved to 7:15 PM.	7:15
amount_08	code	amounts	Moira	We shipped fifteen thousand units in twenty twenty five.	We shipped 15,000 units in 2025.	15,000|2025
prose_01	prose	prose	Samantha	We should use camel case for variable names in the style guide.	We should use camel case for variable names in the style guide.	camel case|variable names	camelCase|--|_
prose_02	prose	prose	Daniel	There is a dot on the map near the trail and a dash of salt in the soup.	There is a dot on the map near the trail and a dash of salt in the soup.	dot on the map|dash of salt	.on|-of|--
prose_03	prose	prose	Karen	Let us schedule the quarterly review for tomorrow morning.	Let us schedule the quarterly review for tomorrow morning.	quarterly review|tomorrow morning	--|_|/
prose_04	prose	prose	Moira	She drew a slash across the canvas and signed her name.	She drew a slash across the canvas and signed her name.	slash across the canvas	/
prose_05	prose	prose	Samantha	The hikers made a short dash to the car before the storm.	The hikers made a short dash to the car before the storm.	short dash to the car	-to|--
prose_06	prose	prose	Daniel	Please thank the team for their patience during the migration.	Please thank the team for their patience during the migration.	thank the team|during the migration	--|_|/
prose_07	prose	prose	Karen	The contact details are at the bottom of the page.	The contact details are at the bottom of the page.	at the bottom of the page	@
prose_08	prose	prose	Moira	The recipe calls for a pinch of salt and a dash of pepper.	The recipe calls for a pinch of salt and a dash of pepper.	dash of pepper	-of|--
TSV
)"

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

REPORT="$OUT_DIR/g2-report.json"
VERIFIER_ARGS=(--seed-demo -ApplePersistenceIgnoreState YES
  --verify-dictation-g2 "$OUT_DIR/manifest.json" --json-out "$REPORT")
# Default Parakeet variant unless the caller picked one.
if [[ " ${PASSTHROUGH[*]-} " != *" --parakeet-variant "* ]]; then
  VERIFIER_ARGS+=(--parakeet-variant fluid-speech-pro)
fi

set +e
"$BINARY" "${VERIFIER_ARGS[@]}" ${PASSTHROUGH[@]+"${PASSTHROUGH[@]}"}
STATUS=$?
set -e

if [[ -n "$JSON_OUT" && -f "$REPORT" ]]; then
  cp "$REPORT" "$JSON_OUT"
  echo "[G2] Copied JSON report to $JSON_OUT"
fi
exit "$STATUS"
