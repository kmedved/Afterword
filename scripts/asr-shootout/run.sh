#!/bin/zsh
# ASR shootout on one Mac: Afterword's Metal 4 Cohere (baseline A and fixed A'), upstream cohere-metal,
# nanoattention, and TheWhisper (WhisperKit), on the keyboard bench's 545 fixed-reference clips, the G2
# coding corpus, and warm latency clips. Fully unattended; every score is computed from fixed references.
#
#   scripts/asr-shootout/run.sh accuracy|g2|determinism|latency [only-label...]
#
# Paths come from the environment (defaults are where docs/DECISIONS.md §14 ran them):
#   OUT            results directory                       (/tmp/asr-shootout/results)
#   APP_A, APP_AP  Afterword-Mac binaries: baseline and fixed builds (Debug config, SWIFT_OPTIMIZATION_LEVEL=-O)
#   COHERE_MODELS_ROOT  optional folder holding CohereMetal/ for Afterword (default: the app's own Models folder)
#   UPSTREAM       required for up-* labels: cohere-metal checkout (03ee5b8) built with `swift build -c release`
#   CM_MODELS      its exported models: nano, nano-q8q4, nano-compact, full   (~/.cache/cohere-metal)
#   NANO_BIN       nanoattention `nano` binary;  NANO_MODELS  folder with its Cohere checkpoints
#   TW_MODEL       WhisperKit folder converted from TheStageAI/thewhisper-large-v3-turbo (whisperkittools)
#   TURBO_MODEL    stock WhisperKit large-v3 turbo folder (control for TW_MODEL), tokenizer.json alongside
#   FIXTURES       keyboard bench fixtures-v1 folder (scripts/keyboard-bench/fixtures.py)
#   G2_DIR         G2 corpus folder (scripts/dictation-g2-bench.sh --out-dir)
#   LAT_DIR        latency clips (scripts/dictation-fixtures.sh)
set -euo pipefail
HERE="${0:A:h}"
OUT="${OUT:-/tmp/asr-shootout/results}"
APP_A="${APP_A:-/tmp/asr-shootout/apps/A/Afterword-Mac.app/Contents/MacOS/Afterword-Mac}"
APP_AP="${APP_AP:-/tmp/asr-shootout/apps/Aprime/Afterword-Mac.app/Contents/MacOS/Afterword-Mac}"
UPSTREAM="${UPSTREAM:-}"
NANO_BIN="${NANO_BIN:-/tmp/asr-shootout/nanoattention/bin/nano}"
NANO_MODELS="${NANO_MODELS:-/tmp/asr-shootout/nanoattention/model}"
TW_MODEL="${TW_MODEL:-/tmp/asr-shootout/thewhisper/model}"
TURBO_MODEL="${TURBO_MODEL:-/tmp/asr-shootout/wk-turbo}"
whisper_folder() { [[ $1 == tw ]] && print -r -- "$TW_MODEL" || print -r -- "$TURBO_MODEL"; }
FIXTURES="${FIXTURES:-$HOME/Library/Caches/afterword-keyboard-bench/fixtures-v1}"
G2_DIR="${G2_DIR:-/tmp/asr-shootout/g2}"
LAT_DIR="${LAT_DIR:-/tmp/asr-shootout/latency-fixtures}"
MAN="$OUT/../manifests"
CM="$UPSTREAM/.build/release/cohere-metal"
CACHE="${CM_MODELS:-$HOME/.cache/cohere-metal}"
LAT_REPEATS=11   # latency: runs per clip, back to back; the first is dropped, the median of the other 10 is reported
mkdir -p "$OUT" "$MAN"
phase="${1:?phase: accuracy|g2|determinism|latency}"; shift
only=("$@")
want() { [[ ${#only[@]} -eq 0 || " ${only[*]} " == *" $1 "* ]]; }
note() { print -r -- "[$(date +%H:%M:%S)] $*"; }
cohere_root=(); [[ -n ${COHERE_MODELS_ROOT:-} ]] && cohere_root=(--cohere-models-root "$COHERE_MODELS_ROOT")
need_upstream() {
  [[ -x $CM ]] || { print -u2 "UPSTREAM must point at a cohere-metal checkout built with 'swift build -c release' (no $CM)"; exit 2; }
}

afterword() {  # afterword <binary> <manifest> <engine> <out> [extra args]
  local bin=$1 manifest=$2 engine=$3 out=$4; shift 4
  "$bin" -ApplePersistenceIgnoreState YES --verify-asr-bench "$manifest" --bench-engine "$engine" --json-out "$out" \
    "${cohere_root[@]}" "$@" 2>&1 \
    | grep -E '^\[ASR bench|FAIL|rror' || true
}
upstream() {  # upstream <label> <manifest> <out> ; env selects the model
  local label=$1 manifest=$2 out=$3
  need_upstream
  case $label in
    up-nano)        COHERE_METAL_DIR="$CACHE/nano" "$CM" eval --manifest "$manifest" --out "$out" --language en ;;
    up-nano-int4none) COHERE_METAL_DIR="$CACHE/nano" COHERE_METAL_INT4=none "$CM" eval --manifest "$manifest" --out "$out" --language en ;;
    up-nano-q8q4)   COHERE_METAL_DIR="$CACHE/nano-q8q4" "$CM" eval --manifest "$manifest" --out "$out" --language en ;;
    up-nano-compact) "$CM" eval --compact "$CACHE/nano-compact" --manifest "$manifest" --out "$out" --language en ;;
    up-2.15b)       COHERE_METAL_DIR="$CACHE/full" "$CM" eval --manifest "$manifest" --out "$out" --language en ;;
  esac 2>&1 | tail -1
}
nano_ckpt() { [[ $1 == na-2b ]] && print -r -- "$NANO_MODELS/cohere-transcribe-2.0-q8-g32" || print -r -- "$NANO_MODELS/cohere-transcribe-2.0-nano-q8"; }
nanoattn() {  # nanoattn <label> <manifest> <out>
  python3 -I "$HERE/cli_eval.py" nano --bin "$NANO_BIN" --checkpoint "$(nano_ckpt $1)" --manifest "$2" --out "$3" | tail -1
}
run_all() {  # run_all <manifest> <suffix> [whisper prompt file]
  local manifest=$1 suffix=$2 prompt=${3:-}
  for label in A-nano A-2b Ap-nano Ap-2b; do
    want $label || continue
    note "$label$suffix"
    local bin=$APP_A; [[ $label == Ap-* ]] && bin=$APP_AP
    local engine=cohere-nano; [[ $label == *-2b ]] && engine=cohere-2b
    afterword "$bin" "$manifest" "$engine" "$OUT/$label$suffix.jsonl"
  done
  for label in up-nano up-nano-int4none up-nano-q8q4 up-nano-compact up-2.15b; do
    want $label || continue
    note "$label$suffix"; upstream $label "$manifest" "$OUT/$label$suffix.jsonl"
  done
  for label in na-nano na-2b; do
    want $label || continue
    note "$label$suffix"; nanoattn $label "$manifest" "$OUT/$label$suffix.jsonl"
  done
  for label in tw wk-turbo; do
    local folder=$(whisper_folder $label)
    want $label && [[ -d $folder ]] || continue
    note "$label$suffix"; afterword "$APP_AP" "$manifest" whisperkit "$OUT/$label$suffix.jsonl" --whisperkit-model-folder "$folder"
    if [[ -n $prompt ]]; then
      note "$label-prompt$suffix"
      afterword "$APP_AP" "$manifest" whisperkit "$OUT/$label-prompt$suffix.jsonl" --whisperkit-model-folder "$folder" --whisperkit-prompt-file "$prompt"
    fi
  done
}

case $phase in
accuracy)
  python3 -I - "$FIXTURES" "$MAN/fixtures-v1.jsonl" <<'PY'
import json, os, sys
folder, out = sys.argv[1], sys.argv[2]
with open(out, "w") as f:
    for item in json.load(open(os.path.join(folder, "index.json"))):
        f.write(json.dumps({"id": item["id"], "wav": os.path.join(folder, item["file"]), "lang": "en"}) + "\n")
PY
  run_all "$MAN/fixtures-v1.jsonl" ""
  ;;
g2)
  # Synthesizes the 40-prompt corpus (if needed) and scores Afterword's own engines through the pipeline.
  [[ -f $G2_DIR/manifest.json ]] || "$HERE/../dictation-g2-bench.sh" "$APP_AP" --out-dir "$G2_DIR" --json-out "$OUT/g2-Ap-parakeet.json" --no-gate-fail --quiet >/dev/null 2>&1 || true
  python3 -I - "$G2_DIR" "$MAN/g2.jsonl" "$MAN/g2-prompt.txt" <<'PY'
import json, os, sys
folder, out, prompt = sys.argv[1:4]
manifest = json.load(open(os.path.join(folder, "manifest.json")))
with open(out, "w") as f:
    for clip in manifest["clips"]:
        f.write(json.dumps({"id": clip["id"], "wav": os.path.join(folder, clip["file"]), "lang": "en"}) + "\n")
open(prompt, "w").write(", ".join(manifest["terms"]) + ".")
PY
  for label in A-nano A-2b Ap-nano Ap-2b; do
    want $label || continue
    bin=$APP_A; [[ $label == Ap-* ]] && bin=$APP_AP
    engine=cohere-nano; [[ $label == *-2b ]] && engine=cohere-2b
    note "g2 $label"
    "$bin" --seed-demo -ApplePersistenceIgnoreState YES --verify-dictation-g2 "$G2_DIR/manifest.json" \
      --dictation-engine $engine --no-gate-fail --quiet --json-out "$OUT/g2-$label.json" 2>&1 | grep -E '^\[G2 SUMMARY' || true
  done
  run_all "$MAN/g2.jsonl" "-g2rows" "$MAN/g2-prompt.txt"
  for rows in "$OUT"/*-g2rows.jsonl(N); do
    label=${${rows:t}%-g2rows.jsonl}
    [[ $label == A-* || $label == Ap-* ]] && continue
    base=${label%-prompt}
    want $base || continue
    note "g2 external $label"
    "$APP_AP" --seed-demo -ApplePersistenceIgnoreState YES --verify-dictation-g2 "$G2_DIR/manifest.json" \
      --g2-raw-jsonl "$rows" --g2-raw-label "$label" --no-gate-fail --quiet --json-out "$OUT/g2-$label.json" 2>&1 \
      | grep -E '^\[G2 SUMMARY' || true
  done
  ;;
determinism)
  # 24 clips of <= 6 s, 20 runs each in one process; distinct_hyps > 1 means the same audio gave different text.
  # The clips: every k-th (by id) referenced clip of <= 6 s from the LibriSpeech, FLEURS, and dictation-TTS sets.
  python3 -I - "$FIXTURES" "$MAN/determinism.jsonl" <<'PY'
import json, os, sys
folder, out = sys.argv[1], sys.argv[2]
short = sorted((it for it in json.load(open(os.path.join(folder, "index.json")))
                if it["reference"] and it["seconds"] <= 6.0
                and it["set"] in ("librispeech-clean", "librispeech-other", "fleurs", "dictation-tts")),
               key=lambda it: it["id"])
with open(out, "w") as f:
    for it in short[::max(1, len(short) // 24)][:24]:
        f.write(json.dumps({"id": it["id"], "wav": os.path.join(folder, it["file"]), "lang": "en"}) + "\n")
PY
  for label in A-nano A-2b Ap-nano Ap-2b; do
    want $label || continue
    bin=$APP_A; [[ $label == Ap-* ]] && bin=$APP_AP
    engine=cohere-nano; [[ $label == *-2b ]] && engine=cohere-2b
    note "determinism $label"
    afterword "$bin" "$MAN/determinism.jsonl" "$engine" "$OUT/det-$label.jsonl" --bench-repeats 20
  done
  ;;
latency)
  # One protocol for every engine, in one process per engine run (nanoattention: three processes per clip):
  #   - load, then the harness's own untimed warm-up, then the 30 s clip LAT_REPEATS times (untimed warm-up rows);
  #   - then the 2/8/15/30 s clips, each LAT_REPEATS times back to back; the first run of each is dropped;
  #   - three rounds; the engine order rotates by one each round, so no engine always runs first.
  # No --bench-wake: no other engine has a key-down wake. latency.py reports the median of the 10 kept runs per clip
  # per round, then the median of the three rounds. nanoattention times only the last of its runs, so its value is
  # its own time for run 11, after its own 11-run warm-up process on the 30 s clip (cli_eval.py nano-latency).
  # Background load: before each round, after 5 s with nothing of ours running, five 1 s samples of the GPU's busy %
  # go to lat-conditions.log.
  [[ -f $LAT_DIR/dictation-02s-samantha.wav ]] || "$HERE/../dictation-fixtures.sh" "$LAT_DIR" >/dev/null
  clips=("$LAT_DIR"/dictation-{02s,08s,15s,30s}-samantha.wav)
  warm_clip=$LAT_DIR/dictation-30s-samantha.wav
  : > "$MAN/latency.jsonl"
  print -r -- "{\"id\": \"warmup\", \"wav\": \"$warm_clip\", \"lang\": \"en\"}" >> "$MAN/latency.jsonl"
  for c in $clips; do print -r -- "{\"id\": \"${c:t:r}\", \"wav\": \"$c\", \"lang\": \"en\"}" >> "$MAN/latency.jsonl"; done
  python3 -I - "$MAN/latency.jsonl" "$MAN/latency-x$LAT_REPEATS.jsonl" $LAT_REPEATS <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
with open(sys.argv[2], "w") as f:
    for r in rows:
        for k in range(int(sys.argv[3])):
            f.write(json.dumps({**r, "id": f'{r["id"]}#{k}'}) + "\n")
PY
  gpu_busy() { ioreg -r -d 1 -c IOAccelerator | grep -o '"Device Utilization %"=[0-9]*' | head -1 | cut -d= -f2; }
  lat_one() {  # lat_one <label> <round>
    local label=$1 r=$2
    note "latency r$r $label"
    case $label in
      A-*|Ap-*)
        local bin=$APP_A; [[ $label == Ap-* ]] && bin=$APP_AP
        local engine=cohere-nano; [[ $label == *-2b ]] && engine=cohere-2b
        afterword "$bin" "$MAN/latency.jsonl" "$engine" "$OUT/lat-$label-r$r.jsonl" --bench-repeats $LAT_REPEATS ;;
      up-*) upstream $label "$MAN/latency-x$LAT_REPEATS.jsonl" "$OUT/lat-$label-r$r.jsonl" ;;
      na-*)
        python3 -I "$HERE/cli_eval.py" nano-latency --bin "$NANO_BIN" --checkpoint "$(nano_ckpt $label)" --clips $clips \
          --warmup "$warm_clip" --warmup-repeats $LAT_REPEATS --repeats $((LAT_REPEATS - 1)) --rounds 1 \
          --out "$OUT/lat-$label-r$r.json" >/dev/null ;;
      tw|wk-turbo)
        afterword "$APP_AP" "$MAN/latency.jsonl" whisperkit "$OUT/lat-$label-r$r.jsonl" --bench-repeats $LAT_REPEATS \
          --whisperkit-model-folder "$(whisper_folder $label)" ;;
    esac
  }
  labels=()
  for label in A-nano A-2b Ap-nano Ap-2b up-nano up-nano-int4none up-nano-q8q4 up-nano-compact up-2.15b na-nano na-2b tw wk-turbo; do
    want $label || continue
    [[ $label == tw || $label == wk-turbo ]] && [[ ! -d $(whisper_folder $label) ]] && continue
    labels+=($label)
  done
  : > "$OUT/lat-conditions.log"
  for round in 1 2 3; do
    sleep 5
    busy=(); repeat 5 { busy+=($(gpu_busy)); sleep 1 }
    print -r -- "round $round $(date +%H:%M:%S) background GPU busy %: $busy" >> "$OUT/lat-conditions.log"
    shift_by=$(( (round - 1) % ${#labels[@]} ))
    order=(${labels[$((shift_by + 1)),-1]} ${labels[1,$shift_by]})
    for label in $order; do lat_one $label $round; done
  done
  python3 -I "$HERE/latency.py" "$OUT" --out "$OUT/latency.md" --json "$OUT/latency.json"
  ;;
*) print -u2 "unknown phase $phase"; exit 2 ;;
esac
note "done $phase"
