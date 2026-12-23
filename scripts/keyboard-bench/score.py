#!/usr/bin/env python3
"""Scores a keyboard bench run against the fixtures' known transcripts. No human judgment:
every number is computed from the reference text, the engine's output, and the device's timings.

    python3 -I scripts/keyboard-bench/score.py RESULTS.jsonl FIXTURES/index.json [--out DIR]

Per engine and fixture set: word error rate (WER, after the same normalization of both sides),
exact names/terms kept in the formatted text, text produced on silence, recognition time p50/p95,
the keyboard's peak footprint and lowest headroom, and fixtures that failed or ended the keyboard.
"""

import argparse
import json
from pathlib import Path
import re
import statistics

ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()
ORDINALS = {"one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth", "nine": "ninth", "twelve": "twelfth"}


def number_words(n):
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + ("" if n % 10 == 0 else " " + ONES[n % 10])
    if n < 1000:
        rest = n % 100
        return ONES[n // 100] + " hundred" + ("" if rest == 0 else " " + number_words(rest))
    for size, name in ((10**9, "billion"), (10**6, "million"), (1000, "thousand")):
        if n >= size:
            rest = n % size
            return number_words(n // size) + " " + name + ("" if rest == 0 else " " + number_words(rest))
    return str(n)


def ordinal_words(n):
    words = number_words(n).split()
    last = words[-1]
    if last in ORDINALS:
        words[-1] = ORDINALS[last]
    elif last.endswith("y"):
        words[-1] = last[:-1] + "ieth"
    else:
        words[-1] = last + "th"
    return " ".join(words)


def spell_number(match):
    text = match.group(0)
    if re.fullmatch(r"\d[\d,]*(st|nd|rd|th)", text):
        return " " + ordinal_words(int(re.sub(r"\D", "", text))) + " "
    if ":" in text:
        hours, minutes = text.split(":")
        return " " + number_words(int(hours)) + ("" if int(minutes) == 0 else " " + number_words(int(minutes))) + " "
    if "." in text:
        # The whole part can have thousands commas and the fraction an ordinal suffix ("2,000.0", "3.5th").
        whole, fraction = text.split(".", 1)
        digits = re.sub(r"\D", "", fraction)
        return " " + number_words(int(whole.replace(",", ""))) + " point " + " ".join(ONES[int(d)] for d in digits) + " "
    return " " + number_words(int(text.replace(",", ""))) + " "


FILLERS = {"um", "uh", "erm", "hmm", "mm", "ah"}


def normalize(text):
    """Lowercase words with numbers, currency and percentages spelled out and punctuation removed,
    applied identically to references and outputs. Filler sounds are dropped on both sides, so an
    engine (or cleanup) that removes them isn't charged for it."""
    text = text.lower().replace("’", "'").replace("‘", "'")
    text = re.sub(r"\$(\d[\d,]*(?:\.\d+)?)", r"\1 dollars", text)
    text = re.sub(r"(\d)%", r"\1 percent", text).replace("%", " percent")
    text = text.replace("&", " and ")
    # A clock time comes first: the number pattern matches its hour too.
    text = re.sub(r"\d{1,2}:\d{2}(?!\.?\d)|\d[\d,]*(?:\.\d+)?(?:st|nd|rd|th)?", spell_number, text)
    text = re.sub(r"[-–—/]", " ", text)
    text = re.sub(r"[^a-z0-9' ]", " ", text)
    words = [word.strip("'") for word in text.split()]
    words = [word for word in words if word and word not in FILLERS]
    # "one hundred and twenty five" and "125" (spelled "one hundred twenty five") match.
    numbers = set(ONES) | set(TENS) | {"hundred", "thousand", "million", "billion"}
    return [word for i, word in enumerate(words)
            if not (word == "and" and 0 < i < len(words) - 1 and words[i - 1] in {"hundred", "thousand", "million", "billion"}
                    and words[i + 1] in numbers)]


def edits(reference, hypothesis):
    previous = list(range(len(hypothesis) + 1))
    for i, word in enumerate(reference, 1):
        row = [i]
        for j, other in enumerate(hypothesis, 1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j - 1] + (word != other)))
        previous = row
    return previous[-1]


def percentile(values, q):
    if not values:
        return None
    ordered = sorted(values)
    position = (len(ordered) - 1) * q
    low, high = int(position), min(int(position) + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def score(results_path, index_path):
    fixtures = {item["id"]: item for item in json.loads(Path(index_path).read_text())}
    rows, loads, keyboards = [], [], []
    for line in Path(results_path).read_text().splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if row.get("event") in ("load", "reload"):
            loads.append(row)
        elif row.get("event") == "keyboard":
            keyboards.append(row)
        elif "fixture" in row:
            rows.append(row)
    engines = list(dict.fromkeys(row["engine"] for row in rows))
    sets = list(dict.fromkeys(item["set"] for item in fixtures.values()))
    report = {"engines": {}, "loads": loads, "keyboards": keyboards}
    for engine in engines:
        mine = [row for row in rows if row["engine"] == engine and row["fixture"] in fixtures]
        engine_report = {"sets": {}, "failures": [], "worst": []}
        for set_name in sets:
            in_set = [row for row in mine if fixtures[row["fixture"]]["set"] == set_name]
            if not in_set:
                continue
            words = errors = sentences_wrong = 0
            terms = terms_kept = 0
            texts_on_silence = 0
            for row in in_set:
                fixture = fixtures[row["fixture"]]
                if "error" in row:
                    engine_report["failures"].append({"fixture": row["fixture"], "error": row["error"]})
                output = row.get("formatted") or row.get("raw") or ""
                reference = normalize(fixture["reference"])
                hypothesis = normalize(output)
                if not reference:
                    texts_on_silence += bool(hypothesis)
                    continue
                wrong = edits(reference, hypothesis)
                words += len(reference)
                errors += wrong
                sentences_wrong += wrong > 0
                if wrong:
                    engine_report["worst"].append({
                        "fixture": row["fixture"], "errors": wrong, "words": len(reference),
                        "reference": fixture["reference"], "output": output,
                    })
                for term in fixture.get("terms", []):
                    terms += 1
                    terms_kept += term in output
            entry = {"fixtures": len(in_set)}
            if words:
                entry.update(wer=round(100 * errors / words, 2), words=words,
                             sentenceErrorRate=round(100 * sentences_wrong / max(1, len(in_set)), 1))
            if terms:
                entry["termsKept"] = f"{terms_kept}/{terms}"
            if set_name == "silence":
                entry["textOnSilence"] = texts_on_silence
            engine_report["sets"][set_name] = entry
        speech = [row for row in mine if fixtures[row["fixture"]]["reference"] and "error" not in row]
        all_words = sum(len(normalize(fixtures[row["fixture"]]["reference"])) for row in speech)
        all_errors = sum(edits(normalize(fixtures[row["fixture"]]["reference"]),
                               normalize(row.get("formatted") or row.get("raw") or "")) for row in speech)
        times = [row["recognitionMs"] for row in speech if row.get("pass", 1) == max(r.get("pass", 1) for r in mine)]
        short = [row["recognitionMs"] for row in speech if row["audioSeconds"] <= 10]
        engine_report["overall"] = {
            "wer": round(100 * all_errors / max(1, all_words), 2),
            "recognitionMsP50": percentile(times, 0.5), "recognitionMsP95": percentile(times, 0.95),
            "shortClipMsP50": percentile(short, 0.5),
            "footprintPeakMB": max((row.get("footprintPeakMB", 0) for row in mine), default=None),
            "availableMinMB": min((row["availableMinMB"] for row in mine if row.get("availableMinMB")), default=None),
            "limitMB": max((row.get("limitMB", 0) for row in mine), default=None),
            "failed": sum("error" in row for row in mine),
            "keyboardEnded": sum("keyboard process ended" in row.get("error", "") for row in mine),
        }
        engine_report["worst"] = sorted(engine_report["worst"], key=lambda w: -w["errors"])[:15]
        report["engines"][engine] = engine_report
    return report, sets


def markdown(report, sets):
    engines = list(report["engines"])
    lines = ["# Keyboard bench", "", "WER % by fixture set (lower is better; same normalization for every engine).", ""]
    lines.append("| Set | " + " | ".join(engines) + " |")
    lines.append("|---|" + "---:|" * len(engines))
    for set_name in sets:
        cells = []
        for engine in engines:
            entry = report["engines"][engine]["sets"].get(set_name)
            if not entry:
                cells.append("—")
            elif set_name == "silence":
                cells.append(f"{entry.get('textOnSilence', 0)} with text")
            else:
                cell = f"{entry['wer']:.2f}" if "wer" in entry else "—"
                if "termsKept" in entry:
                    cell += f" (terms {entry['termsKept']})"
                cells.append(cell)
        lines.append(f"| {set_name} | " + " | ".join(cells) + " |")
    lines += ["", "| Engine | WER all | p50 ms | p95 ms | ≤10 s p50 ms | peak footprint MB | min headroom MB | limit MB | failed | keyboard ended |",
              "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for engine in engines:
        o = report["engines"][engine]["overall"]
        fmt = lambda v, f="{:.0f}": "—" if v is None else f.format(v)
        lines.append(f"| {engine} | {o['wer']:.2f} | {fmt(o['recognitionMsP50'])} | {fmt(o['recognitionMsP95'])} | "
                     f"{fmt(o['shortClipMsP50'])} | {fmt(o['footprintPeakMB'], '{:.1f}')} | {fmt(o['availableMinMB'], '{:.1f}')} | "
                     f"{fmt(o['limitMB'])} | {o['failed']} | {o['keyboardEnded']} |")
    if report["loads"]:
        lines += ["", "| Model load (first compiles; reload is cached) | seconds | footprint before → after MB | headroom after MB | Neural Engine rise MB | error |",
                  "|---|---:|---:|---:|---:|---|"]
        for load in report["loads"]:
            lines.append(f"| {load['engine']} {load['event']} | {load['seconds']:.1f} | {load['footprintBeforeMB']:.1f} → {load['footprintAfterMB']:.1f} | "
                         f"{load['availableAfterMB']:.1f} | {load['neuralRiseMB']:.0f} | {load.get('error', '')} |")
    for engine in engines:
        failures = report["engines"][engine]["failures"]
        if failures:
            lines += ["", f"Failures for {engine}:"]
            lines += [f"- {f['fixture']}: {f['error']}" for f in failures[:20]]
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("results", type=Path)
    parser.add_argument("index", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    report, sets = score(args.results, args.index)
    text = markdown(report, sets)
    out = args.out or args.results.parent
    (out / "score.json").write_text(json.dumps(report, indent=1) + "\n")
    (out / "score.md").write_text(text)
    print(text)


if __name__ == "__main__":
    main()
