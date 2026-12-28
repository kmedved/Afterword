#!/usr/bin/env python3
"""Scores rows against a suite under the bench's rules (failures count, dual normalizers, provenance groups).

    python3 -I scripts/asr-bench/score.py --suite SUITE --rows rows.jsonl [--engine-family cohere]
        [--clip-ids a,b] [--latency] [--normalizers keyboard-bench,whisper-en] [--no-meeteval] [--out scores.json]
    python3 -I scripts/asr-bench/score.py --run RUN_DIR [--out scores.json]   # re-score a ledger run

Without --clip-ids the whole suite is the selection, so every clip without a row counts as a failure.
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import scoring, textnorm  # noqa: E402
from asrbench.util import read_jsonl  # noqa: E402
from run import resolve_suite  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--suite")
    parser.add_argument("--rows")
    parser.add_argument("--run")
    parser.add_argument("--engine-family")
    parser.add_argument("--clip-ids")
    parser.add_argument("--latency", action="store_true")
    parser.add_argument("--normalizers", default=",".join(textnorm.DEFAULT))
    parser.add_argument("--no-meeteval", action="store_true")
    parser.add_argument("--out")
    args = parser.parse_args()
    names = [n for n in args.normalizers.split(",") if n]
    if args.run:
        if not (Path(args.run) / "run.json").exists():
            raise SystemExit(f"no run at {args.run}")
        run = json.loads((Path(args.run) / "run.json").read_text())
        suite = resolve_suite(run["suite_id"])
        if suite.sha256 != run["suite_sha256"]:
            raise SystemExit(f"suite {run['suite_id']} changed since run {run['run_id']} (SHA-256 differs)")
        rows = read_jsonl(Path(args.run) / "rows.jsonl")
        old = json.loads((Path(args.run) / "scores.json").read_text())
        selection = list(old["clips"])
        family, latency = run["engine_id"], run["mode"] == "latency"
    else:
        suite = resolve_suite(args.suite)
        rows = read_jsonl(args.rows)
        selection = args.clip_ids.split(",") if args.clip_ids else None
        family, latency = args.engine_family, args.latency
    scores = scoring.score_run(suite, rows, textnorm.load(names, persist_cache=suite.meta.get("privacy_tier") != "private"),
                               selection, family, latency=latency, meeteval=not args.no_meeteval)
    print(scoring.report(scores))
    if args.out:
        Path(args.out).write_text(json.dumps(scores, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
