#!/usr/bin/env python3
"""BenchVault: the owner's own recordings as a bench suite, with references written by a listening model. Hub only.

    python3 -I scripts/asr-bench/bench_vault.py sample [--count 40] [--window-seconds 180] [--seed N] [--dry-run]
    python3 -I scripts/asr-bench/bench_vault.py label [--limit N] [--codex PATH] [--timeout S] [--dry-run]
    python3 -I scripts/asr-bench/bench_vault.py run --app APP [--engine E ...] [--ledger DIR] [any run.py option]
    python3 -I scripts/asr-bench/bench_vault.py score [--ledger DIR]

`sample` cuts one excerpt each from recordings of at least 3 minutes, `label` has the hub's blind listener
(training-pull.py `listen-auto`) write down what it hears in each, `run` runs engines over the labeled excerpts
with run.py, and `score` rebuilds the report from the ledger. Each picks up where the last one stopped.

--library DIR (default ~/Library/Application Support/Afterword) is only ever read, except for the vault itself:
--vault DIR, by default the library's BenchVault folder, which is also the suite folder run.py and compare.py take:

    manifest.json               the sampler's settings, every excerpt and the recordings passed over
    audio/<id>.wav              24 kHz mono 16-bit PCM
    labels/<id>.json            what the listener heard, with the audio's SHA-256 and the prompt's
    suite.json, corpus.jsonl    the labeled excerpts, written by `run`
    report.json, report.md      written by `run` and `score`
"""

import argparse
import array
import contextlib
import fcntl
import functools
import importlib.util
import json
import math
import operator
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import types
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, scoring  # noqa: E402
from asrbench.suite import Suite, selection_sha256, write_suite  # noqa: E402
from asrbench.util import HOME, LEDGER, REPO, atomic_write_text, percentile, sha256_file, sha256_text  # noqa: E402

HERE = Path(__file__).resolve().parent
LIBRARY = HOME / "Library/Application Support/Afterword"
SCHEMA = "afterword.bench-vault/2"  # /1 was the hand-labeled set's vault.json
LABEL_SCHEMA = "afterword.bench-vault.label/1"
REPORT_SCHEMA = "afterword.bench-vault.report/1"
SAMPLER_VERSION = 1
MIN_RECORDING_S = 180
RATE = 24_000  # the app's capture rate, and what the listener is sent
OFFSET_TRIES = 8  # windows tried in one recording before it is passed over
MIN_ACTIVE = 0.5  # share of a window's seconds with sound in them
ACTIVE_MARGIN_DB = 6.0
ACTIVE_MIN_DBFS = -60.0
ACTIVE_ALWAYS_DBFS = -45.0
SUSPECT_WER = 50.0
ENGINES = ("cohere-2b", "cohere-nano", "parakeet", "large-v3-v20240930_turbo", "apple-speech")
LABEL_TIMEOUT = 900
PROMPT = (
    "Run `python3 hear.py clip.wav`: it prints clip.wav, a few minutes cut from a longer recording made on a watch, a "
    "phone or a Mac, as base64 so you can listen to it. It may start or end mid-sentence and may have several speakers, "
    "some far from the microphone. Work from the audio alone: you are told nothing else about it, and don't open any "
    "other file. Listen to all of it, to the end. Answer with:\n"
    "- heard: true only if you actually listened to the audio.\n"
    "- transcript: everything anyone says, verbatim and in order, from the first second to the last, with restarts, "
    "repeated words and hesitations (um, uh). Never summarize, shorten or correct. Write [word] for a word you heard but "
    "aren't certain of, and [...] for speech you can't make out (any length). Use brackets for nothing else, and add no "
    "speaker names, timestamps or descriptions of sounds. Empty if there is no speech.\n"
    "- defects: what is wrong with the audio itself, each with its time in the clip; empty if nothing.\n"
    "- notes: anything else about the audio, briefly.\n"
    "If you can't actually hear it, answer heard: false with an empty transcript.")
GAP_RE = re.compile(r"\[\s*(?:\.{2,}|…|inaudible|unintelligible)\s*\]", re.I)
UNSURE_RE = re.compile(r"\[([^\[\]]*)\]")


@functools.lru_cache(maxsize=None)
def training_pull():
    """scripts/training-pull.py as a module: the hub's blind listener."""
    spec = importlib.util.spec_from_file_location("afterword_training_pull", REPO / "scripts/training-pull.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ------------------------------------------------------------------------------------------------ the vault's files

def check_location(vault, library):
    """The vault may be a library's BenchVault folder or somewhere outside it, never in the rest or in a checkout."""
    vault = Path(os.path.realpath(vault))
    if ledger.inside_git_checkout(vault):
        raise SystemExit(f"--vault {vault} is inside a git checkout; recordings must stay out of the repo")
    for root in {Path(os.path.realpath(library)), Path(os.path.realpath(LIBRARY))}:
        home = root / "BenchVault"
        if vault == root or vault in root.parents or (root in vault.parents and vault != home and home not in vault.parents):
            raise SystemExit(f"--vault {vault} overlaps the library; use {home} or a folder outside it")


@contextlib.contextmanager
def locked(vault):
    """One command at a time in a vault."""
    vault.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(vault / ".lock", "a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit(f"another bench_vault.py command is using {vault}") from None
        yield


def write_json(path, value):
    atomic_write_text(path, json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + "\n")


def load_manifest(vault):
    path = vault / "manifest.json"
    if not path.exists():
        return None
    manifest = json.loads(path.read_text(encoding="utf-8"))
    if manifest.get("schema") != SCHEMA:
        raise SystemExit(f"{path} isn't a {SCHEMA} manifest")
    return manifest


def need_manifest(vault):
    manifest = load_manifest(vault)
    if not manifest or not manifest["excerpts"]:
        raise SystemExit(f"no excerpts in {vault}: run `bench_vault.py sample` first")
    return manifest


# ------------------------------------------------------------------------------------------------ sample

def scan_library(library, min_s):
    """(English recordings of at least `min_s` seconds with their audio here, how many manifests couldn't be read)."""
    folder = Path(library) / "Recordings"
    if not folder.is_dir():
        raise SystemExit(f"no Recordings folder in {library}")
    found, unreadable = [], 0
    for path in sorted(folder.glob("*/manifest.json")):
        try:
            m = json.loads(path.read_text(encoding="utf-8"))
            audio = path.parent / m["audioFilename"]
            duration = m["durationMs"] / 1000
        except (OSError, ValueError, KeyError, TypeError):
            unreadable += 1
            continue
        locale = m.get("localeIdentifier")
        # The bench's normalizers are English.
        if (m.get("trashedAt") or m.get("deletedAt") or duration < min_s or not audio.is_file()
                or not (locale or "en").startswith("en")):
            continue
        origin = m.get("origin") or {}
        device = origin.get("captureDevice") if origin else m.get("sourceDevice")
        app = origin.get("app") or "afterword"
        found.append({
            "recording_id": path.parent.name, "path": audio, "source_audio_sha256": m.get("audioSHA256"),
            "source_dur_s": round(duration, 3), "recorded_at": m.get("createdAt"), "locale": locale,
            "capture_device": device or "unknown", "source_device": m.get("sourceDevice"), "origin_app": app,
            "origin_via": origin.get("via"), "audio_layout": m.get("audioLayout"),
            "library_transcripts": sorted(p.stem for p in (path.parent / "transcripts").glob("*.json")),
            # Watch and iPhone copies of one event share a group, so they aren't independent.
            "cluster_id": m.get("captureGroupID") or path.parent.name, "stratum": f"{device or 'unknown'}/{app}"})
    return found, unreadable


def sampling_order(recordings, seed):
    """Every recording in one fixed order that takes the strata in turn, so small ones are represented and a bigger
    --count only adds excerpts."""
    strata = {}
    for rec in recordings:
        strata.setdefault(rec["stratum"], []).append(rec)
    ranked = []
    for name, group in strata.items():
        group.sort(key=lambda rec: sha256_text(f"{seed}:{rec['recording_id']}"))
        ranked += [(rank, name, rec) for rank, rec in enumerate(group)]
    return [rec for _, _, rec in sorted(ranked, key=lambda item: item[:2])]


def offsets(recording_id, duration_s, window_s, seed):
    """The windows' starts to try in a recording, in order, in whole seconds."""
    span = int(duration_s - window_s) + 1
    starts = (int(sha256_text(f"{seed}:{recording_id}:{k}")[:16], 16) % span for k in range(OFFSET_TRIES))
    return list(dict.fromkeys(starts))


def sound_stats(pcm):
    """How much of a window has sound in it, and how noisy the room is, from the loudness of each 100 ms (the quiet
    tenth is the room). In a loud room speech barely rises above the noise, so anything over ACTIVE_ALWAYS_DBFS
    counts: this only has to skip quiet windows, never noisy recordings."""
    samples = array.array("h")
    samples.frombytes(pcm)
    step = RATE // 10
    levels = []
    for start in range(0, len(samples) - step + 1, step):
        block = samples[start:start + step]
        power = sum(map(operator.mul, block, block)) / step
        levels.append(10 * math.log10(power / 32768 ** 2) if power else -120.0)
    floor, speech = percentile(levels, 0.1), percentile(levels, 0.9)
    threshold = min(max(floor + ACTIVE_MARGIN_DB, ACTIVE_MIN_DBFS), ACTIVE_ALWAYS_DBFS)
    loud = [level >= threshold for level in levels]
    seconds = [sum(loud[k:k + 10]) >= 2 for k in range(0, len(loud) - 9, 10)]
    return {"active_fraction": round(sum(seconds) / len(seconds), 3), "noise_floor_dbfs": round(floor, 1),
            "speech_dbfs": round(speech, 1), "snr_db": round(speech - floor, 1)}


def wav_layout(handle):
    """(channels, where the samples start, frames) of a 16-bit WAV. Python 3.9's `wave` refuses the extensible header
    afconvert writes for AAC sources."""
    channels = None
    handle.seek(12)
    while True:
        chunk, size = struct.unpack("<4sI", handle.read(8))
        start = handle.tell()
        if chunk == b"fmt ":
            channels = struct.unpack("<HH", handle.read(4))[1]
        elif chunk == b"data":
            return channels, start, size // (2 * channels)
        handle.seek(start + size + size % 2)


def mono(pcm, channels):
    """The channels' average. `afconvert -c 1` would keep only the left one: on a call, the owner's side alone."""
    if channels == 1:
        return pcm
    samples = array.array("h")
    samples.frombytes(pcm)
    return array.array("h", (sum(frame) // channels for frame in zip(*[iter(samples)] * channels))).tobytes()


def cut_excerpt(rec, vault, window_s, seed):
    """The recording's first window that isn't mostly quiet, as a finished manifest entry; None when it has none."""
    if sha256_file(rec["path"]) != rec["source_audio_sha256"]:
        raise ValueError("the audio doesn't match its manifest's SHA-256")
    with tempfile.TemporaryDirectory(prefix=".sample-", dir=vault) as work:
        decoded = Path(work) / "decoded.wav"
        proc = subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", str(rec["path"]), str(decoded)],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            raise ValueError(f"afconvert exit {proc.returncode}: {proc.stderr.strip()[-200:]}")
        with open(decoded, "rb") as source:
            channels, start, frames = wav_layout(source)
            for offset in offsets(rec["recording_id"], rec["source_dur_s"], window_s, seed):
                if (offset + window_s) * RATE > frames:
                    continue
                source.seek(start + offset * RATE * 2 * channels)
                pcm = mono(source.read(window_s * RATE * 2 * channels), channels)
                stats = sound_stats(pcm)
                if stats["active_fraction"] >= MIN_ACTIVE:
                    break
            else:
                return None
        excerpt_id = "x" + sha256_text(f"{rec['recording_id']}:{offset}:{window_s}")[:12]
        cut = Path(work) / "cut.wav"
        with wave.open(str(cut), "wb") as out:
            out.setnchannels(1)
            out.setsampwidth(2)
            out.setframerate(RATE)
            out.writeframes(pcm)
        audio = f"audio/{excerpt_id}.wav"
        (vault / "audio").mkdir(exist_ok=True)
        os.replace(cut, vault / audio)
    return dict({k: v for k, v in rec.items() if k != "path"}, id=excerpt_id, audio=audio, offset_s=offset,
                dur_s=float(window_s), audio_sha256=sha256_file(vault / audio), **stats)


def sample(library, vault, count, window_s, seed, dry_run=False):
    sampler = {"version": SAMPLER_VERSION, "seed": seed, "window_s": window_s, "min_active": MIN_ACTIVE}
    manifest = load_manifest(vault) or {"schema": SCHEMA, "created": ledger.utc_now(), "sampler": sampler,
                                        "excerpts": [], "passed_over": {}}
    if manifest["sampler"] != sampler:
        raise SystemExit(f"{vault} was sampled with {manifest['sampler']}, not {sampler}; use another --vault")
    recordings, unreadable = scan_library(library, max(MIN_RECORDING_S, window_s))
    have = {e["recording_id"] for e in manifest["excerpts"]}
    order = [r for r in sampling_order(recordings, seed)
             if r["recording_id"] not in have and r["recording_id"] not in manifest["passed_over"]]
    sizes = {}
    for rec in recordings:
        sizes[rec["stratum"]] = sizes.get(rec["stratum"], 0) + 1
    print(f"library: {len(recordings)} recordings of at least {max(MIN_RECORDING_S, window_s)} s with audio here ("
          + ", ".join(f"{name} {n}" for name, n in sorted(sizes.items())) + f"); {unreadable} unreadable manifests")
    print(f"vault: {len(have)} excerpts, {len(manifest['passed_over'])} recordings passed over; {count} wanted")
    if dry_run:
        picked = order[:max(0, count - len(have))]
        for rec in picked:
            first = offsets(rec["recording_id"], rec["source_dur_s"], window_s, seed)[0]
            print(f"  would cut {rec['recording_id']} at {first} s of {rec['source_dur_s']:.0f} s [{rec['stratum']}]")
        print(f"dry run: {len(picked)} excerpts, nothing decoded or written; a mostly quiet window moves to "
              "another part of the recording, then to another recording")
        return 0
    for stale in vault.glob(".sample-*"):  # a killed run's decoded copy
        shutil.rmtree(stale)
    errors = 0
    for rec in order:
        if len(manifest["excerpts"]) >= count:
            break
        try:
            excerpt = cut_excerpt(rec, vault, window_s, seed)
        except (OSError, ValueError, struct.error) as error:
            errors += 1
            print(f"  ERROR {rec['recording_id']}: {error}")
            continue
        if excerpt is None:
            manifest["passed_over"][rec["recording_id"]] = "mostly quiet"
            print(f"  passed over {rec['recording_id']}: mostly quiet")
        else:
            manifest["excerpts"].append(excerpt)
            print(f"  {excerpt['id']}: {rec['recording_id']} at {excerpt['offset_s']} s [{rec['stratum']}], "
                  f"sound {excerpt['active_fraction']:.0%}, SNR {excerpt['snr_db']} dB")
        write_json(vault / "manifest.json", manifest)
    print(f"sample: {len(manifest['excerpts'])} of {count} excerpts in {vault}, {errors} errors")
    return 1 if errors else 0


# ------------------------------------------------------------------------------------------------ label

def label_path(vault, excerpt):
    return vault / "labels" / f"{excerpt['id']}.json"


def read_label(vault, excerpt, listener):
    """The excerpt's label if this listener made it from this audio with this prompt, else None."""
    try:
        label = json.loads(label_path(vault, excerpt).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    wanted = (excerpt["audio_sha256"], listener, sha256_text(PROMPT))
    return label if (label.get("audio_sha256"), label.get("listener"), label.get("prompt_sha256")) == wanted else None


def check_heard(heard):
    """What the listener answered, or ValueError when it can't be a reference."""
    if not heard:
        raise ValueError("no answer")
    if heard.get("heard") is not True:
        raise ValueError("it couldn't hear the audio")
    if not isinstance(heard.get("transcript"), str):
        raise ValueError("no transcript in the answer")
    return {"transcript": heard["transcript"], "defects": heard.get("defects") or [], "notes": heard.get("notes") or ""}


def reference(transcript):
    """(reference text, passages it couldn't make out, words it wasn't sure of). An unsure word counts as heard."""
    text, gaps = GAP_RE.subn(" ", transcript)
    text, unsure = UNSURE_RE.subn(r"\1", text)
    return " ".join(text.split()), gaps, unsure


def label(vault, limit=None, codex=None, timeout=LABEL_TIMEOUT, dry_run=False, run=subprocess.run):
    hub = training_pull()
    listener, model = hub.LISTENERS[0]  # one listener for the whole set, so its references are alike
    excerpts = need_manifest(vault)["excerpts"]
    todo = [e for e in excerpts if not read_label(vault, e, listener)]
    print(f"{len(excerpts) - len(todo)} of {len(excerpts)} excerpts labeled by {listener}")
    todo = todo[:limit]
    if dry_run:
        for excerpt in todo:
            print(f"  would send {excerpt['id']} ({excerpt['dur_s']:.0f} s, {excerpt['stratum']})")
        print(f"dry run: {len(todo)} excerpts, {sum(e['dur_s'] for e in todo) / 60:.0f} min of audio; nothing sent or written")
        return 0
    codex = codex or shutil.which("codex") or os.path.expanduser("~/.local/bin/codex")
    failed = unanswered = 0
    for number, excerpt in enumerate(todo, 1):
        audio, started = vault / excerpt["audio"], time.time()
        try:
            if sha256_file(audio) != excerpt["audio_sha256"]:
                raise ValueError("the excerpt's audio changed since it was cut")
            answer = check_heard(hub.hear_clip(types.SimpleNamespace(root=str(vault)), {"audio": str(audio)}, model, codex,
                                               run, timeout, prompt=PROMPT))
        except hub.OutOfUsage as error:
            print(f"STOPPED: {listener} is out of usage; run this again in {hub.usage_retry_after(str(error)) / 60:.0f} min")
            return 1
        except (hub.PullError, OSError, ValueError) as error:
            failed += 1
            unanswered = unanswered + 1 if isinstance(error, hub.CodexFailed) else 0
            print(f"  FAILED {excerpt['id']} ({number}/{len(todo)}): {error}")
            if unanswered == 2:
                print("STOPPED: Codex isn't answering; run this again later")
                return 1
            continue
        unanswered = 0
        text, gaps, unsure = reference(answer["transcript"])
        label_path(vault, excerpt).parent.mkdir(exist_ok=True)
        write_json(label_path(vault, excerpt), dict(
            answer, schema=LABEL_SCHEMA, id=excerpt["id"], audio_sha256=excerpt["audio_sha256"], listener=listener,
            prompt_sha256=sha256_text(PROMPT), at=ledger.utc_now(), took_s=round(time.time() - started, 1)))
        print(f"  {excerpt['id']} ({number}/{len(todo)}): {len(text.split())} words, {gaps} passages not made out, "
              f"{unsure} unsure words")
    print(f"label: {len(todo) - failed} labeled, {failed} failed" + (" (run it again to retry)" if failed else ""))
    return 1 if failed else 0


# ------------------------------------------------------------------------------------------------ run and score

def build_suite(vault, manifest, listener):
    """Writes the labeled excerpts as the bench suite in the vault folder and loads it."""
    rows = []
    for excerpt in manifest["excerpts"]:
        answer = read_label(vault, excerpt, listener)
        if not answer:
            continue
        text, gaps, unsure = reference(answer["transcript"])
        rows.append({"id": excerpt["id"], "audio": excerpt["audio"], "codec": "wav", "dur_s": excerpt["dur_s"],
                     "ref_text": text, "ref_provenance": "silver", "ref_produced_by": listener.split(":")[-1],
                     "cluster_id": excerpt["cluster_id"], "stratum": excerpt["stratum"],
                     "audio_sha256": excerpt["audio_sha256"], "ref_gaps": gaps, "ref_unsure_words": unsure})
    if not rows:
        raise SystemExit(f"no labeled excerpts in {vault}: run `bench_vault.py label` first")
    write_suite(vault, {
        "suite_id": "bench-vault", "version": 1, "created": manifest["created"], "license": "private", "kind": "long-form",
        "privacy_tier": "private", "normalizers": ["keyboard-bench", "whisper-en"],
        "encoder": {"tool": "afconvert", "codec": "wav", "sample_rate_hz": RATE, "channels": 1},
        "sources": [{"name": "Afterword library", "sampler": manifest["sampler"], "listener": listener,
                     "prompt_sha256": sha256_text(PROMPT)}]}, rows)
    return Suite.load(vault)


def run_config(run):
    return run["canonical_engine"], run["bench_path"], bool(run.get("denoise")), bool(run.get("diarize"))


def clip_wer(counts):
    return 100 * sum(counts[1:]) / counts[0] if counts[0] else None


def build_report(suite, ledger_root, excerpts):
    """Each engine's latest whole-suite accuracy run on this exact suite, with its best timing."""
    runs = [r for r in ledger.list_runs(ledger_root)
            if r.get("suite_sha256") == suite.sha256 and r.get("corpus_sha256") == suite.corpus_sha256
            and r.get("app_exit", 0) == 0]
    whole = selection_sha256(suite.by_id)
    accuracy = {run_config(r): r for r in runs if r["mode"] == "accuracy" and r["selection_sha256"] == whole}
    latency = {(run_config(r), r["weights_sha256"]): r for r in runs if r["mode"] == "latency" and r["timing_valid"]}
    engines = []
    all_clips = []
    for config, run in accuracy.items():
        scores = json.loads((Path(run["_dir"]) / "scores.json").read_text())
        clips = scores["clips"]
        all_clips.append(clips)
        clear = [i for i in clips if clips[i]["status"] != "excluded" and not suite.by_id[i]["ref_gaps"]]
        wer = {}
        for norm, block in scores["groups"]["silver"].items():
            wer[norm] = {"overall": block["overall"], "fully_heard": scoring.aggregate(clips, clear, norm),
                         "strata": block["strata"]}
        timed = latency.get((config, run["weights_sha256"]), run)
        timing = json.loads((Path(timed["_dir"]) / "scores.json").read_text())["timing"]
        if timing:
            timing = dict({k: timing[k] for k in ("p50_ms", "p95_ms", "minutes_per_hour", "clips_timed")},
                          rtf=round(timing["proc_s"] / timing["audio_s"], 5) if timing["audio_s"] else None,
                          run_id=timed["run_id"], mode=timed["mode"], valid=timed["timing_valid"],
                          problems=timed["timing_problems"], device=timed["device"]["model"])
        engine, bench_path, denoise, diarize = config
        name = engine + (" +denoise" if denoise else "") + (" +diarize" if diarize else "")
        name += "" if bench_path == "recording" else f" [{bench_path}]"
        engines.append({"engine": name, "run_id": run["run_id"], "created": run["created"], "wer": wer, "timing": timing,
                        "failed_clips": len(scores["failures"])})
    engines.sort(key=lambda e: [block["overall"]["mean_cluster_wer"] or 0 for _, block in sorted(e["wer"].items())])
    # Nobody reads the references, so say where they are likelier wrong than every engine is.
    suspects = [i for i in suite.by_id if len(all_clips) > 1 and all(
        (clip_wer(counts) or 0) >= SUSPECT_WER for clips in all_clips for counts in clips[i]["counts"].values())]
    return {"schema": REPORT_SCHEMA, "suite_sha256": suite.sha256, "listener": suite.meta["sources"][0]["listener"],
            "excerpts": excerpts, "labeled": len(suite.rows), "hours": suite.meta["hours"], "recordings": suite.meta["clusters"],
            "with_gaps": sum(row["ref_gaps"] > 0 for row in suite.rows),
            "strata": {s: sum(row["stratum"] == s for row in suite.rows) for s in sorted({r["stratum"] for r in suite.rows})},
            "engines": engines, "suspect_references": suspects}


def markdown_table(header, rows):
    lines = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    return "\n".join(lines + ["| " + " | ".join("-" if c is None else str(c) for c in row) + " |" for row in rows])


def report_markdown(report):
    engines = report["engines"]
    out = ["# BenchVault report",
           f"{report['labeled']} of {report['excerpts']} excerpts labeled ({report['hours']} h from {report['recordings']} "
           f"recordings), suite `{report['suite_sha256'][:12]}`. References were written by {report['listener']} from the audio "
           "alone and nobody checked them: read a WER as disagreement with that listener, good for comparing engines, not as "
           "an engine's true error rate."]
    if not engines:
        return "\n\n".join(out + ["No finished whole-suite accuracy run on this suite yet."]) + "\n"
    norms = sorted(engines[0]["wer"])
    out += ["## Accuracy",
            f"WER % per recording (every recording counts once), then over all words. \"Fully heard\" leaves out the "
            f"{report['with_gaps']} excerpts where the listener couldn't make out some speech, which count against an engine "
            "that could.",
            markdown_table(
                ["Engine", *(f"Per recording, {n}" for n in norms), *(f"Fully heard, {n}" for n in norms),
                 *(f"All words, {n}" for n in norms), f"S / D / I, {norms[0]}", "Failed"],
                [[e["engine"], *(e["wer"][n]["overall"]["mean_cluster_wer"] for n in norms),
                  *(e["wer"][n]["fully_heard"]["mean_cluster_wer"] for n in norms),
                  *(e["wer"][n]["overall"]["wer"] for n in norms),
                  " / ".join(str(e["wer"][norms[0]]["overall"][k]) for k in "SDI"), e["failed_clips"]] for e in engines]),
            f"By source, WER % per recording ({norms[0]}):",
            markdown_table(["Engine", *(f"{s} ({n})" for s, n in report["strata"].items())],
                           [[e["engine"], *((e["wer"][norms[0]]["strata"].get(s) or {}).get("mean_cluster_wer")
                                            for s in report["strata"])] for e in engines]),
            "`compare.py` says which differences are real.",
            "## Speed",
            markdown_table(["Engine", "RTF", "Min per hour of audio", "p50 per excerpt (s)", "p95 (s)", "Mac", "Trusted"],
                           [[e["engine"], t["rtf"], t["minutes_per_hour"], seconds(t["p50_ms"]), seconds(t["p95_ms"]),
                             t["device"], "yes" if t["valid"] else "no: " + "; ".join(t["problems"])]
                            for e in engines for t in [e["timing"]] if t])]
    if report["suspect_references"]:
        out += ["## References to doubt",
                f"Every engine is at least {SUSPECT_WER:.0f}% off on these, so the reference may be the one that's wrong: "
                + ", ".join(report["suspect_references"])]
    return "\n\n".join(out) + "\n"


def seconds(ms):
    return None if ms is None else round(ms / 1000, 2)


def score(vault, ledger_root):
    if not (vault / "suite.json").exists():
        raise SystemExit(f"no suite in {vault} yet: run `bench_vault.py run` first")
    report = build_report(Suite.load(vault), ledger_root, len(need_manifest(vault)["excerpts"]))
    write_json(vault / "report.json", report)
    text = report_markdown(report)
    atomic_write_text(vault / "report.md", text)
    print(text)
    print(f"report: {vault / 'report.md'} and report.json")
    return 0 if report["engines"] else 1


def run_engines(vault, app, engines, ledger_root, extra):
    suite = build_suite(vault, need_manifest(vault), training_pull().LISTENERS[0][0])
    print(f"suite: {len(suite.rows)} labeled excerpts")
    cmd = [sys.executable, "-I", "-B", str(HERE / "run.py"), "--app", app, "--suite", str(vault), "--ledger", str(ledger_root)]
    for engine in engines:
        cmd += ["--engine", engine]
    status = subprocess.run(cmd + extra).returncode
    return score(vault, ledger_root) or status


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--library", type=Path, default=LIBRARY)
    common.add_argument("--vault", type=Path)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("sample", parents=[common])
    p.add_argument("--count", type=int, default=40, help="excerpts the vault should have in all")
    p.add_argument("--window-seconds", type=int, default=180)
    p.add_argument("--seed", type=int, default=162)
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("label", aliases=["listen"], parents=[common])
    p.add_argument("--limit", type=int, help="send at most this many")
    p.add_argument("--codex", help="Codex CLI (default: on PATH, else ~/.local/bin/codex)")
    p.add_argument("--timeout", type=float, default=LABEL_TIMEOUT, help="seconds to wait for one answer")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("run", parents=[common], help="any other option goes to run.py")
    p.add_argument("--app", required=True)
    p.add_argument("--engine", action="append", help=f"default: {', '.join(ENGINES)}")
    p.add_argument("--ledger", type=Path, default=LEDGER)
    p = sub.add_parser("score", parents=[common])
    p.add_argument("--ledger", type=Path, default=LEDGER)
    args, extra = parser.parse_known_args(argv)
    if extra and args.command != "run":
        parser.error(f"unrecognized arguments: {' '.join(extra)}")
    os.umask(0o077)
    vault = args.vault or args.library / "BenchVault"
    check_location(vault, args.library)
    if args.command == "sample":
        limit = int(training_pull().LISTEN_MAX_SECONDS)
        if not 10 <= args.window_seconds <= limit:
            parser.error(f"--window-seconds must be 10 to {limit}, the most the listener is sent at once")
    dry_run = getattr(args, "dry_run", False)
    with contextlib.nullcontext() if dry_run else locked(vault):
        if args.command == "sample":
            return sample(args.library, vault, args.count, args.window_seconds, args.seed, dry_run)
        if args.command == "run":
            return run_engines(vault, args.app, args.engine or ENGINES, args.ledger, extra)
        if args.command == "score":
            return score(vault, args.ledger)
        return label(vault, args.limit, args.codex, args.timeout, dry_run)


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)  # progress shows as it happens, in a log too
    sys.exit(main())
