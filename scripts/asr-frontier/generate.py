#!/usr/bin/env python3
"""Afterword's speech-model benchmark table: ingest bench results, then generate the Swift data file.

benchmarks.json (next to this script) is the single source of truth for the Speed vs accuracy chart
and the frontier the model lists use. It holds aggregate numbers and provenance only, never any
transcript or personal audio. Regenerate after a new run; the UI and ParetoEvaluator need no change.

    # accuracy for every model, from scripts/asr-shootout/score.py --json (labels as in bench-mac.sh)
    python3 -I generate.py ingest-accuracy SCORE_JSON --measured-on "MacBook Air (M4, 32 GB)" --date 2026-12-14 --commit 277e884
    # recordings speed on a device, from scripts/asr-shootout/latency.py --json (30 s clip, scaled to an hour)
    python3 -I generate.py ingest-recordings DEVICE_ID LATENCY_JSON
    # push-to-talk speed on a device, from ptt-gate.sh's output folder (real key-up -> paste, all voices)
    python3 -I generate.py ingest-ptt DEVICE_ID PTT_DIR
    # write Packages/AfterwordCore/.../ModelBenchmarks+Data.swift; --check fails if it is stale
    python3 -I generate.py swift [--check]

Bench labels (bench-mac.sh / ptt-gate.sh) map to model keys through LABELS below.
"""
import json
import re
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
DATA = HERE / "benchmarks.json"
SWIFT = HERE.parent.parent / "Packages/AfterwordCore/Sources/AfterwordCore/Transcription/ModelBenchmarks+Data.swift"

LABELS = {
    "cohere-2b": "cohere/cohere-2.0", "cohere-nano": "cohere/cohere-2.0-nano",
    "fluid-pro": "parakeet/fluid-speech-pro", "fluid-speech-pro": "parakeet/fluid-speech-pro",
    "tdt-v3": "parakeet/parakeet-tdt-v3", "parakeet-tdt-v3": "parakeet/parakeet-tdt-v3",
    "ultra": "parakeet/parakeet-ultra", "parakeet-ultra": "parakeet/parakeet-ultra",
    "redux": "parakeet/parakeet-redux", "parakeet-redux": "parakeet/parakeet-redux",
    "tdt-v2": "parakeet/parakeet-tdt-v2", "parakeet-tdt-v2": "parakeet/parakeet-tdt-v2",
    "wh-turbo": "whisperkit/large-v3-v20240930_turbo", "thewhisper": "whisperkit/thewhisper-large-v3-turbo",
    "wh-compact": "whisperkit/large-v3-v20240930_turbo_632MB", "wh-small": "whisperkit/small",
    "wh-base": "whisperkit/base.en", "wh-tiny": "whisperkit/tiny.en",
    "apple": "apple-speech", "apple-speech": "apple-speech",
}


def load():
    return json.loads(DATA.read_text())


def save(data):
    DATA.write_text(json.dumps(data, indent=1, sort_keys=True, ensure_ascii=False) + "\n")


def device(data, device_id):
    for d in data["devices"]:
        if d["id"] == device_id:
            return d
    raise SystemExit(f"no device {device_id!r} in benchmarks.json; add its provenance first")


def ingest_accuracy(score_path, measured_on, date, commit):
    data = load()
    results = json.loads(Path(score_path).read_text())["results"]
    acc = data["accuracy"]
    acc.update({"measuredOn": measured_on, "date": date, "commit": commit, "wer": {}, "textOnSilence": {}})
    for label, r in results.items():
        key = LABELS[label]
        acc["wer"][key] = r["wer"]
        silence = r["sets"].get("silence", {})
        acc["textOnSilence"][key] = silence.get("text_on_silence", 0)
        acc["silenceClips"] = silence.get("clips", acc.get("silenceClips", 0))
    save(data)


def ingest_recordings(device_id, latency_path):
    data = load()
    job = device(data, device_id)["jobs"].setdefault("recordings", {})
    lat = json.loads(Path(latency_path).read_text())
    job["speed"] = {LABELS[label]: round(v["30 s"]["median_ms"] * 0.12, 1) for label, v in lat.items() if "30 s" in v}
    save(data)


RUN = re.compile(r"^\[(\d+)s [a-z]+\] \[Run.*key-up→paste (\d+) ms")


def ingest_ptt(device_id, ptt_dir):
    """ptt-gate.sh writes PTT_DIR/r<round>-<label>/afterword-dictation-bench-*.log; pool rounds and voices."""
    data = load()
    job = device(data, device_id)["jobs"].setdefault("pushToTalk", {})
    runs = {}
    for log in Path(ptt_dir).glob("r*-*/afterword-dictation-bench-*.log"):
        label = log.parent.name.split("-", 1)[1]
        for line in log.read_text().splitlines():
            m = RUN.match(line)
            if m:
                runs.setdefault(LABELS[label], {}).setdefault(int(m.group(1)), []).append(int(m.group(2)))

    def p95(values):
        ordered = sorted(values)
        return ordered[min(len(ordered) - 1, int(len(ordered) * 0.95 + 0.999999) - 1)]

    job["speed"] = {k: float(statistics.median(v[8])) for k, v in runs.items() if v.get(8)}
    job["detail"] = {
        k: "p95 " + " · ".join(f"{s} s {p95(v[s])} ms" for s in sorted(v)) for k, v in runs.items()
    }
    job["runs"] = {k: sum(len(x) for x in v.values()) for k, v in runs.items()}
    save(data)


def swift(check):
    data = load()
    body = json.dumps(data, indent=1, sort_keys=True, ensure_ascii=False)
    if '"""#' in body:
        raise SystemExit("benchmarks.json contains a raw-string terminator")
    text = (
        "// Generated by scripts/asr-frontier/generate.py from scripts/asr-frontier/benchmarks.json.\n"
        "// Do not edit by hand: change the JSON (or re-ingest a bench run) and run `generate.py swift`.\n\n"
        "extension ModelBenchmarks {\n"
        "    static let generatedJSON = #\"\"\"\n" + body + "\n\"\"\"#\n}\n"
    )
    if check:
        if not SWIFT.exists() or SWIFT.read_text() != text:
            raise SystemExit(f"{SWIFT} is stale: run scripts/asr-frontier/generate.py swift")
        print("ModelBenchmarks+Data.swift matches benchmarks.json")
        return
    SWIFT.write_text(text)
    print("wrote", SWIFT)


def main():
    args = sys.argv[1:]
    if not args:
        raise SystemExit(__doc__)
    cmd = args[0]
    if cmd == "ingest-accuracy":
        opts = dict(zip(args[2::2], args[3::2]))
        ingest_accuracy(args[1], opts["--measured-on"], opts["--date"], opts["--commit"])
    elif cmd == "ingest-recordings":
        ingest_recordings(args[1], args[2])
    elif cmd == "ingest-ptt":
        ingest_ptt(args[1], args[2])
    elif cmd == "swift":
        swift("--check" in args)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
