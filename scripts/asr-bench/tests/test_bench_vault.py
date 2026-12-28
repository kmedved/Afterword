import argparse
import array
import contextlib
import io
import json
import math
import shutil
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

import bench_vault
import run
from asrbench import ledger, suite
from asrbench.util import sha256_file, sha256_text
from tests.helpers import normalizers

RATE = bench_vault.RATE
WINDOW = 10


def second(level, quiet=20, channels=1, only=None):
    """One second of 24 kHz audio: 0.6 s of tone at `level`, then 0.4 s of room at `quiet`."""
    out = array.array("h")
    for i in range(RATE):
        value = int((level if i < 0.6 * RATE else quiet) * math.sin(i * 0.2))
        out.extend(value if only in (None, c) else 0 for c in range(channels))
    return out.tobytes()


def power(pcm):
    return sum(x * x for x in array.array("h", pcm))


SPEECH = [second(4000 + 1000 * k) for k in range(7)]  # each second of a week-long cycle is a different loudness
HUM = second(100, quiet=100)  # -53 dBFS, steady
LOUD_ROOM = second(1500, quiet=1000)  # speech 3.5 dB over a -33 dBFS room


class VaultCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.library = self.tmp / "library"
        self.vault = self.library / "BenchVault"
        self.out = io.StringIO()

    def recording(self, number, seconds=200, device="appleWatch", app="justPressRecord", chunks=SPEECH, channels=1,
                  aac=False, **fields):
        rid = f"{number:08d}-0000-4000-8000-000000000000"
        folder = self.library / "Recordings" / rid
        (folder / "transcripts").mkdir(parents=True)
        (folder / "transcripts/whisperkit.json").write_text('{"text": "SECRET ENGINE WORDS"}')
        with wave.open(str(folder / "audio.wav"), "wb") as out:
            out.setnchannels(channels)
            out.setsampwidth(2)
            out.setframerate(RATE)
            out.writeframes(b"".join(chunks[k % len(chunks)] for k in range(seconds)))
        name = "audio.wav"
        if aac:  # as the library's recordings are
            name = "audio.m4a"
            subprocess.run(["/usr/bin/afconvert", "-f", "m4af", "-d", "aac", str(folder / "audio.wav"), str(folder / name)], check=True)
        manifest = {"schemaVersion": 3, "id": rid, "createdAt": "2026-01-02T03:04:05.678Z", "sourceDevice": "mac",
                    "audioFilename": name, "durationMs": seconds * 1000, "title": "SECRET TITLE",
                    "audioSHA256": sha256_file(folder / name), "localeIdentifier": "en_US",
                    "origin": {"app": app, "captureDevice": device}}
        manifest.update(fields)
        (folder / "manifest.json").write_text(json.dumps(manifest))
        return rid

    def sample(self, count, vault=None, **kwargs):
        with contextlib.redirect_stdout(self.out):
            vault = vault or self.vault
            if not kwargs.get("dry_run"):
                vault.mkdir(exist_ok=True)
            return bench_vault.sample(self.library, vault, count, WINDOW, 162, **kwargs)

    def excerpts(self, vault=None):
        return bench_vault.load_manifest(vault or self.vault)["excerpts"]

    def library_state(self):
        root = self.library / "Recordings"
        return {str(p.relative_to(root)): (p.stat().st_mtime_ns, sha256_file(p)) for p in root.rglob("*") if p.is_file()}


class SampleTests(VaultCase):
    def test_takes_each_source_in_turn_and_only_usable_recordings(self):
        watch = [self.recording(n) for n in range(1, 5)]
        phone = self.recording(5, device="iPhone")
        self.recording(6, seconds=170)
        self.recording(7, trashedAt="2026-01-03T00:00:00Z")
        self.recording(8, deletedAt="2026-01-03T00:00:00Z")
        self.recording(9, localeIdentifier="ru_RU")
        shutil.rmtree(self.library / "Recordings" / self.recording(10) / "transcripts")
        (self.library / "Recordings" / self.recording(11) / "audio.wav").unlink()
        (self.library / "Recordings" / self.recording(12) / "manifest.json").write_text("{")
        before = self.library_state()
        self.assertEqual(self.sample(2), 0)
        self.assertEqual({e["stratum"] for e in self.excerpts()}, {"appleWatch/justPressRecord", "iPhone/justPressRecord"})
        self.assertIn(phone, {e["recording_id"] for e in self.excerpts()})
        self.assertEqual(self.sample(40), 0)
        self.assertEqual({e["recording_id"] for e in self.excerpts()}, {*watch, phone, "00000010-0000-4000-8000-000000000000"})
        self.assertIn("1 unreadable manifests", self.out.getvalue())
        self.assertEqual(self.library_state(), before, "the recordings are only read")

    def test_an_excerpt_is_the_recording_from_its_offset(self):
        rid = self.recording(1)
        self.sample(1)
        (excerpt,) = self.excerpts()
        with wave.open(str(self.library / "Recordings" / rid / "audio.wav")) as source:
            source.setpos(excerpt["offset_s"] * RATE)
            expected = source.readframes(WINDOW * RATE)
        with wave.open(str(self.vault / excerpt["audio"])) as cut:
            self.assertEqual((cut.getnchannels(), cut.getsampwidth(), cut.getframerate()), (1, 2, RATE))
            self.assertEqual(cut.readframes(cut.getnframes()), expected)
        self.assertEqual(excerpt["audio_sha256"], sha256_file(self.vault / excerpt["audio"]))
        self.assertEqual((excerpt["recording_id"], excerpt["dur_s"], excerpt["active_fraction"]), (rid, 10.0, 1.0))
        self.assertGreater(excerpt["snr_db"], 30)
        self.assertEqual(excerpt["library_transcripts"], ["whisperkit"])
        self.assertNotIn("SECRET", (self.vault / "manifest.json").read_text())

    def test_the_same_seed_gives_the_same_excerpts_in_one_go_or_several(self):
        for n in range(1, 7):
            self.recording(n, device="appleWatch" if n < 5 else "iPhone")
        other = self.tmp / "other"
        self.sample(5, vault=other)
        self.sample(2)
        first = self.excerpts()
        self.sample(2)
        self.assertEqual(self.excerpts(), first, "nothing to add")
        self.sample(5)
        self.assertEqual(self.excerpts(), self.excerpts(other))
        self.assertEqual(self.excerpts()[:2], first)
        with self.assertRaisesRegex(SystemExit, "use another --vault"):
            bench_vault.sample(self.library, self.vault, 5, WINDOW, 7)

    def test_passes_over_a_quiet_recording_and_one_that_changed(self):
        hum, changed = self.recording(1, chunks=[HUM]), self.recording(2, audioSHA256="0" * 64)
        good = self.recording(3)
        self.assertEqual(self.sample(3), 1)
        self.assertEqual([e["recording_id"] for e in self.excerpts()], [good])
        self.assertEqual(bench_vault.load_manifest(self.vault)["passed_over"], {hum: "mostly quiet"})
        self.assertIn(f"ERROR {changed}: the audio doesn't match", self.out.getvalue())
        self.assertEqual(list(self.vault.glob(".sample-*")), [])

    def test_cuts_the_right_seconds_from_aac(self):
        rid = self.recording(1, aac=True)
        self.assertEqual(self.sample(1), 0, self.out.getvalue())
        (excerpt,) = self.excerpts()
        with wave.open(str(self.vault / excerpt["audio"])) as cut, \
                wave.open(str(self.library / "Recordings" / rid / "audio.wav")) as source:
            source.setpos(excerpt["offset_s"] * RATE)
            for _ in range(WINDOW):
                self.assertAlmostEqual(power(cut.readframes(RATE)) / power(source.readframes(RATE)), 1, delta=0.05)

    def test_a_call_keeps_both_sides(self):
        self.recording(1, chunks=[second(8000, channels=2, only=1)], channels=2, aac=True, audioLayout="stereoMeOthers")
        self.assertEqual(self.sample(1), 0, "the other side alone is still sound")

    def test_a_loud_room_is_not_mistaken_for_silence(self):
        # Real recordings at 5 dB SNR with 400 words in 3 minutes looked 7% active against their own noise floor.
        rid = self.recording(1, chunks=[LOUD_ROOM])
        self.assertEqual(self.sample(1), 0)
        (excerpt,) = self.excerpts()
        self.assertEqual((excerpt["recording_id"], excerpt["active_fraction"]), (rid, 1.0))
        self.assertLess(excerpt["snr_db"], 6)

    def test_a_dry_run_names_the_picks_and_writes_nothing(self):
        for n in range(1, 4):
            self.recording(n)
        self.sample(2, dry_run=True)
        self.assertFalse(self.vault.exists())
        planned = [line.split()[2] for line in self.out.getvalue().splitlines() if "would cut" in line]
        self.sample(2)
        self.assertEqual([e["recording_id"] for e in self.excerpts()], planned)

    def test_the_vault_stays_out_of_the_library_and_the_repo(self):
        bench_vault.check_location(self.vault, self.library)
        bench_vault.check_location(self.tmp / "elsewhere", self.library)
        for bad in (self.library, self.tmp, self.library / "Recordings/x", self.library / "Models"):
            with self.assertRaisesRegex(SystemExit, "overlaps the library"):
                bench_vault.check_location(bad, self.library)
        with self.assertRaisesRegex(SystemExit, "overlaps the library"):
            bench_vault.check_location(bench_vault.LIBRARY / "Recordings", self.library)
        with self.assertRaisesRegex(SystemExit, "git checkout"):
            bench_vault.check_location(Path(__file__).parent / "vault", self.library)


class Listener:
    """Stands in for afconvert and `codex exec`: gives the next answer (a dict, or an exit's stderr)."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.sent = []

    def __call__(self, cmd, **kwargs):
        if cmd[0] == "/usr/bin/afconvert":
            shutil.copy(cmd[-2], cmd[-1])
            return subprocess.CompletedProcess(cmd, 0, "", "")
        folder = Path(cmd[cmd.index("-C") + 1])
        self.sent.append({"cmd": cmd, "files": {p.name: sha256_file(p) for p in folder.iterdir()},
                          "text": " ".join(cmd) + "".join(p.read_text() for p in folder.iterdir() if p.suffix != ".wav")})
        answer = self.answers.pop(0)
        if isinstance(answer, str):
            return subprocess.CompletedProcess(cmd, 1, "", answer)
        Path(cmd[cmd.index("-o") + 1]).write_text(json.dumps(answer))
        return subprocess.CompletedProcess(cmd, 0, "", "")


def heard(transcript):
    return {"heard": True, "transcript": transcript, "defects": [], "notes": ""}


class LabelCase(VaultCase):
    """Starts from a vault with three excerpts, cut once for all these tests."""

    @classmethod
    def setUpClass(cls):
        made = VaultCase()
        made.setUp()
        cls.addClassCleanup(made.doCleanups)
        cls.recordings = [made.recording(n) for n in range(1, 4)]
        made.sample(3)
        cls.sampled = made.vault

    def setUp(self):
        super().setUp()
        shutil.copytree(self.sampled, self.vault)

    def label(self, *answers, **kwargs):
        listener = Listener(*answers)
        with contextlib.redirect_stdout(self.out):
            status = bench_vault.label(self.vault, codex="codex", run=listener, **kwargs)
        return status, listener


class LabelTests(LabelCase):
    def test_the_listener_gets_the_audio_and_nothing_else(self):
        status, listener = self.label(*[heard("hello")] * 3)
        self.assertEqual((status, len(listener.sent)), (0, 3))
        for excerpt, sent in zip(self.excerpts(), listener.sent):
            self.assertEqual(set(sent["files"]), {"clip.wav", "hear.py", "schema.json"})
            self.assertEqual(sent["files"]["clip.wav"], excerpt["audio_sha256"])
            self.assertEqual(sent["cmd"][-1], bench_vault.PROMPT)
            self.assertIn("gpt-6.3-astra", sent["cmd"])
            for leak in ("SECRET", excerpt["recording_id"], excerpt["id"], "appleWatch", "whisperkit"):
                self.assertNotIn(leak, sent["text"])

    def test_resumes_with_what_failed(self):
        status, listener = self.label(heard("one"), {"heard": False, "transcript": "", "defects": [], "notes": ""},
                                      heard("three"))
        self.assertEqual((status, len(listener.sent)), (1, 3))
        self.assertIn("couldn't hear the audio", self.out.getvalue())
        status, listener = self.label(heard("two"))
        self.assertEqual((status, len(listener.sent)), (0, 1))
        self.assertEqual([bench_vault.read_label(self.vault, e, "codex:gpt-6.3-astra")["transcript"] for e in self.excerpts()],
                         ["one", "two", "three"])
        self.assertEqual(self.label()[1].sent, [], "labeled excerpts are never sent again")
        with mock.patch.object(bench_vault, "PROMPT", "another prompt"):
            self.assertEqual(len(self.label(heard("x"), limit=1)[1].sent), 1, "a label made with another prompt is redone")

    def test_stops_when_out_of_usage_or_unanswered(self):
        status, listener = self.label(heard("one"), "You've hit your usage limit. Try again in 2 hours.")
        self.assertEqual((status, len(listener.sent)), (1, 2))
        self.assertIn("run this again in 120 min", self.out.getvalue())
        status, listener = self.label("ERROR: offline", "ERROR: offline")
        self.assertEqual((status, len(listener.sent)), (1, 2))
        self.assertIn("Codex isn't answering", self.out.getvalue())

    def test_a_dry_run_sends_and_writes_nothing(self):
        before = sorted(self.vault.rglob("*"))
        status, listener = self.label(dry_run=True, limit=2)
        self.assertEqual((status, listener.sent, sorted(self.vault.rglob("*"))), (0, [], before))
        self.assertIn("dry run: 2 excerpts", self.out.getvalue())

    def test_an_excerpt_whose_audio_changed_is_not_sent(self):
        (self.vault / self.excerpts()[0]["audio"]).write_bytes(b"other")
        self.assertEqual(len(self.label(heard("a"), heard("b"))[1].sent), 2)

    def test_brackets_become_a_reference(self):
        self.assertEqual(bench_vault.reference("So [Kostya] said [...] we [should go] [inaudible] now. […]"),
                         ("So Kostya said we should go now.", 3, 2))
        self.assertEqual(bench_vault.reference(""), ("", 0, 0))


# Stands in for the app: each engine hears what <app>.json says for each clip, at 100 times real time.
APP = """#!%s -I
import json, sys
args = sys.argv
engine, out = args[args.index("--bench-engine") + 1], args[args.index("--json-out") + 1]
with open(out, "w") as f:
    if "--bench-describe" in args:
        json.dump({"engine_id": engine, "variant": None, "model_dir": None}, f)
    else:
        heard = json.load(open(args[0] + ".json"))[engine]
        for line in open(args[args.index("--verify-asr-bench") + 1]):
            clip = json.loads(line)["id"]
            f.write(json.dumps({"id": clip, "hyp": heard[clip], "times_s": [0.1, 0.05], "dur": 10.0}) + "\\n")
with open(out + ".meta.json", "w") as f:
    json.dump({"thermal_pre": "nominal", "thermal_post": "nominal", "swift_optimization": "-O"}, f)
""" % sys.executable
IDLE = {"gpu_busy_pct": 0.0, "pmset_therm": "nominal", "power_source": "AC Power"}


class ReportTests(LabelCase):
    def bench(self, heard_by_engine, mode="accuracy", snapshot=IDLE):
        app, scratch = self.tmp / "app", Path(tempfile.mkdtemp(dir=self.tmp))
        app.write_text(APP)
        app.chmod(0o755)
        Path(f"{app}.json").write_text(json.dumps(heard_by_engine))
        s = suite.Suite.load(self.vault, verify_audio=True)
        selection = run.select(s)
        args = argparse.Namespace(app=str(app), engine=list(heard_by_engine), suite=str(self.vault), ledger=str(self.tmp / "ledger"),
                                  mode=mode, denoise=False, diarize=False, force=False, require_idle=False, label="",
                                  repeats=2 if mode == "latency" else 1, cohere_models_root=None, no_meeteval=True)
        with mock.patch.object(ledger, "snapshot", return_value=snapshot), contextlib.redirect_stdout(self.out):
            self.assertEqual(run.run_engines(args, s, selection, suite.selection_sha256(selection),
                                             run.default_bench_path(s, mode), 10.0, normalizers(), scratch), 0)

    def score(self):
        with contextlib.redirect_stdout(self.out):
            bench_vault.score(self.vault, self.tmp / "ledger")
        return json.loads((self.vault / "report.json").read_text()), (self.vault / "report.md").read_text()

    def test_needs_labels(self):
        with self.assertRaisesRegex(SystemExit, "no labeled excerpts"):
            bench_vault.build_suite(self.vault, bench_vault.need_manifest(self.vault), "codex:gpt-6.3-astra")

    def test_scores_labeled_excerpts_like_any_suite(self):
        self.label(heard("a b c d"), heard("a b [...] c d"), heard("one [two]"))
        s = bench_vault.build_suite(self.vault, bench_vault.need_manifest(self.vault), "codex:gpt-6.3-astra")
        self.assertEqual({(r["ref_provenance"], r["ref_produced_by"]) for r in s.rows}, {("silver", "gpt-6.3-astra")})
        self.assertEqual((s.meta["privacy_tier"], s.meta["kind"]), ("private", "long-form"))
        self.assertEqual({r["cluster_id"] for r in s.rows}, set(self.recordings))
        plain, gapped, wrong = (e["id"] for e in self.excerpts())
        self.bench({"worse": {plain: "a b c x", gapped: "a b", wrong: "something else entirely"},
                    "better": {plain: "a b c d", gapped: "a b c d e", wrong: "nothing like it"}}, snapshot=dict(IDLE, gpu_busy_pct=80.0))
        self.bench({"better": {plain: "a b c d", gapped: "a b c d e", wrong: "nothing like it"}}, mode="latency")
        report, text = self.score()
        better, worse = report["engines"]
        self.assertEqual((better["engine"], worse["engine"]), ("better", "worse"))
        overall = better["wer"]["keyboard-bench"]["overall"]
        self.assertEqual((overall["S"], overall["D"], overall["I"], overall["ref_words"]), (2, 0, 2, 10))
        self.assertEqual((overall["wer"], overall["mean_cluster_wer"]), (40.0, 58.333))
        self.assertEqual(better["wer"]["keyboard-bench"]["fully_heard"]["mean_cluster_wer"], 75.0)
        self.assertEqual(worse["wer"]["whisper-en"]["overall"]["mean_cluster_wer"], 75.0)
        self.assertEqual((better["timing"]["mode"], better["timing"]["valid"], better["timing"]["rtf"], better["timing"]["p95_ms"]),
                         ("latency", True, 0.005, 50.0))
        self.assertEqual((worse["timing"]["mode"], worse["timing"]["valid"], worse["timing"]["rtf"]), ("accuracy", False, 0.01))
        self.assertEqual((report["labeled"], report["with_gaps"], report["suspect_references"]), (3, 1, [wrong]))
        self.assertIn("| better | 58.333 | 58.333 | 75.0 |", text)
        self.assertIn("no: GPU 80.0% busy pre-run", text)
        self.assertIn("nobody checked them", text)

    def test_a_new_label_makes_a_new_suite(self):
        self.label(heard("a"), limit=1)
        manifest = bench_vault.need_manifest(self.vault)
        first = bench_vault.build_suite(self.vault, manifest, "codex:gpt-6.3-astra")
        self.bench({"engine": {first.rows[0]["id"]: "a"}})
        self.assertEqual(len(self.score()[0]["engines"]), 1)
        self.label(heard("b"), limit=1)
        self.assertNotEqual(bench_vault.build_suite(self.vault, manifest, "codex:gpt-6.3-astra").sha256, first.sha256)
        report, text = self.score()
        self.assertEqual(report["engines"], [], "a run on the old suite isn't mixed in")
        self.assertIn("No finished whole-suite accuracy run", text)


class PromptTests(unittest.TestCase):
    def test_hear_clip_keeps_the_dictation_prompt_unless_given_another(self):
        hub = bench_vault.training_pull()
        self.assertEqual(hub.hear_clip.__defaults__[-1], hub.LISTEN_PROMPT)
        self.assertNotEqual(sha256_text(bench_vault.PROMPT), sha256_text(hub.LISTEN_PROMPT))


if __name__ == "__main__":
    unittest.main()
