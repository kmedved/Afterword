#!/usr/bin/env python3
"""The hub-only private gold set: real recordings marked Use for testing, sampled, drafted, labeled blind, and
fed to the bench as the private suite `private-gold-v1` (docs/ASR_BENCH.md, "Private gold set (P4)").

    python3 -I scripts/asr-bench/vault.py status
    python3 -I scripts/asr-bench/vault.py sample [--per-recording 1] [--excerpt-seconds 180] [--min-active 0.5]
        [--seed N] [--top-up] [--limit N]
    python3 -I scripts/asr-bench/vault.py draft --app APP [--engine E ...] [--optional-engine E ...]
        [--cohere-models-root DIR] [--redraft] [--limit N]
    python3 -I scripts/asr-bench/vault.py label [--reviewer NAME] [--port N] [--open]
    python3 -I scripts/asr-bench/vault.py audit-report [--json FILE]
    python3 -I scripts/asr-bench/vault.py build-suite
    python3 -I scripts/asr-bench/vault.py prune [--quiet] [--force] [--max-delete-share 0.5]
    python3 -I scripts/asr-bench/vault.py adopt-library
    python3 -I scripts/asr-bench/vault.py install-agent [--interval 3600] [--dry-run | --uninstall]

Every command takes --vault DIR (default ~/Library/Application Support/Afterword/BenchVault, or
$AFTERWORD_BENCH_VAULT) and --library-root DIR (default ~/Library/Application Support/Afterword, or
$AFTERWORD_LIBRARY_ROOT; only ever read). Every data command first applies retention (prune) and audit assignment,
and refuses to run when the library can't be read. Output is counts, salted ids and engine names only: never a
title, transcript, recording ID or path inside the library.
"""

import argparse
import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import audit, drafting, labelui, textnorm  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402

AGENT_LABEL = "com.kmedved.afterword.bench-vault-prune"


def counts_line(counts):
    return ", ".join(f"{key} {value}" for key, value in sorted(counts.items()) if value) or "nothing"


def prune_summary(result):
    deleted = sum(result["deleted"].values())
    line = (f"retention: {result['visible']} visible, {result['hidden']} hidden"
            + (f", deleted {deleted} ({counts_line(result['deleted'])})" if deleted else ""))
    if result["runs_deleted"]:
        line += f", {result['runs_deleted']} private bench runs deleted"
    suite = result.get("suite")
    if suite and (suite.get("changed") or suite.get("removed")):
        line += f"; suite now {suite['clips']} clips"
    return line, deleted


def open_vault(args):
    os.umask(0o077)
    try:
        return vaultlib.Vault(args.vault, args.library_root)
    except vaultlib.VaultError as error:
        raise SystemExit(f"vault: {error}")


def housekeeping(vault, quiet=False, stream=None, force=False, max_delete_share=vaultlib.DEFAULT_MAX_DELETE_SHARE):
    """Retention, then audit assignment. Fails closed when the library can't be read, belongs to another root,
    or a pass would delete too much at once."""
    stream = stream or sys.stdout
    try:
        result = vault.prune(force=force, max_delete_share=max_delete_share)
    except vaultlib.VaultError as error:
        raise SystemExit(f"refusing to continue: {error}")
    line, deleted = prune_summary(result)
    if not quiet or deleted:
        print(line, file=stream)
    promoted = vault.assign_audit()
    if promoted and not quiet:
        print(f"audit: {promoted} more excerpts assigned to the from-scratch audit", file=stream)
    return result


def cmd_status(vault, args):
    try:
        library, error = vault.scan(), None
    except vaultlib.VaultError as problem:
        library, error = None, str(problem)
    status = vault.status(library, error)
    if args.json:
        print(json.dumps(status, indent=2, sort_keys=True))
        return
    counts = status["counts"]
    print(f"vault: {status['counts'].get('excerpts', 0)} excerpts, {status['hours']} h; backup excluded: "
          f"{status['backup_excluded']}")
    if error:
        print(f"library: unreadable ({error})")
    else:
        print(f"library: {counts.get('library recordings', 0)} recordings; marked for testing {counts.get('marked recordings', 0)} "
              f"(live with audio here {counts.get('marked live with audio here', 0)}, in Trash {counts.get('marked in Trash', 0)})")
    print(f"excerpts: visible {counts.get('excerpts visible', 0)}, hidden {counts.get('excerpts hidden', 0)}, "
          f"drafted {counts.get('drafted', 0)}")
    print(f"labeled: spans {counts.get('labeled (disagreement-spans)', 0)}, from scratch {counts.get('labeled (from-scratch)', 0)}; "
          f"audit assigned {counts.get('audit assigned', 0)}, done {counts.get('audit done', 0)}")
    print(f"suite {vaultlib.SUITE_DIRNAME}: {status['suite_clips']} clips")
    print(f"pruned so far: {counts_line(status['pruned_total'])}")
    print(f"months: {counts_line(status['months'])}")
    print(f"devices: {counts_line(status['devices'])}; origins: {counts_line(status['origins'])}")


def cmd_sample(vault, args):
    counts = vault.sample(per_recording=args.per_recording, excerpt_s=args.excerpt_seconds, min_active=args.min_active,
                          seed=args.seed, top_up=args.top_up, limit=args.limit, progress=print)
    vault.assign_audit()
    print(f"sample: {counts_line(counts)}")


def cmd_draft(vault, args):
    engines = tuple(args.engine or drafting.DEFAULT_ENGINES)
    optional = () if args.no_optional else tuple(args.optional_engine or drafting.OPTIONAL_ENGINES)
    counts = drafting.draft(vault, args.app, engines, optional, args.cohere_models_root, args.redraft, args.limit)
    print(f"draft: {counts_line(counts)}")


def cmd_label(vault, args):
    app = labelui.LabelApp(vault, reviewer=args.reviewer)

    def ready(url):
        print("Labeling page (this Mac only; Ctrl-C to stop):")
        print(f"  {url}")
        sys.stdout.flush()
        if args.open:
            subprocess.run(["/usr/bin/open", url], check=False)

    try:
        labelui.serve(app, port=args.port, ready=ready)
    except KeyboardInterrupt:
        print("stopped")


def cmd_audit(vault, args):
    names = [n for n in textnorm.DEFAULT]
    normalizers = {}
    for name in names:
        try:
            normalizers.update(textnorm.load([name], cache_dir=vault.cache_dir / "norm-cache"))
        except textnorm.NormalizerUnavailable as error:
            print(f"note: {name} unavailable ({error})")
    result = audit.report(vault, normalizers)
    print(f"audit: {result['audit_scored']} of {result['audit_assigned']} audit excerpts have a from-scratch reference "
          f"and a draft ({result['clusters']} recordings)")
    for name, block in result["normalizers"].items():
        if block["miss_rate_pct"] is None:
            print(f"  {name}: nothing to compare yet")
            continue
        ci = f"95% CI {block['ci95_pct'][0]}–{block['ci95_pct'][1]}%" if block.get("ci95_pct") else block.get("ci_note")
        print(f"  {name}: agreement regions miss {block['miss_rate_pct']}% of reference words "
              f"({block['errors']} errors: S {block['S']} D {block['D']} I {block['I']} over {block['agreement_ref_words']} words); "
              f"{block['agreement_coverage_pct']}% of reference words fell in agreement regions; {ci}")
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")


def cmd_build_suite(vault, args):
    summary = vault.build_suite()
    if not summary["clips"]:
        print("build-suite: no labeled excerpts yet" + (" (removed the old suite)" if summary.get("removed") else ""))
        return
    print(f"build-suite: {vaultlib.SUITE_DIRNAME} {summary['clips']} clips from {summary['clusters']} recordings, "
          f"{summary['hours']} h ({counts_line(summary['provenance'])}){'' if summary['changed'] else ', unchanged'}")
    print(f"  run it: python3 -I scripts/asr-bench/run.py --app APP --suite {vault.suite_dir} --engine cohere-2b ...")


def agent_plist(vault, interval):
    script = str(Path(__file__).resolve())
    return {
        "Label": AGENT_LABEL,
        "ProgramArguments": ["/usr/bin/python3", "-I", "-B", script, "--vault", str(vault.root),
                             "--library-root", str(vault.library_root), "prune", "--quiet"],
        "StartInterval": int(interval), "RunAtLoad": True, "LowPriorityIO": True, "Nice": 10,
        "ProcessType": "Background",
        "StandardOutPath": str(vault.logs_dir / "prune-agent.log"),
        "StandardErrorPath": str(vault.logs_dir / "prune-agent.log"),
    }


def cmd_install_agent(vault, args):
    path = Path.home() / "Library/LaunchAgents" / f"{AGENT_LABEL}.plist"
    domain = f"gui/{os.getuid()}"
    if args.uninstall:
        subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{AGENT_LABEL}"], capture_output=True)
        if path.exists():
            path.unlink()
        print(f"removed {AGENT_LABEL}")
        return
    plist = agent_plist(vault, args.interval)
    if args.dry_run:
        sys.stdout.write(plistlib.dumps(plist).decode())
        return
    if "/worktrees/" in plist["ProgramArguments"][3]:
        print("warning: this is a worktree copy of vault.py; install the agent from the main checkout so it keeps working")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(plist))
    subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{AGENT_LABEL}"], capture_output=True)
    proc = subprocess.run(["/bin/launchctl", "bootstrap", domain, str(path)], capture_output=True, text=True)
    if proc.returncode != 0:
        raise SystemExit(f"launchctl bootstrap failed ({proc.returncode})")
    print(f"installed {AGENT_LABEL}: prune every {args.interval} s ({path})")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--vault")
    parser.add_argument("--library-root")
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("status")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("sample")
    p.add_argument("--per-recording", type=int, default=1)
    p.add_argument("--excerpt-seconds", type=int, default=vaultlib.DEFAULT_EXCERPT_S)
    p.add_argument("--min-active", type=float, default=vaultlib.DEFAULT_MIN_ACTIVE)
    p.add_argument("--seed", type=int, default=vaultlib.DEFAULT_SEED)
    p.add_argument("--top-up", action="store_true", help="add excerpts to recordings with fewer than --per-recording")
    p.add_argument("--limit", type=int, help="at most this many new excerpts")
    p = sub.add_parser("draft")
    p.add_argument("--app", required=True)
    p.add_argument("--engine", action="append")
    p.add_argument("--optional-engine", action="append")
    p.add_argument("--no-optional", action="store_true")
    p.add_argument("--cohere-models-root")
    p.add_argument("--redraft", action="store_true")
    p.add_argument("--limit", type=int)
    p = sub.add_parser("label")
    p.add_argument("--reviewer", default="owner")
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--open", action="store_true")
    p = sub.add_parser("audit-report")
    p.add_argument("--json")
    sub.add_parser("build-suite")
    p = sub.add_parser("prune")
    p.add_argument("--quiet", action="store_true")
    p.add_argument("--force", action="store_true", help="allow one pass to delete more than --max-delete-share")
    p.add_argument("--max-delete-share", type=float, default=vaultlib.DEFAULT_MAX_DELETE_SHARE)
    sub.add_parser("adopt-library", help="record --library-root as this vault's library (after a real move)")
    p = sub.add_parser("install-agent")
    p.add_argument("--interval", type=int, default=3600)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--uninstall", action="store_true")
    args = parser.parse_args()

    vault = open_vault(args)
    if args.command == "install-agent":
        cmd_install_agent(vault, args)
        return
    if args.command == "adopt-library":
        with vault.locked():
            try:
                vault.adopt_library()
            except vaultlib.VaultError as error:
                raise SystemExit(f"vault: {error}")
        print("adopted: retention now judges excerpts against this library root (the next prune may delete "
              "excerpts whose recordings aren't in it; more than half at once still needs prune --force)")
        return
    commands = {"status": cmd_status, "sample": cmd_sample, "draft": cmd_draft, "audit-report": cmd_audit,
                "build-suite": cmd_build_suite, "prune": lambda v, a: None}
    if args.command == "label":
        with vault.locked():
            housekeeping(vault)
        cmd_label(vault, args)
        return
    with vault.locked():
        json_out = args.command == "status" and args.json
        pruning = args.command == "prune"
        housekeeping(vault, quiet=pruning and args.quiet, stream=sys.stderr if json_out else None,
                     force=pruning and args.force,
                     max_delete_share=args.max_delete_share if pruning else vaultlib.DEFAULT_MAX_DELETE_SHARE)
        commands[args.command](vault, args)


def guarded_main():
    """Unexpected errors print their type only: messages and tracebacks can name library paths (recording IDs).
    AFTERWORD_VAULT_DEBUG=1 shows the traceback."""
    try:
        main()
    except (SystemExit, KeyboardInterrupt):
        raise
    except Exception as error:  # noqa: BLE001
        if os.environ.get("AFTERWORD_VAULT_DEBUG") == "1":
            raise
        raise SystemExit(f"vault: unexpected {type(error).__name__} (details withheld because they can name library "
                         "paths; rerun with AFTERWORD_VAULT_DEBUG=1 to see them)")


if __name__ == "__main__":
    guarded_main()
