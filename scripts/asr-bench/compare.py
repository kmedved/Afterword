#!/usr/bin/env python3
"""Paired cluster-bootstrap comparisons between ledger runs, and the adoption gate.

    python3 -I scripts/asr-bench/compare.py --incumbent RUN --challenger RUN [--challenger RUN ...]
        [--metric corpus|cluster] [--draws 10000] [--seed N] [--min-clusters 20] [--json OUT]
    python3 -I scripts/asr-bench/compare.py --denoise-pair ENGINE --suite SUITE      # LocalVQE off vs on
    python3 -I scripts/asr-bench/compare.py gate --incumbent ENGINE --challenger ENGINE --noisy SUITE[,SUITE]
        --clean SUITE --silence SUITE [--device MODEL]

RUN is a run id, a run directory, or ENGINE@SUITE (that engine's latest finished accuracy run on the suite without LocalVQE;
ENGINE+denoise@SUITE for with; ENGINE is the canonical name, e.g. cohere:cohere-2.0, or the --engine argument
used). Runs must have scored the same clips of the same suite (suite, corpus and selection SHA-256), under both
normalizers with identical versions. Each pair of engines is compared only on the clips both were eligible for
(an engine is never scored on references its own model family produced), and only on clips with reference words.

Every comparison is reported per reference provenance and per normalizer, under both metrics: the verdict metric
(--metric; default mean per-cluster WER for meeting and long-form suites, corpus WER otherwise) and the other one
for context. The combined verdict is a win only if it holds under both normalizers. Several challengers against
one incumbent are Holm-corrected.

The gate pools the noisy suites' clusters (one provenance only) and compares mean per-cluster WER there, compares
corpus WER on the clean suite (every provenance group must pass), counts silence clips with text, and takes p95
from the challenger's latest push-to-talk latency run on this Mac model (or --device): timing-valid, dictation
path, clips of at most 30 s. It passes only if every check passes under both normalizers; exit 0 = pass, 1 = fail.
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, stats  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402
from asrbench.util import LEDGER  # noqa: E402

METRIC_NAMES = {"cluster": "mean per-cluster WER", "corpus": "corpus WER"}


def finished_accuracy_runs(runs, engine, suite):
    """`engine`'s accuracy runs on `suite` whose app exited cleanly: a crashed one counts its missing clips as errors."""
    return [r for r in runs if r["mode"] == "accuracy" and r.get("app_exit", 0) == 0
            and engine in (r["canonical_engine"], r["engine_arg"])
            and suite in (r["suite_id"], r["suite_id"].rsplit("-v", 1)[0])]


def load_run(ledger_root, ref, runs=None):
    """A run by id, directory, or ENGINE@SUITE (that engine's latest accuracy run on the suite)."""
    runs = runs if runs is not None else ledger.list_runs(ledger_root)
    if "@" in ref:
        engine, suite = ref.split("@", 1)
        denoise = engine.endswith("+denoise")
        engine = engine[:-len("+denoise")] if denoise else engine
        candidates = [r for r in finished_accuracy_runs(runs, engine, suite) if bool(r.get("denoise")) == denoise]
    elif Path(ref).is_dir():
        candidates = [dict(json.loads((Path(ref) / "run.json").read_text()), _dir=str(Path(ref)))]
    else:
        candidates = [r for r in runs if r["run_id"] == ref]
    if not candidates:
        raise SystemExit(f"no run matches {ref!r} in {ledger_root}")
    run = dict(candidates[-1])
    run["_scores"] = json.loads((Path(run["_dir"]) / "scores.json").read_text())
    return run


def apply_retention_to_run_dirs(refs):
    """A run named by its directory inside a bench vault gets that vault's retention first; a run retention
    deleted (an excerpt it used is gone) is refused."""
    for ref in refs:
        if ref and "@" not in ref and Path(ref).is_dir() and vaultlib.vault_root_for(ref) is not None:
            vaultlib.prune_for_path(ref)
            if not (Path(ref) / "run.json").exists():
                raise SystemExit(f"run {ref} was deleted by retention (an excerpt it used is gone)")


def default_metric(run):
    """Mean per-cluster WER for meetings and long-form recordings (each meeting weighs the same), corpus WER else."""
    return "cluster" if run.get("suite_kind") in ("meeting", "long-form") else "corpus"


def check_comparable(incumbent, challengers):
    """Same suite, corpus and clip selection; both normalizers present with identical versions."""
    base = incumbent["_scores"]
    for other in challengers:
        scores = other["_scores"]
        for field in ("suite_sha256", "corpus_sha256", "selection_sha256"):
            if scores.get(field) != base.get(field):
                raise SystemExit(f"run {other['run_id']} and run {incumbent['run_id']} differ in {field}: "
                                 "they didn't score the same clips")
    try:
        stats.check_normalizers([base] + [o["_scores"] for o in challengers])
    except stats.ComparisonError as error:
        raise SystemExit(f"can't compare: {error}") from None


def compare(incumbent, challengers, metric, draws=stats.DRAWS, seed=stats.SEED, min_clusters=stats.MIN_CLUSTERS):
    """{provenance: {normalizer: {run_id: bootstrap (+ "secondary")}, "combined": {run_id: verdict}}}.

    The verdict uses `metric`; each result also carries the other metric under "secondary" (not used for verdicts)."""
    check_comparable(incumbent, challengers)
    base = incumbent["_scores"]
    other_metric = "corpus" if metric == "cluster" else "cluster"
    out = {}
    for provenance in base["groups"]:
        present = [o for o in challengers if provenance in o["_scores"]["groups"]]
        by_id = {o["run_id"]: o for o in present}
        if not present:
            continue
        out[provenance] = {}
        for norm in stats.REQUIRED_NORMALIZERS:
            pairs = {o["run_id"]: stats.paired_counts(base, o["_scores"], norm, provenance) for o in present}
            results = stats.compare_many(pairs, metric, draws, seed, min_clusters)
            for run_id, (inc, chal) in pairs.items():
                secondary = stats.paired_bootstrap(inc, chal, other_metric, draws, seed, min_clusters)
                results[run_id]["secondary"] = {k: secondary[k] for k in (
                    "metric", "incumbent_wer", "challenger_wer", "delta_pp", "ci95_pp", "clusters")}
                results[run_id]["shared_clips"] = len(stats.shared_clips(base, by_id[run_id]["_scores"], provenance))
            out[provenance][norm] = results
        out[provenance]["combined"] = {
            o["run_id"]: stats.combine_normalizers({n: out[provenance][n][o["run_id"]] for n in stats.REQUIRED_NORMALIZERS})
            for o in present}
    return out


def label(run):
    return f"{run['canonical_engine']}{' +denoise' if run.get('denoise') else ''} ({run['run_id']})"


def print_comparison(incumbent, challengers, result, metric):
    names = {o["run_id"]: label(o) for o in challengers}
    print(f"incumbent {label(incumbent)} on {incumbent['suite_id']}; verdicts by {METRIC_NAMES[metric]}")
    for provenance, block in result.items():
        for norm in stats.REQUIRED_NORMALIZERS:
            for run_id, r in block[norm].items():
                sec = r["secondary"]
                print(f"  [{provenance}] {norm:13s} {names[run_id]} ({r['shared_clips']} shared clips, {r['clusters']} clusters):\n"
                      f"      {METRIC_NAMES[metric]} (verdict): {r['incumbent_wer']} -> {r['challenger_wer']} "
                      f"({r['delta_pp']:+} pp, CI {r.get('ci95_pp')}, p {r.get('p_value')}, Holm {r.get('holm_p', '-')}): "
                      f"{r['verdict']}\n"
                      f"      {METRIC_NAMES[sec['metric']]} (context): {sec['incumbent_wer']} -> {sec['challenger_wer']} "
                      f"({sec['delta_pp']:+} pp, CI {sec['ci95_pp']})")
        for run_id, verdict in block["combined"].items():
            print(f"  [{provenance}] under both normalizers ({METRIC_NAMES[metric]}), {names[run_id]}: {verdict}")


def pooled_counts(pairs, norm):
    """(incumbent, challenger) cluster counts pooled across suites (cluster ids prefixed by suite), each suite's pair
    over its shared eligible clips, for the one provenance they all share."""
    provenances = {p for inc, chal in pairs for p in (*inc["_scores"]["groups"], *chal["_scores"]["groups"])}
    if len(provenances) != 1:
        raise SystemExit(f"noisy suites mix reference provenances {sorted(provenances)}; gate them separately")
    provenance = provenances.pop()
    inc, chal = {}, {}
    for a, b in pairs:
        a_counts, b_counts = stats.paired_counts(a["_scores"], b["_scores"], norm, provenance)
        inc.update({f"{a['suite_id']}/{c}": v for c, v in a_counts.items()})
        chal.update({f"{b['suite_id']}/{c}": v for c, v in b_counts.items()})
    return inc, chal


def single(values, flag):
    if len(values) != 1:
        raise SystemExit(f"gate takes exactly one {flag}")
    return values[0]


def latest_ptt_run(runs, engine, device):
    ptt = [r for r in runs if ledger.is_ptt_latency_run(r) and r["device"]["model"] == device
           and engine in (r["canonical_engine"], r["engine_arg"])]
    return ptt[-1] if ptt else None


def gate(args, runs):
    """The adoption gate, evaluated under both normalizers; it passes only if it passes under both."""
    incumbent, challenger = single([args.incumbent] if args.incumbent else [], "--incumbent"), single(args.challenger, "--challenger")
    if not (args.noisy and args.clean and args.silence):
        raise SystemExit("gate needs --noisy, --clean and --silence")

    def latest(engine, suite):
        return load_run(args.ledger, f"{engine}@{suite}", runs)

    noisy_pairs = [(latest(incumbent, s), latest(challenger, s)) for s in args.noisy.split(",")]
    clean_pair = (latest(incumbent, args.clean), latest(challenger, args.clean))
    for a, b in noisy_pairs + [clean_pair]:
        check_comparable(a, [b])
    silence = (latest(challenger, args.silence)["_scores"].get("nonspeech") or {}).get("silence") or {}
    silence_text = silence.get("clips_with_text") if silence.get("clips") else None
    device = args.device or ledger.device()["model"]
    ptt = latest_ptt_run(runs, challenger, device)
    p95 = (json.loads((Path(ptt["_dir"]) / "scores.json").read_text()).get("timing") or {}).get("p95_ms") if ptt else None
    results = {}
    for norm in stats.REQUIRED_NORMALIZERS:
        inc, chal = pooled_counts(noisy_pairs, norm)
        noisy = stats.paired_bootstrap(inc, chal, "cluster", args.draws, args.seed, args.min_clusters)
        clean_by_group = {}
        for provenance in clean_pair[0]["_scores"]["groups"]:
            a, b = stats.paired_counts(clean_pair[0]["_scores"], clean_pair[1]["_scores"], norm, provenance)
            clean_by_group[provenance] = stats.paired_bootstrap(a, b, "corpus", args.draws, args.seed, args.min_clusters)
        worst = max(clean_by_group, key=lambda g: clean_by_group[g]["delta_pp"]) if clean_by_group else None
        results[norm] = stats.adoption_gate(noisy, clean_by_group.get(worst), silence_text, p95)
        results[norm]["noisy_metric"] = METRIC_NAMES["cluster"]
        results[norm]["clean_metric"] = METRIC_NAMES["corpus"]
        results[norm]["clean_by_provenance"] = {g: r["delta_pp"] for g, r in clean_by_group.items()}
    passed = all(r["pass"] for r in results.values())
    report = {"pass": passed, "incumbent": incumbent, "challenger": challenger, "device": device,
              "ptt_latency_run": ptt["run_id"] if ptt else None,
              "runs": {"noisy": [[a["run_id"], b["run_id"]] for a, b in noisy_pairs],
                       "clean": [clean_pair[0]["run_id"], clean_pair[1]["run_id"]]},
              "per_normalizer": results}
    print(json.dumps(report, indent=2))
    if args.json:
        Path(args.json).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    sys.exit(0 if passed else 1)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", nargs="?", choices=("compare", "gate"), default="compare")
    parser.add_argument("--ledger", default=str(LEDGER))
    parser.add_argument("--incumbent")
    parser.add_argument("--challenger", action="append", default=[])
    parser.add_argument("--denoise-pair")
    parser.add_argument("--suite")
    parser.add_argument("--metric", choices=("corpus", "cluster"))
    parser.add_argument("--draws", type=int, default=stats.DRAWS)
    parser.add_argument("--seed", type=int, default=stats.SEED)
    parser.add_argument("--min-clusters", type=int, default=stats.MIN_CLUSTERS)
    parser.add_argument("--noisy")
    parser.add_argument("--clean")
    parser.add_argument("--silence")
    parser.add_argument("--device")
    parser.add_argument("--json")
    args = parser.parse_args(argv)
    try:
        vaultlib.prune_if_vault_ledger(args.ledger)
        apply_retention_to_run_dirs([args.incumbent, *args.challenger])
    except vaultlib.VaultError as error:
        raise SystemExit(f"refusing to compare private runs without retention ({error})")
    runs = ledger.list_runs(args.ledger)
    if args.command == "gate":
        gate(args, runs)
        return
    if args.denoise_pair:
        pair = finished_accuracy_runs(runs, args.denoise_pair, args.suite)
        off = [r for r in pair if not r.get("denoise")]
        on = [r for r in pair if r.get("denoise") and off and r["selection_sha256"] == off[-1]["selection_sha256"]
              and r["bench_path"] == off[-1]["bench_path"] and bool(r.get("diarize")) == bool(off[-1].get("diarize"))]
        if not off or not on:
            raise SystemExit("need runs of that engine on that suite with and without --denoise over the same clips")
        incumbent, challengers = load_run(args.ledger, off[-1]["run_id"], runs), [load_run(args.ledger, on[-1]["run_id"], runs)]
    else:
        if not args.incumbent or not args.challenger:
            raise SystemExit("--incumbent and --challenger (or --denoise-pair) are required")
        incumbent = load_run(args.ledger, args.incumbent, runs)
        challengers = [load_run(args.ledger, c, runs) for c in args.challenger]
    metric = args.metric or default_metric(incumbent)
    result = compare(incumbent, challengers, metric, args.draws, args.seed, args.min_clusters)
    print_comparison(incumbent, challengers, result, metric)
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
