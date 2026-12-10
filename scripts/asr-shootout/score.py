#!/usr/bin/env python3
"""Scores ASR shootout runs against the keyboard bench's fixed references. No human judgment.

    python3 -I scripts/asr-shootout/score.py FIXTURES/index.json LABEL=rows.jsonl [LABEL=rows.jsonl ...]
        [--latency LABEL=latency.json ...] [--out report.md] [--json report.json]

Each rows file has one {"id", "hyp", "dur", "proc_s"} per clip (upstream cohere-metal `eval`, Afterword
`--verify-asr-bench`, or the nanoattention/WhisperKit adapters in run.sh). Text is normalized exactly as the
keyboard bench does (scripts/keyboard-bench/score.py), so these WERs compare with docs/DECISIONS.md §10.
"""

import argparse
import importlib.util
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("kbscore", HERE.parent / "keyboard-bench" / "score.py")
kb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kb)

SET_ORDER = ["librispeech-clean", "librispeech-other", "fleurs", "noisy-babble-10db", "noisy-babble-5db",
             "noisy-pink-10db", "dictation-tts", "long", "silence"]
SHORT = {"librispeech-clean": "LS clean", "librispeech-other": "LS other", "fleurs": "FLEURS",
         "noisy-babble-10db": "Babble 10", "noisy-babble-5db": "Babble 5", "noisy-pink-10db": "Pink 10",
         "dictation-tts": "Dictation TTS", "long": "Long", "silence": "Silence"}


def load_rows(path):
    rows = {}
    for line in Path(path).read_text().splitlines():
        if line.strip():
            row = json.loads(line)
            rows[row["id"]] = row
    return rows


def score_engine(rows, fixtures):
    sets = {}
    total_words = total_errors = 0
    audio = proc = 0.0
    short_times = []
    missing = 0
    for fid, fixture in fixtures.items():
        row = rows.get(fid)
        if row is None or "error" in row:
            missing += 1
            continue
        entry = sets.setdefault(fixture["set"], {"words": 0, "errors": 0, "clips": 0, "terms": 0, "kept": 0, "silence_text": 0})
        entry["clips"] += 1
        hyp = row.get("hyp") or ""
        reference = kb.normalize(fixture["reference"])
        hypothesis = kb.normalize(hyp)
        if row.get("proc_s") is not None:
            audio += row.get("dur") or fixture["seconds"]
            proc += row["proc_s"]
            if fixture["seconds"] <= 10 and reference:
                short_times.append(row["proc_s"] * 1000)
        if not reference:
            entry["silence_text"] += bool(hypothesis)
            continue
        wrong = kb.edits(reference, hypothesis)
        entry["words"] += len(reference)
        entry["errors"] += wrong
        total_words += len(reference)
        total_errors += wrong
        for term in fixture.get("terms", []):
            entry["terms"] += 1
            entry["kept"] += term in hyp
    out = {"sets": {}, "missing": missing}
    for name, entry in sets.items():
        value = {"clips": entry["clips"]}
        if entry["words"]:
            value["wer"] = round(100 * entry["errors"] / entry["words"], 2)
        if entry["terms"]:
            value["terms"] = f'{entry["kept"]}/{entry["terms"]}'
        if name == "silence":
            value["text_on_silence"] = entry["silence_text"]
        out["sets"][name] = value
    out["wer"] = round(100 * total_errors / max(1, total_words), 2)
    out["rtfx"] = round(audio / proc, 1) if proc else None
    out["short_ms_p50"] = round(kb.percentile(short_times, 0.5), 1) if short_times else None
    out["short_ms_p95"] = round(kb.percentile(short_times, 0.95), 1) if short_times else None
    return out


def markdown(results, latency):
    lines = []
    present = [s for s in SET_ORDER if any(s in r["sets"] for r in results.values())]
    header = "| WER % | " + " | ".join(SHORT[s] for s in present) + " | **All** | RTFx | ≤10 s p50 / p95 ms |"
    lines += [header, "|" + "---|" * (len(present) + 4)]
    for label, r in results.items():
        cells = []
        for s in present:
            v = r["sets"].get(s, {})
            if s == "silence":
                cells.append(f'{v.get("text_on_silence", "–")}/{v.get("clips", 0)} text')
            elif s == "dictation-tts" and "wer" in v:
                cells.append(f'{v["wer"]:.2f} ({v.get("terms", "–")})')
            else:
                cells.append(f'{v["wer"]:.2f}' if "wer" in v else "–")
        speed = f'{r["short_ms_p50"]} / {r["short_ms_p95"]}' if r["short_ms_p50"] is not None else "–"
        missing = f' (missing {r["missing"]})' if r["missing"] else ""
        lines.append(f'| {label}{missing} | ' + " | ".join(cells) + f' | **{r["wer"]:.2f}** | {r["rtfx"] or "–"} | {speed} |')
    if latency:
        clips = sorted({c for v in latency.values() for c in v})
        lines += ["", "| Warm latency, median ms | " + " | ".join(clips) + " |", "|" + "---|" * (len(clips) + 1)]
        for label, values in latency.items():
            lines.append(f"| {label} | " + " | ".join(
                f'{values[c]:.1f}' if isinstance(values.get(c), (int, float)) else "–" for c in clips) + " |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("index", type=Path)
    parser.add_argument("runs", nargs="+", help="LABEL=rows.jsonl")
    parser.add_argument("--latency", nargs="*", default=[], help="LABEL=latency.json ({clip: median ms})")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()
    fixtures = {item["id"]: item for item in json.loads(args.index.read_text())}
    results = {}
    for run in args.runs:
        label, path = run.split("=", 1)
        results[label] = score_engine(load_rows(path), fixtures)
    latency = {}
    for item in args.latency:
        label, path = item.split("=", 1)
        latency[label] = json.loads(Path(path).read_text())
    text = markdown(results, latency)
    print(text)
    if args.out:
        args.out.write_text(text)
    if args.json:
        args.json.write_text(json.dumps({"results": results, "latency": latency}, indent=2))


if __name__ == "__main__":
    main()
