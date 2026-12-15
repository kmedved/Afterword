#!/usr/bin/env python3
"""Prepares a public corpus as a bench suite (idempotent; downloads are cached and checked).

    ~/Library/Caches/afterword-bench/venv/bin/python -I scripts/asr-bench/corpora/prep.py CORPUS --app APP [--limit N]
    ... prep.py CORPUS --download-only

CORPUS: notsofar | ami | dipco | wildasr | earnings21. Downloads go to ~/Library/Caches/afterword-bench/downloads,
the suite to ~/Library/Caches/afterword-bench/suites/<suite_id>-v1 (or -smoke with --limit). Every clip is
re-encoded to the capture format through the app (`--bench-encode`). A download is refused if it would leave
less than 50 GB free. notsofar, ami and dipco need only the standard library; wildasr and earnings21 need
pyarrow (the bench venv).
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import common  # noqa: E402

CORPORA = ("notsofar", "ami", "dipco", "wildasr", "earnings21")


def runner(name):
    if name == "notsofar":
        import notsofar
        return notsofar.run
    if name == "ami":
        import ami
        return ami.run
    if name == "dipco":
        import dipco
        return dipco.run
    import hfparquet
    return hfparquet.run_wildasr if name == "wildasr" else hfparquet.run_earnings21


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("corpus", choices=CORPORA)
    common.common_args(parser)
    args = parser.parse_args()
    if args.limit:
        common.SUITE_SUFFIX = "-smoke"
    result = runner(args.corpus)(args)
    if result is None:
        common.log(f"{args.corpus}: downloads verified")
        return
    out, meta, jobs, rows = result
    if args.limit:
        meta = dict(meta, suite_id=meta["suite_id"] + common.SUITE_SUFFIX,
                    description=meta["description"] + f" (first {args.limit} only)")
    from asrbench.suite import write_suite
    from asrbench.textnorm import DEFAULT
    from asrbench.util import sha256_file
    meta = dict(meta, normalizers=list(DEFAULT))
    for row in rows:
        row["audio_sha256"] = sha256_file(out / row["audio"])
    written = write_suite(out, meta, rows)
    print(json.dumps({key: written[key] for key in ("suite_id", "clips", "clusters", "hours", "suite_sha256")}))
    common.log(f"{written['suite_id']}: {written['clips']} clips, {written['hours']} h, {common.du_bytes(out) / 1e9:.2f} GB at {out}")


if __name__ == "__main__":
    main()
