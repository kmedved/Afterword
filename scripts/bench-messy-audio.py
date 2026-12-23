#!/usr/bin/env python3
"""Messy, quiet, muffled, noisy, and whispered audio benchmark across Afterword's ASR engines.

Generates controlled degraded WAV suites from fixed-reference speech clips (`fixtures-v1`)
plus macOS `say -v Whisper` utterances and silence/room-tone clips, then runs Afterword's
real `--verify-asr-bench` engines across both untouched audio and active-RMS loudness
normalization (A/B test) to measure:
  - WER across clean, -18/-30/-40 dB quiet, muffled low-pass + reverb, pink 5/0 dB SNR,
    babble 5 dB SNR, synthetic whisper, quiet whisper, and silence/room-tone hallucination rate.
  - Whether software normalization clears Astra's adoption bar:
      >= 10% relative whispered/messy WER improvement,
      <= 0.5 pp clean-speech regression,
      0 silence/room-tone hallucinations.

Usage:
  python3 scripts/bench-messy-audio.py --app-bin <Afterword-Mac-Debug-binary>
"""

import argparse
import array
import importlib.util
import json
import math
import os
import random
import subprocess
import sys
import wave
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCORE_SPEC = importlib.util.spec_from_file_location(
    "kbscore", REPO_ROOT / "scripts" / "keyboard-bench" / "score.py"
)
kb = importlib.util.module_from_spec(SCORE_SPEC)
SCORE_SPEC.loader.exec_module(kb)

SR = 16_000

WHISPER_PROMPTS = [
    "good example just now i was trying to type out below on the keyboard",
    "our autocorrect and our transcriptions are not doing a great job right now",
    "let us make sure we keep local logs so we can figure out how to improve going forward",
    "there are probably a ton of typos getting through when i speak quietly",
    "please send the updated meeting notes before tomorrow morning",
    "i need to check whether the keyboard caught that missed space between words",
    "can you push the release build to my phone once the tests pass",
    "the microphone was a little far away and the audio sounded muffled",
    "we should compare cohere two b cohere nano parakeet and apple speech",
    "make sure we never record passwords credit cards or search fields",
    "let me know if we can move the call from Tuesday to Wednesday afternoon",
    "hold right option to dictate and release when you finish speaking",
]


def read_wav_f32(path: Path) -> list[float]:
    with wave.open(str(path), "rb") as w:
        assert w.getnchannels() == 1, f"expected mono: {path}"
        assert w.getsampwidth() == 2, f"expected 16-bit: {path}"
        assert w.getframerate() == SR, f"expected {SR} Hz: {path} ({w.getframerate()})"
        raw = array.array("h")
        raw.frombytes(w.readframes(w.getnframes()))
    scale = 1.0 / 32768.0
    return [s * scale for s in raw]


def write_wav_f32(path: Path, samples: list[float]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pcm = array.array(
        "h",
        (max(-32768, min(32767, int(round(s * 32767.0)))) for s in samples),
    )
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm.tobytes())


def db_to_lin(db: float) -> float:
    return 10.0 ** (db / 20.0)


def rms(samples: list[float]) -> float:
    if not samples:
        return 0.0
    return math.sqrt(sum(x * x for x in samples) / len(samples))


def pink_noise(n: int, seed: int) -> list[float]:
    """Paul Kellet 3-pole pink noise filter, unit RMS."""
    rng = random.Random(seed)
    b0 = b1 = b2 = 0.0
    out = [0.0] * n
    for i in range(n):
        w = rng.uniform(-1.0, 1.0)
        b0 = 0.99765 * b0 + w * 0.0990460
        b1 = 0.96300 * b1 + w * 0.2965164
        b2 = 0.57000 * b2 + w * 1.0526913
        out[i] = b0 + b1 + b2 + w * 0.1848
    r = rms(out) or 1.0
    inv = 1.0 / r
    return [x * inv for x in out]


def lowpass_and_reverb(samples: list[float], cutoff_hz: float = 1800.0) -> list[float]:
    """2-stage RC low-pass (simulating muffled/hand-over-mic) + light room reflections."""
    rc = 1.0 / (2.0 * math.pi * cutoff_hz)
    dt = 1.0 / SR
    a = dt / (rc + dt)
    buf = samples[:]
    for _ in range(2):
        y = 0.0
        nxt = [0.0] * len(buf)
        for i, x in enumerate(buf):
            y += a * (x - y)
            nxt[i] = y
        buf = nxt
    # Early reflections at 18 ms, 37 ms, 61 ms
    taps = [(int(0.018 * SR), 0.30), (int(0.037 * SR), 0.20), (int(0.061 * SR), 0.12)]
    out = buf[:]
    n = len(out)
    for delay, gain in taps:
        for i in range(delay, n):
            out[i] += gain * buf[i - delay]
    return out


def active_rms_normalize(
    samples: list[float],
    target_dbfs: float = -20.0,
    max_gain_db: float = 18.0,
    speech_gate_dbfs: float = -52.0,
) -> list[float]:
    """Active-speech RMS normalization with a silence/noise-floor gate and tanh soft limiter.

    Measures 20 ms frame RMS, takes the 90th-percentile frame (`p90`) as active speech energy,
    and refuses to boost clips whose active energy doesn't clearly rise above `speech_gate_dbfs`
    or lacks speech-like crest/modulation above the 10th-percentile noise floor (`p90 - p10 >= 6 dB`).
    """
    frame = 320  # 20 ms
    if len(samples) < frame:
        return samples
    frame_dbs = []
    for off in range(0, len(samples) - frame + 1, frame):
        seg = samples[off : off + frame]
        r = math.sqrt(sum(x * x for x in seg) / frame)
        db = 20.0 * math.log10(max(r, 1e-6))
        frame_dbs.append(db)
    frame_dbs.sort()
    p10 = frame_dbs[int(0.10 * (len(frame_dbs) - 1))]
    p90 = frame_dbs[int(0.90 * (len(frame_dbs) - 1))]
    # Silence / flat stationary room-tone gate: never amplify pure room noise!
    if p90 < speech_gate_dbfs or (p90 - p10) < 6.0:
        return samples
    needed_db = target_dbfs - p90
    if needed_db <= 1.0:
        return samples
    gain = db_to_lin(min(needed_db, max_gain_db))
    # Soft tanh ceiling at -1 dBFS (~0.891)
    ceil = 0.891
    inv_ceil = 1.0 / ceil
    return [ceil * math.tanh((x * gain) * inv_ceil) for x in samples]


def synthesize_whisper_clips(out_dir: Path) -> list[dict]:
    out_dir.mkdir(parents=True, exist_ok=True)
    clips = []
    for i, text in enumerate(WHISPER_PROMPTS):
        aiff = out_dir / f"whisper-{i:02d}.aiff"
        wav = out_dir / f"whisper-{i:02d}.wav"
        if not wav.exists():
            subprocess.run(["say", "-v", "Whisper", "-r", "170", "-o", str(aiff), text], check=True)
            subprocess.run(
                ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav)],
                check=True,
            )
            aiff.unlink(missing_ok=True)
        samples = read_wav_f32(wav)
        clips.append(
            {
                "id": f"whisper-synth-{i:02d}",
                "set": "whisper_synth",
                "wav": str(wav),
                "reference": text,
                "seconds": len(samples) / SR,
            }
        )
    return clips


def build_suite(fixtures_dir: Path, work_dir: Path, max_per_source: int = 8) -> list[dict]:
    index = json.loads((fixtures_dir / "index.json").read_text())
    by_set: dict[str, list[dict]] = {}
    for row in index:
        by_set.setdefault(row["set"], []).append(row)

    # 24 base speech clips (8 LS-clean, 8 LS-other, 8 dictation-tts)
    base_clips = (
        by_set.get("librispeech-clean", [])[:max_per_source]
        + by_set.get("librispeech-other", [])[:max_per_source]
        + by_set.get("dictation-tts", [])[:max_per_source]
    )
    babble5_clips = by_set.get("noisy-babble-5db", [])[:16]

    audio_dir = work_dir / "wavs"
    audio_dir.mkdir(parents=True, exist_ok=True)
    manifest: list[dict] = []

    def add_clip(cid: str, cset: str, samples: list[float], ref: str):
        p = audio_dir / f"{cid}.wav"
        if not p.exists():
            write_wav_f32(p, samples)
        manifest.append(
            {"id": cid, "set": cset, "wav": str(p), "reference": ref, "seconds": len(samples) / SR}
        )

    for idx_i, item in enumerate(base_clips):
        src = fixtures_dir / item["file"]
        clean = read_wav_f32(src)
        ref = item["reference"]
        bid = item["id"]
        sig_rms = rms(clean) or 0.05

        # 1. Clean baseline
        add_clip(f"clean__{bid}", "clean", clean, ref)
        # 2. Quiet -18 dB, -30 dB, -40 dB
        for db in (-18, -30, -40):
            g = db_to_lin(db)
            add_clip(f"quiet{abs(db)}__{bid}", f"quiet_{db}dB", [x * g for x in clean], ref)
        # 3. Muffled low-pass 1.8 kHz + mild room reverb + -18 dB
        muffled = lowpass_and_reverb(clean, cutoff_hz=1800.0)
        g18 = db_to_lin(-18.0)
        add_clip(f"muffled__{bid}", "muffled_lp1800_-18dB", [x * g18 for x in muffled], ref)
        # 4. Pink noise at +5 dB SNR and 0 dB SNR
        noise = pink_noise(len(clean), seed=1000 + idx_i)
        for snr_db in (5, 0):
            noise_scale = sig_rms / db_to_lin(snr_db)
            mixed = [max(-0.99, min(0.99, s + n * noise_scale)) for s, n in zip(clean, noise)]
            add_clip(f"pink{snr_db}__{bid}", f"noisy_pink_{snr_db}dB", mixed, ref)

    # 5. Real multi-talker babble 5 dB from fixtures-v1
    for item in babble5_clips:
        src = fixtures_dir / item["file"]
        manifest.append(
            {
                "id": f"babble5__{item['id']}",
                "set": "noisy_babble_5dB",
                "wav": str(src),
                "reference": item["reference"],
                "seconds": item["seconds"],
            }
        )

    # 6. Synthetic whisper (normal + quiet -18 dB with -55 dBFS room floor)
    whisper_clips = synthesize_whisper_clips(work_dir / "whisper_raw")
    for idx_i, wc in enumerate(whisper_clips):
        manifest.append(wc)
        w_samples = read_wav_f32(Path(wc["wav"]))
        floor = pink_noise(len(w_samples), seed=5000 + idx_i)
        floor_gain = db_to_lin(-55.0)
        g18 = db_to_lin(-18.0)
        quiet_w = [s * g18 + n * floor_gain for s, n in zip(w_samples, floor)]
        add_clip(f"whisper_quiet18__{idx_i:02d}", "whisper_quiet_-18dB", quiet_w, wc["reference"])

    # 7. Silence & room-tone hallucination gate (6 clips: pure silence + -65/-55/-45 dBFS room tone)
    add_clip("silence__zero_3s", "silence_roomtone", [0.0] * (3 * SR), "")
    add_clip("silence__zero_6s", "silence_roomtone", [0.0] * (6 * SR), "")
    for idx_i, floor_db in enumerate((-65, -55, -48, -42)):
        n = pink_noise(4 * SR, seed=9000 + idx_i)
        g = db_to_lin(floor_db)
        add_clip(f"silence__room_{abs(floor_db)}dB", "silence_roomtone", [x * g for x in n], "")

    return manifest


def build_normalized_suite(base_manifest: list[dict], work_dir: Path, max_gain_db: float) -> list[dict]:
    tag = f"norm{int(max_gain_db)}dB"
    out_dir = work_dir / f"wavs_{tag}"
    out_dir.mkdir(parents=True, exist_ok=True)
    out = []
    for item in base_manifest:
        p = out_dir / f"{item['id']}.wav"
        if not p.exists():
            samples = read_wav_f32(Path(item["wav"]))
            norm = active_rms_normalize(samples, target_dbfs=-20.0, max_gain_db=max_gain_db)
            write_wav_f32(p, norm)
        out.append({**item, "wav": str(p)})
    return out


def run_engine(app_bin: Path, manifest_path: Path, engine: str, out_jsonl: Path, extra_args: list[str]):
    cmd = [
        str(app_bin),
        "--seed-demo",  # the app opens its demo library, never the real one
        "-ApplePersistenceIgnoreState",
        "YES",
        "--verify-asr-bench",
        str(manifest_path),
        "--bench-engine",
        engine,
        "--json-out",
        str(out_jsonl),
    ] + extra_args
    print(f"Running: {' '.join(cmd)}", flush=True)
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        print(res.stdout[-1500:], file=sys.stderr)
        print(res.stderr[-1500:], file=sys.stderr)
        raise RuntimeError(f"Engine {engine} failed (exit {res.returncode})")


def score_run(rows_path: Path, manifest: list[dict]) -> dict:
    rows = {}
    for line in rows_path.read_text().splitlines():
        if line.strip():
            r = json.loads(line)
            rows[r["id"]] = r
    by_set: dict[str, dict] = {}
    for item in manifest:
        s = item["set"]
        st = by_set.setdefault(s, {"words": 0, "errors": 0, "clips": 0, "hallucinations": 0})
        st["clips"] += 1
        hyp_raw = rows.get(item["id"], {}).get("hyp", "")
        ref = kb.normalize(item["reference"])
        hyp = kb.normalize(hyp_raw)
        if not ref:
            if hyp:
                st["hallucinations"] += 1
        else:
            st["words"] += len(ref)
            st["errors"] += kb.edits(ref, hyp)
    out = {}
    for s, st in by_set.items():
        if st["words"] > 0:
            out[s] = {"wer": round(100.0 * st["errors"] / st["words"], 2), "words": st["words"], "errors": st["errors"]}
        else:
            out[s] = {"hallucinations": st["hallucinations"], "clips": st["clips"]}
    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app-bin", type=Path, required=True)
    parser.add_argument(
        "--fixtures",
        type=Path,
        default=Path.home() / "Library/Caches/afterword-keyboard-bench/fixtures-v1",
    )
    parser.add_argument("--work-dir", type=Path, default=Path("/tmp/messy-audio-bench"))
    parser.add_argument("--thewhisper-dir", type=Path, default=Path("/tmp/asr-shootout/thewhisper/model"))
    args = parser.parse_args()

    args.work_dir.mkdir(parents=True, exist_ok=True)
    print("Building messy/quiet/muffled/whispered audio suite...", flush=True)
    base_manifest = build_suite(args.fixtures, args.work_dir)
    norm12_manifest = build_normalized_suite(base_manifest, args.work_dir, max_gain_db=12.0)
    norm24_manifest = build_normalized_suite(base_manifest, args.work_dir, max_gain_db=24.0)

    def write_manifest(name: str, items: list[dict]) -> Path:
        p = args.work_dir / f"manifest-{name}.jsonl"
        p.write_text("\n".join(json.dumps({"id": x["id"], "wav": x["wav"]}) for x in items) + "\n")
        return p

    m_raw = write_manifest("raw", base_manifest)
    m_n12 = write_manifest("norm12", norm12_manifest)
    m_n24 = write_manifest("norm24", norm24_manifest)

    runs: list[tuple[str, str, Path, list[dict], list[str]]] = [
        ("Cohere 2B (raw)", "cohere-2b", m_raw, base_manifest, []),
        ("Cohere 2B (+12dB norm)", "cohere-2b", m_n12, norm12_manifest, []),
        ("Cohere 2B (+24dB norm)", "cohere-2b", m_n24, norm24_manifest, []),
        ("Cohere Nano (raw)", "cohere-nano", m_raw, base_manifest, []),
        ("Cohere Nano (+12dB norm)", "cohere-nano", m_n12, norm12_manifest, []),
        ("Cohere Nano (+24dB norm)", "cohere-nano", m_n24, norm24_manifest, []),
        ("Parakeet v3 (raw)", "parakeet", m_raw, base_manifest, []),
        ("Parakeet v3 (+24dB norm)", "parakeet", m_n24, norm24_manifest, []),
        ("Apple Speech (raw)", "apple-speech", m_raw, base_manifest, []),
        ("Apple Speech (+24dB norm)", "apple-speech", m_n24, norm24_manifest, []),
    ]
    if args.thewhisper_dir.exists():
        runs.append(
            ("TheWhisper (raw)", "whisperkit", m_raw, base_manifest, ["--whisperkit-model-folder", str(args.thewhisper_dir)])
        )
        runs.append(
            ("TheWhisper (+24dB norm)", "whisperkit", m_n24, norm24_manifest, ["--whisperkit-model-folder", str(args.thewhisper_dir)])
        )

    all_scores = {}
    for label, engine, mpath, items, extra in runs:
        slug = label.lower().replace(" ", "_").replace("(", "").replace(")", "").replace("+", "p")
        out_jsonl = args.work_dir / f"rows-{slug}.jsonl"
        run_engine(args.app_bin, mpath, engine, out_jsonl, extra)
        all_scores[label] = score_run(out_jsonl, items)

    sets = [
        "clean",
        "quiet_-18dB",
        "quiet_-30dB",
        "quiet_-40dB",
        "muffled_lp1800_-18dB",
        "noisy_pink_5dB",
        "noisy_pink_0dB",
        "noisy_babble_5dB",
        "whisper_synth",
        "whisper_quiet_-18dB",
        "silence_roomtone",
    ]
    short = {
        "clean": "Clean",
        "quiet_-18dB": "-18 dB",
        "quiet_-30dB": "-30 dB",
        "quiet_-40dB": "-40 dB",
        "muffled_lp1800_-18dB": "Muffled",
        "noisy_pink_5dB": "Pink 5dB",
        "noisy_pink_0dB": "Pink 0dB",
        "noisy_babble_5dB": "Babble 5dB",
        "whisper_synth": "Whisper",
        "whisper_quiet_-18dB": "Whisper -18dB",
        "silence_roomtone": "Silence Halluc",
    }
    header = "| Engine / Gain | " + " | ".join(short[s] for s in sets) + " |"
    sep = "|" + "---|" * (len(sets) + 1)
    lines = [header, sep]
    for label, sc in all_scores.items():
        cells = []
        for s in sets:
            v = sc.get(s, {})
            if s == "silence_roomtone":
                cells.append(f"{v.get('hallucinations', 0)}/{v.get('clips', 0)}")
            else:
                cells.append(f"{v['wer']:.2f}%" if "wer" in v else "–")
        lines.append(f"| {label} | " + " | ".join(cells) + " |")
    table = "\n".join(lines)
    print("\n=== MESSY / QUIET / MUFFLED / WHISPERED AUDIO RESULTS ===\n")
    print(table)
    (args.work_dir / "summary.md").write_text(table + "\n")
    (args.work_dir / "summary.json").write_text(json.dumps(all_scores, indent=2))


if __name__ == "__main__":
    main()
