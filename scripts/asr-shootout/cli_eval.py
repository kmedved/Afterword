#!/usr/bin/env python3
"""Adapters that turn one-file-per-process CLIs into shootout rows ({"id", "hyp", "dur", "proc_s"} per line).

    # nanoattention: `nano cohere transcribe CKPT clip.wav --lang=en --json`, one process per clip
    python3 -I scripts/asr-shootout/cli_eval.py nano --bin nano --checkpoint DIR --manifest m.jsonl --out rows.jsonl

    # warm latency: per clip, an untimed warm-up process (--warmup clip, --warmup-repeats runs), then one process
    # with K+1 runs; reports nano's own time for its last run (it times only that one). The raw file also keeps
    # wall(K+1 runs) - wall(1 run), over K, as a cross-check; process start-up noise swamps it on short clips.
    python3 -I scripts/asr-shootout/cli_eval.py nano-latency --bin nano --checkpoint DIR --clips a.wav b.wav \\
        [--warmup long.wav --warmup-repeats 11] --repeats 10 --rounds 3 --out latency.json

The binary and checkpoint are third-party; this script only runs them on the listed WAV files and reads
their JSON output. proc_s is the engine's own total for its first (cold-process) transcription, so use the
latency mode, not proc_s, to compare speed.
"""

import argparse
import json
from pathlib import Path
import statistics
import subprocess
import time
import wave


def wav_seconds(path):
    with wave.open(str(path)) as w:
        return w.getnframes() / w.getframerate()


def nano_once(binary, checkpoint, wav, repeats=1):
    cmd = [binary, "cohere", "transcribe", checkpoint, wav, "--lang=en", "--json"]
    if repeats > 1:
        cmd.append(f"--repeats={repeats}")
    start = time.perf_counter()
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    wall = time.perf_counter() - start
    data = None
    for line in reversed(out.stdout.splitlines()):
        line = line.strip()
        if line.startswith("{"):
            data = json.loads(line)
            break
    if out.returncode != 0 or data is None:
        raise RuntimeError(f"exit {out.returncode}: {out.stderr.strip()[-300:]}")
    return data, wall


def run_nano(args):
    clips = [json.loads(l) for l in Path(args.manifest).read_text().splitlines() if l.strip()]
    with open(args.out, "w") as out:
        for n, clip in enumerate(clips, 1):
            row = {"id": clip["id"], "dur": wav_seconds(clip["wav"])}
            try:
                data, wall = nano_once(args.bin, args.checkpoint, clip["wav"])
                row.update(hyp=data.get("text", "").strip(), proc_s=data.get("total_s"), wall_s=wall,
                           load_s=data.get("load_s"), backend=data.get("backend"))
            except Exception as error:  # recorded per clip, scored as missing
                row["error"] = str(error)
            out.write(json.dumps(row) + "\n")
            if n % 50 == 0 or n == len(clips):
                print(f"[nano eval] {n}/{len(clips)}", flush=True)


def run_nano_latency(args):
    results = {}
    for _ in range(args.rounds):
        for wav in args.clips:
            if args.warmup:
                nano_once(args.bin, args.checkpoint, args.warmup, args.warmup_repeats)
            _, single = nano_once(args.bin, args.checkpoint, wav, 1)
            data, multi = nano_once(args.bin, args.checkpoint, wav, args.repeats + 1)
            per_run = (multi - single) / args.repeats * 1000
            results.setdefault(Path(wav).stem, []).append({"wall_ms": per_run, "engine_last_ms": data["total_s"] * 1000})
    summary = {clip: statistics.median(r["engine_last_ms"] for r in runs) for clip, runs in results.items()}
    Path(args.out).write_text(json.dumps(summary, indent=2))
    Path(args.out + ".raw.json").write_text(json.dumps(results, indent=2))
    print(json.dumps(summary, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    p = sub.add_parser("nano")
    p.add_argument("--bin", required=True)
    p.add_argument("--checkpoint", required=True)
    p.add_argument("--manifest", required=True)
    p.add_argument("--out", required=True)
    q = sub.add_parser("nano-latency")
    q.add_argument("--bin", required=True)
    q.add_argument("--checkpoint", required=True)
    q.add_argument("--clips", nargs="+", required=True)
    q.add_argument("--repeats", type=int, default=10)
    q.add_argument("--warmup", help="clip transcribed (untimed) in its own process before each measured clip")
    q.add_argument("--warmup-repeats", type=int, default=11)
    q.add_argument("--rounds", type=int, default=3)
    q.add_argument("--out", required=True)
    args = parser.parse_args()
    {"nano": run_nano, "nano-latency": run_nano_latency}[args.mode](args)


if __name__ == "__main__":
    main()
