#!/bin/zsh
# CBT-26 Step 1: the real push-to-talk gate (scripts/dictation-bench.sh, 3 voices x 4 lengths) on this Mac for
# every push-to-talk engine, 2 rounds with the engine order rotated, runs per voice per round = RUNS.
set -u
FB=${FB:-/tmp/fb}
APP=$FB/app/Afterword-Mac.app/Contents/MacOS/Afterword-Mac
OUT=$FB/ptt; mkdir -p $OUT
RUNS=${RUNS:-2}
export CFFIXED_USER_HOME=$FB/home AFTERWORD_DICTATION_FIXTURES=$FB/dictation-fixtures
ENGINES=(cohere-2b:- cohere-nano:- parakeet:fluid-speech-pro parakeet:parakeet-tdt-v2 parakeet:parakeet-ultra parakeet:parakeet-tdt-v3 parakeet:parakeet-redux apple-speech:-)
gpu_busy() { ioreg -r -d 1 -c IOAccelerator | grep -o '"Device Utilization %"=[0-9]*' | head -1 | cut -d= -f2; }
for round in 1 2; do
  n=${#ENGINES[@]}; s=$(( (round - 1) % n )); order=(${ENGINES[$((s + 1)),-1]} ${ENGINES[1,$s]})
  for e in $order; do
    engine=${e%%:*}; variant=${e##*:}; [[ $variant == - ]] && variant=fluid-speech-pro
    label=$engine; [[ $engine == parakeet ]] && label=$variant
    busy=(); repeat 5 { busy+=($(gpu_busy)); sleep 1 }
    print -r -- "$(date +%H:%M:%S) r$round $label load=$(sysctl -n vm.loadavg | tr -d '{}') gpu%=[$busy]" >> $OUT/conditions.log
    mkdir -p $OUT/r$round-$label
    print -r -- "[$(date +%H:%M:%S)] r$round $label"
    TMPDIR=$OUT/r$round-$label/ AFTERWORD_DICTATION_ENGINE=$engine AFTERWORD_DICTATION_VARIANT=$variant \
      ${BENCH:-$(dirname $0)/../dictation-bench.sh} $APP $RUNS > $OUT/r$round-$label/summary.txt 2>&1
    grep -E "key-up" $OUT/r$round-$label/summary.txt | sed "s/^/  /"
  done
done
print -r -- "PTT_DONE"
