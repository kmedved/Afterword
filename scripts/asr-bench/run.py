#!/usr/bin/env python3
"""Runs engines over a suite through the Mac app and records each run in the append-only ledger.

    python3 -I scripts/asr-bench/run.py --app APP --suite SUITE --engine cohere-2b --engine parakeet
        [--mode accuracy|latency] [--bench-path auto|dictation|recording] [--limit-clusters N | --clip-ids a,b]
        [--denoise] [--diarize] [--repeats N] [--require-idle] [--force] [--cohere-models-root DIR]
        [--ledger DIR] [--normalizers keyboard-bench,whisper-en] [--no-meeteval] [--label TEXT]

APP is a Debug Afterword-Mac binary built with SWIFT_OPTIMIZATION_LEVEL=-O (the verifiers only exist in Debug
builds; see docs/ASR_BENCH.md). SUITE is a suite folder or id (~/Library/Caches/afterword-bench/suites). Engines are
anything `--bench-engine` takes: catalog preset IDs (fluid-speech-pro, cohere-2.0, large-v3-v20240930_turbo,
parakeet:parakeet-tdt-v3, ...), apple-speech, or the shorthands cohere-nano / cohere-2b / parakeet.

A private suite built by vault.py (the private gold set) gets retention first: vault.py's prune runs before the
suite loads, and the run refuses to start if the library can't be read. Its runs go to the vault's own ledger
(<vault>/ledger, so a deletion can reach them), its scratch files and whisper-en text cache stay inside the vault,
and its audio hashes skip the shared cache.

Accuracy runs are cached by (engine, variant, weights SHA-256, suite and corpus SHA-256, clip selection,
normalizer versions, bench path, and the LocalVQE / speaker-identification settings and model SHA-256): an
unchanged combination is reported from the ledger instead of re-run (--force re-runs; do that after changing
engine code, which the key can't see). Latency runs are never cached.

The default bench path is recording for meeting and long-form suites; otherwise dictation for latency runs (push-
to-talk timing comes only from the dictation path on clips of at most 30 s) and auto for accuracy runs. --denoise
and --diarize need the recording path. The suite's audio is checked against its SHA-256s before every run (a
size/mtime cache keeps that quick), and the ledger may not be inside a git checkout.
"""

import argparse
import contextlib
import json
import shutil
import subprocess
import sys
import tempfile
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, scoring, textnorm  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402
from asrbench.suite import AudioHashCache, Suite, selection_sha256  # noqa: E402
from asrbench.util import CACHE, LEDGER, REPO, SUITES, read_jsonl, sha256_file, sha256_text  # noqa: E402

HERE = Path(__file__).resolve().parent


def suite_candidates(name):
    vault_suites = vaultlib.default_vault_root() / "suites"
    return (Path(name), SUITES / name, SUITES / f"{name}-v1", vault_suites / name, vault_suites / f"{name}-v1")


def private_vault(suite):
    """The Vault behind a private vault-built suite, else None."""
    if suite.meta.get("privacy_tier") == "private" and suite.meta.get("vault"):
        return vaultlib.Vault(vaultlib.vault_for_suite(suite.folder))
    return None


def ledger_for(suite, requested):
    """(ledger path, Vault or None): a private vault suite's runs go to the vault's ledger, nowhere else, and a
    public suite's runs never go into a vault (its frontier and timing would mix with private runs)."""
    vault = private_vault(suite)
    if vault is None:
        target = requested or str(LEDGER)
        if vaultlib.vault_root_for(target) is not None:
            raise SystemExit("a public suite's runs may not go into a bench vault's ledger; use the hub ledger")
        return target, None
    if requested and Path(requested).resolve() != vault.ledger_dir.resolve():
        raise SystemExit("a private vault suite's runs stay in the vault's ledger (so deletions reach them); "
                         f"drop --ledger or pass {vault.ledger_dir}")
    return str(vault.ledger_dir), vault


def resolve_suite(name, verify_audio=False):
    for candidate in suite_candidates(name):
        if (candidate / "suite.json").exists():
            try:
                meta = json.loads((candidate / "suite.json").read_text(encoding="utf-8"))
            except ValueError:
                meta = {}
            private = meta.get("privacy_tier") == "private"
            if private and meta.get("vault"):
                try:
                    vaultlib.prune_before_run(candidate)
                except vaultlib.VaultError as error:
                    raise SystemExit(f"private suite {name}: refusing to run without retention ({error})")
                if not (candidate / "suite.json").exists():
                    raise SystemExit(f"private suite {name}: nothing left after retention")
            # Private audio hashes stay out of the shared cache (they'd outlive a deletion there).
            cache = AudioHashCache(CACHE / "cache" / "audio-sha256.json") if verify_audio and not private else None
            return Suite.load(candidate, verify_audio=verify_audio, hash_cache=cache)
    raise SystemExit(f"no suite at {name} (looked in {SUITES} and the bench vault)")


def default_bench_path(suite, mode):
    if suite.meta.get("kind") in ("meeting", "long-form"):
        return "recording"
    return "dictation" if mode == "latency" else "auto"


def check_options(bench_path, denoise, diarize, ledger_path):
    """Refuses combinations that would record something that didn't happen, or results inside the repo."""
    if (denoise or diarize) and bench_path != "recording":
        raise SystemExit("--denoise and --diarize run only on the recording path (--bench-path recording)")
    if ledger.inside_git_checkout(ledger_path):
        raise SystemExit(f"--ledger {ledger_path} is inside a git checkout; bench results must stay out of the repo")


def stage_identity(described, stage, hasher):
    """None when the stage is off, else its settings plus the SHA-256 of its model folder."""
    info = described.get(stage)
    if not info:
        return None
    return dict(info, model_sha256=hasher.digest(info.get("model_dir")))


def select(suite, limit_clusters=None, clip_ids=None):
    if clip_ids:
        missing = [c for c in clip_ids if c not in suite.by_id]
        if missing:
            raise SystemExit(f"clips not in {suite.suite_id}: {missing[:5]}")
        return list(clip_ids)
    ids = [row["id"] for row in suite.rows]
    if limit_clusters:
        keep = sorted({row["cluster_id"] for row in suite.rows})[:limit_clusters]
        ids = [row["id"] for row in suite.rows if row["cluster_id"] in keep]
    return ids


def app_command(args, engine, manifest, out, bench_path):
    # --seed-demo: the app opens its demo library, never the real one. The bench reads installed models either way.
    cmd = [args.app, "--seed-demo", "-ApplePersistenceIgnoreState", "YES", "--verify-asr-bench", str(manifest),
           "--bench-engine", engine, "--json-out", str(out)]
    if bench_path != "auto":
        cmd += ["--bench-path", bench_path]
    if args.cohere_models_root:
        cmd += ["--cohere-models-root", args.cohere_models_root]
    if args.denoise:
        cmd.append("--bench-denoise")
    if args.diarize:
        cmd.append("--bench-diarize")
    if args.repeats > 1:
        cmd += ["--bench-repeats", str(args.repeats)]
    if getattr(args, "scratch_dir", None):
        # Private suites: the app warms up on synthetic audio and writes denoised audio only under this folder.
        cmd += ["--bench-scratch-dir", str(args.scratch_dir)]
    return cmd


def record_run(vault, ledger_dir, run, rows, scores, app_log):
    """Writes a ledger run (with `scores` None, just its rows; see ledger.write_run). A private run is written under
    the vault lock and only if every excerpt it used still exists (one deleted mid-run discards the run: retention
    already removed everything else derived from it). Returns the run folder, or None when discarded."""
    if vault is None:
        return ledger.write_run(ledger_dir, run, rows, scores, app_log)
    with vault.locked():
        existing = {meta["excerpt_id"] for meta in vault.excerpts()}
        if set(run["private_clip_ids"]) - existing:
            return None
        return ledger.write_run(ledger_dir, run, rows, scores, app_log)


def describe(args, engine, scratch, bench_path):
    out = Path(scratch) / f"describe-{engine.replace(':', '_')}.json"
    cmd = app_command(args, engine, "/dev/null", out, bench_path) + ["--bench-describe"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if not out.exists():
        raise RuntimeError(f"{engine}: {proc.stdout.strip()[-500:]}")
    return json.loads(out.read_text())


def summarize(run, scores):
    lines = [f"{run['canonical_engine']} [{run['bench_path']}] on {run['suite_id']} ({scores['clips_selected']} clips): "
             f"run {run['run_id']}"]
    notes = scores.get("provenance_notes") or {}
    for provenance, group in scores["groups"].items():
        parts = []
        for norm, block in group.items():
            o = block["overall"]
            parts.append(f"{norm}: corpus WER {o['wer']}% (S {o['S']} D {o['D']} I {o['I']}), "
                         f"mean per-cluster {o['mean_cluster_wer']}%")
        lines.append(f"  [{provenance}] " + "; ".join(parts))
        if provenance in notes:
            lines.append(f"    NOTE: {notes[provenance]}")
    if scores["failures"]:
        lines.append(f"  failed clips ({len(scores['failures'])}, counted as all deletions): "
                     + ", ".join(f["id"] for f in scores["failures"][:8]))
    if scores.get("excluded"):
        lines.append(f"  excluded: {len(scores['excluded']['ids'])} clips ({scores['excluded']['reason']})")
    timing = scores.get("timing") or {}
    if timing:
        lines.append(f"  timing ({'valid' if run['timing_valid'] else 'NOT valid: ' + '; '.join(run['timing_problems'])}): "
                     f"p50 {timing['p50_ms']} ms, p95 {timing['p95_ms']} ms, {timing['minutes_per_hour']} min/h")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--suite", required=True)
    parser.add_argument("--engine", action="append", required=True)
    parser.add_argument("--mode", choices=("accuracy", "latency"), default="accuracy")
    parser.add_argument("--bench-path", choices=("auto", "dictation", "recording"))
    parser.add_argument("--limit-clusters", type=int)
    parser.add_argument("--clip-ids")
    parser.add_argument("--denoise", action="store_true")
    parser.add_argument("--diarize", action="store_true")
    parser.add_argument("--repeats", type=int)
    parser.add_argument("--require-idle", action="store_true")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--cohere-models-root")
    parser.add_argument("--ledger", help=f"default {LEDGER} (private vault suites: the vault's ledger)")
    parser.add_argument("--normalizers", default=",".join(textnorm.DEFAULT))
    parser.add_argument("--no-meeteval", action="store_true")
    parser.add_argument("--label", default="")
    args = parser.parse_args()
    args.repeats = args.repeats or (11 if args.mode == "latency" else 1)

    suite = resolve_suite(args.suite, verify_audio=True)
    args.ledger, vault = ledger_for(suite, args.ledger)
    selection = select(suite, args.limit_clusters, args.clip_ids.split(",") if args.clip_ids else None)
    selection_hash = selection_sha256(selection)
    bench_path = args.bench_path or default_bench_path(suite, args.mode)
    check_options(bench_path, args.denoise, args.diarize, args.ledger)
    max_clip_s = max((suite.by_id[i]["dur_s"] for i in selection), default=0.0)
    normalizers = textnorm.load([n for n in args.normalizers.split(",") if n],
                                cache_dir=vault.cache_dir / "norm-cache" if vault else None)
    if set(normalizers) != set(textnorm.DEFAULT):
        print(f"note: scoring under {sorted(normalizers)} only; a win needs both {list(textnorm.DEFAULT)}")
    with contextlib.ExitStack() as stack:
        if vault is not None:  # held while in use, so retention never removes it mid-run
            scratch = stack.enter_context(vault.scratch(prefix="run-"))
            args.scratch_dir = scratch / "app"
            args.scratch_dir.mkdir(mode=0o700)
        else:
            work = CACHE / "work" if (CACHE / "work").exists() else None
            scratch = Path(tempfile.mkdtemp(prefix="run-", dir=str(work) if work else None))
            stack.callback(shutil.rmtree, scratch, True)  # the ledger holds the rows now, scored or not
        status = run_engines(args, suite, vault, selection, selection_hash, bench_path, max_clip_s, normalizers,
                             scratch)
    sys.exit(status)


def run_engines(args, suite, vault, selection, selection_hash, bench_path, max_clip_s, normalizers, scratch):
    hasher = ledger.WeightsHasher(args.ledger)
    host = ledger.device()
    git = ledger.git_state(REPO)
    app_sha = sha256_file(args.app)
    bench_sha = sha256_text("".join(f"{p.relative_to(HERE)}\t{sha256_file(p)}\n"
                                    for p in sorted(HERE.rglob("*.py")) if "tests" not in p.parts))
    status = 0
    for engine in args.engine:
        try:
            described = describe(args, engine, scratch, bench_path)
        except RuntimeError as error:
            print(f"SKIP {engine}: {error}")
            status = 1
            continue
        if described.get("installed") is False:
            print(f"SKIP {engine}: not installed (the bench never downloads models)")
            status = 1
            continue
        if vault is not None and not described.get("scratch_dir"):
            print(f"SKIP {engine}: this app build doesn't support --bench-scratch-dir, so private audio could land "
                  "in the system temp folder; rebuild it")
            status = 1
            continue
        weights = hasher.digest(described.get("model_dir")) or (
            f"system:{host['macos_build']}" if described.get("engine_id") == "apple-speech" else None)
        denoise = stage_identity(described, "denoise", hasher) if args.denoise else None
        diarize = stage_identity(described, "diarize", hasher) if args.diarize else None
        if (args.denoise and not denoise) or (args.diarize and not diarize):
            print(f"SKIP {engine}: this app build doesn't describe its LocalVQE / speaker-identification models")
            status = 1
            continue
        key = ledger.accuracy_cache_key(described.get("engine_id"), described.get("variant"), weights, suite.sha256,
                                        selection_hash, [n.version for n in normalizers.values()], bench_path,
                                        denoise, diarize, suite.corpus_sha256)
        if args.mode == "accuracy" and not args.force:
            cached = ledger.find_cached(args.ledger, key)
            if cached:
                scores = json.loads((Path(cached["_dir"]) / "scores.json").read_text())
                print(f"CACHED {engine}: run {cached['run_id']} ({cached['_dir']}, git {cached.get('git_sha', '?')[:10]})")
                print(summarize(cached, scores))
                continue
        pre = ledger.snapshot()
        if args.require_idle:
            problems = ledger.idle_problems(pre)
            if problems:
                print(f"ABORT (--require-idle): {'; '.join(problems)}")
                sys.exit(3)
        manifest = scratch / "manifest.jsonl"
        manifest.write_text("".join(json.dumps({"id": i, "wav": str(suite.audio_path(suite.by_id[i]))}) + "\n"
                                    for i in selection))
        rows_path = scratch / f"rows-{ledger.new_run_id()}.jsonl"
        created = ledger.utc_now()
        proc = subprocess.run(app_command(args, engine, manifest, rows_path, bench_path), capture_output=True, text=True)
        post = ledger.snapshot()
        rows = read_jsonl(rows_path) if rows_path.exists() else []
        meta_path = Path(str(rows_path) + ".meta.json")
        app_meta = json.loads(meta_path.read_text()) if meta_path.exists() else {}
        try:
            scores = scoring.score_run(suite, rows, normalizers, selection, described.get("engine_id"),
                                       latency=args.mode == "latency", meeteval=not args.no_meeteval)
        except Exception as error:  # keep the transcripts, and let the other engines run
            status = 1
            unscored = {
                "run_id": ledger.new_run_id(), "created": created, "label": args.label, "mode": args.mode, "engine_arg": engine,
                "engine_id": described.get("engine_id"), "variant": described.get("variant"), "weights_sha256": weights,
                "bench_path": bench_path, "suite_id": suite.suite_id, "suite_sha256": suite.sha256, "selection": selection,
                "app_exit": proc.returncode, "error": traceback.format_exc(),
            }
            if vault is not None:
                unscored["private_clip_ids"] = list(selection)
            folder = record_run(vault, args.ledger, unscored, rows, None, proc.stdout + proc.stderr)
            print(f"FAILED {engine}: scoring raised {type(error).__name__}: {error}")
            if folder is None:
                print("  excerpts were deleted by retention while this ran; nothing was kept")
                continue
            print(f"  not recorded as a run; its {len(rows)} rows and the full error are in {folder}")
            print(f"  once scoring is fixed: score.py --suite {args.suite} --rows {folder}/rows.jsonl"
                  f" --engine-family {described.get('engine_id')}"
                  + (" --latency" if args.mode == "latency" else "")
                  + (" --clip-ids <its selection, in unscored.json>" if len(selection) < len(suite.rows) else ""))
            continue
        problems = ledger.timing_problems(pre, post, app_meta, failed_clips=len(scores["failures"]))
        if proc.returncode != 0:
            problems.append(f"app exited {proc.returncode}")
        # A stage counts as on only if the app says it ran; otherwise the run is never reused from the cache.
        ran_denoise = denoise if args.denoise and app_meta.get("denoise") else None
        ran_diarize = diarize if args.diarize and app_meta.get("diarize") else None
        stages_confirmed = bool(args.denoise) == bool(ran_denoise) and bool(args.diarize) == bool(ran_diarize)
        run = {
            "schema": ledger.SCHEMA, "run_id": ledger.new_run_id(), "created": created, "label": args.label,
            "mode": args.mode, **git, "bench_scripts_sha256": bench_sha,
            "app_binary": args.app, "app_binary_sha256": app_sha,
            "build_configuration": app_meta.get("build_configuration"), "swift_optimization": app_meta.get("swift_optimization"),
            "app_version": app_meta.get("app_version"),
            "engine_arg": engine, "engine_id": described.get("engine_id"), "variant": described.get("variant"),
            "canonical_engine": described.get("canonical") or engine,
            "backend": app_meta.get("backend") or described.get("backend"),
            "model_dir": described.get("model_dir"), "weights_sha256": weights,
            "bench_path": bench_path, "denoise": ran_denoise, "diarize": ran_diarize, "repeats": args.repeats,
            "max_clip_s": max_clip_s,
            "device": host, "environment": {"pre": pre, "post": post},
            "thermal_app": {"pre": app_meta.get("thermal_pre"), "post": app_meta.get("thermal_post")},
            "timing_valid": not problems, "timing_problems": problems,
            "suite_id": suite.suite_id, "suite_sha256": suite.sha256, "corpus_sha256": suite.corpus_sha256,
            "suite_version": suite.meta.get("version"),
            "suite_kind": suite.meta.get("kind"),
            "privacy_tier": suite.meta.get("privacy_tier"), "selection_sha256": selection_hash,
            "clips_selected": len(selection), "normalizers": scores["normalizers"],
            "accuracy_cache_key": key if args.mode == "accuracy" and stages_confirmed else None,
            "app_exit": proc.returncode, "app_meta": app_meta,
        }
        if vault is not None:
            run["private_clip_ids"] = list(selection)  # retention deletes the run if any of these goes
        folder = record_run(vault, args.ledger, run, rows, scores, proc.stdout + proc.stderr)
        if folder is None:
            print(f"DISCARDED {engine}: excerpts were deleted by retention while this ran; nothing was recorded")
            status = 1
            continue
        print(summarize(run, scores))
        print(f"  ledger: {folder}")
        if proc.returncode != 0:
            status = 1
    return status


if __name__ == "__main__":
    main()
