"""Scores one run's rows against a suite.

Rules (docs/ASR_BENCH.md):
- A clip whose row is missing, has `error`, or has no `hyp` counts as 100% deletion of its reference words and is
  listed under `failures`. Nothing is skipped. Two rows for one clip, or a row for a clip outside the run's
  selection, is an error.
- Every number is computed under each normalizer (keyboard-bench and whisper-en).
- Clips are grouped by `ref_provenance`; numbers are never blended across provenances.
- A clip whose reference was produced by the engine's own model family (`ref_produced_by`) is excluded from that
  engine's numbers, and listed with the reason.
- Per provenance: S/D/I, corpus WER, mean per-cluster WER (the primary number for meetings), per-stratum tables.
  Clips with no reference words (silence) are left out of WER and cluster counts; they are judged by the
  non-speech check instead.
- Non-WER checks, under the keyboard-bench normalizer: words inserted per minute of non-speech (silence clips, and
  reference gaps when both sides have timing), repetition loops, long dropouts (long runs of deleted reference
  words), and MeetEval cpWER/tcpWER/DER per provenance group when the run has speaker output (a failed meeting
  is scored as an empty transcript, i.e. every word deleted).
- Latency runs with a failed clip report no p50/p95: their workload is incomplete.
- A reference may mark audio a person couldn't make out with `suite.UNSURE_TOKEN`: it aligns as a wildcard that
  matches any hypothesis words at no cost and counts no reference words (excluded, never guessed).
- A suite can attach a note to a provenance group (`provenance_notes` in suite.json, e.g. the private gold set's
  agreement-bias caveat); it is carried into scores.json and printed with that group's numbers.
"""

import json
import os
import subprocess
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

from . import align
from .suite import UNSURE_TOKEN, selection_sha256
from .textnorm import KEYBOARD
from .util import VENV_PYTHON, percentile

SCHEMA = "afterword.asr-bench.scores/1"
# Engine family -> model family that a reference's `ref_produced_by` names.
MODEL_FAMILY = {"whisperkit": "whisper", "cohere": "cohere", "parakeet": "parakeet", "apple-speech": "apple-speech"}
DROPOUT_MIN_WORDS = 20
NONSPEECH_MIN_GAP_S = 1.0
NONSPEECH_TOLERANCE_S = 0.25
# Total reference x hypothesis words from which alignment runs on every core: about a second of work on one.
PARALLEL_ALIGNMENT = 2e7


class ScoreError(ValueError):
    pass


def index_rows(rows, selection):
    """{clip id: row}; refuses duplicates and rows for clips the run didn't select."""
    out = {}
    selected = set(selection)
    for row in rows:
        clip_id = row.get("id")
        if clip_id in out:
            raise ScoreError(f"duplicate rows for clip {clip_id!r}")
        if clip_id not in selected:
            raise ScoreError(f"row for clip {clip_id!r}, which is not in this run's selection")
        out[clip_id] = row
    return out


def reference_words(words):
    """Reference words that count: every normalized word except unsure markers."""
    return sum(1 for word in words if word != UNSURE_TOKEN)


def _align_pair(pair):
    ref, hyp = pair
    return align.align_wildcards(ref, hyp, UNSURE_TOKEN) if UNSURE_TOKEN in ref else align.align(ref, hyp)


def align_all(pairs):
    """Alignments of (reference words, hypothesis words) pairs, in order; several long recordings at once."""
    if len(pairs) < 2 or sum(len(ref) * len(hyp) for ref, hyp in pairs) < PARALLEL_ALIGNMENT:
        return [_align_pair(pair) for pair in pairs]
    workers = min(len(pairs), os.cpu_count() or 1)
    with ProcessPoolExecutor(workers) as pool:
        return list(pool.map(_align_pair, pairs, chunksize=max(1, len(pairs) // (4 * workers))))


def row_failure(row):
    if row is None:
        return "missing row"
    if row.get("error"):
        return str(row["error"])
    if not isinstance(row.get("hyp"), str):
        return "row has no hyp"
    return None


def _tally(entries):
    words = sum(e[0] for e in entries)
    s = sum(e[1] for e in entries)
    d = sum(e[2] for e in entries)
    i = sum(e[3] for e in entries)
    return {"ref_words": words, "S": s, "D": d, "I": i, "errors": s + d + i,
            "wer": round(100 * (s + d + i) / words, 3) if words else None}


def aggregate(clips, ids, norm):
    """Corpus WER, S/D/I and mean per-cluster WER over `ids` (already filtered to one provenance). Clips without
    reference words don't enter WER or the cluster count (`clips_without_reference_words` counts them)."""
    speech = [i for i in ids if clips[i]["counts"][norm][0]]
    out = _tally([clips[i]["counts"][norm] for i in speech])
    clusters = {}
    for clip_id in speech:
        clusters.setdefault(clips[clip_id]["cluster"], []).append(clips[clip_id]["counts"][norm])
    rates = [100 * sum(e[1] + e[2] + e[3] for e in v) / sum(e[0] for e in v) for v in clusters.values()]
    out["clips"] = len(ids)
    out["clips_without_reference_words"] = len(ids) - len(speech)
    out["failed_clips"] = sum(clips[i]["status"] == "failed" for i in ids)
    out["clusters"] = len(clusters)
    out["mean_cluster_wer"] = round(sum(rates) / len(rates), 3) if rates else None
    return out


def repetition_loops(words, ref_words, private=False):
    """N-grams (n <= 8) repeated back to back more often than the reference ever repeats them. Each loop has its
    length in words, repeat count and starting word; `private` leaves the words themselves out (a private suite's
    scores must not carry transcript text)."""
    def runs(seq, n):
        best = {}
        i = 0
        while i + n <= len(seq):
            gram = tuple(seq[i:i + n])
            count = 1
            while seq[i + count * n:i + (count + 1) * n] == list(gram):
                count += 1
            if count > 1:
                if count > best.get(gram, (0, 0))[0]:
                    best[gram] = (count, i)
                i += (count - 1) * n
            i += 1
        return best

    found = []
    for n in range(1, 9):
        threshold = 6 if n == 1 else 4 if n == 2 else 3
        ref_runs = runs(ref_words, n)
        for gram, (count, start) in runs(words, n).items():
            if count >= threshold and count > ref_runs.get(gram, (1, 0))[0]:
                loop = {"ngram_words": n, "repeats": count, "start_word": start}
                if not private:
                    loop["ngram"] = " ".join(gram)
                found.append(loop)
    # Keep the longest loop for overlapping n-grams ("a b a b a b" is also "a b" x3): biggest span first.
    found.sort(key=lambda f: -f["ngram_words"] * f["repeats"])
    return found[:5]


def long_dropouts(ops, min_words=DROPOUT_MIN_WORDS):
    """Runs of deleted reference words (insertions inside a run don't end it; a hit or substitution does).
    Wildcard steps ("w", unsure reference audio) neither extend nor end a run, and positions count every
    alignment step that consumes a reference token or a wildcard."""
    out = []
    ref_pos = run_start = run_len = 0
    for op in ops + "C":
        if op == "D":
            if run_len == 0:
                run_start = ref_pos
            run_len += 1
            ref_pos += 1
        elif op in ("I", "w"):
            continue
        else:
            if run_len >= min_words:
                out.append({"start_word": run_start, "words": run_len})
            run_len = 0
            ref_pos += 1
    return out


def nonspeech_gaps(segments, duration, min_gap=NONSPEECH_MIN_GAP_S):
    spans = sorted((s["start"], s["end"]) for s in segments)
    gaps, cursor = [], 0.0
    for start, end in spans:
        if start - cursor >= min_gap:
            gaps.append((cursor, start))
        cursor = max(cursor, end)
    if duration - cursor >= min_gap:
        gaps.append((cursor, duration))
    return gaps


def run_meeteval(payload, python=VENV_PYTHON):
    worker = Path(__file__).with_name("meeteval_worker.py")
    proc = subprocess.run([str(python), "-I", str(worker)], input=json.dumps(payload), capture_output=True, text=True)
    if proc.returncode != 0:
        return {"error": proc.stderr[-1500:]}
    return json.loads(proc.stdout)


def timing_summary(clips_rows, latency=False):
    """Per-clip wall clock. Latency runs drop each clip's first repeat (warm-up) and pool the rest."""
    audio = proc = 0.0
    times_ms = []
    for row in clips_rows:
        times = row.get("times_s") or ([row["proc_s"]] if row.get("proc_s") is not None else [])
        if not times:
            continue
        kept = times[1:] if latency and len(times) > 1 else times[:1]
        times_ms += [t * 1000 for t in kept]
        audio += row.get("dur") or 0.0
        proc += times[0] if not latency else sum(kept) / len(kept)
    if not times_ms:
        return None
    return {"clips_timed": len(clips_rows), "samples": len(times_ms),
            "p50_ms": round(percentile(times_ms, 0.5), 2), "p95_ms": round(percentile(times_ms, 0.95), 2),
            "rtfx": round(audio / proc, 2) if proc else None,
            "minutes_per_hour": round(60 * proc / audio, 4) if audio else None,
            "audio_s": round(audio, 3), "proc_s": round(proc, 3), "drops_first_repeat": bool(latency)}


def score_run(suite, rows, normalizers, selection=None, engine_family=None, latency=False, meeteval=True,
              meeteval_runner=run_meeteval):
    selection = list(selection) if selection is not None else [row["id"] for row in suite.rows]
    unknown = [clip_id for clip_id in selection if clip_id not in suite.by_id]
    if unknown:
        raise ScoreError(f"selection names clips not in the suite: {unknown[:5]}")
    by_id = index_rows(rows, selection)
    model_family = MODEL_FAMILY.get(engine_family, engine_family)

    clips, failures, excluded = {}, [], []
    ok_ids = []
    for clip_id in selection:
        clip = suite.by_id[clip_id]
        row = by_id.get(clip_id)
        failure = row_failure(row)
        status = "failed" if failure else "ok"
        if model_family and clip.get("ref_produced_by") == model_family:
            status = "excluded"
            excluded.append(clip_id)
        elif failure:
            failures.append({"id": clip_id, "error": failure})
        else:
            ok_ids.append(clip_id)
        clips[clip_id] = {"cluster": clip["cluster_id"], "stratum": clip["stratum"], "provenance": clip["ref_provenance"],
                          "status": status, "counts": {}}

    ref_texts = [suite.by_id[i]["ref_text"] for i in selection]
    hyp_texts = [by_id[i]["hyp"] for i in ok_ids]
    primary_ops = {}
    normalized_kb = {}
    for name, normalizer in normalizers.items():
        refs = dict(zip(selection, normalizer.normalize_many(ref_texts)))
        hyps = dict(zip(ok_ids, normalizer.normalize_many(hyp_texts)))
        aligned = dict(zip(ok_ids, align_all([(refs[i], hyps[i]) for i in ok_ids])))
        for clip_id in selection:
            words = reference_words(refs[clip_id])
            result = aligned.get(clip_id)
            if result is not None:
                clips[clip_id]["counts"][name] = [words, result.substitutions, result.deletions, result.insertions]
                if name == KEYBOARD:
                    primary_ops[clip_id] = result.ops
            else:
                clips[clip_id]["counts"][name] = [words, 0, words, 0]
        if name == KEYBOARD:
            normalized_kb = {"ref": refs, "hyp": hyps}

    groups = {}
    scored = [i for i in selection if clips[i]["status"] != "excluded"]
    for provenance in sorted({clips[i]["provenance"] for i in scored}):
        ids = [i for i in scored if clips[i]["provenance"] == provenance]
        groups[provenance] = {}
        for name in normalizers:
            strata = {}
            for stratum in sorted({clips[i]["stratum"] for i in ids}):
                strata[stratum] = aggregate(clips, [i for i in ids if clips[i]["stratum"] == stratum], name)
            groups[provenance][name] = {"overall": aggregate(clips, ids, name), "strata": strata}

    out = {
        "schema": SCHEMA, "suite_id": suite.suite_id, "suite_sha256": suite.sha256, "corpus_sha256": suite.corpus_sha256,
        "selection_sha256": selection_sha256(selection), "clips_selected": len(selection),
        "engine_family": engine_family, "model_family": model_family,
        "normalizers": {name: n.version for name, n in normalizers.items()},
        "groups": groups, "clips": clips, "failures": failures,
        "provenance_notes": {p: note for p, note in sorted((suite.meta.get("provenance_notes") or {}).items())
                             if p in groups} or None,
        "unsure_reference_clips": sum(1 for i in selection if UNSURE_TOKEN in (suite.by_id[i]["ref_text"] or "")) or None,
        "excluded": {"reason": f"reference produced by the engine's own model family ({model_family})", "ids": excluded}
        if excluded else None,
        "timing": timing_summary([by_id[i] for i in ok_ids], latency=latency),
    }
    if latency and failures and out["timing"]:
        # A latency number from a workload with holes isn't comparable with a complete one.
        out["timing"].update(p50_ms=None, p95_ms=None, incomplete=f"{len(failures)} clips failed")
    if normalized_kb:
        out.update(_behavior_checks(suite, selection, clips, by_id, ok_ids, normalized_kb, primary_ops,
                                    private=suite.meta.get("privacy_tier") == "private"))
    if meeteval and KEYBOARD in normalizers:
        out["meeteval"] = _meeteval(suite, selection, clips, by_id, normalizers[KEYBOARD], meeteval_runner)
    return out


def _behavior_checks(suite, selection, clips, by_id, ok_ids, normalized, ops, private=False):
    silence = {"clips": 0, "clips_with_text": 0, "inserted_words": 0, "minutes": 0.0}
    gap_words = gap_minutes = 0.0
    loops, dropouts = [], []
    for clip_id in selection:
        clip = suite.by_id[clip_id]
        if not reference_words(normalized["ref"][clip_id]):
            if normalized["ref"][clip_id]:
                continue  # all unsure: nothing to judge, not silence either
            silence["clips"] += 1
            silence["minutes"] += clip["dur_s"] / 60
            if clip_id in normalized["hyp"]:
                words = len(normalized["hyp"][clip_id])
                silence["inserted_words"] += words
                silence["clips_with_text"] += words > 0
            continue
        if clip_id not in normalized["hyp"]:
            continue
        found = repetition_loops(normalized["hyp"][clip_id], normalized["ref"][clip_id], private=private)
        if found:
            loops.append({"id": clip_id, "loops": found})
        runs = long_dropouts(ops[clip_id])
        if runs:
            dropouts.append({"id": clip_id, "runs": runs, "words": sum(r["words"] for r in runs)})
        hyp_segments = by_id[clip_id].get("segments")
        if clip.get("segments") and hyp_segments:
            gaps = nonspeech_gaps(clip["segments"], clip["dur_s"])
            gap_minutes += sum(end - start for start, end in gaps) / 60
            for seg in hyp_segments:
                start, end = seg["s"] / 1000, seg["e"] / 1000
                if any(start >= g0 - NONSPEECH_TOLERANCE_S and end <= g1 + NONSPEECH_TOLERANCE_S for g0, g1 in gaps):
                    gap_words += len(seg["text"].split())
    minutes = silence["minutes"] + gap_minutes
    words = silence["inserted_words"] + gap_words
    silence["minutes"] = round(silence["minutes"], 3)
    return {
        "nonspeech": {"silence": silence, "reference_gap_minutes": round(gap_minutes, 3),
                      "reference_gap_inserted_words": int(gap_words), "min_gap_s": NONSPEECH_MIN_GAP_S,
                      "inserted_words_per_minute": round(words / minutes, 3) if minutes else None},
        "repetition_loops": loops,
        "long_dropouts": {"min_words": DROPOUT_MIN_WORDS, "clips": dropouts,
                          "words": sum(d["words"] for d in dropouts)},
    }


def _meeteval(suite, selection, clips, by_id, normalizer, runner):
    """cpWER/tcpWER/DER per provenance group (never pooled across groups). Runs only when the run has speaker
    output; then every selected meeting with timed reference segments counts, and a failed one is scored as an
    empty transcript (all words deleted)."""
    if not any(any(seg.get("spk") for seg in (by_id[i].get("segments") or []))
               for i in selection if clips[i]["status"] == "ok"):
        return {"status": "no speaker output in this run (run with --diarize on the recording path)"}
    groups = {}
    for clip_id in selection:
        clip = suite.by_id[clip_id]
        status = clips[clip_id]["status"]
        if status == "excluded" or not clip.get("segments"):
            continue
        payload = groups.setdefault(clip["ref_provenance"], {"ref": [], "hyp": [], "turns": [], "failed": []})
        ref_words = normalizer.normalize_many([s["text"] for s in clip["segments"]])
        for seg, words in zip(clip["segments"], ref_words):
            payload["ref"].append({"session_id": clip_id, "speaker": seg["speaker"], "start_time": seg["start"],
                                   "end_time": seg["end"], "words": " ".join(words)})
        segments = (by_id[clip_id].get("segments") or []) if status == "ok" else []
        if not segments:
            # MeetEval needs every session in the hypothesis; an empty one deletes every reference word.
            payload["hyp"].append({"session_id": clip_id, "speaker": "none", "start_time": 0.0, "end_time": 0.0, "words": ""})
            if status != "ok":
                payload["failed"].append(clip_id)
            continue
        hyp_words = normalizer.normalize_many([s["text"] for s in segments])
        for seg, words in zip(segments, hyp_words):
            payload["hyp"].append({"session_id": clip_id, "speaker": seg.get("spk") or "unknown",
                                   "start_time": seg["s"] / 1000, "end_time": seg["e"] / 1000, "words": " ".join(words)})
        for turn in by_id[clip_id].get("turns") or []:
            payload["turns"].append({"session_id": clip_id, "speaker": turn["spk"], "start_time": turn["s"] / 1000,
                                     "end_time": turn["e"] / 1000, "words": ""})
    if not groups:
        return {"status": "no selected clip has timed speaker references"}
    out = {"normalizer": normalizer.version, "tcpwer_collar_s": 5.0, "groups": {}}
    for provenance, payload in sorted(groups.items()):
        result = runner({"ref": payload["ref"], "hyp": payload["hyp"], "turns": payload["turns"], "collar": 5.0,
                         "der_collar": 0.25})
        if "sessions" in result:
            totals = {}
            for metric in ("cpwer", "tcpwer"):
                errors = sum(s[metric]["errors"] for s in result["sessions"].values() if metric in s)
                length = sum(s[metric]["length"] for s in result["sessions"].values() if metric in s)
                totals[metric] = round(100 * errors / length, 3) if length else None
            result["totals_pct"] = totals
        result["failed_sessions"] = payload["failed"]
        out["groups"][provenance] = result
        out.setdefault("meeteval", result.get("meeteval"))
    return out


def report(scores, heading=None, timing=None, details=True):
    """The scores as text. `details` adds the per-stratum tables and the non-WER checks."""
    lines = [heading or f"{scores['suite_id']} ({scores['clips_selected']} clips, engine family {scores['engine_family']})"]
    notes = scores.get("provenance_notes") or {}
    for provenance, group in scores["groups"].items():
        if provenance in notes:
            lines.append(f"  [{provenance}] NOTE: {notes[provenance]}")
        for norm, block in group.items():
            o = block["overall"]
            lines.append(f"  [{provenance}] {norm}: corpus WER {o['wer']}% (S {o['S']} D {o['D']} I {o['I']} / {o['ref_words']} words), "
                         f"mean per-cluster WER {o['mean_cluster_wer']}% over {o['clusters']} clusters, {o['failed_clips']} failed"
                         + (f", {o['clips_without_reference_words']} clips without reference words (see non-speech)"
                            if o.get("clips_without_reference_words") else ""))
            for stratum, s in block["strata"].items() if details else ():
                lines.append(f"      {stratum}: WER {s['wer']}% ({s['clips']} clips, {s['failed_clips']} failed)")
    shown = scores["failures"] if details else scores["failures"][:8]
    lines += [f"  FAILED {failure['id']}: {failure['error'][:160]}" for failure in shown]
    if len(shown) < len(scores["failures"]):
        lines.append(f"  ... {len(scores['failures'])} clips failed in all, counted as all deletions")
    if scores.get("excluded"):
        lines.append(f"  EXCLUDED {len(scores['excluded']['ids'])} clips: {scores['excluded']['reason']}")
    if timing:
        lines.append(f"  {timing}")
    if not details:
        return "\n".join(lines)
    nonspeech = scores.get("nonspeech") or {}
    if nonspeech:
        lines.append(f"  non-speech: {nonspeech['silence']['clips_with_text']}/{nonspeech['silence']['clips']} silence clips with text; "
                     f"{nonspeech['inserted_words_per_minute']} inserted words/min")
    for loop in scores.get("repetition_loops") or []:
        lines.append(f"  LOOP {loop['id']}: {loop['loops'][0]}")
    dropouts = scores.get("long_dropouts") or {}
    if dropouts.get("clips"):
        lines.append(f"  DROPOUTS: {dropouts['words']} words in runs >= {dropouts['min_words']} across {len(dropouts['clips'])} clips")
    for provenance, group in ((scores.get("meeteval") or {}).get("groups") or {}).items():
        totals = group.get("totals_pct") or {}
        failed = f", {len(group['failed_sessions'])} failed meetings scored as empty" if group.get("failed_sessions") else ""
        lines.append(f"  MeetEval [{provenance}]: cpWER {totals.get('cpwer')}%, tcpWER {totals.get('tcpwer')}%{failed}"
                     if totals else f"  MeetEval [{provenance}]: {group.get('error', 'no result')[:200]}")
    return "\n".join(lines)
