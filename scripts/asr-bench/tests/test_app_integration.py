"""Opt-in checks of the Mac app's `--verify-asr-bench` (skipped unless AFTERWORD_BENCH_APP names a Debug -O binary).

    AFTERWORD_BENCH_APP=<Afterword-Mac> [AFTERWORD_BENCH_MODELS_ROOT=<models clone>] [AFTERWORD_BENCH_ENGINE=parakeet] \
        python3 -I -B -m unittest discover -s scripts/asr-bench/tests -t scripts/asr-bench -p test_app_integration.py

Never downloads models and never writes outside a temp folder.
"""

import json
import os
import random
import struct
import subprocess
import tempfile
import threading
import time
import unittest
import wave
from pathlib import Path

APP = os.environ.get("AFTERWORD_BENCH_APP")
MODELS = os.environ.get("AFTERWORD_BENCH_MODELS_ROOT")
ENGINE = os.environ.get("AFTERWORD_BENCH_ENGINE", "parakeet")


def write_wav(path, seconds=2.0, rate=16_000):
    rng = random.Random(7)
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(b"".join(struct.pack("<h", rng.randint(-60, 60)) for _ in range(int(seconds * rate))))


@unittest.skipUnless(APP, "set AFTERWORD_BENCH_APP to a Debug -O Afterword-Mac binary")
class AppBenchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def bench(self, clips, *flags, engine=ENGINE):
        manifest = self.dir / "manifest.jsonl"
        manifest.write_text("".join(json.dumps({"id": i, "wav": str(p)}) + "\n" for i, p in clips))
        out = self.dir / f"rows-{len(list(self.dir.iterdir()))}.jsonl"
        cmd = [APP, "--seed-demo", "-ApplePersistenceIgnoreState", "YES", "--verify-asr-bench", str(manifest),
               "--bench-engine", engine, "--json-out", str(out), *flags]
        if MODELS:
            cmd += ["--cohere-models-root", MODELS]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        if "--bench-describe" in flags:
            return proc, [], json.loads(out.read_text()) if out.exists() else None
        return proc, [json.loads(line) for line in out.read_text().splitlines()] if out.exists() else [], None

    def test_a_missing_first_clip_doesnt_stop_the_recording_path(self):
        # Fix 14: warm-up skips to the first loadable clip; the bad clip still gets its own error row.
        good = self.dir / "good.wav"
        write_wav(good)
        proc, rows, _ = self.bench([("missing", self.dir / "nope.wav"), ("good", good)], "--bench-path", "recording")
        self.assertEqual(proc.returncode, 0, proc.stdout[-2000:] + proc.stderr[-2000:])
        by_id = {r["id"]: r for r in rows}
        self.assertIn("error", by_id["missing"])
        self.assertIn("hyp", by_id["good"])

    def test_only_missing_clips_falls_back_to_synthetic_warm_up(self):
        # Fix 14: with nothing loadable, warm-up uses generated audio and every clip is an error row.
        proc, rows, _ = self.bench([("missing", self.dir / "nope.wav")], "--bench-path", "recording")
        self.assertEqual(proc.returncode, 0, proc.stdout[-2000:] + proc.stderr[-2000:])
        self.assertEqual([(r["id"], "error" in r) for r in rows], [("missing", True)])

    def test_stages_off_the_recording_path_are_an_error(self):
        # Fix 15: never label LocalVQE / speaker identification as on when the dictation path can't run them.
        good = self.dir / "good.wav"
        write_wav(good)
        for flag in ("--bench-denoise", "--bench-diarize"):
            proc, rows, _ = self.bench([("good", good)], "--bench-path", "dictation", flag)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("need --bench-path recording", proc.stdout + proc.stderr)
            self.assertEqual(rows, [])

    def test_scratch_dir_keeps_clip_audio_out_of_the_system_temp_folder(self):
        # CBT-29 review fix 3: with --bench-scratch-dir the recording path warms up on synthetic audio and the
        # denoiser writes under the scratch folder, so nothing derived from a (private) clip lands in the system
        # temp folder. A watcher polls the temp folder for the bench's file names during the whole run.
        system_tmp = Path(subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip())
        scratch = self.dir / "scratch"
        good = self.dir / "good.wav"
        write_wav(good, seconds=6.0)
        proc, _, described = self.bench([], "--bench-describe", "--bench-path", "recording", "--bench-scratch-dir", str(scratch))
        self.assertEqual((described or {}).get("scratch_dir"), str(scratch), proc.stdout[-2000:])
        seen, stop = set(), threading.Event()

        def watch():
            while not stop.is_set():
                for entry in os.listdir(system_tmp):
                    if entry.startswith(("afterword-bench-warmup-", "AfterwordDenoise-")):
                        seen.add(entry)
                time.sleep(0.02)

        before = {e for e in os.listdir(system_tmp) if e.startswith(("afterword-bench-warmup-", "AfterwordDenoise-"))}
        watcher = threading.Thread(target=watch, daemon=True)
        watcher.start()
        flags = ["--bench-path", "recording", "--bench-scratch-dir", str(scratch)]
        if os.path.isdir(os.path.expanduser("~/Library/Application Support/Afterword/Models/Denoiser")):
            flags.append("--bench-denoise")
        try:
            proc, rows, _ = self.bench([("good", good)], *flags)
        finally:
            stop.set()
            watcher.join(5)
        self.assertEqual(proc.returncode, 0, proc.stdout[-2000:] + proc.stderr[-2000:])
        self.assertIn("hyp", rows[0])
        self.assertEqual(seen - before, set(), "bench audio appeared in the system temp folder")
        meta = json.loads(Path(str(self.dir / sorted(p.name for p in self.dir.glob("rows-*.jsonl"))[-1]) + ".meta.json").read_text())
        self.assertEqual((meta["scratch_dir"], meta["warmup_source"]), (str(scratch), "synthetic"))
        self.assertEqual([p.name for p in scratch.iterdir()], [], "the scratch folder is left empty")

    def test_no_warm_up_copy_outlives_a_run(self):
        # CBT-29 review fix 3: the clip warm-up used `lazy.compactMap { ... }.first`, which ran twice and left one
        # copy of the first clip's audio in the system temp folder after every run.
        system_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()

        def leftovers():
            return {e for e in os.listdir(system_tmp) if e.startswith("afterword-bench-warmup-")}
        good = self.dir / "good.wav"
        write_wav(good)
        before = leftovers()
        proc, rows, _ = self.bench([("good", good)], "--bench-path", "recording")
        self.assertEqual(proc.returncode, 0, proc.stdout[-2000:] + proc.stderr[-2000:])
        self.assertEqual(leftovers() - before, set())

    def test_apple_speech_reports_its_asset_without_installing_it(self):
        # Fix 16: describe checks the en_US asset without starting a download; a run without it fails clearly.
        proc, _, described = self.bench([], "--bench-describe", engine="apple-speech")
        self.assertIsNotNone(described, proc.stdout[-2000:])
        self.assertIsInstance(described["installed"], bool)
        if not described["installed"]:
            good = self.dir / "good.wav"
            write_wav(good)
            proc, _, _ = self.bench([("good", good)], engine="apple-speech")
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("never downloads", proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
