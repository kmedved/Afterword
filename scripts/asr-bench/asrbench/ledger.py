"""The append-only run ledger: Bench/runs/<UTC>_<run_id>/{run.json, rows.jsonl, scores.json, app.log}.

A run directory is created exclusively and its files with O_EXCL, so nothing is ever overwritten; `run.json` is
written last, to a temporary name then renamed, so a directory without it is an interrupted or unscored run and is
ignored (as is a run.json that can't be read, with a warning). Files are made read-only. The ledger may not live inside
a git checkout, so results can't be committed by accident.

`run.json` records what was measured and under which conditions. Its timing is trusted (`timing_valid`) only if,
before and after the run, the GPU was at most 10% busy, the thermal state was nominal, the Mac was on AC power,
and the build was optimized; otherwise the reasons are listed (or `--require-idle` aborts before the run).
"""

import datetime
import json
import os
import re
import secrets
import statistics
import subprocess
import sys
import time
from pathlib import Path

from .util import canonical_json, sha256_file, sha256_text, write_json_new, write_jsonl_new

SCHEMA = "afterword.asr-bench.run/1"
GPU_BUSY_MAX = 10.0


def _run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def gpu_busy_samples(samples=4, interval=0.5, run=_run):
    """GPU "Device Utilization %" from IOAccelerator. The first read is often a stale high value, so it's dropped."""
    values = []
    for k in range(samples + 1):
        match = re.search(r'"Device Utilization %"=(\d+)', run(["ioreg", "-r", "-d", "1", "-c", "IOAccelerator"]))
        if match and k > 0:
            values.append(float(match.group(1)))
        if k < samples:
            time.sleep(interval)
    return values


def parse_pmset_therm(text):
    """'nominal' unless pmset reports a thermal or performance warning level or a CPU speed limit below 100."""
    if not text.strip():
        return "unknown"
    limit = re.search(r"CPU_Speed_Limit\s*=\s*(\d+)", text)
    if limit and int(limit.group(1)) < 100:
        return "throttled"
    for line in text.splitlines():
        if re.search(r"(thermal|performance) warning level", line, re.I) and "No " not in line:
            return "warning"
    return "nominal"


def parse_power_source(text):
    match = re.search(r"Now drawing from '([^']+)'", text)
    return match.group(1) if match else "unknown"


def snapshot(run=_run, gpu_samples=4):
    busy = gpu_busy_samples(gpu_samples, run=run)
    return {
        "time": utc_now(),
        "gpu_busy_pct": round(statistics.median(busy), 1) if busy else None,
        "gpu_busy_samples": busy,
        "pmset_therm": parse_pmset_therm(run(["pmset", "-g", "therm"])),
        "power_source": parse_power_source(run(["pmset", "-g", "batt"])),
        "load_avg": [round(x, 2) for x in os.getloadavg()],
    }


def device(run=_run):
    def sysctl(name):
        return run(["sysctl", "-n", name]).strip()
    memory = sysctl("hw.memsize")
    return {
        "model": sysctl("hw.model"), "chip": sysctl("machdep.cpu.brand_string"),
        "ram_gb": round(int(memory) / 2**30) if memory.isdigit() else None,
        "macos": run(["sw_vers", "-productVersion"]).strip(), "macos_build": run(["sw_vers", "-buildVersion"]).strip(),
    }


def git_state(repo):
    """The commit the bench scripts ran from. The app may be built from another; `app_binary_sha256` identifies it."""
    sha = _run(["git", "-C", str(repo), "rev-parse", "HEAD"]).strip() or None
    dirty = bool(_run(["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=no"]).strip())
    return {"scripts_git_sha": sha, "scripts_git_dirty": dirty}


def scripts_commit(run):
    """`run`'s scripts commit; older runs call it `git_sha`."""
    return run.get("scripts_git_sha") or run.get("git_sha") or "?"


def timing_problems(pre, post, app_meta, failed_clips=0):
    """Reasons a run's timing can't be trusted (empty when it can). A run with failed clips timed a different
    workload than a complete one, so it isn't timing-valid either."""
    problems = [f"{failed_clips} clips failed"] if failed_clips else []
    for label, snap in (("pre", pre), ("post", post)):
        if snap is None:
            problems.append(f"no {label}-run snapshot")
            continue
        busy = snap.get("gpu_busy_pct")
        if busy is None or busy > GPU_BUSY_MAX:
            problems.append(f"GPU {busy}% busy {label}-run (> {GPU_BUSY_MAX:.0f}%)")
        if snap.get("pmset_therm") != "nominal":
            problems.append(f"pmset thermal {snap.get('pmset_therm')} {label}-run")
        if snap.get("power_source") != "AC Power":
            problems.append(f"on {snap.get('power_source')} {label}-run")
    for key in ("thermal_pre", "thermal_post"):
        if app_meta.get(key) != "nominal":
            problems.append(f"app {key.replace('_', ' ')} {app_meta.get(key)}")
    if app_meta.get("swift_optimization") in (None, "-Onone"):
        problems.append(f"build not optimized ({app_meta.get('swift_optimization')})")
    return problems


def idle_problems(pre):
    return [p for p in timing_problems(pre, pre, {"thermal_pre": "nominal", "thermal_post": "nominal",
                                                  "swift_optimization": "optimized"}) if "post" not in p]


def accuracy_cache_key(engine_id, variant, weights_sha256, suite_sha256, selection_sha256, normalizer_versions,
                       bench_path, denoise, diarize, corpus_sha256=None):
    """`denoise`/`diarize` are None when off, else the stage's identity (settings and model folder SHA-256);
    `corpus_sha256` covers clusters and strata, which the suite hash doesn't."""
    return sha256_text(canonical_json({
        "engine_id": engine_id, "variant": variant, "weights_sha256": weights_sha256, "suite_sha256": suite_sha256,
        "corpus_sha256": corpus_sha256, "selection_sha256": selection_sha256,
        "normalizers": sorted(normalizer_versions), "bench_path": bench_path, "denoise": denoise, "diarize": diarize}))


PTT_MAX_CLIP_S = 30.0


def is_ptt_latency_run(run):
    """Push-to-talk timing comes only from timing-valid latency runs on the dictation path over clips of at most
    30 s (a recording-path or `auto` run, or longer clips, time something else)."""
    return (run.get("mode") == "latency" and bool(run.get("timing_valid")) and run.get("bench_path") == "dictation"
            and run.get("max_clip_s") is not None and run["max_clip_s"] <= PTT_MAX_CLIP_S)


def inside_git_checkout(path):
    """Whether `path` (existing or not) is inside a git work tree, judged on both the path as given and its real
    path (so a symlink into a checkout, or out of one, can't hide it)."""
    for current in {Path(os.path.abspath(path)), Path(os.path.realpath(path))}:
        for folder in (current, *current.parents):
            if (folder / ".git").exists():
                return True
    return False


def utc_now():
    return datetime.datetime.utcnow().replace(microsecond=0).isoformat() + "Z"


def new_run_id():
    return secrets.token_hex(4)


def runs_dir(ledger):
    return Path(ledger) / "runs"


def list_runs(ledger):
    """Completed runs (directories with run.json), oldest first."""
    out = []
    root = runs_dir(ledger)
    if not root.exists():
        return out
    for folder in sorted(root.iterdir()):
        meta = folder / "run.json"
        if not meta.exists():
            continue
        try:
            run = json.loads(meta.read_text())
            if not isinstance(run, dict) or "run_id" not in run:
                raise ValueError("not a run record")
        except (OSError, ValueError) as error:
            print(f"warning: skipping {folder.name}: unreadable run.json ({error})", file=sys.stderr)
            continue
        run["_dir"] = str(folder)
        out.append(run)
    return out


def find_cached(ledger, key):
    """The latest accuracy run with this cache key whose app exited cleanly (a crashed run is never reused)."""
    for run in reversed(list_runs(ledger)):
        if run.get("mode") == "accuracy" and run.get("accuracy_cache_key") == key and run.get("app_exit", 0) == 0:
            return run
    return None


def write_run(ledger, run, rows, scores, app_log=""):
    """Writes one run into a new directory; refuses if it exists or the ledger is inside a git checkout. Returns
    the directory. With `scores` None (scoring failed) it keeps rows.jsonl and app.log, and `run` as unscored.json
    instead of run.json, so the transcripts survive but nothing ever reads it as a run."""
    if inside_git_checkout(ledger):
        raise ValueError(f"refusing to write bench results inside a git checkout ({ledger})")
    created = run["created"].replace(":", "").replace("-", "")
    folder = runs_dir(ledger) / f"{created}_{run['run_id']}"
    folder.parent.mkdir(parents=True, exist_ok=True)
    os.mkdir(folder)  # FileExistsError: never reuse a run directory
    write_jsonl_new(folder / "rows.jsonl", rows)
    with open(folder / "app.log", "x", encoding="utf-8") as handle:
        handle.write(app_log)
    outcome = "unscored.json" if scores is None else "scores.json"
    write_json_new(folder / outcome, run if scores is None else scores)
    for name in ("rows.jsonl", "app.log", outcome):
        os.chmod(folder / name, 0o444)
    if scores is None:
        return folder
    # run.json marks the run complete, so it appears whole or not at all.
    temporary = folder / ".run.json.tmp"
    with open(temporary, "x", encoding="utf-8") as handle:
        handle.write(json.dumps(run, indent=2, sort_keys=True) + "\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.chmod(temporary, 0o444)
    os.rename(temporary, folder / "run.json")
    return folder


class WeightsHasher:
    """SHA-256 of a model folder: over sorted "relative path, size, SHA-256 of the file" lines. Cached by
    (path, file count, total size, newest mtime) in the ledger, so an unchanged 2 GB folder hashes once."""

    def __init__(self, ledger):
        self.cache_path = Path(ledger) / "cache" / "weights-sha256.json"
        try:
            self.cache = json.loads(self.cache_path.read_text())
        except (OSError, ValueError):
            self.cache = {}

    def digest(self, folder):
        if not folder:
            return None
        folder = Path(folder)
        if not folder.exists():
            return None
        files = sorted(p for p in folder.rglob("*") if p.is_file() and not p.name.startswith("."))
        stats = [p.stat() for p in files]
        stamp = f"{folder}|{len(files)}|{sum(s.st_size for s in stats)}|{max((s.st_mtime_ns for s in stats), default=0)}"
        if stamp in self.cache:
            return self.cache[stamp]
        lines = "".join(f"{p.relative_to(folder)}\t{s.st_size}\t{sha256_file(p)}\n" for p, s in zip(files, stats))
        value = sha256_text(lines)
        self.cache[stamp] = value
        self.cache_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.cache_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.cache, indent=1, sort_keys=True))
        os.replace(tmp, self.cache_path)
        return value
