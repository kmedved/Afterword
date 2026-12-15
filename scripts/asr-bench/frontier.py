#!/usr/bin/env python3
"""Accuracy-vs-speed Pareto frontiers from the ledger, written to a versioned frontier.json.

    python3 -I scripts/asr-bench/frontier.py [--ledger DIR] [--out FILE] [--markdown FILE] [--include-private]
        [--draws 10000] [--seed N] [--min-clusters 20]

A configuration is (engine, variant, weights SHA-256, LocalVQE model SHA-256 or off). Its accuracy on a suite is
its latest accuracy run there. Accuracy runs are compared only when they scored the same suite version and clips
(identical suite, corpus and selection SHA-256) under both normalizers with identical versions; per suite, the
group holding the most configurations is used, its hashes are reported, and the others are listed as left out.

Its speed on a device class (Mac model) is its latest timing-valid latency run on that Mac with the same
configuration, over one shared workload (suite SHA-256, clip selection and bench path; per device, the workload
the most configurations were timed on). Dictation suites use push-to-talk p95 ms, which comes only from runs on
the dictation path over clips of at most 30 s; meeting and long-form suites use minutes of processing per hour of
audio on the recording path.

One configuration dominates another when, under both normalizers with enough clusters (stats.MIN_CLUSTERS):
- it is significantly better under both and no slower (speeds within 100 ms push-to-talk p95 or 1 min/h are a
  speed tie), or
- it is statistically tied under both and faster.
A `too small to rank` comparison, or one where the normalizers disagree (`mixed`, including better-or-tie and
worse-or-tie), never dominates: a faster configuration can't eliminate one that may be more accurate. The frontier
is every configuration nothing dominates; ties are listed per point.

Private suites are left out of the JSON and the Markdown (including the list of untimed configurations) unless
--include-private, which refuses to write inside a git checkout. --markdown rewrites the block between
`<!-- BENCH:FRONTIER -->` and `<!-- /BENCH:FRONTIER -->` in that file (refusing if the markers are missing).
Nothing here generates Swift sources.
"""

import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, stats  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402
from asrbench.util import LEDGER, atomic_write_text, canonical_json  # noqa: E402

SCHEMA = "afterword.asr-bench.frontier/1"
SPEED_TIE = {"ptt_p95_ms": 100.0, "minutes_per_hour": 1.0}
BEGIN, END = "<!-- BENCH:FRONTIER -->", "<!-- /BENCH:FRONTIER -->"
MEETING_KINDS = ("meeting", "long-form")
FLIP = {"better": "worse", "worse": "better", "tie": "tie", "mixed": "mixed", "too small to rank": "too small to rank"}


def config_key(run):
    """The configuration's full identity: engine, variant, weights SHA-256, and LocalVQE (model SHA-256) or off."""
    denoise = run.get("denoise")
    if isinstance(denoise, dict):
        denoise = denoise.get("model_sha256") or canonical_json(denoise)
    return (run["engine_id"], run.get("variant"), run.get("weights_sha256"), denoise or None)


def config_id(run):
    return canonical_json(list(config_key(run)))


def config_name(run):
    weights = run.get("weights_sha256") or "?"
    return f"{run['canonical_engine']}{' +LocalVQE' if run.get('denoise') else ''} @{weights[:10]}"


def is_public(run):
    return run.get("privacy_tier") == "public"


def speed_relation(a, b, tie):
    """'faster' / 'slower' / 'tie' for a against b."""
    if a < b - tie:
        return "faster"
    if a > b + tie:
        return "slower"
    return "tie"


def accuracy_relation(a, b, provenance, metric, draws, seed, min_clusters):
    """a's accuracy against b's, paired on their shared clips: 'better' / 'worse' / 'tie' only when both
    normalizers agree with enough clusters, else 'too small to rank' or 'mixed'."""
    verdicts = set()
    for norm in stats.REQUIRED_NORMALIZERS:
        inc, chal = stats.paired_counts(b, a, norm, provenance)
        verdicts.add(stats.paired_bootstrap(inc, chal, metric, draws, seed, min_clusters)["verdict"])
    if "too small to rank" in verdicts:
        return "too small to rank"
    return verdicts.pop() if len(verdicts) == 1 else "mixed"


def dominates(acc, speed):
    """Whether b dominates a, given b's accuracy relation and speed relation to a."""
    return (acc == "better" and speed in ("faster", "tie")) or (acc == "tie" and speed == "faster")


def pareto(points, relation, speed_tie):
    """Marks each point's dominators and ties. Points carry a unique "id"; `relation(a, b)` is a's accuracy
    relation to b."""
    for a in points:
        a["dominated_by"], a["ties"] = [], []
    for a in points:
        for b in points:
            if a is b:
                continue
            speed = speed_relation(b["latency"], a["latency"], speed_tie)
            if speed == "slower":
                continue
            acc = relation(b, a)
            if dominates(acc, speed):
                a["dominated_by"].append(b["config"])
            elif acc == "tie" and speed == "tie":
                a["ties"].append(b["config"])
    for a in points:
        a["on_frontier"] = not a["dominated_by"]
    return [p["config"] for p in sorted(points, key=lambda p: p["latency"]) if p["on_frontier"]]


def _latest_group(groups):
    """The group with the most configurations (then the most recent run)."""
    return max(groups, key=lambda k: (len(groups[k]), max(r["created"] for r in groups[k].values())))


def timing_candidates(runs, privacy_tier, suite_sha256):
    """Latency runs that may time a suite: the same privacy tier (a public frontier never uses private timing, nor
    the other way round), and for a private suite only timing on that same suite version."""
    out = [r for r in runs if r.get("privacy_tier") == privacy_tier]
    if privacy_tier != "public":
        out = [r for r in out if r.get("suite_sha256") == suite_sha256]
    return out


def build(runs, load_scores, draws=stats.DRAWS, seed=stats.SEED, min_clusters=stats.MIN_CLUSTERS, include_private=False):
    visible = [r for r in runs if include_private or is_public(r)]
    accuracy = [r for r in visible if r["mode"] == "accuracy" and r.get("app_exit", 0) == 0]
    latency = [r for r in visible if r["mode"] == "latency" and r.get("timing_valid")]
    devices = sorted({r["device"]["model"] for r in latency})
    chips = {r["device"]["model"]: r["device"].get("chip") for r in latency}
    frontiers, timed = [], set()
    for suite_id in sorted({r["suite_id"] for r in accuracy}):
        left_out, groups = [], {}
        for run in (r for r in accuracy if r["suite_id"] == suite_id):
            norms = load_scores(run).get("normalizers") or {}
            if any(n not in norms for n in stats.REQUIRED_NORMALIZERS):
                left_out.append({"config": config_name(run), "run": run["run_id"], "why": "not scored under both normalizers"})
                continue
            key = (run["suite_sha256"], run.get("corpus_sha256"), run["selection_sha256"], canonical_json(norms))
            groups.setdefault(key, {})[config_key(run)] = run  # oldest first, so the latest run per config wins
        if not groups:
            continue
        chosen_key = _latest_group(groups)
        chosen = groups[chosen_key]
        left_out += [{"config": config_name(r), "run": r["run_id"],
                      "why": "scored another suite version, clip selection or normalizer version"}
                     for key, group in groups.items() if key != chosen_key for cfg, r in group.items() if cfg not in chosen]
        kind = next(iter(chosen.values())).get("suite_kind")
        axis = "minutes_per_hour" if kind in MEETING_KINDS else "ptt_p95_ms"
        metric = "cluster" if kind in MEETING_KINDS else "corpus"
        scores = {cfg: load_scores(run) for cfg, run in chosen.items()}
        first = next(iter(scores.values()))
        normalizer_versions = {n: first["normalizers"][n] for n in stats.REQUIRED_NORMALIZERS}
        if axis == "ptt_p95_ms":
            candidates = [r for r in latency if ledger.is_ptt_latency_run(r)]
        else:
            candidates = [r for r in latency if r.get("bench_path") == "recording"]
        candidates = timing_candidates(candidates, next(iter(chosen.values())).get("privacy_tier"), chosen_key[0])
        for device in devices:
            workloads = {}
            for run in candidates:
                if run["device"]["model"] != device or config_key(run) not in chosen:
                    continue
                value = (load_scores(run).get("timing") or {}).get("p95_ms" if axis == "ptt_p95_ms" else "minutes_per_hour")
                if value is None:
                    continue
                workload = (run["suite_id"], run["suite_sha256"], run["selection_sha256"], run["bench_path"])
                workloads.setdefault(workload, {})[config_key(run)] = (run, value)
            workload = _latest_group({k: {c: r for c, (r, _) in v.items()} for k, v in workloads.items()}) if workloads else None
            timings = workloads.get(workload, {})
            timed.update(timings)
            for provenance in sorted({p for s in scores.values() for p in s["groups"]}):
                points, unmatched = [], []
                for cfg, run in sorted(chosen.items(), key=lambda kv: config_name(kv[1])):
                    if provenance not in scores[cfg]["groups"]:
                        continue
                    if cfg not in timings:
                        why = (f"no timing-valid {axis} latency run on {device}" if not workload
                               else f"not timed on {device}'s shared workload")
                        unmatched.append({"config": config_name(run), "why": why})
                        continue
                    timed_run, value = timings[cfg]
                    group = scores[cfg]["groups"][provenance]
                    overall = {n: group[n]["overall"] for n in stats.REQUIRED_NORMALIZERS}
                    points.append({
                        "id": config_id(run), "config": config_name(run), "engine_id": run["engine_id"],
                        "canonical_engine": run["canonical_engine"], "variant": run.get("variant"),
                        "weights_sha256": run.get("weights_sha256"), "denoise": config_key(run)[3],
                        "accuracy_run": run["run_id"], "latency_run": timed_run["run_id"],
                        "wer": {n: o["mean_cluster_wer" if metric == "cluster" else "wer"] for n, o in overall.items()},
                        "wer_other_metric": {n: o["wer" if metric == "cluster" else "mean_cluster_wer"] for n, o in overall.items()},
                        "clusters": overall[stats.REQUIRED_NORMALIZERS[0]]["clusters"], "latency": value, "_cfg": cfg})
                if not points:
                    continue  # nothing timed on this device's axis; accuracy_without_timing lists them
                seen, cache = set(), {}

                def relation(a, b):
                    if (b["id"], a["id"]) in cache:
                        return FLIP[cache[(b["id"], a["id"])]]
                    rel = accuracy_relation(scores[a["_cfg"]], scores[b["_cfg"]], provenance, metric, draws, seed, min_clusters)
                    cache[(a["id"], b["id"])] = rel
                    seen.add(rel)
                    return rel
                front = pareto(points, relation, SPEED_TIE[axis])
                for p in points:
                    p.pop("_cfg")
                frontiers.append({
                    "device_model": device, "chip": chips.get(device), "suite_id": suite_id,
                    "suite_sha256": chosen_key[0], "corpus_sha256": chosen_key[1], "selection_sha256": chosen_key[2],
                    "clips": first["clips_selected"], "provenance": provenance, "normalizers": normalizer_versions,
                    "wer_metric": "mean per-cluster WER" if metric == "cluster" else "corpus WER",
                    "other_wer_metric": "corpus WER" if metric == "cluster" else "mean per-cluster WER",
                    "latency_axis": axis, "speed_tie": SPEED_TIE[axis],
                    "latency_workload": dict(zip(("suite_id", "suite_sha256", "selection_sha256", "bench_path"), workload))
                    if workload else None,
                    "unranked_pairs": "too small to rank" in seen,
                    "frontier": front, "points": sorted(points, key=lambda p: p["latency"]), "unmatched": unmatched,
                    "left_out": left_out})
    untimed = sorted({f"{config_name(r)} @ {r['suite_id']}" for r in accuracy if config_key(r) not in timed})
    return {"schema": SCHEMA, "generated": ledger.utc_now(), "includes_private_suites": include_private,
            "accuracy_without_timing": untimed,
            "note": None if devices else "no timing-valid latency runs in the ledger yet, so no frontier",
            "rules": {"speed_tie": SPEED_TIE, "draws": draws, "seed": seed, "min_clusters": min_clusters,
                      "ptt_max_clip_s": ledger.PTT_MAX_CLIP_S,
                      "dominance": "significantly better under both normalizers and no slower, or tied under both "
                                   "and faster; too-small-to-rank or mixed comparisons never dominate"},
            "devices": devices, "frontiers": frontiers}


def render_markdown(doc):
    lines = [f"Generated {doc['generated']} by `scripts/asr-bench/frontier.py` (schema `{doc['schema']}`).", ""]
    if not doc["frontiers"]:
        lines.append("No frontier yet: needs accuracy runs plus timing-valid latency runs for the same configurations.")
    if doc.get("accuracy_without_timing"):
        lines += ["", "Accuracy runs with no timing-valid latency run: " + ", ".join(doc["accuracy_without_timing"]) + "."]
    for f in doc["frontiers"]:
        unit = "p95 ms (push-to-talk)" if f["latency_axis"] == "ptt_p95_ms" else "min per hour of audio"
        ranked = "some pairs too small to rank (they never dominate)" if f["unranked_pairs"] else "ranked by bootstrap"
        lines += [f"**{f['suite_id']}** (suite `{f['suite_sha256'][:12]}`, {f['provenance']} references, {f['clips']} clips) "
                  f"on {f['device_model']}{' ' + f['chip'] if f.get('chip') else ''}: {f['wer_metric']} vs {unit}; {ranked}.", "",
                  "| Configuration | " + " | ".join(f"WER {n}" for n in f["normalizers"]) + f" | {unit} | Frontier | Ties |",
                  "|---|" + "---:|" * len(f["normalizers"]) + "---:|---|---|"]
        for p in f["points"]:
            lines.append(f"| {p['config']} | " + " | ".join(f"{p['wer'][n]}%" for n in f["normalizers"])
                         + f" | {p['latency']} | {'yes' if p['on_frontier'] else 'no'} | {', '.join(p['ties']) or '-'} |")
        for u in f["unmatched"]:
            lines.append(f"| {u['config']} | " + " | ".join("-" for _ in f["normalizers"]) + f" | - | {u['why']} | - |")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def rewrite_block(text, block):
    start, end = text.find(BEGIN), text.find(END)
    if start < 0 or end < start:
        raise ValueError(f"missing {BEGIN} ... {END} markers")
    return text[:start + len(BEGIN)] + "\n" + block + text[end:]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ledger", default=str(LEDGER))
    parser.add_argument("--out")
    parser.add_argument("--markdown")
    parser.add_argument("--include-private", action="store_true")
    parser.add_argument("--draws", type=int, default=stats.DRAWS)
    parser.add_argument("--seed", type=int, default=stats.SEED)
    parser.add_argument("--min-clusters", type=int, default=stats.MIN_CLUSTERS)
    args = parser.parse_args()
    out = Path(args.out or Path(args.ledger) / "frontier.json")
    vault_root = vaultlib.vault_root_for(args.ledger)
    for target in filter(None, (out, args.markdown)):
        if args.include_private and ledger.inside_git_checkout(target):
            raise SystemExit(f"--include-private won't write private-suite numbers inside a git checkout ({target})")
        if vault_root is not None and Path(os.path.realpath(target)).parent != Path(os.path.realpath(args.ledger)):
            # Retention removes everything directly in the vault's ledger folder when its runs go.
            raise SystemExit(f"a bench vault's frontier stays in its ledger folder ({args.ledger}): {target}")
    try:
        vaultlib.prune_if_vault_ledger(args.ledger)
    except vaultlib.VaultError as error:
        raise SystemExit(f"refusing to read private runs without retention ({error})")
    runs = ledger.list_runs(args.ledger)

    def load_scores(run):
        return json.loads((Path(run["_dir"]) / "scores.json").read_text())

    doc = build(runs, load_scores, args.draws, args.seed, args.min_clusters, include_private=args.include_private)
    atomic_write_text(out, json.dumps(doc, indent=2, sort_keys=True) + "\n")
    if vault_root is not None:
        os.chmod(out, 0o600)
    print(f"{len(doc['frontiers'])} frontiers over {len(doc['devices'])} device classes -> {out}")
    if doc["note"]:
        print(f"  {doc['note']}; untimed: {', '.join(doc['accuracy_without_timing'])}")
    for f in doc["frontiers"]:
        print(f"  {f['suite_id']} [{f['provenance']}] on {f['device_model']}: {', '.join(f['frontier']) or '(no points)'}")
    if args.markdown:
        path = Path(args.markdown)
        atomic_write_text(path, rewrite_block(path.read_text(), render_markdown(doc)))
        print(f"rewrote the {BEGIN} block in {path}")


if __name__ == "__main__":
    main()
