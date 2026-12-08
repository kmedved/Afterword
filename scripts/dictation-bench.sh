#!/bin/zsh
# G1 latency bench for Mac push-to-talk (component latency). Replays each fixture through the
# real capture path (DEBUG fixture source → adaptive tail → recognition session → pipeline →
# paste payload written to a private pasteboard and ⌘V built), and reports key-up → paste and
# capture-end → paste per clip length, pooled over voices. The production focus check and the
# event post (a few ms) are measured live by the app's own stage timings. No microphone, no
# insertion into any app, nothing added to the library (--seed-demo), and no transcript text in
# the log (character counts only). A run with empty output fails the gate.
#
#   scripts/dictation-bench.sh <Debug Afterword-Mac binary> [runs-per-voice=10] [--contend]
#
# Fixtures come from scripts/dictation-fixtures.sh (default /tmp/afterword-dictation-fixtures).
# --contend loops a library-style Parakeet transcription of contend-long.wav beside every run.
# Extra environment: AFTERWORD_DICTATION_ENGINE (parakeet|cohere-2b|cohere-nano|apple-speech),
# AFTERWORD_DICTATION_VARIANT, AFTERWORD_RELEASE_BEFORE_END_MS (release while still speaking, so
# the adaptive tail runs; the say fixtures end in silence, so by default the tail is ~0 ms).
set -uo pipefail

bin="${1:?usage: dictation-bench.sh <Afterword-Mac binary> [runs-per-voice] [--contend]}"
runs="${2:-10}"
contend="${3:-}"
fixtures="${AFTERWORD_DICTATION_FIXTURES:-/tmp/afterword-dictation-fixtures}"
engine="${AFTERWORD_DICTATION_ENGINE:-parakeet}"
variant="${AFTERWORD_DICTATION_VARIANT:-fluid-speech-pro}"
release_early="${AFTERWORD_RELEASE_BEFORE_END_MS:-0}"
log="${TMPDIR:-/tmp}/afterword-dictation-bench-$(date +%Y%m%d-%H%M%S)${contend:+-contended}.log"

extra=()
if [[ "$contend" == "--contend" ]]; then
  extra=(--dictation-contend "$fixtures/contend-long.wav" --contend-variant parakeet-tdt-v3)
fi

failed=0
echo "Engine $engine ($variant), $runs runs per voice, ${contend:-idle}, release ${release_early} ms before end; log: $log"
for len in 02s 08s 15s 30s; do
  for voice in samantha daniel karen; do
    f="$fixtures/dictation-$len-$voice.wav"
    [[ -f "$f" ]] || { echo "Missing $f (run scripts/dictation-fixtures.sh)"; exit 1; }
    AFTERWORD_DICTATION_FIXTURE="$f" "$bin" --seed-demo -ApplePersistenceIgnoreState YES \
      --verify-dictation "$f" --runs "$runs" --dictation-via-capture \
      --dictation-engine "$engine" --parakeet-variant "$variant" --release-before-end-ms "$release_early" "${extra[@]}" 2>&1 \
      | sed -u "s|^|[$len $voice] |" >> "$log"
    rc=${pipestatus[1]}
    if [[ "$rc" -ne 0 ]]; then
      echo "[$len $voice] [FAIL] process exited $rc"
      failed=1
    fi
    grep -E "^\[$len $voice\] \[G1" "$log" | tail -1
  done
done

echo
echo "Pooled over voices (gate: p95 key-up→paste < 300 ms):"
for len in 02s 08s 15s 30s; do
  for metric in "key-up→paste" "capture-end→paste"; do
    grep -E "^\[$len [a-z]+\] \[Run" "$log" \
      | sed -E "s/.*${metric} ([0-9]+) ms.*/\1/" | sort -n \
      | awk -v len="$len" -v metric="$metric" '
          { v[NR] = $1 }
          END {
            if (NR == 0) { printf "%s %-18s no runs  FAIL\n", len, metric; exit 1 }
            p50 = v[int((NR * 0.50) + 0.999999)]; p95 = v[int((NR * 0.95) + 0.999999)]
            gate = (metric == "key-up→paste") ? (p95 < 300 ? "  PASS" : "  FAIL") : ""
            printf "%s %-18s n=%d  p50 %d ms  p95 %d ms  max %d ms%s\n", len, metric, NR, p50, p95, v[NR], gate
            if (metric == "key-up→paste" && p95 >= 300) exit 1
          }' || failed=1
  done
done
echo "Adaptive tail (ms: count): $(grep -oE 'adaptive tail [0-9]+ ms' "$log" | awk '{print $3}' | sort -n | uniq -c | awk '{printf "%s:%s ", $2, $1}')"
if grep -qE "\[FAIL\]|Fatal error|crashed|EMPTY" "$log"; then
  echo "Errors or empty runs in $log"
  failed=1
fi
exit "$failed"
