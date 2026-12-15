"""Synthetic fixtures for the private gold set tests: temporary library roots with fake manifest v3 recordings and
generated audio (tones and noise, or macOS `say`), and a fake Afterword-Mac that answers `--verify-asr-bench`.
Nothing here reads the real library."""

import atexit
import datetime
import json
import math
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import uuid
import wave
from pathlib import Path

RATE = 16_000
TITLE_MARK = "SECRET-TITLE"


def synth_wav(path, pattern, seed=1, rate=RATE):
    """[(seconds, "speech" | "silence")] -> 16 kHz mono WAV. Speech: two tones with a 4 Hz syllable envelope at
    about -20 dBFS; silence: faint noise at about -75 dBFS."""
    rng = random.Random(seed)
    frames = bytearray()
    t = 0
    for seconds, kind in pattern:
        for _ in range(int(seconds * rate)):
            if kind == "speech":
                envelope = 0.55 + 0.45 * math.sin(2 * math.pi * 4 * t / rate)
                value = 0.18 * envelope * (math.sin(2 * math.pi * 220 * t / rate) + 0.5 * math.sin(2 * math.pi * 440 * t / rate))
            else:
                value = rng.uniform(-1, 1) * 0.0002
            frames += struct.pack("<h", max(-32767, min(32767, int(value * 32767))))
            t += 1
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(bytes(frames))
    return Path(path)


def to_aac(wav, out):
    """ADTS AAC, 24 kHz mono 48 kbps (Afterword's capture format)."""
    subprocess.run(["/usr/bin/afconvert", "-f", "adts", "-d", "aac@24000", "-b", "48000", "-c", "1", str(wav), str(out)],
                   check=True, capture_output=True)
    return Path(out)


def say_aac(text, out, voice=None):
    aiff = Path(out).with_suffix(".aiff")
    cmd = ["/usr/bin/say", "-o", str(aiff)] + (["-v", voice] if voice else []) + [text]
    subprocess.run(cmd, check=True, capture_output=True)
    to_aac(aiff, out)
    aiff.unlink()
    return Path(out)


_MEDIA = {}


def shared_media():
    """Generated once per test process (and removed at exit): a 60 s file with speech only from 25 to 50 s, 12 s of
    speech, and 40 s of near-silence, each as ADTS AAC."""
    if not _MEDIA:
        folder = Path(tempfile.mkdtemp(prefix="vault-media-"))
        atexit.register(shutil.rmtree, folder, True)
        _MEDIA["middle"] = to_aac(synth_wav(folder / "m.wav", [(25, "silence"), (25, "speech"), (10, "silence")]),
                                  folder / "middle.aac")
        _MEDIA["short"] = to_aac(synth_wav(folder / "s.wav", [(12, "speech")], seed=2), folder / "short.aac")
        _MEDIA["silent"] = to_aac(synth_wav(folder / "q.wav", [(40, "silence")], seed=3), folder / "silent.aac")
    return dict(_MEDIA)


def iso(moment):
    return moment.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def sha256(path):
    import hashlib
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def add_recording(library, audio, testing=True, trashed_at=None, deleted_at=None, device="appleWatch",
                  origin_app="justPressRecord", created="2025-03-04T10:00:00.000Z", rid=None, title=None):
    """Writes Recordings/<UUID>/{manifest.json, audio} like the app does (manifest v3). Returns the UUID string."""
    rid = rid or str(uuid.uuid4()).upper()
    folder = Path(library) / "Recordings" / rid
    folder.mkdir(parents=True, exist_ok=True)
    name = f"{rid}{Path(audio).suffix}"
    target = folder / name
    target.write_bytes(Path(audio).read_bytes())
    manifest = {"schemaVersion": 3, "id": rid, "createdAt": created, "sourceDevice": "iPhone",
                "audioFilename": name, "durationMs": 1000, "audioByteCount": target.stat().st_size,
                "audioSHA256": sha256(target), "endReason": "userStopped",
                "title": title or f"{TITLE_MARK} {rid[:4]}"}
    if origin_app != "afterword":
        manifest["origin"] = {"app": origin_app, "captureDevice": device, "sourceID": "2025-03-04/10-00-00",
                              "originalFilename": "10-00-00.m4a"}
    else:
        manifest["sourceDevice"] = device
    if testing is not None:
        manifest["testing"] = testing
        manifest["testingModifiedAt"] = created
    if trashed_at:
        manifest["trashedAt"] = iso(trashed_at)
    if deleted_at:
        manifest["deletedAt"] = iso(deleted_at)
        manifest["audioSHA256"] = ""
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2))
    return rid


def update_manifest(library, rid, **changes):
    path = Path(library) / "Recordings" / rid / "manifest.json"
    manifest = json.loads(path.read_text())
    for key, value in changes.items():
        if value is None:
            manifest.pop(key, None)
        else:
            manifest[key] = iso(value) if isinstance(value, datetime.datetime) else value
    path.write_text(json.dumps(manifest, indent=2))


FAKE_APP = r'''#!/usr/bin/env python3
"""A stand-in for Afterword-Mac's --verify-asr-bench (tests only)."""
import json, os, sys
args = sys.argv[1:]
def value(flag):
    return args[args.index(flag) + 1] if flag in args else None
engine, out, manifest = value("--bench-engine"), value("--json-out"), value("--verify-asr-bench")
families = {"cohere-2b": ("cohere", "cohere:cohere-2.0"), "parakeet": ("parakeet", "parakeet:fluid-speech-pro"),
            "large-v3-v20240930_turbo": ("whisperkit", "whisperkit:large-v3-v20240930_turbo"),
            "apple-speech": ("apple-speech", "apple-speech")}
missing = set(filter(None, os.environ.get("FAKE_NOT_INSTALLED", "").split(",")))
family, canonical = families.get(engine, (engine, engine))
scratch = None if os.environ.get("FAKE_NO_SCRATCH") else value("--bench-scratch-dir")
if "--bench-describe" in args:
    described = {"engine_id": family, "canonical": canonical, "variant": canonical.split(":")[-1],
                 "installed": engine not in missing, "model_dir": None}
    if scratch:
        described["scratch_dir"] = scratch
    json.dump(described, open(out, "w"))
    sys.exit(0)
script = json.load(open(os.environ["FAKE_HYPS"]))
with open(out, "w") as handle:
    for line in open(manifest):
        clip = json.loads(line)
        text = script.get(engine, script.get("default", "hello world"))
        if text is None:
            handle.write(json.dumps({"id": clip["id"], "error": "engine failed", "path": "recording"}) + "\n")
            continue
        words = text.split()
        half = len(words) // 2
        segments = [{"s": 0, "e": 1000, "text": " ".join(words[:half]), "spk": None},
                    {"s": 1000, "e": 2000, "text": " ".join(words[half:]), "spk": None}]
        handle.write(json.dumps({"id": clip["id"], "hyp": text, "dur": 2.0, "proc_s": 0.1, "times_s": [0.1],
                                 "distinct_hyps": 1, "path": "recording", "segments": segments}) + "\n")
print("[ASR bench fake] done")
'''


def fake_app(folder, hyps):
    """A fake app script plus the env it needs. `hyps` maps --bench-engine to the text it returns (None = error)."""
    folder = Path(folder)
    app = folder / "fake-afterword"
    app.write_text(FAKE_APP.replace("#!/usr/bin/env python3", f"#!{sys.executable}", 1))
    app.chmod(0o755)
    script = folder / "fake-hyps.json"
    script.write_text(json.dumps(hyps))
    return app, {"FAKE_HYPS": str(script)}
