#!/usr/bin/env bash
set -euo pipefail

# Crash-safety check for Mac capture (AGENTS.md invariant 1), no physical devices needed.
#
# Usage: scripts/verify-mac-aac-crash.sh <Debug Afterword-Mac binary> [options]
#
#   --kill-after-ms N   Let the recording run N ms before SIGKILL (default 3000).
#   --mic               Record the microphone through AVAudioRecorder (the Mac's primary capture
#                       backend; needs microphone permission) instead of a synthetic tone written
#                       through AVAudioFile (the AVAudioEngine backend's writer).
#   --call              Record a call's format instead: stereo, a tone of its own for Me and for Others.
#   --keep DIR          Keep the killed recordings in DIR (default: a temporary directory).
#
# 1. Starts `--verify-aac-crash <file> --aac-crash-phase record`, which writes ADTS AAC with
#    AudioCaptureConfiguration's capture settings and never closes the file.
# 2. Sends SIGKILL mid-recording once audio is on disk.
# 3. Verifies the killed file as launch recovery would (complete ADTS frames, AVAudioFile length,
#    every frame decoded, AVURLAsset duration), and again with its last frame cut in half, as a
#    kill during a write leaves it.
#
# Deleted recordings staying deleted (invariant 4) is covered by RecordingRepositoryTests.

usage() { sed -n '4,14p' "$0" | sed 's/^# \{0,1\}//'; }

BINARY=""
KILL_AFTER_MS=3000
SOURCE=tone
KEEP_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --kill-after-ms) KILL_AFTER_MS="${2:?--kill-after-ms needs a number}"; shift 2 ;;
    --mic) SOURCE=mic; shift ;;
    --call) SOURCE=call; shift ;;
    --keep) KEEP_DIR="${2:?--keep needs a directory}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) if [[ -z "$BINARY" ]]; then BINARY="$1"; shift; else echo "Unknown argument: $1" >&2; exit 2; fi ;;
  esac
done
[[ -n "$BINARY" ]] || { usage >&2; exit 2; }
[[ -x "$BINARY" ]] || { echo "Not an executable: $BINARY" >&2; exit 2; }

if [[ -n "$KEEP_DIR" ]]; then
  mkdir -p "$KEEP_DIR"
  WORK="$(cd "$KEEP_DIR" && pwd)"
else
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/afterword-aac-crash.XXXXXX")"
fi
RECORDER_PID=""
cleanup() {
  if [[ -n "$RECORDER_PID" ]] && kill -0 "$RECORDER_PID" 2>/dev/null; then
    kill -9 "$RECORDER_PID" 2>/dev/null || true
  fi
  [[ -n "$KEEP_DIR" ]] || rm -rf "$WORK"
}
trap cleanup EXIT

COMMON=(--seed-demo -ApplePersistenceIgnoreState YES)
AAC="$WORK/audio.aac"
LOG="$WORK/record.log"

echo "== Recording ($SOURCE) into $AAC; SIGKILL after ${KILL_AFTER_MS} ms of audio"
"$BINARY" "${COMMON[@]}" --verify-aac-crash "$AAC" --aac-crash-phase record --aac-source "$SOURCE" \
  --aac-record-seconds 60 > "$LOG" 2>&1 &
RECORDER_PID=$!

deadline=$((SECONDS + 90))
elapsed_ms=0
while :; do
  if ! kill -0 "$RECORDER_PID" 2>/dev/null; then
    echo "[FAIL] The recorder exited before it was killed:" >&2
    grep -E '^\[|===' "$LOG" >&2 || tail -20 "$LOG" >&2
    exit 1
  fi
  last="$(grep -E '^\[AAC\] PROGRESS' "$LOG" | tail -1 || true)"
  if [[ "$last" =~ bytes=([0-9]+)\ ms=([0-9]+) ]]; then
    bytes="${BASH_REMATCH[1]}"
    elapsed_ms="${BASH_REMATCH[2]}"
    if (( elapsed_ms >= KILL_AFTER_MS && bytes > 0 )); then break; fi
  fi
  if (( SECONDS > deadline )); then
    echo "[FAIL] No audio reached $AAC in time:" >&2
    tail -20 "$LOG" >&2
    exit 1
  fi
  /bin/sleep 0.1
done

kill -9 "$RECORDER_PID"
set +e
wait "$RECORDER_PID" 2>/dev/null
status=$?
set -e
RECORDER_PID=""
if [[ "$status" -ne 137 ]]; then
  echo "[FAIL] Expected the recorder to die from SIGKILL (exit 137), got $status" >&2
  exit 1
fi
echo "[OK] SIGKILL at ${elapsed_ms} ms; $(stat -f %z "$AAC") bytes on disk"

EXPECT=()
[[ "$SOURCE" == tone ]] && EXPECT=(--aac-expect-signal)
[[ "$SOURCE" == call ]] && EXPECT=(--aac-expect-signal --aac-expect-call)

run_verify() {
  local file="$1" min_ms="$2"
  echo "== Verifying $(basename "$file")"
  set +e
  "$BINARY" "${COMMON[@]}" --verify-aac-crash "$file" --aac-crash-phase verify --aac-min-duration-ms "$min_ms" \
    ${EXPECT[@]+"${EXPECT[@]}"} > "$WORK/verify.log" 2>&1
  local rc=$?
  set -e
  grep -E '^\[' "$WORK/verify.log" || true
  if [[ "$rc" -ne 0 ]] || ! grep -q '^\[AAC-CRASH\] PASS' "$WORK/verify.log"; then
    echo "[FAIL] $(basename "$file") did not verify (exit $rc)" >&2
    exit 1
  fi
}

# The killed file itself must hold at least half of what the recorder reported writing.
run_verify "$AAC" $((KILL_AFTER_MS / 2))

# A kill during a write leaves a partial final ADTS frame: cut the last frame in half.
size="$(stat -f %z "$AAC")"
CUT="$WORK/audio-cut-mid-frame.aac"
head -c $((size - 40)) "$AAC" > "$CUT"
run_verify "$CUT" $((KILL_AFTER_MS / 2))

echo "PASS: crash-safe ADTS .aac capture survives SIGKILL"
