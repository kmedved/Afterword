#!/usr/bin/env python3
"""Summarize `run.sh latency` output: warm latency per engine and clip, in ms.

    python3 -I scripts/asr-shootout/latency.py RESULTS_DIR [--out latency.md] [--json latency.json]

Reads every lat-<label>-r<round>.jsonl / .json in RESULTS_DIR:
  - Afterword and WhisperKit rows ({"id", "times_s": [...]}, one row per clip): drop the first run, median of the rest;
  - upstream cohere-metal rows ({"id": "<clip>#<k>", "proc_s"}): drop k = 0, median of the rest;
  - nanoattention summaries ({clip: ms}): already the mean of its timed runs.
The "warmup" rows are never timed. Each cell is the median of the per-round values, with their range.
"""

import argparse
import json
from pathlib import Path
import re
import statistics

FILE = re.compile(r"^lat-(?P<label>.+)-r(?P<round>\d+)\.jsonl?$")
CLIP = re.compile(r"-(\d+)s-")


def clip_name(clip_id):
    match = CLIP.search(clip_id)
    return f"{int(match.group(1))} s" if match else clip_id


def round_values(path):
    """{clip: ms} for one engine run."""
    if path.suffix == ".json":
        return {clip_name(k): float(v) for k, v in json.loads(path.read_text()).items()}
    runs = {}
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if "error" in row:
            continue
        clip_id = row["id"]
        if "times_s" in row:
            base = clip_id
            if base == "warmup":
                continue
            runs[base] = [t * 1000 for t in row["times_s"][1:]]
        else:
            base, _, k = clip_id.partition("#")
            if base == "warmup" or k == "0":
                continue
            runs.setdefault(base, []).append(row["proc_s"] * 1000)
    return {clip_name(k): statistics.median(v) for k, v in runs.items() if v}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("results", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()

    per_label = {}
    for path in sorted(args.results.iterdir()):
        match = FILE.match(path.name)
        if not match:
            continue
        per_label.setdefault(match["label"], {})[int(match["round"])] = round_values(path)

    summary = {}
    for label, rounds in per_label.items():
        clips = sorted({c for values in rounds.values() for c in values}, key=lambda c: int(c.split()[0]))
        summary[label] = {}
        for clip in clips:
            values = [rounds[r][clip] for r in sorted(rounds) if clip in rounds[r]]
            summary[label][clip] = {
                "median_ms": statistics.median(values),
                "min_round_ms": min(values),
                "max_round_ms": max(values),
                "rounds": len(values),
            }

    clips = sorted({c for v in summary.values() for c in v}, key=lambda c: int(c.split()[0]))
    lines = [
        "| Warm latency, ms (median of round medians; range) | " + " | ".join(clips) + " |",
        "|---|" + "---:|" * len(clips),
    ]
    for label, cells in summary.items():
        row = []
        for clip in clips:
            cell = cells.get(clip)
            row.append("" if cell is None else
                       f"{cell['median_ms']:.1f} ({cell['min_round_ms']:.1f}–{cell['max_round_ms']:.1f})")
        lines.append(f"| {label} | " + " | ".join(row) + " |")
    text = "\n".join(lines) + "\n"
    print(text, end="")
    if args.out:
        args.out.write_text(text)
    if args.json:
        args.json.write_text(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
