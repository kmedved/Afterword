#!/usr/bin/env python3
"""Scores rows against a suite under the bench's rules (failures count, dual normalizers, provenance groups).

    python3 -I scripts/asr-bench/score.py --suite SUITE --rows rows.jsonl [--engine-family cohere]
        [--clip-ids a,b] [--latency] [--normalizers keyboard-bench,whisper-en] [--no-meeteval] [--out scores.json]
    python3 -I scripts/asr-bench/score.py --run RUN_DIR [--out scores.json]   # re-score a ledger run

Without --clip-ids the whole suite is the selection, so every clip without a row counts as a failure.
"""

import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, scoring, textnorm  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402
from asrbench.util import read_jsonl  # noqa: E402
from run import private_vault, resolve_suite  # noqa: E402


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
        try:  # a private run directory: retention first (it may delete this very run)
            vaultlib.prune_for_path(args.run)
        except vaultlib.VaultError as error:
            raise SystemExit(f"refusing to read a private run without retention ({error})")
        if not (Path(args.run) / "run.json").exists():
            raise SystemExit(f"no run at {args.run} (retention deletes a private run when an excerpt it used is gone)")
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
    vault = private_vault(suite)
    normalizers = textnorm.load(names, cache_dir=vault.cache_dir / "norm-cache" if vault else None)
    scores = scoring.score_run(suite, rows, normalizers, selection, family, latency=latency, meeteval=not args.no_meeteval)
    print(scoring.report(scores))
    if args.out:
        write_scores(args.out, scores, vault)


def write_scores(out, scores, vault):
    """Writes scores.json. A private suite's scores go only inside its vault, mode 0600, never into a checkout."""
    if vault is not None:
        if ledger.inside_git_checkout(out) or not vaultlib.inside(out, vault.root):
            raise SystemExit(f"--out for a private suite must be inside its vault ({vault.root})")
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write(json.dumps(scores, indent=2, sort_keys=True) + "\n")
        return
    Path(out).write_text(json.dumps(scores, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
