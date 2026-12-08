#!/bin/zsh
# Generates the G1 dictation latency fixtures (≈2 s, 8 s, 15 s, 30 s of speech with natural pauses)
# in several voices as 16 kHz mono 16-bit WAV. They are test assets made with `say`, not dictation
# capture, and are written outside the repo (default /tmp/afterword-dictation-fixtures).
#
#   scripts/dictation-fixtures.sh [output-dir]
set -euo pipefail

out="${1:-/tmp/afterword-dictation-fixtures}"
mkdir -p "$out"

typeset -A texts
texts[02s]="Rename the queue planner to job scheduler."
texts[08s]="Refactor the transcription coordinator so dictation never waits behind library jobs. [[slnc 450]] Then run the core tests and tell me what failed."
texts[15s]="Open the Mac dictation controller and look at how the hotkey starts a capture. [[slnc 500]] I want the microphone to start on the key press, not before. [[slnc 450]] Keep the samples in memory, and never write them to disk. [[slnc 400]] Then show me the diff."
texts[30s]="Here is the plan for today. [[slnc 500]] First, add a fixture bench that replays these files through the recognition session and prints the latency percentiles. [[slnc 600]] Second, check the insertion matrix in T3 Code, Claude, Chrome, Safari, Terminal, Xcode, Notes, Mail and Messages. [[slnc 500]] Third, make sure the clipboard comes back exactly as it was, with every type restored. [[slnc 450]] Finally, write up the numbers so the other thread can rerun them."

voices=("Samantha" "Daniel" "Karen")

# A ~3-minute clip for the contention runs (a library transcription looping beside dictation).
contend_aiff="$out/.tmp-contend.aiff"
say -v Samantha -o "$contend_aiff" "${texts[30s]} ${texts[15s]} ${texts[30s]} ${texts[08s]} ${texts[30s]} ${texts[15s]} ${texts[30s]}"
afconvert -f WAVE -d LEI16@16000 -c 1 "$contend_aiff" "$out/contend-long.wav"
rm -f "$contend_aiff"
printf '%-48s %6.2f s\n' "$out/contend-long.wav" "$(afinfo "$out/contend-long.wav" | awk '/estimated duration/ {print $3}')"

for voice in "${voices[@]}"; do
  slug="${voice:l}"
  for key in ${(k)texts}; do
    aiff="$out/.tmp-$slug-$key.aiff"
    wav="$out/dictation-$key-$slug.wav"
    say -v "$voice" -o "$aiff" "${texts[$key]}"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$aiff" "$wav"
    rm -f "$aiff"
    seconds=$(afinfo "$wav" | awk '/estimated duration/ {print $3}')
    printf '%-48s %6.2f s\n' "$wav" "$seconds"
  done
done
