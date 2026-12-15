#!/bin/zsh
# One-protocol bench of all 13 Afterword presets + Apple Speech on this Mac (CBT-24). Copy the bench app,
# fixtures-v1, latency clips and models under $FB first (see docs/DECISIONS.md §20), then ingest with generate.py.
#   bench-mac.sh prep|prefetch|accuracy|latency|personal [labels...]
# Everything lives under /tmp/fb; the app runs with CFFIXED_USER_HOME=/tmp/fb/home and --seed-demo,
# so no real Afterword data, CloudKit, or push-to-talk service is touched.
set -u
FB=${FB:-/tmp/fb}
APP=$FB/app/Afterword-Mac.app/Contents/MacOS/Afterword-Mac
HOMEF=$FB/home
MODELS="$HOMEF/Library/Application Support/Afterword/Models"
FIX=$FB/fixtures-v1
LAT=$FB/lat
WK=$FB/wk
OUT=${OUT:-$FB/results}
MAN=$FB/manifests
LAT_REPEATS=11
mkdir -p $OUT $MAN
ALL=(cohere-2b cohere-nano fluid-pro tdt-v3 ultra redux tdt-v2 wh-turbo thewhisper wh-compact wh-small wh-base wh-tiny apple)
phase=${1:?phase}; shift
labels=("$@"); [[ ${#labels[@]} -eq 0 ]] && labels=($ALL)
note() { print -r -- "[$(date +%H:%M:%S)] $*"; }

engine_args() {  # engine_args <label> -> argv for the verifier
  case $1 in
    cohere-2b)   print -r -- "--bench-engine cohere-2b" ;;
    cohere-nano) print -r -- "--bench-engine cohere-nano" ;;
    fluid-pro)   print -r -- "--bench-engine parakeet --parakeet-variant fluid-speech-pro" ;;
    tdt-v3)      print -r -- "--bench-engine parakeet --parakeet-variant parakeet-tdt-v3" ;;
    ultra)       print -r -- "--bench-engine parakeet --parakeet-variant parakeet-ultra" ;;
    redux)       print -r -- "--bench-engine parakeet --parakeet-variant parakeet-redux" ;;
    tdt-v2)      print -r -- "--bench-engine parakeet --parakeet-variant parakeet-tdt-v2" ;;
    wh-turbo)    print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/large-v3-turbo" ;;
    thewhisper)  print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/thewhisper" ;;
    wh-compact)  print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/turbo-compact" ;;
    wh-small)    print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/small" ;;
    wh-base)     print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/base.en" ;;
    wh-tiny)     print -r -- "--bench-engine whisperkit --whisperkit-model-folder $WK/tiny.en" ;;
    apple)       print -r -- "--bench-engine apple-speech" ;;
    *) print -u2 "unknown label $1"; return 1 ;;
  esac
}
run_bench() {  # run_bench <label> <manifest> <out> [extra]
  local label=$1 manifest=$2 out=$3; shift 3
  CFFIXED_USER_HOME=$HOMEF "$APP" --seed-demo -ApplePersistenceIgnoreState YES --verify-asr-bench "$manifest" \
    ${=$(engine_args $label)} --json-out "$out" "$@" 2>&1 | grep -E '^\[ASR bench|FAIL|rror' | grep -v '/[0-9]* clips$' || true
}
gpu_busy() { ioreg -r -d 1 -c IOAccelerator | grep -o '"Device Utilization %"=[0-9]*' | head -1 | cut -d= -f2; }
conditions() {  # one line: load average, GPU busy (5 samples), memory pressure, thermal notes
  local busy=(); repeat 5 { busy+=($(gpu_busy)); sleep 1 }
  print -r -- "$(date +%H:%M:%S) $1 load=$(sysctl -n vm.loadavg | tr -d '{}') gpu%=[$busy] mem=$(memory_pressure -Q 2>/dev/null | awk -F': ' '/free percentage/{print $2}') therm=$(pmset -g therm | grep -Eo 'level[^,]*|CPU_Speed_Limit[^,]*' | tr '\n' ' ')"
}

case $phase in
prep)
  python3 -I - "$FIX" "$MAN/fixtures-v1.jsonl" "$MAN/smoke.jsonl" <<'PY'
import json, os, sys
folder, out, smoke = sys.argv[1:4]
items = json.load(open(os.path.join(folder, "index.json")))
rows = [json.dumps({"id": it["id"], "wav": os.path.join(folder, it["file"]), "lang": "en"}) for it in items]
open(out, "w").write("\n".join(rows) + "\n")
open(smoke, "w").write(rows[0] + "\n")
print(len(rows), "clips")
PY
  : > "$MAN/latency.jsonl"
  print -r -- "{\"id\": \"warmup\", \"wav\": \"$LAT/dictation-30s-samantha.wav\", \"lang\": \"en\"}" >> "$MAN/latency.jsonl"
  for s in 02s 08s 15s 30s; do print -r -- "{\"id\": \"dictation-$s-samantha\", \"wav\": \"$LAT/dictation-$s-samantha.wav\", \"lang\": \"en\"}" >> "$MAN/latency.jsonl"; done
  wc -l "$MAN/latency.jsonl"
  ;;
prefetch)
  # First use of each engine: Cohere FP16 -> Q8/Q4 (what M3+ Macs run), Parakeet / Apple Speech downloads,
  # Core ML compiles. Untimed; results go to $OUT/prefetch-*.
  for label in $labels; do
    note "prefetch $label"
    extra=(); [[ $label == cohere-* ]] && extra=(--quantize-cohere-metal)
    run_bench $label "$MAN/smoke.jsonl" "$OUT/prefetch-$label.jsonl" $extra
  done
  ;;
accuracy)
  # One process per engine over all 545 clips; 20 s idle before each, conditions logged.
  for label in $labels; do
    sleep 20
    conditions "acc $label" >> "$OUT/acc-conditions.log"
    note "accuracy $label"
    run_bench $label "$MAN/fixtures-v1.jsonl" "$OUT/acc-$label.jsonl"
  done
  ;;
latency)
  # Same protocol as scripts/asr-shootout/run.sh latency: per engine run, load + harness warm-up, the 30 s clip
  # LAT_REPEATS times untimed, then 2/8/15/30 s clips LAT_REPEATS times each (first dropped); three rounds with the
  # engine order rotated by one each round.
  for round in 1 2 3; do
    sleep 10
    conditions "round $round" >> "$OUT/lat-conditions.log"
    n=${#labels[@]}; shift_by=$(( (round - 1) % n ))
    order=(${labels[$((shift_by + 1)),-1]} ${labels[1,$shift_by]})
    for label in $order; do
      note "latency r$round $label"
      run_bench $label "$MAN/latency.jsonl" "$OUT/lat-$label-r$round.jsonl" --bench-repeats $LAT_REPEATS
    done
  done
  ;;
personal)
  # Local sanity check on your own clips: manifest at $FB/private/manifest.jsonl, rows in $FB/private/results.
  # Never ingest these into benchmarks.json, never commit them, and delete $FB/private afterwards.
  P=$FB/private
  mkdir -p $P/results
  for label in $labels; do
    note "personal $label"
    run_bench $label "$P/manifest.jsonl" "$P/results/$label.jsonl"
  done
  ;;
*) print -u2 "unknown phase $phase"; exit 2 ;;
esac
note "done $phase"
