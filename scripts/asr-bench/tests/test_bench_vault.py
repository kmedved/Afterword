import argparse
import array
import base64
import contextlib
import io
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import wave
from pathlib import Path
from unittest import mock

import bench_vault
import run
from asrbench import ledger, segments, suite
from asrbench.util import canonical_json, sha256_file, sha256_text
from tests.helpers import normalizers

HUB = bench_vault.training_pull()
RATE = bench_vault.RATE
ASTRA = "codex:gpt-6.3-astra"
DEV = "11111111-2222-3333-4444-555555555555"
DAY = 86400.0
NOW = HUB.day_start("2026-12-28") + 50000  # dictation days 2026-12-23 and -26 are held out, -22 and -24 aren't


def second(level, quiet=20, channels=1, only=None):
    """One second of 24 kHz audio: 0.6 s of tone at `level`, then 0.4 s of room at `quiet`."""
    out = array.array("h")
    for i in range(RATE):
        value = int((level if i < 0.6 * RATE else quiet) * math.sin(i * 0.2))
        out.extend(value if only in (None, c) else 0 for c in range(channels))
    return out.tobytes()


SPEECH = [second(4000 + 1000 * k) for k in range(7)]  # each second of a week-long cycle is a different loudness
ROOM = second(20)  # -67 dBFS: dead air
MURMUR = second(28)  # -64 dBFS: only an engine's transcript says there are words here


def power(pcm):
    return sum(x * x for x in array.array("h", pcm)) / (len(pcm) / 2)


def speech(seconds):
    return [SPEECH[k % len(SPEECH)] for k in range(seconds)]


def write_wav(path, chunks, channels=1):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as out:
        out.setnchannels(channels)
        out.setsampwidth(2)
        out.setframerate(RATE)
        out.writeframes(b"".join(chunks))


def uid(number):
    return f"{number:08d}-0000-4000-8000-000000000000"


def everything_written(folder):
    return "".join(p.read_text(encoding="utf-8", errors="replace") for p in Path(folder).rglob("*") if p.is_file() and p.suffix != ".wav")


class SegmentTests(unittest.TestCase):
    """Levels in frames of 100 ms."""

    def plan(self, *parts, times=()):
        levels = [db for seconds, db in parts for _ in range(round(seconds * 10))]
        clips, quiet = segments.plan(levels, times)
        self.assertTrue(all(b - a <= 900 for a, b in clips))
        return [(a / 10, b / 10) for a, b in clips], [(a / 10, b / 10) for a, b in quiet]

    def test_dead_air_goes_and_the_edges_of_the_speech_stay(self):
        self.assertEqual(self.plan((5, -20), (10, -70), (5, -20))[0], [(0, 5.4), (14.6, 20)])
        self.assertEqual(self.plan((5, -20), (2.5, -70), (5, -20))[0], [(0, 12.5)], "a pause for thought isn't dead air")

    def test_a_short_utterance_is_a_clip_and_a_click_is_not(self):
        self.assertEqual(self.plan((20, -70), (0.4, -20), (20, -70))[0], [(19.6, 20.8)])
        self.assertEqual(self.plan((20, -70), (0.2, -20), (20, -70))[0], [])

    def test_long_speech_is_cut_at_pauses_into_30_to_60_seconds(self):
        self.assertEqual(self.plan((40, -20), (0.4, -70), (40, -20), (0.4, -70), (40, -20))[0], [(0, 40.2), (40.2, 80.6), (80.6, 120.8)])
        self.assertEqual(self.plan((20, -20), (0.4, -70), (15, -20), (0.8, -70), (20, -20), (0.4, -70), (20, -20))[0],
                         [(0, 35.8), (35.8, 76.6)], "the longest pause, and no short end")
        self.assertEqual(self.plan((61, -20))[0], [(0, 61)])
        self.assertEqual(self.plan((40, -20), (0.3, -70), (40, -20))[0], [(0, 80.3)], "0.3 s is too short to cut at")
        self.assertEqual(self.plan((70, -20), (0.4, -70), (70, -20))[0], [(0, 70.2), (70.2, 140.4)], "up to 90 s without a pause")

    def test_speech_without_a_pause_is_cut_at_its_quietest_moment(self):
        self.assertEqual(self.plan((75, -20), (0.1, -40), (75, -20))[0], [(0, 75), (75, 150.1)])

    def test_the_room_is_judged_where_it_is(self):
        # Speech at -52 dBFS in a quiet room, after a street at -50 that would hide it if both shared one threshold.
        self.assertEqual(self.plan((300, -90), (5, -52), (300, -90))[0], [(299.6, 305.4)])
        clips, _ = self.plan((400, -50), (300, -75), (5, -58), (300, -75))
        self.assertEqual(clips[-1], (699.6, 705.4))

    def test_transcripts_add_what_loudness_missed(self):
        self.assertEqual(self.plan((60, -70), times=[(20, 25)])[0], [(19.1, 25.9)])
        clips, quiet = self.plan((60, -70), times=[(20, 25)])
        self.assertEqual(quiet, [(0.4, 19.1), (28.0, 57.5)] if quiet[1][0] == 28.0 else quiet)
        self.assertTrue(all(b <= 19.5 or a >= 25.5 for a, b in quiet))
        self.assertEqual(self.plan((10, -70), times=[(8, 99)])[0], [(7.1, 10)], "a time past the end")

    def test_silence_controls_are_10_to_30_seconds_with_nothing_in_them(self):
        self.assertEqual(self.plan((5, -20), (12, -70), (5, -20), (100, -70), (5, -20), (10, -70), (5, -20))[1], [(5.4, 16.6), (57, 87)])

    def test_transcript_times_have_no_words(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "whisperkit.json"
            path.write_text(json.dumps({"engine": "x", "segments": [
                {"index": 0, "startMs": 1500, "endMs": 2000, "text": "SECRET", "speaker": "SECRET"},
                {"startMs": 3000, "endMs": 3000, "text": "SECRET"}, {"text": "SECRET"}, "SECRET"]}))
            self.assertEqual(segments.transcript_times(path), [(1.5, 2.0)])
            path.write_text('{"segments": {"text": "SECRET"}}')
            self.assertEqual(segments.transcript_times(path), [])


class VaultCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.library = self.tmp / "library"
        (self.library / "Recordings").mkdir(parents=True)
        self.vault = self.library / "BenchVault"
        self.training = HUB.Vault(str(self.library / "TrainingVault"))
        self.labels = self.vault / "labels"
        self.out = io.StringIO()

    def quietly(self, function, *args, **kwargs):
        with contextlib.redirect_stdout(self.out), contextlib.redirect_stderr(self.out):
            return function(*args, **kwargs)

    def recording(self, number, chunks=None, device="appleWatch", channels=1, aac=False, segments=(), **fields):
        chunks = speech(20) if chunks is None else chunks
        rid, folder = uid(number), self.library / "Recordings" / uid(number)
        write_wav(folder / "audio.wav", chunks, channels)
        (folder / "transcripts").mkdir()
        (folder / "transcripts/whisperkit.json").write_text(json.dumps(
            {"segments": [{"startMs": a, "endMs": b, "text": "SECRET ENGINE WORDS"} for a, b in segments]}))
        name = "audio.wav"
        if aac:  # as the library's recordings are
            name = "audio.m4a"
            subprocess.run(["/usr/bin/afconvert", "-f", "m4af", "-d", "aac", str(folder / "audio.wav"), str(folder / name)], check=True)
        manifest = {"schemaVersion": 3, "id": rid, "createdAt": f"2026-01-{number:02d}T03:04:05.678Z", "sourceDevice": device,
                    "audioFilename": name, "durationMs": len(chunks) * 1000, "title": "Standup", "titleSource": "user",
                    "titleModifiedAt": "2026-02-01T00:00:00Z",
                    "audioSHA256": sha256_file(folder / name), "localeIdentifier": "en_US"}
        manifest.update(fields)
        (folder / "manifest.json").write_text(json.dumps(manifest))
        return rid

    def change_recording(self, rid, **fields):
        path = self.library / "Recordings" / rid / "manifest.json"
        path.write_text(json.dumps(dict(json.loads(path.read_text()), **fields)))

    def dictation(self, number, at, seconds=3, outcome=None, final=None, listen=None, generation=1, **fields):
        """A dictation in the training vault, as a pull files it."""
        rid, dev_dir = uid(number), Path(self.training.p("devices", DEV))
        day = dev_dir / HUB.utc_day(at)
        write_wav(day / "audio" / f"{rid}.wav", speech(seconds))
        record = {"schema": "afterword.training.dictation", "v": 1, "id": rid, "capturedAt": at, "generation": generation,
                  "source": "ios-keyboard", "actualEngine": "cohere-nano", "cleanupEngine": "gemini",
                  "cleanupStatus": "applied", "audioSeconds": seconds,
                  "rawText": "SECRET RAW", "formattedText": "SECRET FORMATTED", "cleanedText": "SECRET CLEANED",
                  "insertedText": "SECRET INSERTED", "appBundleID": "com.apple.MobileSMS", "audioFile": f"audio/{rid}.wav", **fields}
        if record.get("cleanupEngine") is None and "cleanupStatus" not in fields:
            record["cleanupStatus"] = "skipped"
        with open(day / "dictations.jsonl", "a") as handle:
            handle.write(json.dumps(record) + "\n")
        if outcome:
            with open(day / "outcomes.jsonl", "a") as handle:
                handle.write(json.dumps({"schema": "afterword.training.outcome", "v": 1, "id": rid, "capturedAt": at,
                                         "observedAt": at + 5, "outcome": outcome, "finalText": final}) + "\n")
        if listen is not None:
            (day / "derived").mkdir(exist_ok=True)
            (day / "derived" / f"{rid}.listen.json").write_text(json.dumps(
                {"schema": "afterword.training.listen", "id": rid, "generation": generation, "at": at + 60, "listener": ASTRA,
                 "transcript": listen, "defects": ["wind"]}))
        (dev_dir / "device.json").write_text(json.dumps({"schema": "afterword.training.device", "v": 1, "deviceID": DEV, "name": "iPhone",
                                                         "platform": "ios", "generation": generation, "retentionDays": 21}))
        return rid

    def ingest(self, **kwargs):
        self.vault.mkdir(exist_ok=True)
        return self.quietly(bench_vault.ingest_recordings, self.library, self.vault, **kwargs)

    def ingest_dictations(self, now=NOW):
        self.vault.mkdir(exist_ok=True)
        return self.quietly(bench_vault.ingest_dictations, self.vault, self.training, now)

    def clips(self, source=None, controls=False):
        manifest = bench_vault.load_manifest(self.vault)
        return [c for c in manifest["clips"] if source in (None, c["source_id"]) and c["is_silence_control"] == controls]

    def heard(self, clip, transcript, listener=ASTRA):
        """A Step 1 label, as `hear_clips` writes it."""
        bench_vault.write_label(self.labels, "step1", clip, {
            "schema": bench_vault.STEP1_SCHEMA_ID, "listener": listener, "served_model": None, "transcript": transcript, "defects": [],
            "notes": "", "prompt_sha256": sha256_text(bench_vault.step1_prompt(listener)), "took_s": 20.0, "est_cost_usd": None})
        return bench_vault.read_step1(self.labels, clip)

    def meant(self, clip, verbatim, edits=(), clean=None, recheck=False, model="claude-opus-5-6"):
        """A Step 2 label on top of the Step 1 one."""
        step1 = bench_vault.read_step1(self.labels, clip)
        checked = bench_vault.check_review(step1["transcript"], {"intended_verbatim": verbatim, "intended_clean": clean or verbatim,
                                                                 "edits": list(edits), "needs_audio_recheck": recheck})
        bench_vault.write_label(self.labels, "step2", clip, dict(
            checked, schema=bench_vault.STEP2_SCHEMA_ID, model=model, prompt_sha256=bench_vault.step2_prompt_key(),
            step1_sha256=bench_vault.step1_key(step1), took_s=2.0, est_cost_usd=0.01))
        return bench_vault.read_step2(self.labels, clip, step1)


def edit(heard, intended, confidence="high", provenance="inferred"):
    return {"heard": heard, "intended": intended, "provenance": provenance, "confidence": confidence, "reason": "said earlier"}


class IngestTests(VaultCase):
    def test_every_live_english_recording_whatever_its_length(self):
        short, long = self.recording(1, speech(2)), self.recording(2, speech(200), device="iPhone")
        self.recording(3, trashedAt="2026-01-03T00:00:00Z")
        self.recording(4, deletedAt="2026-01-03T00:00:00Z", audioFilename="", durationMs=0)
        self.recording(5, localeIdentifier="ru_RU")
        (self.library / "Recordings" / self.recording(6) / "audio.wav").unlink()
        (self.library / "Recordings" / self.recording(7) / "manifest.json").write_text("{")
        changed = self.recording(8, audioSHA256="0" * 64)
        before = {p: (p.stat().st_mtime_ns, sha256_file(p)) for p in (self.library / "Recordings").rglob("*") if p.is_file()}
        self.assertEqual(self.ingest(), 1)
        self.assertEqual({c["source_id"] for c in self.clips()}, {short, long})
        self.assertIn("1 unreadable manifests", self.out.getvalue())
        self.assertIn(f"ERROR {changed}: the audio doesn't match", self.out.getvalue())
        self.assertEqual(before, {p: (p.stat().st_mtime_ns, sha256_file(p)) for p in (self.library / "Recordings").rglob("*") if p.is_file()},
                         "the recordings are only read")
        self.assertEqual(list(self.vault.glob(".ingest-*")), [])
        self.assertEqual([c["dur_s"] for c in self.clips(short)], [2.0])
        self.assertTrue(all(30 <= c["dur_s"] <= 60 for c in self.clips(long)), [c["dur_s"] for c in self.clips(long)])

    def test_a_clip_is_the_recording_from_its_offset(self):
        rid = self.recording(1, speech(12) + [ROOM] * 20 + speech(100))
        self.ingest()
        clips, controls = self.clips(), self.clips(controls=True)
        self.assertEqual([c["offset_s"] for c in clips][:2], [0.0, 31.6])
        with wave.open(str(self.library / "Recordings" / rid / "audio.wav")) as source:
            for clip in clips + controls:
                source.setpos(round(clip["offset_s"] * RATE))
                with wave.open(str(self.vault / clip["audio"])) as cut:
                    self.assertEqual((cut.getnchannels(), cut.getsampwidth(), cut.getframerate()), (1, 2, RATE))
                    self.assertEqual(cut.getnframes(), round(clip["dur_s"] * RATE))
                    self.assertEqual(cut.readframes(cut.getnframes()), source.readframes(cut.getnframes()))
                self.assertEqual(clip["audio_sha256"], sha256_file(self.vault / clip["audio"]))
        self.assertEqual([c["seq_idx"] for c in sorted(clips + controls, key=lambda c: c["offset_s"])], list(range(len(clips) + 1)))
        (control,) = controls
        self.assertEqual((control["stratum"], control["ref_text"], control["is_silence_control"]), ("silence-control", "", True))
        self.assertTrue(10 <= control["dur_s"] <= 30 and 12 <= control["offset_s"] and control["offset_s"] + control["dur_s"] <= 32)
        first = clips[0]
        self.assertEqual({k: first[k] for k in ("source_kind", "source_id", "cluster_id", "title", "recorded_at", "stratum")},
                         {"source_kind": "recording", "source_id": rid, "cluster_id": rid, "title": "Standup",
                          "recorded_at": "2026-01-01T03:04:05.678Z", "stratum": "appleWatch/afterword"})
        source = bench_vault.load_manifest(self.vault)["sources"][f"recording:{rid}"]
        self.assertEqual((source["clips"], source["silence_controls"], source["source_dur_s"]), (len(clips), 1, 132.0))

    def test_an_engines_words_never_get_in(self):
        murmur = [ROOM] * 10 + [MURMUR] * 4 + [ROOM] * 10
        found = self.recording(1, murmur, segments=[(10500, 13500)])
        self.recording(2, murmur)
        # The app saves AI-generated titles via updateTitle (which sets titleModifiedAt), so titleModifiedAt alone is
        # not human provenance; only titleSource=="user" or an imported non-generic originalFilename carries through.
        titled = self.recording(3, title="SECRET GENERATED TITLE", titleSource=None, titleModifiedAt="2026-02-01T00:00:00Z")
        imported = self.recording(4, title="Board call", titleSource=None, titleModifiedAt=None,
                                  origin={"app": "macWhisper", "originalFilename": "Board call.m4a"})
        self.ingest()
        self.assertEqual({c["source_id"] for c in self.clips()}, {found, titled, imported})
        (clip,) = self.clips(found)
        self.assertEqual((clip["offset_s"], clip["dur_s"], clip["library_transcripts"]), (9.6, 4.8, ["whisperkit"]))
        self.assertEqual([(c["title"], c["title_generated"]) for c in self.clips(titled) + self.clips(imported)],
                         [(None, True), ("Board call", False)])
        self.assertNotIn("SECRET", everything_written(self.vault))

    def test_resumes_and_repeats_nothing(self):
        for n in range(1, 5):
            self.recording(n, speech(5), device="iPhone" if n == 4 else "appleWatch")
        self.ingest(limit=2)
        first = self.clips()
        self.assertEqual({c["capture_device"] for c in first}, {"appleWatch", "iPhone"}, "the sources take turns")
        stamps = {p: p.stat().st_mtime_ns for p in (self.vault / "audio").iterdir()}
        self.ingest()
        self.assertEqual((self.clips()[:2], len(self.clips())), (first, 4))
        self.assertTrue(all(p.stat().st_mtime_ns == t for p, t in stamps.items()))
        before = (self.vault / "manifest.json").read_bytes()
        self.ingest()
        self.assertEqual((self.vault / "manifest.json").read_bytes(), before)
        shutil.rmtree(self.vault)
        self.ingest()
        self.assertEqual(json.loads(before)["clips"], self.clips(), "the same library always makes the same clips")

    def test_at_most_fifty_silence_controls_two_from_a_recording(self):
        for n in range(1, 5):
            self.recording(n, speech(2) + [ROOM] * 12 + speech(2) + [ROOM] * 14 + speech(2) + [ROOM] * 16)
        with mock.patch.object(bench_vault, "SILENCE_CONTROLS", 5):
            self.ingest()
        self.assertEqual(sorted(len(self.clips(uid(n), controls=True)) for n in range(1, 5)), [0, 1, 2, 2])

    def test_a_dry_run_writes_nothing(self):
        self.recording(1)
        self.dictation(2, NOW - DAY)
        self.quietly(bench_vault.main, ["ingest", "--library", str(self.library), "--dry-run"])
        self.assertFalse(self.vault.exists())
        self.assertIn("1 to cut", self.out.getvalue())

    def test_cuts_the_right_seconds_from_aac(self):
        rid = self.recording(1, speech(12), aac=True)
        self.assertEqual(self.ingest(), 0, self.out.getvalue())
        (clip,) = self.clips()
        with wave.open(str(self.vault / clip["audio"])) as cut, wave.open(str(self.library / "Recordings" / rid / "audio.wav")) as source:
            source.setpos(round(clip["offset_s"] * RATE))
            for _ in range(int(clip["dur_s"])):
                self.assertAlmostEqual(power(cut.readframes(RATE)) / power(source.readframes(RATE)), 1, delta=0.05)

    def test_a_call_keeps_both_sides(self):
        self.recording(1, [second(8000, channels=2, only=1)] * 12, channels=2, aac=True, audioLayout="stereo-me-others-v1")
        self.assertEqual(self.ingest(), 0)
        self.assertEqual(len(self.clips()), 1, "the other side alone is still speech")

    def test_splits_go_by_cluster_and_are_fixed(self):
        pair = [self.recording(n, speech(3), captureGroupID="group") for n in (1, 2)]
        others = [self.recording(n, speech(3)) for n in range(3, 20)]
        self.ingest()
        by_source = {c["source_id"]: c for c in self.clips()}
        self.assertEqual({by_source[r]["cluster_id"] for r in pair}, {"group"})
        for clip in by_source.values():
            self.assertEqual(clip["split"], HUB.eval_cluster_split(clip["cluster_id"]))
        self.assertGreater(len({by_source[r]["split"] for r in others}), 1)
        manifest = json.loads((self.vault / "manifest.json").read_text())
        self.assertEqual((manifest["schema"], manifest["split_seed"], manifest["split_ratios"]),
                         ("afterword.bench-vault/3", HUB.DEFAULT_SPLIT_SEED, {"train": 0.7, "dev": 0.15, "eval": 0.15}))
        with mock.patch.object(HUB, "DEFAULT_SPLIT_SEED", 5), self.assertRaisesRegex(SystemExit, "fixed for good"):
            self.ingest()
        (self.vault / "manifest.json").write_text('{"schema": "afterword.bench-vault/2"}')
        with self.assertRaisesRegex(SystemExit, "use another --vault"):
            self.ingest()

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

    def test_one_command_at_a_time(self):
        with bench_vault.locked(self.vault), self.assertRaisesRegex(SystemExit, "another bench_vault.py"):
            with bench_vault.locked(self.vault):
                pass


class DictationTests(VaultCase):
    def test_archives_and_reuses_what_was_heard(self):
        heard = self.dictation(1, NOW - DAY, listen="um send it [now]")
        edited = self.dictation(2, NOW - 30 * DAY, outcome="edited", final="Send it now.")  # past the window, not yet swept
        self.dictation(3, NOW - DAY, outcome="unchanged", final="SECRET NOT AN EDIT")
        self.dictation(4, NOW - DAY, calibration={"run": "r1", "reference": "Please pick up milk."})
        self.assertEqual(self.ingest_dictations(), 0, self.out.getvalue())
        by_source = {c["source_id"]: c for c in self.clips()}
        self.assertEqual(set(by_source), {heard, edited, uid(3)}, "calibration is scored elsewhere")
        clip = by_source[heard]
        self.assertEqual({k: clip[k] for k in ("source_kind", "cluster_id", "captured_at", "appBundleID", "device", "offset_s", "dur_s")},
                         {"source_kind": "dictation", "cluster_id": f"dictation-day:{HUB.utc_day(NOW - DAY)}", "captured_at": NOW - DAY,
                          "appBundleID": "com.apple.MobileSMS", "device": "iPhone", "offset_s": 0.0, "dur_s": 3.0})
        self.assertEqual(clip["split"], HUB.eval_cluster_split(clip["cluster_id"]))
        label = bench_vault.read_step1(self.labels, clip)
        self.assertEqual((label["listener"], label["transcript"], label["defects"], label["reused_from"]),
                         (ASTRA, "um send it [now]", ["wind"], "training-vault"))
        self.assertIsNone(bench_vault.read_step1(self.labels, by_source[edited]))
        self.assertEqual([by_source[r]["gold_edited_text"] for r in (heard, edited, uid(3))], [None, "Send it now.", None])
        self.assertNotIn("SECRET", everything_written(self.vault))
        # An outcome or a listen that comes later is taken in; nothing is cut again.
        self.dictation(5, NOW - 2 * DAY)
        self.ingest_dictations()
        stamp = (self.vault / by_source[heard]["audio"]).stat().st_mtime_ns
        self.dictation(5, NOW - 2 * DAY, outcome="edited", final="Later.", listen="later")
        self.ingest_dictations()
        (clip,) = self.clips(uid(5))
        self.assertEqual((clip["gold_edited_text"], bench_vault.read_step1(self.labels, clip)["transcript"]), ("Later.", "later"))
        self.assertEqual((self.vault / by_source[heard]["audio"]).stat().st_mtime_ns, stamp)

    def test_a_long_dictation_is_cut_like_a_recording(self):
        rid = self.dictation(1, NOW - DAY, seconds=150, outcome="edited", final="All of it.", listen="all of it")
        self.ingest_dictations()
        clips = self.clips(rid)
        self.assertGreater(len(clips), 2)
        self.assertTrue(all(c["dur_s"] <= 90 and c["cluster_id"] == clips[0]["cluster_id"] for c in clips))
        self.assertEqual({c["gold_edited_text"] for c in clips}, {None}, "the owner's text is of the whole")
        self.assertFalse(any(bench_vault.read_step1(self.labels, c) for c in clips))

    def test_a_listener_that_may_not_label_is_not_reused(self):
        self.dictation(1, NOW - DAY, listen="x")
        path = next(Path(self.training.root).rglob("*.listen.json"))
        path.write_text(path.read_text().replace(ASTRA, "gemini:gemini-3.5-flash-lite"))
        self.ingest_dictations()
        self.assertIsNone(bench_vault.read_step1(self.labels, self.clips()[0]))


class PruneTests(VaultCase):
    def setUp(self):
        super().setUp()
        self.kept, self.trashed, self.deleted, self.lost = (self.recording(n, speech(4)) for n in range(1, 5))
        self.silent = self.recording(5, [ROOM] * 3)
        self.said, self.forgotten = self.dictation(6, NOW - DAY), self.dictation(7, NOW - 2 * DAY)
        self.ingest_dictations()
        self.ingest()
        for clip in self.clips():
            self.heard(clip, "a b c")
            self.meant(clip, "a b c")
            self.heard(clip, "another try")  # the first goes to superseded/
            bench_vault.write_json(self.labels / "context" / f"{bench_vault.session_file(bench_vault.session_of(clip))}.json", {"context": {}})

    def prune(self, **kwargs):
        return self.quietly(bench_vault.prune_deleted, self.library, self.vault, self.training, now=NOW, **kwargs)

    def test_every_deletion_is_followed(self):
        self.change_recording(self.trashed, trashedAt="2026-12-01T00:00:00Z")
        self.change_recording(self.deleted, deletedAt="2026-12-01T00:00:00Z", audioFilename="")
        self.change_recording(self.silent, deletedAt="2026-12-01T00:00:00Z")
        shutil.rmtree(self.library / "Recordings" / self.lost)
        with open(self.training.p("devices", DEV, "tombstones.jsonl"), "w") as handle:
            handle.write(json.dumps({"schema": "afterword.training.tombstone", "v": 1, "at": NOW, "id": self.forgotten, "generation": 1}) + "\n")
        (self.vault / "audio" / "xffffffffffff.wav").write_bytes(b"left by a killed run")
        self.prune(dry_run=True)
        self.assertIn("would drop 4 clips", self.out.getvalue())
        self.assertEqual(len(self.clips()), 6)
        self.prune()
        clips = self.clips()
        self.assertEqual({c["source_id"] for c in clips}, {self.kept, self.said})
        self.assertEqual(set(bench_vault.load_manifest(self.vault)["sources"]), {f"recording:{self.kept}", f"dictation:{self.said}"})
        ids = {c["id"] for c in clips} | {bench_vault.session_file(bench_vault.session_of(c)) for c in clips}
        files = [p for folder in ("audio", "labels") for p in (self.vault / folder).rglob("*") if p.is_file()]
        self.assertEqual({p.name.split(".")[0] for p in files}, ids)
        self.assertEqual(len(files), 2 + 2 * 3 + 2)  # audio; step1, step2 and the superseded step1; context
        self.assertNotIn(self.forgotten, everything_written(self.vault / "dictation-archive"))
        self.assertEqual(list((self.vault / "dictation-archive").rglob(f"{self.forgotten}.*")), [])

    def test_a_hub_that_forgets_reaches_the_corpus_by_itself(self):
        self.quietly(HUB.forget_dictation, self.training, self.said, now=NOW)
        self.assertNotIn(self.said, {c["source_id"] for c in self.clips()})
        device = json.loads(Path(self.training.p("devices", DEV, "device.json")).read_text())
        Path(self.training.p("devices", DEV, "device.json")).write_text(json.dumps(dict(device, generation=2)))
        self.quietly(HUB.sweep, self.training, now=NOW)  # Delete Everything on the phone
        self.assertEqual({c["source_kind"] for c in self.clips()}, {"recording"})
        self.assertEqual(HUB.archived_dictations(str(self.vault)), {})

    def test_an_unreachable_library_prunes_nothing(self):
        for rid in (self.kept, self.trashed, self.deleted, self.lost, self.silent):
            shutil.rmtree(self.library / "Recordings" / rid)
        with self.assertRaisesRegex(SystemExit, "is empty"):
            self.prune()
        (self.library / "Recordings").rmdir()
        with self.assertRaisesRegex(SystemExit, "not pruning"):
            self.prune()
        self.assertEqual(len(self.clips()), 6)

    def test_an_unreadable_manifest_is_no_deletion(self):
        (self.library / "Recordings" / self.kept / "manifest.json").write_text("{")
        self.prune()
        self.assertIn(self.kept, {c["source_id"] for c in self.clips()})

    def test_a_running_command_never_writes_a_forgotten_dictation_back(self):
        with contextlib.redirect_stdout(self.out), bench_vault.locked(self.vault):
            manifest = bench_vault.load_manifest(self.vault)
            HUB.forget_dictation(self.training, self.said, now=NOW)
            bench_vault.save_manifest(self.vault, manifest)
        self.assertNotIn(self.said, (self.vault / "manifest.json").read_text())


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
    """Starts from a vault with three one-clip recordings, cut once for all these tests."""

    @classmethod
    def setUpClass(cls):
        made = VaultCase()
        made.setUp()
        cls.addClassCleanup(made.doCleanups)
        cls.recordings = [made.recording(n, speech(5 + n)) for n in range(1, 4)]
        made.ingest()
        cls.made = made.library

    def setUp(self):
        super().setUp()
        shutil.rmtree(self.library)
        shutil.copytree(self.made, self.library)

    def label(self, *answers, listener=None, **kwargs):
        codex = Listener(*answers)
        listener = listener or bench_vault.CodexListener(self.vault, "codex", run=codex)
        status = self.quietly(bench_vault.label, self.library, self.vault, self.training, listener, **kwargs)
        return status, codex


class CodexTests(LabelCase):
    def test_the_listener_gets_the_audio_and_nothing_else(self):
        status, codex = self.label(*[heard("hello")] * 3)
        self.assertEqual((status, len(codex.sent)), (0, 3))
        for clip, sent in zip(self.clips(), codex.sent):
            self.assertEqual(set(sent["files"]), {"clip.wav", "hear.py", "schema.json"})
            self.assertEqual(sent["files"]["clip.wav"], clip["audio_sha256"])
            self.assertEqual(sent["cmd"][-1], bench_vault.step1_prompt(ASTRA))
            self.assertIn("gpt-6.3-astra", sent["cmd"])
            for leak in ("SECRET", clip["source_id"], clip["id"], "appleWatch", "Standup", "whisperkit"):
                self.assertNotIn(leak, sent["text"])
        label = bench_vault.read_step1(self.labels, self.clips()[0])
        self.assertEqual((label["listener"], label["audio_sha256"]), (ASTRA, self.clips()[0]["audio_sha256"]))
        self.assertGreaterEqual(label["took_s"], 0)
        self.assertFalse((self.vault / ".replay").exists() and list((self.vault / ".replay").iterdir()))

    def test_resumes_with_what_failed(self):
        status, codex = self.label(heard("one"), {"heard": False, "transcript": "", "defects": [], "notes": ""}, heard("three"))
        self.assertEqual((status, len(codex.sent)), (1, 3))
        self.assertIn("couldn't hear the audio", self.out.getvalue())
        status, codex = self.label(heard("two"))
        self.assertEqual((status, len(codex.sent)), (0, 1))
        self.assertEqual([bench_vault.read_step1(self.labels, c)["transcript"] for c in self.clips()], ["one", "two", "three"])
        self.assertEqual(self.label()[1].sent, [], "labeled clips are never sent again")
        with mock.patch.object(bench_vault, "STEP1_TASK", "another prompt"):
            self.assertEqual(len(self.label(heard("x"), limit=1)[1].sent), 1, "a label made with another prompt is redone")
        (old,) = (self.labels / "superseded" / "step1").iterdir()
        self.assertEqual(json.loads(old.read_text())["transcript"], "one", "and kept")

    def test_stops_when_out_of_usage_or_unanswered(self):
        status, codex = self.label(heard("one"), "You've hit your usage limit. Try again in 2 hours.")
        self.assertEqual((status, len(codex.sent)), (1, 2))
        self.assertIn("run this again in 120 min", self.out.getvalue())
        status, codex = self.label("ERROR: offline", "ERROR: offline")
        self.assertEqual((status, len(codex.sent)), (1, 2))
        self.assertIn("isn't answering", self.out.getvalue())

    def test_several_at_once(self):
        status, codex = self.label(*[heard("hello")] * 3, workers=3)
        self.assertEqual((status, len(codex.sent)), (0, 3))
        self.assertEqual(bench_vault.unlabeled(self.labels, self.clips()), [])

    def test_a_dry_run_sends_and_writes_nothing(self):
        before = sorted(self.vault.rglob("*"))
        status, codex = self.label(dry_run=True, limit=2)
        self.assertEqual((status, codex.sent, sorted(self.vault.rglob("*"))), (0, [], before))
        self.assertIn("dry run: 2 clips", self.out.getvalue())

    def test_changed_audio_and_deleted_recordings_are_not_sent(self):
        (self.vault / self.clips()[0]["audio"]).write_bytes(b"other")
        self.change_recording(self.clips()[1]["source_id"], trashedAt="2026-12-01T00:00:00Z")
        self.assertEqual(len(self.label(heard("a"))[1].sent), 1)

    def test_a_recording_deleted_while_it_was_heard_keeps_no_label(self):
        class Slow(Listener):
            def __call__(inner, cmd, **kwargs):
                if cmd[0] == "codex":
                    self.change_recording(self.clips()[0]["source_id"], deletedAt="2026-12-01T00:00:00Z")
                return super().__call__(cmd, **kwargs)
        self.label(listener=bench_vault.CodexListener(self.vault, "codex", run=Slow(heard("a"))), limit=1)
        self.assertEqual([p for p in self.labels.rglob("*") if p.is_file()], [])

    def test_never_at_the_same_time_as_listen_auto(self):
        os.makedirs(self.training.root)
        lock = HUB.claim_listening(self.training)
        status, codex = self.label(heard("a"))
        self.assertEqual((status, codex.sent), (1, []))
        self.assertIn("listen-auto is listening", self.out.getvalue())
        os.close(lock)

        def busy(cmd, **kwargs):
            self.assertIsNone(HUB.claim_listening(self.training), "held while a clip is out")
            return Listener(heard("a"))(cmd, **kwargs)
        self.assertEqual(self.label(listener=bench_vault.CodexListener(self.vault, "codex", run=busy), limit=1)[0], 0, self.out.getvalue())
        os.close(HUB.claim_listening(self.training))

    def test_brackets_become_a_reference(self):
        self.assertEqual(bench_vault.reference("So [Kostya] said [...] we [should go] [inaudible] now. […]"),
                         ("So Kostya said we should go now.", 3, 2))
        self.assertEqual(bench_vault.reference(""), ("", 0, 0))

    def test_hear_clip_keeps_the_dictation_prompt_unless_given_another(self):
        self.assertEqual(HUB.hear_clip.__defaults__[-1], HUB.LISTEN_PROMPT)
        self.assertNotEqual(bench_vault.step1_prompt(ASTRA), HUB.LISTEN_PROMPT)


class Google:
    """Stands in for generateContent: gives the next answer, a (status, headers, body) or a transcript."""

    def __init__(self, *answers, served="gemini-3.8-flash", **more):
        self.answers, self.served, self.more, self.sent, self.slept = list(answers), served, more, [], []

    def __call__(self, url, headers, body, timeout):
        self.sent.append((url, headers, json.loads(body)))
        answer = self.answers.pop(0)
        if isinstance(answer, Exception):
            raise answer
        if isinstance(answer, tuple):
            status, given, said = answer
            return status, given, json.dumps(said).encode()
        return 200, {}, json.dumps(dict({
            "modelVersion": self.served, "candidates": [{"finishReason": "STOP", "content": {"parts": [
                {"text": "thinking", "thought": True}, {"text": json.dumps(heard(answer))}]}}],
            "usageMetadata": {"promptTokenCount": 1300, "promptTokensDetails": [{"modality": "TEXT", "tokenCount": 300},
                                                                                {"modality": "AUDIO", "tokenCount": 1000}],
                              "candidatesTokenCount": 100, "thoughtsTokenCount": 400}}, **self.more)).encode()


class GeminiTests(LabelCase):
    def gemini(self, google, max_usd=5.0, model="gemini-2.5-pro"):
        budget = bench_vault.Budget(max_usd)
        return bench_vault.GeminiListener(model, "KEY", budget, post=google, sleep=google.slept.append)

    def test_the_audio_itself_goes_in_the_request(self):
        google = Google("one", "two", "three")
        listener = self.gemini(google)
        self.assertEqual(self.label(listener=listener)[0], 0, self.out.getvalue())
        url, headers, body = google.sent[0]
        self.assertEqual(url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:generateContent")
        self.assertEqual(headers["x-goog-api-key"], "KEY")
        self.assertNotIn("KEY", url)
        text, audio = body["contents"][0]["parts"]
        self.assertEqual(text["text"], bench_vault.step1_prompt("gemini:x"))
        self.assertNotIn("hear.py", text["text"])
        self.assertEqual(audio["inlineData"]["mimeType"], "audio/wav")
        sound = base64.b64decode(audio["inlineData"]["data"])
        channels, start, frames = bench_vault.wav_layout(io.BytesIO(sound))
        self.assertEqual((channels, sound[:4]), (1, b"RIFF"))
        self.assertAlmostEqual(frames / 16000, self.clips()[0]["dur_s"], delta=0.01)
        config = body["generationConfig"]
        self.assertEqual((config["responseMimeType"], config["responseSchema"]["required"]),
                         ("application/json", ["heard", "transcript", "defects", "notes"]))
        for leak in ("SECRET", "Standup", self.clips()[0]["id"], self.clips()[0]["source_id"]):
            self.assertNotIn(leak, json.dumps(body))
        label = bench_vault.read_step1(self.labels, self.clips()[0])
        # Google answers for gemini-2.5-pro with another model now: the label says which, and what it cost.
        self.assertEqual((label["listener"], label["served_model"], label["transcript"]), ("gemini:gemini-2.5-pro", "gemini-3.8-flash", "one"))
        self.assertAlmostEqual(label["est_cost_usd"], (1300 * 1.5 + 500 * 7.5) / 1e6)
        self.assertAlmostEqual(listener.budget.spent, 3 * label["est_cost_usd"], places=5)
        self.assertEqual(label["usage"]["thoughtsTokenCount"], 400)
        (row, *_) = bench_vault.suite_rows(self.vault, self.clips(), "step1")
        self.assertEqual(row["ref_produced_by"], "gemini-3.8-flash")

    def test_the_cap_is_never_passed(self):
        google = Google("one", "two", "three")
        listener = self.gemini(google, max_usd=0.09)  # room for one worst case (8,192 tokens out), not for two
        self.assertEqual(self.label(listener=listener)[0], 1)
        self.assertEqual(len(google.sent), 2, "after the first one's real cost there is room for another")
        self.assertIn("STOPPED: --max-usd 0.09", self.out.getvalue())
        self.assertLessEqual(listener.budget.spent, 0.09)
        self.assertEqual(self.label(listener=self.gemini(Google(), max_usd=0.01))[0], 1)
        budget = bench_vault.Budget(1.0)
        budget.reserve(0.6)
        with self.assertRaises(bench_vault.OverBudget):
            budget.reserve(0.6)  # what is out counts too
        budget.settle(0.6, 0.1)
        budget.reserve(0.6)
        self.assertAlmostEqual(budget.left(0.6), 0.9)
        self.assertGreaterEqual(listener.cost("gemini-9-unheard-of", 0, 0, 1000), listener.cost("gemini-4-carbon", 0, 0, 1000))

    def test_waits_and_tries_again_then_gives_up_for_now(self):
        busy = (429, {"Retry-After": "3"}, {"error": {"message": "slow down"}})
        google = Google((503, {}, {}), busy, (429, {}, {"error": {"details": [{"retryDelay": "7s"}]}}), ConnectionResetError("cut"), "one")
        self.assertEqual(self.label(listener=self.gemini(google), limit=1)[0], 0, self.out.getvalue())
        self.assertEqual(google.slept, [2.0, 3.0, 7.0, 16.0])
        google = Google(*[(429, {}, {})] * 5)
        self.assertEqual(self.label(listener=self.gemini(google))[0], 1)
        self.assertEqual((len(google.sent), google.slept), (5, [2.0, 4.0, 8.0, 16.0]))
        self.assertIn("is out of usage", self.out.getvalue())
        google = Google((429, {}, {"error": {"details": [{"retryDelay": "7200s"}]}}))  # the day's quota: no point waiting here
        self.label(listener=self.gemini(google))
        self.assertEqual((len(google.sent), google.slept), (1, []))
        self.assertIn("in 120 min", self.out.getvalue())

    def test_a_refused_request_is_not_repeated(self):
        google = Google((400, {}, {"error": {"message": "API key not valid"}}), (400, {}, {}))
        self.assertEqual(self.label(listener=self.gemini(google))[0], 1)
        self.assertEqual((len(google.sent), google.slept), (2, []))
        self.assertIn("API key not valid", self.out.getvalue())
        google = Google("cut sho", "x", "y", candidates=[{"finishReason": "MAX_TOKENS", "content": {"parts": [{"text": "{"}]}}])
        self.assertEqual(self.label(listener=self.gemini(google), limit=1)[0], 1)
        self.assertIn("no whole answer (MAX_TOKENS)", self.out.getvalue())

    def test_the_model_that_cleans_up_dictations_never_labels(self):
        for name in ("gemini-3.5-flash-lite", "models/Gemini-3.5-Flash-Lite", "google/gemini-3.5-flash-lite-preview", "gemini:gemini-3.5-flash-lite",
                     "gemini-2.5-flash", "gemini-2.5-flash-preview-09-2025", "gemini-2.5-flash-001"):
            for make in (lambda: self.gemini(Google(), model=name), lambda: bench_vault.ClaudeReviewer(name, bench_vault.Budget())):
                with self.assertRaisesRegex(SystemExit, "gemini-3.5-flash-lite"):
                    make()
        for name in ("", "  "):
            with self.assertRaisesRegex(SystemExit, "needs a name"):
                bench_vault.ClaudeReviewer(name, bench_vault.Budget())
        for name in ("gemini-2.5-flash-lite", "gemini-3.8-flash", "gemini-2.5-pro"):
            self.gemini(Google(), model=name)
        # Whatever name was asked for, what answered decides.
        google = Google("one", "two", "three", served="gemini-3.5-flash-lite")
        self.assertEqual(self.label(listener=self.gemini(google, model="gemini-flash-latest"))[0], 1)
        self.assertEqual((len(google.sent), list(self.labels.rglob("*.json"))), (1, []))
        self.assertIn("cleans up the live dictations", self.out.getvalue())

    def test_the_key_comes_from_the_environment_or_a_file_never_the_keychain(self):
        path = Path(self.training.root) / "hub" / "gemini-api-key"
        with mock.patch.dict(os.environ, {"GEMINI_API_KEY": " from-env "}):
            self.assertEqual(bench_vault.gemini_key(self.training), "from-env")
        with mock.patch.dict(os.environ), mock.patch.object(subprocess, "run", side_effect=AssertionError("ran something")):
            os.environ.pop("GEMINI_API_KEY", None)
            with self.assertRaisesRegex(SystemExit, "no Gemini key"):
                bench_vault.gemini_key(self.training)
            path.parent.mkdir(parents=True)
            path.write_text("from-file\n")
            path.chmod(0o644)
            self.assertEqual(self.quietly(bench_vault.gemini_key, self.training), "from-file")
            self.assertIn("chmod 600", self.out.getvalue())
            path.chmod(0o600)
            self.out.truncate(0)
            self.quietly(bench_vault.gemini_key, self.training)
            self.assertEqual(self.out.getvalue().strip("\0"), "")
        self.assertNotIn("find-generic-password", Path(bench_vault.__file__).read_text())


class Claude:
    """Stands in for `claude -p`: `answer(clip)` gives each clip's (verbatim, edits), or the next of `replies` is used whole."""

    def __init__(self, answer=None, replies=(), cost=0.02):
        self.answer, self.replies, self.cost = answer or (lambda clip: (clip["transcript"], [])), list(replies), cost
        self.calls, self.messages = [], []

    def __call__(self, cmd, **kwargs):
        self.calls.append((cmd, kwargs))
        self.messages.append(json.loads(kwargs["input"]))
        if self.replies:
            reply = self.replies.pop(0)
            return subprocess.CompletedProcess(cmd, 1 if reply.get("is_error") else 0, json.dumps(reply), "")
        clips = []
        for clip in self.messages[-1]["clips"]:
            verbatim, edits = self.answer(clip)
            clips.append({"id": clip["id"], "intended_verbatim": verbatim, "intended_clean": verbatim.replace("um ", ""), "edits": edits,
                          "needs_audio_recheck": False})
        return subprocess.CompletedProcess(cmd, 0, json.dumps({
            "type": "result", "is_error": False, "structured_output": {"clips": clips}, "total_cost_usd": self.cost,
            "usage": {"output_tokens": 9}, "modelUsage": {"claude-opus-5-6": {}}}), "")


class Step2Tests(VaultCase):
    def step2(self, claude, max_usd=5.0, model="claude-opus-5-6", now=NOW, **kwargs):
        reviewer = bench_vault.ClaudeReviewer(model, bench_vault.Budget(max_usd), "claude", run=claude)
        return self.quietly(bench_vault.step2, self.library, self.vault, reviewer, now=now, **kwargs)

    def label_of(self, clip):
        return bench_vault.read_step2(self.labels, clip, bench_vault.read_step1(self.labels, clip))

    def test_corrects_a_session_from_its_context(self):
        rid = self.recording(1, speech(4) + [ROOM] * 4 + speech(4), title="Media mergers")
        (self.library / "shared-speech").mkdir()
        (self.library / "shared-speech/vocabulary.json").write_text('{"terms": ["Siobhan"], "replacements": [{"from": "SECRET"}]}')
        self.ingest()
        one, two = self.clips()
        self.heard(one, "um the Parasky deal [closed]")
        claude = Claude(lambda clip: (clip["transcript"].replace("Parasky", "Paramount Skydance"), [edit("Parasky", "Paramount Skydance")]
                                      if "Parasky" in clip["transcript"] else []))
        self.assertEqual((self.step2(claude), claude.calls), (0, []), "not before every clip was heard")
        self.heard(two, "Paramount Skydance closed")
        self.assertEqual(self.step2(claude), 0, self.out.getvalue())
        ((cmd, options),), (message,) = claude.calls, claude.messages
        for flag, value in (("--model", "claude-opus-5-6"), ("--tools", ""), ("--effort", "high"), ("--output-format", "json"),
                            ("--system-prompt", bench_vault.STEP2_PROMPT), ("--json-schema", json.dumps(bench_vault.STEP2_ANSWER_SCHEMA)),
                            ("--max-budget-usd", "5.00")):
            self.assertEqual(cmd[cmd.index(flag) + 1], value)
        self.assertEqual(cmd[:2], ["claude", "-p"])
        self.assertLessEqual({"--no-session-persistence", "--safe-mode"}, set(cmd))
        self.assertNotIn(str(self.tmp), options["cwd"])
        self.assertEqual(message["session"], {"kind": "recording", "title": "Media mergers", "recorded_at": "2026-01-01T03:04:05.678Z",
                                              "device": "appleWatch", "personal_dictionary": ["Siobhan"]})
        self.assertEqual([c["transcript"] for c in message["clips"]], ["um the Parasky deal [closed]", "Paramount Skydance closed"])
        self.assertNotIn("SECRET", json.dumps(message))
        label = self.label_of(one)
        self.assertEqual((label["intended_verbatim"], label["intended_clean"]),
                         ("um the Paramount Skydance deal [closed]", "the Paramount Skydance deal [closed]"))
        self.assertEqual((label["edits"][0]["provenance"], label["needs_audio_recheck"], label["unlisted_changes"]), ("inferred", False, 0))
        self.assertEqual((label["model"], label["step1_sha256"]), ("claude-opus-5-6", bench_vault.step1_key(bench_vault.read_step1(self.labels, one))))
        context = json.loads((self.labels / "context" / f"{rid}.json").read_text())["context"]
        self.assertEqual(label["context_sha256"], sha256_text(canonical_json(context)))
        self.assertEqual(label["est_cost_usd"], 0.01)

    def test_a_label_lasts_until_what_it_was_made_from_changes(self):
        self.recording(1, speech(4))
        self.ingest()
        (clip,) = self.clips()
        self.heard(clip, "a b c")
        claude = Claude()
        self.step2(claude)
        (self.library / "shared-speech").mkdir()
        (self.library / "shared-speech/vocabulary.json").write_text('{"terms": ["New"]}')
        self.step2(claude)
        self.assertEqual(len(claude.calls), 1, "a new dictionary word changes no finished session")
        self.heard(clip, "a b c d")
        self.assertIsNone(self.label_of(clip))
        self.step2(claude)
        self.step2(claude, model="claude-sonnet-5-6")
        self.assertEqual((len(claude.calls), self.label_of(clip)["model"]), (3, "claude-sonnet-5-6"))
        self.assertEqual(len(list((self.labels / "superseded" / "step2").iterdir())), 2)

    def test_a_day_of_dictations_once_it_is_over_and_never_the_owners_edit(self):
        today, before = NOW - 3600, NOW - DAY
        gold = self.dictation(1, before, outcome="edited", final="GOLD ANSWER", listen="send it", windowTitle="Inbox")
        self.dictation(2, before + 600, listen="send the other")
        self.dictation(3, today, listen="not yet")
        self.ingest_dictations()
        claude = Claude()
        self.assertEqual(self.step2(claude), 0, self.out.getvalue())
        (message,) = claude.messages
        self.assertEqual(message["session"], {"kind": "dictation", "day": HUB.utc_day(before)})
        self.assertEqual(message["clips"][0], {"id": self.clips(gold)[0]["id"], "transcript": "send it", "at_s": 0.0,
                                               "time": bench_vault.utc(before), "app": "com.apple.MobileSMS", "window": "Inbox"})
        self.assertEqual([c["transcript"] for c in message["clips"]], ["send it", "send the other"])
        for leak in ("GOLD", "SECRET", "edited"):
            self.assertNotIn(leak, json.dumps([message, claude.calls[0][0]]))
        self.step2(claude, now=NOW + DAY)
        self.assertEqual([c["transcript"] for c in claude.messages[1]["clips"]], ["not yet"])
        # Its phrases can only come from what was heard before, and none of it is from a held-out day.

    def test_phrases_come_from_earlier_clips_outside_the_eval_split(self):
        days = {"held out": "2026-12-23", "earlier": "2026-12-22", "same": "2026-12-24", "later": "2026-12-25"}
        self.assertEqual({k: HUB.is_eval_dictation_day(HUB.day_start(d)) for k, d in days.items()},
                         {"held out": True, "earlier": False, "same": False, "later": False})
        n = 0
        for when, word in (("held out", "Heldoutish"), ("earlier", "Earlierish"), ("same", "Sameish"), ("later", "Laterish")):
            for k in range(4):
                n += 1
                self.dictation(n, HUB.day_start(days[when]) + 60 * k, listen=f"ask the {word} parser")
        self.ingest_dictations()
        claude = Claude()
        self.step2(claude)
        phrases = {m["session"]["day"]: m["session"].get("recurring_phrases") for m in claude.messages}
        self.assertEqual(phrases[days["earlier"]], None)
        self.assertEqual(phrases[days["same"]], ["Earlierish parser"])
        self.assertEqual(sorted(phrases[days["later"]]), ["Earlierish parser", "Sameish parser"])

    def test_a_long_session_goes_in_pieces_with_what_came_just_before(self):
        self.recording(1, (speech(1) + [ROOM] * 4) * 45)
        self.ingest()
        clips = self.clips()
        self.assertEqual(len(clips), 45)
        for k, clip in enumerate(clips):
            self.heard(clip, f"clip number {k}" if k != 3 else "")
        claude = Claude()
        self.assertEqual(self.step2(claude), 0, self.out.getvalue())
        self.assertEqual([len(m["clips"]) for m in claude.messages], [20, 20, 4])
        self.assertEqual([[e["transcript"] for e in m["earlier"]] for m in claude.messages],
                         [[], ["clip number 19", "clip number 20"], ["clip number 39", "clip number 40"]])
        self.assertEqual(self.label_of(clips[3])["intended_verbatim"], "", "nobody spoke, so nobody was asked")
        self.assertTrue(all(self.label_of(c) for c in clips))

    def test_an_answer_that_rewrites_is_refused(self):
        said = "so we went over the plan for the launch and then the budget and who will do what by the end of the week I think"
        check = lambda verbatim, edits=(): bench_vault.check_review(said, {
            "intended_verbatim": verbatim, "intended_clean": "", "edits": list(edits), "needs_audio_recheck": False})
        for bad, why in ((said + " and that everyone should be at the office before nine", "added a passage"), (said[:60], "left a passage out"),
                         (" ".join("x" + w if k % 2 else w for k, w in enumerate(said.split())), "reworded")):
            with self.assertRaisesRegex(ValueError, why):
                check(bad)
        with self.assertRaisesRegex(ValueError, "malformed"):
            check(said, [dict(edit("a", "b"), confidence="certain")])
        fine = check(said.replace("launch", "Lunar launch"), [edit("launch", "Lunar launch", "low")])
        self.assertEqual((fine["needs_audio_recheck"], fine["unlisted_changes"]), (True, 0))
        self.assertEqual(check(said.replace("budget", "gadget"))["unlisted_changes"], 1)
        self.recording(1, speech(3) + [ROOM] * 4 + speech(3))
        self.ingest()
        one, two = self.clips()
        self.heard(one, said)
        self.heard(two, "fine")
        self.assertEqual(self.step2(Claude(lambda c: (c["transcript"] + " and" * 12 if c["transcript"] == said else c["transcript"], []))), 1)
        self.assertIsNone(self.label_of(one))
        self.assertIsNotNone(self.label_of(two), "the rest of the session stands")

    def test_stops_when_out_of_usage_over_budget_or_unanswered(self):
        for n in (1, 2, 3):
            self.recording(n, speech(3))
        self.ingest()
        for clip in self.clips():
            self.heard(clip, "a b c")
        out = lambda text, **more: dict({"is_error": True, "result": text}, **more)
        claude = Claude(replies=[out("You've hit your usage limit. Try again in 3 hours.")])
        self.assertEqual((self.step2(claude), len(claude.calls)), (1, 1))
        self.assertIn("in 180 min", self.out.getvalue())
        claude = Claude(replies=[out("offline")] * 3)
        self.assertEqual((self.step2(claude), len(claude.calls)), (1, 2))
        claude = Claude(cost=0.3)
        self.assertEqual((self.step2(claude, max_usd=0.35), len(claude.calls)), (1, 1))
        self.assertIn("STOPPED: --max-usd 0.35", self.out.getvalue())
        claude = Claude(replies=[out("", subtype="error_max_budget_usd", total_cost_usd=0.2)])
        self.assertEqual((self.step2(claude), len(claude.calls)), (1, 1))
        claude = Claude(replies=[{"structured_output": {"clips": []}, "modelUsage": {"gemini-3.5-flash-lite": {}}}])
        self.assertEqual((self.step2(claude), len(claude.calls)), (1, 1))
        self.assertIn("cleans up the live dictations", self.out.getvalue())

    def test_a_dry_run_asks_nobody(self):
        self.recording(1, speech(3))
        self.ingest()
        self.heard(self.clips()[0], "a")
        before = sorted(self.vault.rglob("*"))
        claude = Claude()
        self.assertEqual((self.step2(claude, dry_run=True), claude.calls, sorted(self.vault.rglob("*"))), (0, [], before))
        self.assertIn("1 sessions ready", self.out.getvalue())


class RecheckTests(LabelCase):
    def test_the_audio_settles_doubtful_edits_without_being_told_whose_they_are(self):
        clip = self.clips()[0]
        self.heard(clip, "call Shaun about the sore blood parser and Ann")
        label = self.meant(clip, "call Siobhan about the Zorblatt parser and Anne", [
            edit("Shaun", "Siobhan", "low"), edit("sore blood", "Zorblatt", "medium"), edit("Ann", "Anne", "high")])
        self.assertEqual(bench_vault.doubtful_edits(label), [0, 1])
        self.assertEqual([e["intended"] for e in bench_vault.trusted_edits(label, None)], ["Anne"])
        asked = []

        def ears(audio, seconds, task):
            asked.append(task)
            pairs = re.findall(r"(\d+)\. A: “(.+?)”  B: “(.+?)”", task)
            return heard("\n".join(f"{n}: {'A' if a in ('Siobhan', 'sore blood') else 'B'}" for n, a, b in pairs)), {"est_cost_usd": None}
        listener = argparse.Namespace(name=ASTRA, hear=ears)
        recheck = lambda **kw: self.quietly(bench_vault.recheck_audio, self.library, self.vault, self.training, listener, **kw)
        self.assertEqual((recheck(dry_run=True), asked), (0, []))
        self.assertEqual((recheck(), len(asked)), (0, 1))
        self.assertIn("Siobhan", asked[0])
        for leak in ("intended", "first reporter", "Anne", clip["id"]):
            self.assertNotIn(leak, asked[0])
        settled = bench_vault.read_recheck(self.labels, clip, label)
        self.assertEqual([v["audio_has"] for v in settled["verdicts"]], ["intended", "heard"])
        self.assertEqual([e["intended"] for e in bench_vault.trusted_edits(label, settled)], ["Siobhan", "Anne"])
        self.assertEqual((recheck(), len(asked)), (0, 1), "asked once")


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
            f.write(json.dumps({"id": clip, "hyp": heard.get(clip, ""), "times_s": [0.1, 0.05], "dur": 10.0}) + "\\n")
with open(out + ".meta.json", "w") as f:
    json.dump({"thermal_pre": "nominal", "thermal_post": "nominal", "swift_optimization": "-O"}, f)
""" % sys.executable
IDLE = {"gpu_busy_pct": 0.0, "pmset_therm": "nominal", "power_source": "AC Power"}


class ReportTests(LabelCase):
    def bench(self, heard_by_engine, mode="accuracy", snapshot=IDLE, clip_ids=None, target="step1"):
        self.quietly(bench_vault.build_suite, self.vault, bench_vault.need_manifest(self.vault), "all", target)
        app, scratch = self.tmp / "app", Path(tempfile.mkdtemp(dir=self.tmp))
        app.write_text(APP)
        app.chmod(0o755)
        Path(f"{app}.json").write_text(json.dumps(heard_by_engine))
        s = suite.Suite.load(self.vault, verify_audio=True)
        selection = run.select(s, clip_ids=clip_ids)
        args = argparse.Namespace(app=str(app), engine=list(heard_by_engine), suite=str(self.vault), ledger=str(self.tmp / "ledger"),
                                  mode=mode, denoise=False, diarize=False, force=False, require_idle=False, label="",
                                  repeats=2 if mode == "latency" else 1, cohere_models_root=None, no_meeteval=True)
        with mock.patch.object(ledger, "snapshot", return_value=snapshot), contextlib.redirect_stdout(self.out):
            self.assertEqual(run.run_engines(args, s, selection, suite.selection_sha256(selection),
                                             run.default_bench_path(s, mode), 10.0, normalizers(), scratch), 0)

    def score(self, split="all"):
        self.quietly(bench_vault.score, self.vault, self.training, self.tmp / "ledger", split, normalizers(), NOW)
        return json.loads((self.vault / "report.json").read_text()), (self.vault / "report.md").read_text()

    def test_needs_labels(self):
        with self.assertRaisesRegex(SystemExit, "no eval clips with a step1 reference"):
            bench_vault.build_suite(self.vault, bench_vault.need_manifest(self.vault))

    def test_scores_labeled_clips_like_any_suite(self):
        for clip, text in zip(self.clips(), ("a b c d", "a b [...] c d", "one [two]")):
            self.heard(clip, text)
        s = bench_vault.build_suite(self.vault, bench_vault.need_manifest(self.vault), "all")
        self.assertEqual({(r["ref_provenance"], r["ref_produced_by"]) for r in s.rows}, {("silver", "gpt-6.3-astra")})
        self.assertEqual((s.meta["privacy_tier"], s.meta["kind"], s.meta["suite_id"]), ("private", "long-form", "bench-vault-all-step1"))
        self.assertEqual({r["cluster_id"] for r in s.rows}, set(self.recordings))
        plain, gapped, wrong = (c["id"] for c in self.clips())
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
        self.assertIsNone(worse["timing"])
        self.assertEqual((report["labeled"], report["with_gaps"], report["suspect_references"]), (3, 1, [wrong]))
        self.assertIn("| better | 58.333 | 58.333 | 75.0 |", text)
        self.assertIn("Nobody checked them", text)

    def test_a_run_counts_on_every_later_version_of_the_labels(self):
        one, two, three = self.clips()
        for clip in (one, two):
            self.heard(clip, "a b")
        self.bench({"first": {one["id"]: "a b", two["id"]: "a b"}, "smoke": {}}, clip_ids=[one["id"], two["id"]])
        self.heard(three, "a b")
        self.heard(one, "a b c")  # heard again: what the engine heard in it is the same
        report, _ = self.score()
        self.assertEqual((report["scored"], report["engines"][0]["wer"]["keyboard-bench"]["overall"]["D"]), (2, 1))
        self.bench({"second": {c["id"]: "a b" for c in (one, two, three)}})
        report, _ = self.score()
        self.assertEqual((report["scored"], len(report["engines"]), report["partial_runs"]), (2, 3, {}), "all on the same clips")
        self.bench({"tiny": {}}, clip_ids=[three["id"]])
        report, text = self.score()
        self.assertEqual((report["scored"], report["partial_runs"]), (2, {"tiny": 1}))
        self.assertIn("less than half of these clips: tiny (1)", text)

    def test_an_engine_that_failed_a_clip_lost_every_word_of_it(self):
        for clip in self.clips():
            self.heard(clip, "a b")
        self.bench({"e": {c["id"]: "a b" for c in self.clips()}})
        rows = next((self.tmp / "ledger").rglob("rows.jsonl"))
        rows.chmod(0o644)
        rows.write_text("".join(rows.read_text().splitlines(True)[1:]))
        report, _ = self.score()
        self.assertEqual((report["engines"][0]["failed_clips"], report["engines"][0]["wer"]["keyboard-bench"]["overall"]["D"]), (1, 2))

    def test_both_references_changed_words_and_a_rank_inversion(self):
        one, two, three = self.clips()
        self.heard(one, "the para sky deal is done")
        self.heard(two, "ask shaun")
        self.heard(three, "plain words")
        self.meant(one, "the Paramount Skydance deal is done", [edit("para sky", "Paramount Skydance")])
        self.meant(two, "ask Siobhan", [edit("shaun", "Siobhan", "low")])  # unsure, and the audio wasn't asked
        self.bench({"literal": {one["id"]: "the para sky deal is done", two["id"]: "ask shaun", three["id"]: "plain words"},
                    "knowing": {one["id"]: "the paramount skydance deal is done", two["id"]: "ask siobhan", three["id"]: "plain words"}})
        report, text = self.score()
        literal, knowing = (next(e for e in report["engines"] if e["engine"] == name) for name in ("literal", "knowing"))
        self.assertEqual((report["scored"], report["dual_scored"]), (3, 2))
        self.assertEqual((literal["dual"]["keyboard-bench"], knowing["dual"]["keyboard-bench"]),
                         ({"step1": 0.0, "step2": 41.667}, {"step1": 41.667, "step2": 0.0}))
        self.assertEqual({p["normalizer"] for p in report["rank_inversions"]}, {"keyboard-bench", "whisper-en"})
        self.assertIn("**RANK INVERSION:** literal and knowing change places", text)
        self.assertEqual(knowing["changed_words"]["keyboard-bench"],
                         {"spans": 1, "spans_right": 1, "words": 2, "words_right": 2, "accuracy_pct": 100.0})
        self.assertEqual((literal["changed_words"]["keyboard-bench"]["words_right"], literal["changed_words"]["keyboard-bench"]["spans"]), (0, 1))
        self.assertIn("| knowing | 100.0% of 2 | 1 of 1 |", text)
        self.assertEqual(report["reviewers"], {"claude-opus-5-6": 2})
        rows = bench_vault.suite_rows(self.vault, self.clips(), "step2_verbatim")
        self.assertEqual({(r["ref_provenance"], r["ref_produced_by"], r["ref_derived_from"]) for r in rows},
                         {("silver", "claude-opus-5-6", "gpt-6.3-astra")})

    def test_no_inversion_when_the_order_holds(self):
        for clip in self.clips():
            self.heard(clip, "a b c d")
            self.meant(clip, "a b c D")
        ids = [c["id"] for c in self.clips()]
        self.bench({"good": dict.fromkeys(ids, "a b c d"), "bad": dict.fromkeys(ids, "a")})
        report, text = self.score()
        self.assertEqual(report["rank_inversions"], [])
        self.assertIn("No two engines change places", text)

    def test_silence_the_owners_edits_and_cleanup_each_get_their_own_table(self):
        self.recording(9, speech(3) + [ROOM] * 32 + speech(3))
        edited = self.dictation(1, NOW - DAY, outcome="edited", final="Call Siobhan now", listen="um call shaun now",
                                insertedText="Call Shaun now")
        self.dictation(2, NOW - DAY, listen="so long", insertedText="So long", actualEngine="parakeet", cleanupEngine=None)
        self.dictation(3, NOW - DAY, outcome="edited", final="b", listen="b", actualEngine="parakeet")
        self.ingest_dictations()
        self.ingest()
        for clip in self.clips():
            if not bench_vault.read_step1(self.labels, clip):
                self.heard(clip, "a b")
        clips = {c["source_id"]: c for c in self.clips()}
        self.meant(clips[edited], "um call Siobhan now", [edit("shaun", "Siobhan")], clean="Call Siobhan now")
        self.meant(clips[uid(2)], "so long", clean="So long")
        (control,) = self.clips(controls=True)
        self.assertEqual(control["dur_s"], 30.0)
        said = {**{c["id"]: "a b" for c in self.clips()}, clips[edited]["id"]: "um call siobhan now", clips[uid(2)]["id"]: "so long",
                clips[uid(3)]["id"]: "b"}
        self.bench({"quiet": said, "chatty": {**said, control["id"]: "thank you for watching"}, "cohere": said})
        report, text = self.score()
        by_name = {e["engine"]: e for e in report["engines"]}
        self.assertEqual({n: (e["silence"]["words_per_minute"], e["silence"]["clips"]) for n, e in by_name.items()},
                         {"quiet": (0.0, 1), "chatty": (8.0, 1), "cohere": (0.0, 1)})
        self.assertIn("| chatty | 8.0 | 1 of 1 | 0.5 |", text)
        # Two edits; the one that began as Cohere's text doesn't grade Cohere. Never pooled with the listener's references.
        self.assertEqual((report["gold_edited"], by_name["quiet"]["gold_edited"]["keyboard-bench"]["clips"],
                          by_name["cohere"]["gold_edited"]["keyboard-bench"]["clips"]), (2, 2, 1))
        rows = bench_vault.suite_rows(self.vault, self.clips() + [control], "gold_edited")
        self.assertEqual(sorted((r["ref_provenance"], r["ref_produced_by"], r["ref_text"]) for r in rows),
                         [("edited-span", "cohere", "Call Siobhan now"), ("edited-span", "parakeet", "b")])
        pipelines = {p["pipeline"]: (p["clips"], p["wer"]["keyboard-bench"]) for p in report["pipelines"]}
        self.assertEqual(pipelines, {"Cohere Nano + gemini": (1, 33.333), "Parakeet + no cleanup": (1, 0.0)})
        self.assertEqual(by_name["quiet"]["against_clean"], {"pipeline": "quiet, no cleanup", "clips": 2,
                                                             "wer": {"keyboard-bench": 20.0, "whisper-en": 20.0}})
        self.assertIn("## ASR + cleanup against clean text", text)
        for leak in ("SECRET", "Shaun", "Siobhan"):
            self.assertNotIn(leak, (self.vault / "report.json").read_text() + text)
        self.assertNotIn("Call Shaun now", everything_written(self.vault), "what went in is scored, never kept")

    def test_a_split_and_a_target_at_a_time(self):
        manifest = bench_vault.need_manifest(self.vault)
        for k, clip in enumerate(manifest["clips"]):
            clip["split"] = bench_vault.SPLITS[k]
        bench_vault.write_json(self.vault / "manifest.json", manifest)
        one, two, three = self.clips()
        for clip in (one, two, three):
            self.heard(clip, "a [b]")
        self.meant(two, "a bee", [edit("[b]", "bee")], clean="A bee.")
        ids = lambda split, target: [(r["id"], r["ref_text"]) for r in bench_vault.build_suite(self.vault, manifest, split, target).rows]
        self.assertEqual([ids(s, "step1") for s in bench_vault.SPLITS], [[(c["id"], "a b")] for c in (one, two, three)])
        self.assertEqual((ids("dev", "step2_verbatim"), ids("all", "step2_clean")), ([(two["id"], "a bee")], [(two["id"], "A bee.")]))
        with self.assertRaisesRegex(SystemExit, "no eval clips with a step2_clean"):
            ids("eval", "step2_clean")
        self.bench({"e": {c["id"]: "a b" for c in self.clips()}})
        report, text = self.score("eval")
        self.assertEqual((report["split"], report["scored"]), ("eval", 1))
        self.assertTrue(text.startswith("# BenchVault report: eval"))


class QueueTests(VaultCase):
    def queue(self, listener, claude=None, now=None, **kwargs):
        reviewer = claude and bench_vault.ClaudeReviewer("claude-opus-5-6", bench_vault.Budget(5.0), "claude", run=claude)
        with bench_vault.locked(self.vault):
            return self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener, reviewer, now=now, **kwargs)

    def codex(self, *answers):
        answers = Listener(*answers)
        return bench_vault.CodexListener(self.vault, "codex", run=answers), answers

    def test_dictations_first_then_the_backlog_then_step_2(self):
        now = round(time.time())  # listen_record checks the window against the clock
        self.quietly(HUB.set_archive_policy, self.training, True, now=now)
        old = self.dictation(1, now - 10 * DAY)  # too old for listen-auto, archived all the same
        new = self.dictation(2, now - 2 * DAY)
        first, second_ = self.recording(11, speech(4)), self.recording(12, speech(4))
        listener, codex = self.codex(heard("new"), heard("old"), heard("a recording"))
        self.assertEqual(self.queue(listener, Claude(), now, max_clips=3), 0, self.out.getvalue())
        texts = {c["source_id"]: (bench_vault.read_step1(self.labels, c) or {}).get("transcript") for c in self.clips()}
        self.assertEqual((texts[new], texts[old], len(codex.sent)), ("new", "old", 3))
        self.assertEqual(len(texts), 3, "a recording is cut only when there is room to label it")
        self.assertIn(texts.get(first) or texts.get(second_), ("a recording",))
        # The hub's own listener heard the fresh one, so the nightly report has it too.
        self.assertEqual(codex.sent[0]["cmd"][-1], HUB.LISTEN_PROMPT)
        self.assertEqual(len(list(Path(self.training.root).rglob("*.listen.json"))), 1)
        labeled = [c for c in self.clips() if bench_vault.read_step2(self.labels, c, bench_vault.read_step1(self.labels, c))]
        self.assertEqual(len(labeled), 3, "every session was ready")
        listener, codex = self.codex(heard("the other"))
        self.queue(listener, None, now)
        self.assertEqual((len(codex.sent), len(self.clips())), (1, 4))
        listener, codex = self.codex()
        self.queue(listener, None, now)
        self.assertEqual(codex.sent, [], "nothing is due")

    def test_a_rolling_vault_is_not_archived_by_the_queue(self):
        now = round(time.time())
        self.dictation(1, now - DAY)
        listener, codex = self.codex(heard("x"))
        self.queue(listener, None, now)
        self.assertEqual((len(codex.sent), HUB.archived_dictations(str(self.vault))), (1, {}))
        self.assertIn("archive-policy is rolling", self.out.getvalue())

    def test_rests_when_out_of_usage_or_another_run_listens(self):
        now = round(time.time())
        self.dictation(1, now - DAY)
        self.recording(1, speech(4))
        listener, codex = self.codex("You've hit your usage limit. Try again in 2 hours.")
        self.queue(listener, None, now)
        self.assertEqual(len(codex.sent), 1, "the recordings wait too")
        self.assertIn("STOPPED listening", self.out.getvalue())
        lock = HUB.claim_listening(self.training)
        listener, codex = self.codex()
        self.queue(listener, None, now + 3 * 3600)
        self.assertEqual(codex.sent, [])
        os.close(lock)

    def test_leaves_a_clip_nobody_can_hear_alone_after_three_tries(self):
        self.recording(1, speech(4))
        self.recording(2, speech(4))
        deaf = {"heard": False, "transcript": "", "defects": [], "notes": ""}
        sent = []
        for _ in range(5):
            listener, codex = self.codex(deaf, heard("fine"), heard("fine"))
            self.queue(listener)
            sent.append(len(codex.sent))
        self.assertEqual(sent, [2, 1, 1, 0, 0])
        # Its session goes on without it.
        self.assertEqual(len(bench_vault.given_up(self.vault)), 1)
        rid = self.recording(3, speech(4) + [ROOM] * 4 + speech(4))
        for _ in range(3):
            listener, codex = self.codex(deaf, heard("the other half"))
            self.queue(listener, claude := Claude())
        labels = [bench_vault.read_step2(self.labels, c, bench_vault.read_step1(self.labels, c)) for c in self.clips(rid)]
        self.assertEqual([bool(label) for label in labels], [False, True])
        self.assertEqual(len(claude.calls), 1)

    def test_a_dry_run_only_counts(self):
        self.recording(1, speech(4))
        self.dictation(1, time.time() - DAY)
        self.quietly(bench_vault.main, ["queue", "--library", str(self.library), "--dry-run", "--step2"])
        self.assertFalse(self.vault.exists())
        self.assertIn("1 dictations nobody heard, 0 clips without Step 1, 1 recordings to cut", self.out.getvalue())


class PilotTests(VaultCase):
    def setUp(self):
        super().setUp()
        self.fixtures = self.tmp / "fixtures"
        rows = []
        for n, (stratum, text) in enumerate([("tts", "ask the zorblatt team"), ("clean", "plain words here"), ("silence", " ")]):
            write_wav(self.fixtures / f"audio/f{n}.wav", speech(3))
            rows.append({"id": f"f{n}", "audio": f"audio/f{n}.wav", "codec": "wav", "dur_s": 3.0, "ref_text": text, "ref_provenance": "script",
                         "cluster_id": f"c{n}", "stratum": stratum, "audio_sha256": sha256_file(self.fixtures / f"audio/f{n}.wav")})
        suite.write_suite(self.fixtures, {"suite_id": "f", "version": 1, "created": "", "license": "", "sources": [], "privacy_tier": "public",
                                          "encoder": {}, "normalizers": []}, rows)
        self.edited = self.dictation(1, NOW - DAY, outcome="edited", final="send it to Siobhan")
        self.dictation(2, NOW - DAY, outcome="unchanged")
        self.recording(11, speech(4) + [ROOM] * 4 + speech(4))

    def pilot(self, listeners, claude, max_usd=1.0, count=6, **kwargs):
        budget = bench_vault.Budget(max_usd)
        make = lambda spend: bench_vault.ClaudeReviewer("claude-opus-5-6", spend, "claude", run=claude)
        return self.quietly(bench_vault.pilot, self.library, self.vault, self.training, [l(budget) for l in listeners], make, budget, count,
                            self.fixtures, 1, normalizers=normalizers(), now=NOW, **kwargs)

    def hears(self, by_truth, name="codex:gpt-6.3-astra", cost=None):
        def make(budget):
            def hear(audio, seconds, task):
                clips = json.loads((self.vault / "pilot/manifest.json").read_text())["clips"]
                clip = next(c for c in clips if c["id"] == Path(audio).stem)
                return heard(by_truth.get(clip.get("truth"), "something else")), {"served_model": None, "usage": None, "est_cost_usd": cost}
            return argparse.Namespace(name=name, hear=hear, worst_case=lambda s: 0.01)
        return make

    def test_scores_both_steps_against_known_words_and_projects_the_rest(self):
        astra = self.hears({"ask the zorblatt team": "ask the sore blood team", "plain words here": "plain words here",
                            "send it to Siobhan": "send it to shaun"})
        gemini = self.hears({"ask the zorblatt team": "ask the zorblatt team", "plain words here": "plain words here",
                             "send it to Siobhan": "send it to Siobhan"}, "gemini:gemini-2.5-pro", 0.005)
        fixes = {"ask the sore blood team": ("ask the zorblatt team", [edit("sore blood", "zorblatt")]),
                 "send it to shaun": ("send it to Shauna", [edit("shaun", "Shauna")])}
        claude = Claude(lambda clip: fixes.get(clip["transcript"], (clip["transcript"], [])))
        self.assertEqual(self.pilot([astra, gemini], claude), 0, self.out.getvalue())
        report = json.loads((self.vault / "pilot/pilot-report.json").read_text())
        self.assertEqual(report["clips"], {"edited-span": 1, "recording": 2, "script": 2})
        first, second_ = report["listeners"]
        script, edits = first["scores"]["script"], first["scores"]["edited-span"]
        self.assertEqual({k: v["keyboard-bench"] for k, v in script["wer"].items()},
                         {"step1": 28.571, "step1, same clips": 28.571, "step2_verbatim": 0.0, "step2_clean": 0.0})
        self.assertEqual((script["edits"]["keyboard-bench"]["accuracy_pct"], edits["edits"]["keyboard-bench"]["accuracy_pct"]), (100.0, 0.0))
        self.assertEqual([(e["heard"], e["intended"]) for e in first["wrong_edits"]], [("shaun", "Shauna")])
        self.assertEqual(second_["scores"]["script"]["wer"]["step1"]["keyboard-bench"], 0.0)
        self.assertEqual((first["rates"]["step1"]["usd"], second_["rates"]["step1"]["usd"]), (None, 0.025))
        audio = second_["rates"]["step1"]["audio_s"]
        speech_s = 12.0 * report["backlog"]["speech_fraction"]
        self.assertAlmostEqual(second_["backfill"]["step1"]["usd"], round(0.025 * speech_s / audio, 2))
        self.assertEqual(report["daily"], {"dictations": 0.3, "hours": 0.0})
        # One question about the known clips, one about the dictations, one per recording, for each listener.
        self.assertEqual(len(claude.calls), 6)
        self.assertNotIn("Siobhan", json.dumps(claude.messages[:3]), "never told what the owner made of it")
        text = (self.vault / "pilot/pilot-report.md").read_text()
        self.assertIn("“shaun” → “Shauna” (high)", text)
        self.assertIn("| script | 2 | 28.571 | 28.571 | 0.0 | 0.0 | 100.0% of 1 |", text)
        self.assertFalse((self.vault / "manifest.json").exists(), "the corpus itself isn't touched")
        # Again: everything is there already.
        self.assertEqual((self.pilot([astra, gemini], claude), len(claude.calls)), (0, 6))

    def test_stops_at_the_cap_and_says_so(self):
        astra = self.hears({})
        self.assertEqual(self.pilot([astra], Claude(cost=0.3), max_usd=0.35), 1)
        report = json.loads((self.vault / "pilot/pilot-report.json").read_text())
        self.assertIn("--max-usd 0.35", report["listeners"][0]["stopped"][0])
        self.assertLessEqual(report["spent_usd"], 0.35)

    def test_forgetting_a_dictation_takes_its_pilot_clip_and_the_report(self):
        self.pilot([self.hears({})], Claude())
        self.assertEqual(self.quietly(HUB.forget_dictation, self.training, self.edited, now=NOW), True)
        self.quietly(bench_vault.prune_deleted, self.library, self.vault, self.training, now=NOW)
        manifest = json.loads((self.vault / "pilot/manifest.json").read_text())
        self.assertNotIn(self.edited, json.dumps(manifest))
        self.assertFalse((self.vault / "pilot/pilot-report.json").exists())

    def test_a_dry_run_writes_nothing(self):
        with mock.patch.dict(os.environ, {"GEMINI_API_KEY": "k"}):
            self.assertEqual(self.quietly(bench_vault.main, ["pilot", "--library", str(self.library), "--count", "40", "--dry-run",
                                                             "--fixtures-suite", str(self.fixtures)]), 0)
        self.assertFalse(self.vault.exists())
        self.assertIn("codex:gpt-6.3-astra, gemini:gemini-4-hydrogen", self.out.getvalue())
        with mock.patch.dict(os.environ):
            os.environ.pop("GEMINI_API_KEY", None)
            self.quietly(bench_vault.main, ["pilot", "--library", str(self.library), "--dry-run"])
        self.assertIn("leaving Gemini out: no Gemini key", self.out.getvalue())


class CommandLineTests(VaultCase):
    def test_refused_models_stop_before_anything_is_read(self):
        with mock.patch.dict(os.environ, {"GEMINI_API_KEY": "k"}):
            for argv in (["label", "--listener", "gemini", "--gemini-model", "gemini-3.5-flash-lite"], ["step2", "--step2-model", ""],
                         ["queue", "--step2", "--step2-model", "gemini-3.5-flash-lite"]):
                with self.assertRaises(SystemExit):
                    self.quietly(bench_vault.main, [*argv, "--library", str(self.library), "--dry-run"])

    def test_ingest_then_prune_from_the_command_line(self):
        self.recording(1, speech(3))
        self.dictation(1, time.time() - DAY, listen="hello")
        run_it = lambda *argv: self.quietly(bench_vault.main, [*argv, "--library", str(self.library)])
        self.assertEqual(run_it("ingest"), 0, self.out.getvalue())
        self.assertIn("archive-policy --permanent", self.out.getvalue())
        self.assertEqual({c["source_kind"] for c in self.clips()}, {"recording", "dictation"})
        self.assertEqual((run_it("sample", "--limit", "1"), run_it("ingest-dictations"), run_it("prune-deleted")), (0, 0, 0))
        self.assertEqual(len(self.clips()), 2)
        with self.assertRaises(SystemExit):
            run_it("label", "--no-such-option")

    def test_the_vault_follows_the_archive_policy(self):
        elsewhere = self.tmp / "corpus"
        self.quietly(HUB.set_archive_policy, self.training, True, str(elsewhere))
        self.recording(1, speech(3))
        self.quietly(bench_vault.main, ["ingest", "--library", str(self.library)])
        self.assertTrue((elsewhere / "manifest.json").exists())
        self.assertFalse(self.vault.exists())


class AstraReviewRegressionTests(VaultCase):
    def test_concurrent_forget_removes_written_files_on_save_manifest(self):
        rid = self.dictation(1, NOW - DAY, listen="hello")
        self.ingest_dictations()
        (clip,) = self.clips(rid)
        audio_path = self.vault / clip["audio"]
        self.assertTrue(audio_path.exists())
        manifest = bench_vault.load_manifest(self.vault)
        HUB.append_lines(str(self.vault / HUB.CORPUS_FORGOTTEN), [HUB.dump_line({"deviceID": DEV, "id": rid, "purgedAt": NOW})])
        bench_vault.save_manifest(self.vault, manifest)
        self.assertFalse(audio_path.exists())
        self.assertIsNone(bench_vault.read_step1(self.labels, clip))

    def test_long_dictation_single_trimmed_clip_never_inherits_whole_references(self):
        rid = self.dictation(1, NOW - DAY, seconds=10, outcome="edited", final="Full edit text", listen="whole listen")
        # Rewrite WAV to 100 s with central speech only (produces 1 trimmed clip, not whole source)
        day = Path(self.training.p("devices", DEV)) / HUB.utc_day(NOW - DAY)
        write_wav(day / "audio" / f"{rid}.wav", [ROOM] * 25 + speech(50) + [ROOM] * 25)
        self.ingest_dictations()
        (clip,) = self.clips(rid)
        src = bench_vault.load_manifest(self.vault)["sources"][f"dictation:{rid}"]
        self.assertFalse(src["whole_source"])
        self.assertIsNone(clip["gold_edited_text"])
        self.assertIsNone(bench_vault.read_step1(self.labels, clip))

    def test_served_model_validation_and_gemini_budget_retention(self):
        with self.assertRaises(bench_vault.Circular):
            bench_vault.check_served(["gemini:gemini-2.5-flash"])
        with self.assertRaises(bench_vault.Circular):
            bench_vault.check_served(["models/gemini-3.5-flash-lite"])
        self.recording(1, speech(4))
        self.ingest()
        (clip,) = self.clips()
        # Missing modelVersion must be refused
        bad_post = lambda *a: (200, {}, json.dumps({
            "candidates": [{"finishReason": "STOP", "content": {"parts": [{"text": json.dumps(heard("ok"))}]}}],
            "usageMetadata": {"promptTokenCount": 100, "candidatesTokenCount": 10}}).encode())
        listener = bench_vault.GeminiListener("gemini-2.5-pro", "k", bench_vault.Budget(5.0), post=bad_post, sleep=lambda s: None)
        with self.assertRaises(bench_vault.Circular):
            listener.hear(self.vault / clip["audio"], clip["dur_s"], bench_vault.STEP1_TASK)
        # Post-send timeout retains reservation and caps retries within --max-usd
        calls = []
        def flakey(*a):
            calls.append(1)
            raise OSError("timed out after upload")
        budget = bench_vault.Budget(listener.worst_case(clip["dur_s"]) * 1.5)
        listener2 = bench_vault.GeminiListener("gemini-2.5-pro", "k", budget, post=flakey, sleep=lambda s: None)
        with self.assertRaises(bench_vault.OverBudget):
            listener2.hear(self.vault / clip["audio"], clip["dur_s"], bench_vault.STEP1_TASK)
        self.assertEqual(len(calls), 1)
        self.assertGreater(budget.spent, 0.0)

    def test_short_wholesale_rewrite_rejected_and_1_to_1_changed_words(self):
        with self.assertRaisesRegex(ValueError, "reworded"):
            bench_vault.check_review("send it now", {"intended_verbatim": "please cancel everything",
                                                     "intended_clean": "Please cancel everything.", "edits": [], "needs_audio_recheck": False})
        norm = bench_vault.textnorm.load([bench_vault.textnorm.KEYBOARD], persist_cache=False)[bench_vault.textnorm.KEYBOARD]
        # Duplicate target where only the first edit is trusted, plus phrase containing unchanged context word "launch"
        scored = bench_vault.score_changed([
            ("call shaun then shaun for the launch", "call siobhan then siobhan for the lunar launch",
             [edit("shaun", "siobhan"), edit("launch", "lunar launch")],
             "call siobhan then shaun for the launch")], norm)
        self.assertEqual((scored["spans"], scored["spans_right"], scored["words"], scored["words_right"]), (2, 1, 2, 1))

    def test_engine_family_apple_speech_and_mac_cleanup_status(self):
        self.assertEqual(bench_vault.engine_family("appleSpeech"), "apple-speech")
        self.assertEqual(bench_vault.engine_family("apple-speech"), "apple-speech")
        mac = self.dictation(1, NOW - DAY, actualEngine="cohere-2.0", cleanupEngine=None, cleanupProvider="google",
                             cleanupStatus="applied", insertedText="Hello.")
        failed = self.dictation(2, NOW - DAY, actualEngine="cohere-nano", cleanupEngine="gemini",
                                cleanupStatus="failed", insertedText="hello")
        live = bench_vault.live_dictations(self.training, NOW)
        self.assertEqual(live[mac][0], "Cohere 2.0 (2B) + google")
        self.assertEqual(live[failed][0], "Cohere Nano + no cleanup")

    def test_gold_only_report_and_failed_silence_controls(self):
        self.recording(1, speech(3) + [ROOM] * 25 + speech(3))
        self.dictation(2, NOW - DAY, outcome="edited", final="call siobhan", actualEngine="appleSpeech")
        self.ingest_dictations()
        self.ingest()
        (control,) = self.clips(controls=True)
        (dclip,) = self.clips(uid(2))
        ledger_dir = self.tmp / "ledger"
        run_dir = ledger_dir / "runs" / "20260101_r1"
        run_dir.mkdir(parents=True)
        # Write minimal ledger run with gold clip ok + failed silence control
        rows = [{"id": dclip["id"], "status": "ok", "hyp": "call siobhan"},
                {"id": control["id"], "status": "error", "error": "boom"}]
        (run_dir / "rows.jsonl").write_text("\n".join(json.dumps(r) for r in rows) + "\n")
        (run_dir / "scores.json").write_text(json.dumps({"clips": {dclip["id"]: {}, control["id"]: {}}}))
        (run_dir / "run.json").write_text(json.dumps({
            "run_id": "r1", "created": "2026-01-01T00:00:00Z", "suite_id": "bench-vault-all-gold-edited",
            "mode": "accuracy", "app_exit": 0, "canonical_engine": "cohere-2b", "engine_id": "cohere",
            "bench_path": "recording", "weights_sha256": "0" * 64, "selection_sha256": "1" * 64,
            "timing_valid": False, "timing_problems": [], "device": {"model": "Mac"}}))
        norms = bench_vault.textnorm.load([bench_vault.textnorm.KEYBOARD], persist_cache=False)
        report = bench_vault.build_report(self.vault, bench_vault.need_manifest(self.vault), self.training, ledger_dir, "all", norms, NOW)
        self.assertEqual(len(report["engines"]), 1)
        eng = report["engines"][0]
        self.assertEqual(eng["gold_edited"][bench_vault.textnorm.KEYBOARD]["wer"], 0.0)
        self.assertEqual((eng["silence"]["clips"], eng["silence"]["failed_clips"], eng["silence"]["words_per_minute"]), (0, 1, None))
        md = bench_vault.report_markdown(report)
        self.assertIn("Against the owner's own edits", md)
        self.assertNotIn("No finished accuracy run", md)


class CumulativeBudgetAndRecitationTests(VaultCase):
    def gemini_response(self, answer, finish="STOP", served="gemini-4-hydrogen", prompt_tokens=1000, out_tokens=100):
        parts = [{"text": json.dumps(answer)}] if finish == "STOP" else []
        return 200, {}, {
            "modelVersion": served,
            "candidates": [{"finishReason": finish, "content": {"parts": parts}}],
            "usageMetadata": {
                "promptTokenCount": prompt_tokens,
                "promptTokensDetails": [{"modality": "TEXT", "tokenCount": 200},
                                        {"modality": "AUDIO", "tokenCount": prompt_tokens - 200}],
                "candidatesTokenCount": out_tokens,
                "thoughtsTokenCount": 0,
            },
        }

    def test_cumulative_vault_cap_reconciles_labels_pilot_pruning_and_timeouts(self):
        rid1 = self.recording(1, speech(4))
        rid2 = self.recording(2, speech(4))
        self.ingest()
        c1, c2 = self.clips(rid1)[0], self.clips(rid2)[0]
        # Seed historical Gemini spend across main step1, superseded, recheck, and pilot labels (no spend-state.json yet).
        bench_vault.write_label(self.labels, "step1", c1, {
            "schema": bench_vault.STEP1_SCHEMA_ID, "listener": "gemini:gemini-4-hydrogen", "served_model": "gemini-4-hydrogen",
            "transcript": "one", "defects": [], "notes": "", "prompt_sha256": sha256_text(bench_vault.step1_prompt("gemini")),
            "took_s": 1.0, "est_cost_usd": 1.25})
        bench_vault.write_label(self.labels, "step1", c1, {  # moves the $1.25 label into superseded/
            "schema": bench_vault.STEP1_SCHEMA_ID, "listener": "gemini:gemini-4-hydrogen", "served_model": "gemini-4-hydrogen",
            "transcript": "one again", "defects": [], "notes": "", "prompt_sha256": sha256_text(bench_vault.step1_prompt("gemini")),
            "took_s": 1.0, "est_cost_usd": 0.75})
        bench_vault.write_json(self.labels / "recheck" / f"{c1['id']}.json", {
            "schema": bench_vault.RECHECK_SCHEMA_ID, "listener": "gemini:gemini-4-hydrogen", "est_cost_usd": 0.50})
        bench_vault.write_json(self.vault / "pilot" / "labels" / "gemini-gemini-4-hydrogen" / "step1" / "p1.json", {
            "schema": bench_vault.STEP1_SCHEMA_ID, "listener": "gemini:gemini-4-hydrogen", "est_cost_usd": 1.50})
        # Step 2 (Claude) cost must never be counted in Gemini spend.
        self.meant(c1, "one again")
        self.assertAlmostEqual(bench_vault.load_gemini_spend(self.vault), 4.00, places=6)

        # Dry run must read cumulative spend accurately without creating spend-state.json.
        with mock.patch.dict(os.environ, {"GEMINI_API_KEY": "k"}):
            rc = self.quietly(bench_vault.main, [
                "queue", "--library", str(self.library), "--listener", "gemini",
                "--max-usd", "10.00", "--max-total-usd", "4.50", "--dry-run",
            ])
        self.assertEqual(rc, 0)
        self.assertFalse((self.vault / "spend-state.json").exists())
        self.assertIn("vault Gemini spend: $4.00 / $4.50 ($0.50 left)", self.out.getvalue())

        # Deleting rid1 after syncing must never reduce cumulative spend.
        self.change_recording(rid1, deletedAt="2026-12-01T00:00:00Z", audioFilename="")
        self.quietly(bench_vault.prune_deleted, self.library, self.vault, self.training, now=NOW)
        self.assertTrue((self.vault / "spend-state.json").exists())
        self.assertAlmostEqual(bench_vault.load_gemini_spend(self.vault), 4.00, places=6)

        # Post-send timeout on c2 charges worst_case and persists it to spend-state.json despite writing no label JSON.
        prior = bench_vault.load_gemini_spend(self.vault)
        budget = bench_vault.Budget(max_usd=5.0, max_total_usd=4.10, prior_usd=prior,
                                    on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        listener = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget,
                                              post=lambda *a: (_ for _ in ()).throw(OSError("timeout")),
                                              sleep=lambda s: None)
        with self.assertRaises(bench_vault.OverTotalBudget):
            listener.hear(self.vault / c2["audio"], c2["dur_s"], bench_vault.STEP1_TASK)
        after = bench_vault.load_gemini_spend(self.vault)
        self.assertGreater(after, 4.06)
        self.assertLessEqual(after, 4.10)

        # ClaudeReviewer must neither be blocked by --max-total-usd nor pollute spend-state.json.
        claude = Claude(cost=0.40)
        reviewer = bench_vault.ClaudeReviewer("claude-opus-5-6", budget, "claude", run=claude)
        reviewer.review(json.dumps({"session": {}, "earlier": [], "clips": [{"id": c2["id"], "transcript": "hi", "at_s": 0.0}]}))
        self.assertAlmostEqual(bench_vault.load_gemini_spend(self.vault), after, places=6)

        # Corrupt spend-state.json must fail closed for Gemini / prune-deleted, while ingest-dictations & step2 still work.
        (self.vault / "spend-state.json").write_text("{broken")
        with self.assertRaisesRegex(SystemExit, "unreadable"):
            bench_vault.load_gemini_spend(self.vault)
        self.assertEqual(self.quietly(bench_vault.main, ["ingest-dictations", "--library", str(self.library)]), 0)
        self.assertEqual(self.quietly(bench_vault.main, ["step2", "--library", str(self.library), "--dry-run"]), 0)

    def test_reserve_persists_before_http_send_against_midflight_kill(self):
        self.recording(1, speech(4))
        self.ingest()
        (clip,) = self.clips()
        bench_vault.write_gemini_spend(self.vault, 44.9327)
        seen_on_disk_during_post = []

        class SimulatedKill(BaseException):
            pass

        def crash_mid_post(url, headers, body, timeout):
            seen_on_disk_during_post.append(bench_vault.load_gemini_spend(self.vault))
            raise SimulatedKill("SIGKILL mid-flight")

        budget1 = bench_vault.Budget(max_usd=10.0, max_total_usd=45.0,
                                     prior_usd=bench_vault.load_gemini_spend(self.vault),
                                     on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        listener1 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget1, post=crash_mid_post, sleep=lambda s: None)
        with self.assertRaises(SimulatedKill):
            # Simulate SIGKILL bypassing `finally` by raising BaseException? No, BaseException still triggers `finally`!
            # So inspect persisted spend-state.json *inside* post() before settle(), and emulate a hard crash by
            # snapshotting the persisted file back after the exception unwinds.
            listener1.hear(self.vault / clip["audio"], clip["dur_s"], bench_vault.STEP1_TASK)
        self.assertEqual(len(seen_on_disk_during_post), 1)
        self.assertGreater(seen_on_disk_during_post[0], 44.99, "worst-case reservation is persisted BEFORE HTTP send")
        self.assertLessEqual(seen_on_disk_during_post[0], 45.00)
        # If process was SIGKILLed right there (no settle ran), spend-state.json stays at seen_on_disk_during_post[0]
        # and a restarted run cannot authorize a second call past $45.00.
        bench_vault.write_gemini_spend(self.vault, seen_on_disk_during_post[0])
        budget2 = bench_vault.Budget(max_usd=10.0, max_total_usd=45.0,
                                     prior_usd=bench_vault.load_gemini_spend(self.vault),
                                     on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        listener2 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget2, post=Google("nope"), sleep=lambda s: None)
        with self.assertRaises(bench_vault.OverTotalBudget):
            listener2.hear(self.vault / clip["audio"], clip["dur_s"], bench_vault.STEP1_TASK)

    def test_mid_recording_cap_unblocks_step2_on_already_labeled_clips(self):
        rid = self.recording(1, speech(4) + [ROOM] * 4 + speech(4))
        self.ingest()
        c1, c2 = self.clips(rid)
        # Prior $0.935 leaves $0.065: c1 ($0.0631 worst case) runs and costs $0.0057 -> $0.9407 ($0.0593 left < $0.0631),
        # so c2 hits OverTotalBudget midway through recording 1!
        bench_vault.write_gemini_spend(self.vault, 0.935)
        google = Google("first half only", "unfunded second half", served="gemini-4-hydrogen")
        budget = bench_vault.Budget(max_usd=10.0, max_total_usd=1.00,
                                    prior_usd=bench_vault.load_gemini_spend(self.vault),
                                    on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        listener = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget, post=google, sleep=lambda s: None)
        with bench_vault.locked(self.vault):
            rc = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener, None,
                              max_clips=10, workers=1, now=NOW)
        self.assertEqual(rc, 0, self.out.getvalue())
        self.assertIsNotNone(bench_vault.read_step1(self.labels, c1))
        self.assertIsNone(bench_vault.read_step1(self.labels, c2))
        self.assertTrue(bench_vault.step1_paused_at_cap(self.vault))
        # Standalone `step2` (as run by the LaunchAgent) must NOT stall forever on unfunded c2: it reviews c1 now!
        claude = Claude()
        reviewer = bench_vault.ClaudeReviewer("claude-opus-5-6", bench_vault.Budget(10.0), "claude", run=claude)
        rc_s2 = self.quietly(bench_vault.step2, self.library, self.vault, reviewer, now=NOW)
        self.assertEqual(rc_s2, 0, self.out.getvalue())
        self.assertEqual(len(claude.calls), 1)
        self.assertIsNotNone(bench_vault.read_step2(self.labels, c1, bench_vault.read_step1(self.labels, c1)))

    def test_queue_stops_gemini_at_total_cap_while_archiving_dictations_and_running_step2(self):
        now = round(time.time())
        self.quietly(HUB.set_archive_policy, self.training, True, now=now)
        self.recording(1, speech(4))
        self.recording(2, speech(4))
        self.dictation(10, now - 2 * DAY, listen="already heard dictation")
        # Seed prior to $0.9325 ($0.0675 left >= worst_case(90s)=$0.06726): Run 1 cuts recordings, labels clip 1
        # (~$0.0057 -> $0.9382, leaving $0.0618 < worst_case(4s)=$0.06313), then hits OverTotalBudget on clip 2.
        bench_vault.write_gemini_spend(self.vault, 0.9325)

        def make_gemini(google, max_total_usd=1.00):
            prior = bench_vault.load_gemini_spend(self.vault)
            budget = bench_vault.Budget(max_usd=10.0, max_total_usd=max_total_usd, prior_usd=prior,
                                        on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
            return bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget, post=google, sleep=lambda s: None), budget
        google1 = Google("first recording clip", "should not run", served="gemini-4-hydrogen")
        listener1, budget1 = make_gemini(google1, max_total_usd=1.00)
        claude1 = Claude()
        reviewer1 = bench_vault.ClaudeReviewer("claude-opus-5-6", budget1, "claude", run=claude1)
        with bench_vault.locked(self.vault):
            rc1 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener1, reviewer1,
                               max_clips=10, workers=1, now=now)
        self.assertEqual(rc1, 0, self.out.getvalue())
        self.assertEqual(len(google1.sent), 1)
        self.assertLessEqual(bench_vault.load_gemini_spend(self.vault), 1.00)
        self.assertIn("STOPPED listening: --max-total-usd 1.00", self.out.getvalue())
        # Step 2 ran on the already-labeled dictation day (yesterday) AND the newly labeled 1-clip recording!
        self.assertEqual(len(claude1.calls), 2)

        # Run 2: a fresh dictation arrives + another uncut recording sits in the library.
        # Cumulative cap is already exhausted: must archive the new dictation, NOT cut recording 3, send 0 Gemini calls,
        # still run Step 2 on newly eligible sessions, and exit 0.
        self.recording(3, speech(4))
        d_new = self.dictation(11, now - DAY, listen="fresh permanent dictation")
        sources_before = set(bench_vault.load_manifest(self.vault)["sources"])
        google2 = Google("must never be sent", served="gemini-4-hydrogen")
        listener2, budget2 = make_gemini(google2, max_total_usd=1.00)
        claude2 = Claude()
        reviewer2 = bench_vault.ClaudeReviewer("claude-opus-5-6", budget2, "claude", run=claude2)
        with bench_vault.locked(self.vault):
            rc2 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener2, reviewer2,
                               max_clips=10, workers=1, now=now)
        self.assertEqual(rc2, 0, self.out.getvalue())
        self.assertEqual(google2.sent, [], "zero Gemini requests after cumulative cap is reached")
        sources_after = set(bench_vault.load_manifest(self.vault)["sources"])
        self.assertIn(f"dictation:{d_new}", sources_after, "permanent daily dictation archiving stays healthy")
        self.assertNotIn(f"recording:{uid(3)}", sources_after, "uncut recordings are not cut once cumulative cap is reached")
        self.assertEqual(len(claude2.calls), 1, "Step 2 still runs on ready sessions after Gemini cap is reached")
        d_clip = self.clips(d_new)[0]
        self.assertIsNotNone(bench_vault.read_step2(self.labels, d_clip, bench_vault.read_step1(self.labels, d_clip)))

    def test_recitation_triggers_single_try_codex_fallback_and_unblocks_step2(self):
        rid = self.recording(1, speech(4) + [ROOM] * 4 + speech(4))
        self.ingest()
        c1, c2 = self.clips(rid)

        # Clip 1 returns RECITATION from Gemini; Clip 2 returns normal STOP.
        google = Google(
            self.gemini_response(None, finish="RECITATION"),
            self.gemini_response(heard("second half"), finish="STOP"),
            served="gemini-4-hydrogen",
        )
        budget = bench_vault.Budget(max_usd=5.0, max_total_usd=45.0, prior_usd=0.0,
                                    on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        listener = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget, post=google, sleep=lambda s: None)
        codex_runner = Listener(heard("first half from codex"))
        fallback = bench_vault.CodexListener(self.vault, "codex", run=codex_runner)
        claude = Claude()
        reviewer = bench_vault.ClaudeReviewer("claude-opus-5-6", budget, "claude", run=claude)

        with bench_vault.locked(self.vault):
            rc = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener, reviewer,
                              max_clips=10, workers=1, now=NOW, fallback=fallback)
        self.assertEqual(rc, 0, self.out.getvalue())
        self.assertEqual(len(google.sent), 2, "Gemini is tried once per clip, never retried 3x on RECITATION")
        self.assertEqual(len(codex_runner.sent), 1, "Codex fallback ran once for the RECITATION-blocked clip")
        s1 = bench_vault.read_step1(self.labels, c1)
        s2 = bench_vault.read_step1(self.labels, c2)
        self.assertEqual((s1["listener"], s1["transcript"], s1["fallback_from"], s1["fallback_reason"]),
                         (ASTRA, "first half from codex", "gemini:gemini-4-hydrogen", "RECITATION"))
        self.assertEqual((s2["listener"], s2["transcript"]), ("gemini:gemini-4-hydrogen", "second half"))
        # Both Gemini calls (including the RECITATION response) were charged to spend-state.json.
        self.assertGreater(bench_vault.load_gemini_spend(self.vault), 0.004)
        # Step 2 ran immediately on the full 2-clip recording now that c1 was labeled via fallback!
        self.assertEqual(len(claude.calls), 1)
        self.assertIsNotNone(bench_vault.read_step2(self.labels, c1, s1))
        self.assertIsNotNone(bench_vault.read_step2(self.labels, c2, s2))

    def test_recitation_fallback_out_of_usage_defers_without_recharging_gemini_and_no_fallback_stops_in_one_try(self):
        rid = self.recording(1, speech(4) + [ROOM] * 4 + speech(4))
        self.ingest()
        c1, c2 = self.clips(rid)

        # Run 1: c1 hits RECITATION and Codex fallback is out of usage; c2 still succeeds on Gemini!
        google1 = Google(
            self.gemini_response(None, finish="RECITATION"),
            self.gemini_response(heard("second ok"), finish="STOP"),
            served="gemini-4-hydrogen",
        )
        listener1 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", bench_vault.Budget(5.0), post=google1, sleep=lambda s: None)
        fb1_runner = Listener("You've hit your usage limit. Try again in 2 hours.")
        fb1 = bench_vault.CodexListener(self.vault, "codex", run=fb1_runner)
        with bench_vault.locked(self.vault):
            rc1 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener1, None,
                               max_clips=10, workers=1, now=NOW, fallback=fb1)
        self.assertEqual(rc1, 1)
        self.assertEqual((len(google1.sent), len(fb1_runner.sent)), (2, 1))
        self.assertIsNotNone(bench_vault.read_step1(self.labels, c2), "non-blocked clip still labeled in same run")
        state = json.loads((self.vault / "queue-state.json").read_text())
        self.assertEqual(state.get("recitation"), [c1["id"]])
        self.assertEqual(state["step1"].get(c1["id"], 0), 0, "Codex OutOfUsage does not burn clip tries")

        # Run 2: c1 is remembered as RECITATION-blocked -> skips Gemini completely and goes straight to Codex!
        google2 = Google(served="gemini-4-hydrogen")
        listener2 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", bench_vault.Budget(5.0), post=google2, sleep=lambda s: None)
        fb2_runner = Listener(heard("deferred rescue"))
        fb2 = bench_vault.CodexListener(self.vault, "codex", run=fb2_runner)
        with bench_vault.locked(self.vault):
            rc2 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener2, None,
                               max_clips=10, workers=1, now=NOW, fallback=fb2)
        self.assertEqual(rc2, 0, self.out.getvalue())
        self.assertEqual(google2.sent, [], "never pays Gemini a second time for a known RECITATION clip")
        self.assertEqual(len(fb2_runner.sent), 1)
        self.assertEqual(bench_vault.read_step1(self.labels, c1)["transcript"], "deferred rescue")
        state2 = json.loads((self.vault / "queue-state.json").read_text())
        self.assertNotIn("recitation", state2)

        # Without any fallback configured, RECITATION gives up after 1 try instead of retrying Gemini 3x,
        # and does not block Step 2 — yet automatically recovers once Codex fallback is restored!
        rid2 = self.recording(2, speech(4))
        self.ingest()
        (c3,) = self.clips(rid2)
        google3 = Google(self.gemini_response(None, finish="RECITATION"), served="gemini-4-hydrogen")
        listener3 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", bench_vault.Budget(5.0), post=google3, sleep=lambda s: None)
        with bench_vault.locked(self.vault):
            self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener3, None,
                         max_clips=10, workers=1, now=NOW, fallback=None)
        self.assertEqual(len(google3.sent), 1)
        self.assertIn(c3["id"], bench_vault.given_up(self.vault))
        # Next run without fallback must not retry c3 on Gemini.
        google4 = Google(served="gemini-4-hydrogen")
        listener4 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", bench_vault.Budget(5.0), post=google4, sleep=lambda s: None)
        with bench_vault.locked(self.vault):
            rc4 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener4, None,
                               max_clips=10, workers=1, now=NOW, fallback=None)
        self.assertEqual((rc4, google4.sent), (0, []))
        # Once Codex is restored, c3 automatically recovers via Codex with zero repeat Gemini calls!
        google5 = Google(served="gemini-4-hydrogen")
        listener5 = bench_vault.GeminiListener("gemini-4-hydrogen", "k", bench_vault.Budget(5.0), post=google5, sleep=lambda s: None)
        fb5_runner = Listener(heard("recovered once codex returned"))
        fb5 = bench_vault.CodexListener(self.vault, "codex", run=fb5_runner)
        with bench_vault.locked(self.vault):
            rc5 = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener5, None,
                               max_clips=10, workers=1, now=NOW, fallback=fb5)
        self.assertEqual((rc5, google5.sent, len(fb5_runner.sent)), (0, [], 1))
        self.assertEqual(bench_vault.read_step1(self.labels, c3)["transcript"], "recovered once codex returned")

    def test_queue_prioritizes_eval_then_dev_then_train_past_preexisting_train_clips(self):
        # Find deterministic recording IDs landing in train, dev, and eval splits.
        by_split = {}
        for n in range(1, 200):
            cand = uid(n)
            split = HUB.eval_cluster_split(cand)
            if split not in by_split:
                by_split[split] = n
            if len(by_split) == 3:
                break
        self.assertEqual(set(by_split), {"train", "dev", "eval"})
        train_id = self.recording(by_split["train"], speech(4) + [ROOM] * 4 + speech(4))
        # Pre-cut the train recording so 2 unlabeled train clips already sit in manifest.json (mirroring live Hub).
        self.ingest()
        self.assertEqual(len(self.clips(train_id)), 2)

        dev_id = self.recording(by_split["dev"], speech(4) + [ROOM] * 4 + speech(4))
        eval_id = self.recording(by_split["eval"], speech(4) + [ROOM] * 4 + speech(4))

        # Dry run must advertise eval as the next recording to cut despite 2 waiting train clips,
        # and upper-bound worst-case cost across multi-clip short recordings (>= $0.1263 for 2 clips).
        with mock.patch.dict(os.environ, {"GEMINI_API_KEY": "k"}):
            rc_dry = self.quietly(bench_vault.main, [
                "queue", "--library", str(self.library), "--listener", "gemini",
                "--max-clips", "2", "--max-total-usd", "45.00", "--dry-run",
            ])
        self.assertEqual(rc_dry, 0)
        dry_out = self.out.getvalue()
        self.assertIn(f"next cut: {eval_id} [eval]", dry_out)
        self.assertIn("for at most $0.13", dry_out)

        # Round 1 (max_clips=2): must cut eval (not stop because 2 train clips already exist!) and label both eval clips.
        def run_round(answers, max_clips=2, max_total_usd=45.0, workers=1):
            google = Google(*answers, served="gemini-4-hydrogen")
            budget = bench_vault.Budget(max_usd=10.0, max_total_usd=max_total_usd,
                                        prior_usd=bench_vault.load_gemini_spend(self.vault),
                                        on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
            listener = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget, post=google, sleep=lambda s: None)
            with bench_vault.locked(self.vault):
                return self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener, None,
                                    max_clips=max_clips, workers=workers, now=NOW), google

        rc1, g1 = run_round(["eval one", "eval two"], max_clips=2)
        self.assertEqual((rc1, len(g1.sent)), (0, 2), self.out.getvalue())
        self.assertEqual([bench_vault.read_step1(self.labels, c)["transcript"] for c in self.clips(eval_id)],
                         ["eval one", "eval two"])
        self.assertNotIn(f"recording:{dev_id}", bench_vault.load_manifest(self.vault)["sources"], "dev waits until room opens")
        self.assertTrue(all(bench_vault.read_step1(self.labels, c) is None for c in self.clips(train_id)))

        # Round 2 (max_clips=2): eval is 100% done -> must cut and label dev next, still leaving preexisting train clips for last.
        rc2, g2 = run_round(["dev one", "dev two"], max_clips=2)
        self.assertEqual((rc2, len(g2.sent)), (0, 2), self.out.getvalue())
        self.assertEqual([bench_vault.read_step1(self.labels, c)["transcript"] for c in self.clips(dev_id)],
                         ["dev one", "dev two"])
        self.assertTrue(all(bench_vault.read_step1(self.labels, c) is None for c in self.clips(train_id)))

        # Round 3 (max_clips=2): eval + dev are 100% done -> labels the preexisting train clips.
        rc3, g3 = run_round(["train one", "train two"], max_clips=2)
        self.assertEqual((rc3, len(g3.sent)), (0, 2), self.out.getvalue())
        self.assertEqual([bench_vault.read_step1(self.labels, c)["transcript"] for c in self.clips(train_id)],
                         ["train one", "train two"])

    def test_tight_budget_cuts_affordable_eval_and_never_races_train_with_workers(self):
        by_split = {}
        for n in range(1, 200):
            cand = uid(n)
            split = HUB.eval_cluster_split(cand)
            if split in ("eval", "train") and split not in by_split:
                by_split[split] = n
            if len(by_split) == 2:
                break
        train_id = self.recording(by_split["train"], speech(4))
        self.ingest()  # pre-existing 4s train clip
        eval_id = self.recording(by_split["eval"], speech(4))
        # Seed $44.9350 ($0.0650 left: < worst_case(90s)=$0.06726, >= worst_case(4s)=$0.06313).
        # With 2 workers, eval must still be cut AND win the last budget slot ahead of the existing train clip!
        bench_vault.write_gemini_spend(self.vault, 44.9350)
        google = Google("eval wins", "train loses", served="gemini-4-hydrogen")
        budget = bench_vault.Budget(max_usd=10.0, max_total_usd=45.0,
                                    prior_usd=bench_vault.load_gemini_spend(self.vault),
                                    on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
        # Delay eval's afconvert slightly to prove tiered execution (not luck) keeps train from racing eval.
        real_run = subprocess.run

        def slow_eval_convert(cmd, **kwargs):
            if "afconvert" in str(cmd[0]) and any(self.clips(eval_id)[0]["id"] in str(arg) for arg in cmd):
                time.sleep(0.05)
            return real_run(cmd, **kwargs)

        listener = bench_vault.GeminiListener("gemini-4-hydrogen", "k", budget, run=slow_eval_convert, post=google, sleep=lambda s: None)
        with bench_vault.locked(self.vault):
            rc = self.quietly(bench_vault.queue, self.library, self.vault, self.training, listener, None,
                              max_clips=4, workers=2, now=NOW)
        self.assertEqual(rc, 0, self.out.getvalue())
        self.assertEqual(len(google.sent), 1)
        self.assertEqual(bench_vault.read_step1(self.labels, self.clips(eval_id)[0])["transcript"], "eval wins")
        self.assertIsNone(bench_vault.read_step1(self.labels, self.clips(train_id)[0]))


class Step2T3ContextAndProxyTests(Step2Tests):
    def make_t3_db(self, path, threads, messages):
        """Create a minimal read-only-compatible T3 statev2.sqlite fixture."""
        import sqlite3
        path.parent.mkdir(parents=True, exist_ok=True)
        with sqlite3.connect(path) as db:
            db.execute("CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT)")
            db.execute("""CREATE TABLE orchestration_v2_projection_threads (
                thread_id TEXT PRIMARY KEY, project_id TEXT, title TEXT, updated_at TEXT,
                archived_at TEXT, deleted_at TEXT, payload_json TEXT)""")
            db.execute("""CREATE TABLE orchestration_v2_projection_messages (
                message_id TEXT PRIMARY KEY, thread_id TEXT, role TEXT, streaming INTEGER,
                created_at TEXT, updated_at TEXT, payload_json TEXT)""")
            seen_projects = set()
            for tid, pid, ptitle, ttitle in threads:
                if pid not in seen_projects:
                    db.execute("INSERT INTO projection_projects VALUES (?, ?)", (pid, ptitle))
                    seen_projects.add(pid)
                db.execute(
                    "INSERT INTO orchestration_v2_projection_threads VALUES (?, ?, ?, ?, NULL, NULL, ?)",
                    (tid, pid, ttitle, "2026-12-23T23:59:59Z", json.dumps({"lineage": {}})),
                )
            for mid, tid, role, cat, uat, text, created_by, streaming in messages:
                payload = {"text": text}
                if created_by is not None:
                    payload["createdBy"] = created_by
                db.execute(
                    "INSERT INTO orchestration_v2_projection_messages VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (mid, tid, role, streaming, cat, uat, json.dumps(payload)),
                )
        return path

    def test_causal_t3_context_on_eval_and_train_with_head_tail_and_zero_leakage(self):
        # Held-out eval day (2026-12-23): verifies eval dictations also get strictly causal prior context.
        day_base = HUB.day_start("2026-12-23") + 3600
        clip_a_ts = day_base + 1000
        clip_b_ts = day_base + 1300
        self.dictation(1, clip_a_ts, outcome="edited", final="OWNER_EDITED_SECRET_A",
                       listen="switch the greedy try to beam for try please")
        self.dictation(2, clip_b_ts, outcome="edited", final="OWNER_EDITED_SECRET_B",
                       listen="check our APM kit latency numbers next")
        self.ingest_dictations(now=day_base + 86400)
        clips = sorted(self.clips(), key=bench_vault.clip_time)
        self.assertEqual([c["split"] for c in clips], ["eval", "eval"])

        # Long assistant reply (>1,800 chars) whose key term "beam-4 trie" sits at the very tail,
        # ensuring head+tail windowing preserves both opening and tail (no 1,200-char head truncation).
        long_reply = ("HEAD_CONTEXT_START " + ("filler words " * 220)
                      + "TAIL_TERM_MARKER beam-4 trie and greedy trie options ready.")
        db_path = self.make_t3_db(
            self.tmp / "t3" / "statev2.sqlite",
            threads=[("t-aw", "p-aw", "Afterword", "Cohere Beam Biasing")],
            messages=[
                # 6 strictly prior messages before clip_a_ts - 2s:
                ("m1", "t-aw", "user", bench_vault.utc(clip_a_ts - 600), bench_vault.utc(clip_a_ts - 600),
                 "Compare greedy trie vs beam-4 trie [Product workstreams: SECRET_CHROME]", "user", 0),
                ("m2", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 500), bench_vault.utc(clip_a_ts - 495),
                 long_reply, None, 0),
                ("m3", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 400), bench_vault.utc(clip_a_ts - 399),
                 "Prior msg 3 about VocabTrie", None, 0),
                ("m4", "t-aw", "user", bench_vault.utc(clip_a_ts - 300), bench_vault.utc(clip_a_ts - 300),
                 "Prior msg 4 about Cohere 2B", "user", 0),
                ("m5", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 200), bench_vault.utc(clip_a_ts - 199),
                 "Prior msg 5 about failure backoff", None, 0),
                ("m6", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 30), bench_vault.utc(clip_a_ts - 25),
                 "Prior msg 6 right before dictation", None, 0),
                # Non-causal traps that MUST be excluded from clip A:
                # 1) Created < clip_a_ts - 2s, but updated_at >= clip_a_ts - 2s (still streaming / post-edited)
                ("m-updated-late", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 10), bench_vault.utc(clip_a_ts + 5),
                 "LEAK_UPDATED_AFTER_CLIP_A", None, 0),
                # 2) Streaming = 1
                ("m-streaming", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 15), bench_vault.utc(clip_a_ts - 15),
                 "LEAK_STREAMING_MSG", None, 1),
                # 3) Within the 2-second guard window (clip_a_ts - 1s)
                ("m-margin", "t-aw", "assistant", bench_vault.utc(clip_a_ts - 1), bench_vault.utc(clip_a_ts - 1),
                 "LEAK_WITHIN_2S_MARGIN", None, 0),
                # 4) Clip A's own sent T3 message (clock-skewed -3s BEFORE clip_a_ts! Must STILL be excluded!)
                ("m-self-a", "t-aw", "user", bench_vault.utc(clip_a_ts - 3), bench_vault.utc(clip_a_ts - 3),
                 "Switch the greedy trie to beam-4 trie please SELF_MARKER_A", "user", 0),
                # 5) Assistant reply between clip A and clip B (causal for B, MUST NOT appear in A's chunk!)
                ("m-between", "t-aw", "assistant", bench_vault.utc(clip_a_ts + 60), bench_vault.utc(clip_a_ts + 62),
                 "Updated RAPMKit latency benchmarks ready for clip B", None, 0),
                # 6) Clip B's own sent T3 message (MUST NOT appear in B!)
                ("m-self-b", "t-aw", "user", bench_vault.utc(clip_b_ts + 1), bench_vault.utc(clip_b_ts + 1),
                 "Check RAPMKit latency numbers next SELF_MARKER_B", "user", 0),
                # 7) Future reply after clip B
                ("m-future", "t-aw", "assistant", bench_vault.utc(clip_b_ts + 30), bench_vault.utc(clip_b_ts + 31),
                 "LEAK_FUTURE_AFTER_B", None, 0),
            ],
        )

        claude = Claude()
        self.assertEqual(self.step2(claude, now=day_base + 86400, t3_db=db_path), 0, self.out.getvalue())
        # Chunk splitting guarantees clip A and clip B went in SEPARATE Step 2 calls because m-between came after clip A!
        self.assertEqual(len(claude.messages), 2)
        msg_a, msg_b = claude.messages
        self.assertEqual([c["id"] for c in msg_a["clips"]], [clips[0]["id"]])
        self.assertEqual([c["id"] for c in msg_b["clips"]], [clips[1]["id"]])

        t3_a = msg_a["clips"][0]["t3_thread"]
        self.assertEqual(t3_a["project"], "Afterword")
        self.assertNotIn("title", t3_a, "mutable thread titles can be renamed after dictation")
        self.assertEqual(len(t3_a["prior_messages"]), 6)
        raw_a = json.dumps(msg_a)
        self.assertIn("HEAD_CONTEXT_START", raw_a)
        self.assertIn("TAIL_TERM_MARKER beam-4 trie", raw_a)
        self.assertLessEqual(sum(len(m["text"]) for m in t3_a["prior_messages"]), bench_vault.T3_CONTEXT_MAX_CHARS)
        for forbidden in ("SELF_MARKER_A", "SELF_MARKER_B", "LEAK_UPDATED_AFTER_CLIP_A", "LEAK_STREAMING_MSG",
                          "LEAK_WITHIN_2S_MARGIN", "m-between", "RAPMKit latency benchmarks", "LEAK_FUTURE_AFTER_B",
                          "OWNER_EDITED_SECRET", "SECRET_CHROME", "Cohere Beam Biasing"):
            self.assertNotIn(forbidden, raw_a)

        # Clip B gets m-between (causal for B), still NEVER gets clip A's or clip B's sent user message or future!
        t3_b = msg_b["clips"][0]["t3_thread"]
        raw_b = json.dumps(msg_b)
        self.assertIn("Updated RAPMKit latency benchmarks ready for clip B", raw_b)
        for forbidden in ("SELF_MARKER_A", "SELF_MARKER_B", "LEAK_FUTURE_AFTER_B", "OWNER_EDITED_SECRET"):
            self.assertNotIn(forbidden, raw_b)
        # Internal chunking metadata never leaks to Claude.
        self.assertNotIn("thread_id", t3_a)
        self.assertNotIn("latest_prior_ts", t3_a)
        self.assertNotIn("cutoff_ts", t3_a)

    def test_astra_anti_leakage_edge_cases(self):
        # Covers: (1) unmatched short clip "Proceed" never leaks into next clip, (2) matched-message cutoff
        # (A captured 100, sent 97 -> cutoff 95; B prior at 96) forces chunk split, (3) two-digit fractional
        # updated_at (.12Z) and malformed updated_at both fail closed, (4) --t3-db "" overrides cached t3_threads.
        day_base = HUB.day_start("2026-12-22") + 3600
        self.dictation(1, day_base + 100, listen="proceed")  # 1 word -> unmatched
        self.dictation(2, day_base + 100, listen="switch the greedy try to beam")  # matched at +97 -> cutoff 95
        self.dictation(3, day_base + 120, listen="check our APM kit latency next")  # matched at +121, prior at +96
        self.ingest_dictations(now=day_base + 86400)
        clips = sorted(self.clips(), key=lambda c: (bench_vault.clip_time(c), c["id"]))
        t_96 = bench_vault.utc(day_base + 96)
        t_96_frac = t_96[:-1] + ".12Z"
        t_130_frac = bench_vault.utc(day_base + 130)[:-1] + ".12Z"
        db_path = self.make_t3_db(
            self.tmp / "t3-edge" / "statev2.sqlite",
            threads=[("t1", "p1", "Afterword", "FUTURE_RENAMED_TITLE")],
            messages=[
                ("m-old", "t1", "assistant", bench_vault.utc(day_base + 10), bench_vault.utc(day_base + 10),
                 "Early causal message before all clips", None, 0),
                # Post-edited with 2-digit fractional updated_at (.12Z): must NOT fail open on Python 3.9!
                ("m-frac-edit", "t1", "assistant", bench_vault.utc(day_base + 20), t_130_frac,
                 "LEAK_FRAC_UPDATED_LATE", None, 0),
                # Malformed updated_at: must fail closed!
                ("m-bad-uat", "t1", "assistant", bench_vault.utc(day_base + 25), "not-a-timestamp",
                 "LEAK_MALFORMED_UPDATED_AT", None, 0),
                # Prior message at +96.12Z: after clip 2's cutoff (95), before clip 3's cutoff (118).
                ("m-96", "t1", "assistant", t_96_frac, t_96_frac, "PRIOR_AT_96_FOR_CLIP3", None, 0),
                # Unmatched clip 1's sent message at +99 (within unmatched window): must be excluded from clip 3!
                ("m-proceed", "t1", "user", bench_vault.utc(day_base + 99), bench_vault.utc(day_base + 99),
                 "Proceed UNMATCHED_SELF_LEAK", "user", 0),
                # Clip 2's own sent message clock-skewed at +97 (cutoff = 95)
                ("m-clip2", "t1", "user", bench_vault.utc(day_base + 97), bench_vault.utc(day_base + 97),
                 "Switch the greedy trie to beam CLIP2_SELF", "user", 0),
                # Clip 3's own sent message at +121
                ("m-clip3", "t1", "user", bench_vault.utc(day_base + 121), bench_vault.utc(day_base + 121),
                 "Check RAPMKit latency next CLIP3_SELF", "user", 0),
            ],
        )
        claude = Claude()
        self.assertEqual(self.step2(claude, now=day_base + 86400, t3_db=db_path), 0, self.out.getvalue())
        # Clip 3's prior at +96 >= clip 2's cutoff (95) -> clip 3 MUST be split into its own chunk!
        self.assertEqual(len(claude.messages), 2)
        chunk1_raw = json.dumps(claude.messages[0])
        chunk2_raw = json.dumps(claude.messages[1])
        self.assertNotIn("PRIOR_AT_96_FOR_CLIP3", chunk1_raw)
        self.assertIn("PRIOR_AT_96_FOR_CLIP3", chunk2_raw)
        for forbidden in ("UNMATCHED_SELF_LEAK", "LEAK_FRAC_UPDATED_LATE", "LEAK_MALFORMED_UPDATED_AT",
                          "FUTURE_RENAMED_TITLE", "CLIP2_SELF", "CLIP3_SELF"):
            self.assertNotIn(forbidden, chunk1_raw)
            self.assertNotIn(forbidden, chunk2_raw)

        # Passing t3_db=None (--t3-db "") must disable T3 context even when labels/context already cached t3_threads.
        sess = bench_vault.session_of(clips[0])
        heard = {c["id"]: bench_vault.read_step1(self.labels, c) for c in clips}
        self.assertTrue(bench_vault.session_t3_threads(self.library, self.labels, sess, clips, heard, t3_db=db_path))
        self.assertEqual(bench_vault.session_t3_threads(self.library, self.labels, sess, clips, heard, t3_db=None), {})

    def test_private_isolation_and_step1_blind(self):
        # A DB path inside library/Private is refused completely, and private-flagged clips get no T3 context.
        day_base = HUB.day_start("2026-12-22") + 3600
        self.dictation(1, day_base + 100, listen="check the private kalman notes")
        self.ingest_dictations(now=day_base + 86400)
        (clip,) = self.clips()
        private_db = self.make_t3_db(
            self.library / "Private" / "statev2.sqlite",
            threads=[("t-p", "p-p", "Secret", "Secret")],
            messages=[
                ("mp1", "t-p", "assistant", bench_vault.utc(day_base), bench_vault.utc(day_base), "PRIVATE_PRIOR", None, 0),
                ("mp2", "t-p", "user", bench_vault.utc(day_base + 101), bench_vault.utc(day_base + 101),
                 "check the private kalman notes", "user", 0),
            ],
        )
        heard = {clip["id"]: bench_vault.read_step1(self.labels, clip)}
        self.assertEqual(bench_vault.build_t3_contexts(self.library, [clip], heard, private_db), {})
        # Private-flagged clip also receives no T3 context even with a normal DB path.
        normal_db = self.make_t3_db(
            self.tmp / "ok.sqlite",
            threads=[("t-p", "p-p", "Open", "Open")],
            messages=[
                ("mp1", "t-p", "assistant", bench_vault.utc(day_base), bench_vault.utc(day_base), "OPEN_PRIOR", None, 0),
                ("mp2", "t-p", "user", bench_vault.utc(day_base + 101), bench_vault.utc(day_base + 101),
                 "check the private kalman notes", "user", 0),
            ],
        )
        self.assertEqual(bench_vault.build_t3_contexts(self.library, [dict(clip, is_private=True)], heard, normal_db), {})
        # Step 1 prompt remains strictly blind (contains no mention of t3_thread).
        self.assertNotIn("t3_thread", bench_vault.step1_prompt("gemini"))
        self.assertNotIn("statev2", bench_vault.step1_prompt("codex"))

    def test_claude_proxy_env_isolation_redaction_and_spend_state_unchanged(self):
        # Write a proxy config referencing a chmod-600 token JSON file (same layout as Mac Studio CLIProxyAPI pool).
        tok_file = self.tmp / "pool-auth.json"
        secret_tok = "sk-test-proxy-secret-token-9999"
        tok_file.write_text(json.dumps({"OPENAI_API_KEY": secret_tok}))
        os.chmod(tok_file, 0o600)
        proxy_cfg = Path(self.training.root) / "hub" / bench_vault.CLAUDE_PROXY_FILE
        proxy_cfg.parent.mkdir(parents=True, exist_ok=True)
        proxy_cfg.write_text(json.dumps({
            "base_url": "https://mac-studio.taild8f5ba.ts.net:8317",
            "token_file": str(tok_file),
            "token_json_key": "OPENAI_API_KEY",
        }))
        os.chmod(proxy_cfg, 0o600)

        old_env = {k: os.environ.get(k) for k in ("ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN")}
        try:
            os.environ.pop("ANTHROPIC_BASE_URL", None)
            os.environ.pop("ANTHROPIC_AUTH_TOKEN", None)
            os.environ["ANTHROPIC_API_KEY"] = "sk-ant-should-be-cleared"
            os.environ["CLAUDE_CODE_OAUTH_TOKEN"] = "stale-oauth-should-be-removed"

            proxy = bench_vault.claude_proxy_env(self.training)
            self.assertEqual(proxy, {
                "ANTHROPIC_BASE_URL": "https://mac-studio.taild8f5ba.ts.net:8317",
                "ANTHROPIC_AUTH_TOKEN": secret_tok,
                "ANTHROPIC_API_KEY": "",
            })

            # Seed Gemini spend-state.json at $44.82 and verify Step 2 leaves it completely untouched!
            self.vault.mkdir(exist_ok=True)
            bench_vault.write_gemini_spend(self.vault, 44.82)
            self.recording(1, speech(4))
            self.ingest()
            (clip,) = self.clips()
            self.heard(clip, "testing proxy auth")
            claude = Claude()
            budget = bench_vault.Budget(5.0, max_total_usd=45.0, prior_usd=44.82,
                                        on_spend=lambda total: bench_vault.write_gemini_spend(self.vault, total))
            reviewer = bench_vault.ClaudeReviewer("claude-opus-5-6", budget, "claude", run=claude, proxy_env=proxy)
            self.assertEqual(self.quietly(bench_vault.step2, self.library, self.vault, reviewer, now=NOW), 0)
            _, kwargs = claude.calls[0]
            env = kwargs["env"]
            self.assertEqual(env["ANTHROPIC_BASE_URL"], "https://mac-studio.taild8f5ba.ts.net:8317")
            self.assertEqual(env["ANTHROPIC_AUTH_TOKEN"], secret_tok)
            self.assertEqual(env["ANTHROPIC_API_KEY"], "")
            self.assertEqual(env["CLAUDE_CONFIG_DIR"], kwargs["cwd"])
            self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", env)
            self.assertAlmostEqual(bench_vault.load_gemini_spend(self.vault), 44.82, places=6)

            # Error path must scrub ANTHROPIC_AUTH_TOKEN from error messages.
            def failing_run(cmd, **kw):
                return subprocess.CompletedProcess(cmd, 1, "", f"proxy rejected {secret_tok}")
            bad_rev = bench_vault.ClaudeReviewer("claude-opus-5-6", bench_vault.Budget(5.0), "claude",
                                                 run=failing_run, proxy_env=proxy)
            with self.assertRaises(HUB.CodexFailed) as ctx:
                bad_rev.review("{}")
            self.assertNotIn(secret_tok, str(ctx.exception))
            self.assertIn("<redacted>", str(ctx.exception))

            # Even WITHOUT proxy_env, ClaudeReviewer must still blank ambient ANTHROPIC_API_KEY (no paid API fallback).
            direct_claude = Claude()
            direct_rev = bench_vault.ClaudeReviewer("claude-opus-5-6", bench_vault.Budget(5.0), "claude",
                                                    run=direct_claude, proxy_env=None)
            direct_rev.review(json.dumps({"clips": [{"id": "c1", "transcript": "hi"}]}))
            self.assertEqual(direct_claude.calls[0][1]["env"]["ANTHROPIC_API_KEY"], "")

            # Plaintext non-localhost http:// AND localhost-prefix spoofs must be rejected.
            for bad_url in ("http://example.com:8317", "http://localhost.evil.com:8317", "http://127.0.0.1.evil.com:8317"):
                bad_cfg = self.tmp / "bad-proxy.json"
                bad_cfg.write_text(json.dumps({"base_url": bad_url, "auth_token": "x"}))
                os.chmod(bad_cfg, 0o600)
                with self.assertRaises(SystemExit):
                    bench_vault.claude_proxy_env(self.training, bad_cfg)

            # Group/world-readable token files must be refused, not merely warned.
            open_tok = self.tmp / "open-tok.txt"
            open_tok.write_text("secret-token")
            os.chmod(open_tok, 0o644)
            open_cfg = self.tmp / "open-proxy.json"
            open_cfg.write_text(json.dumps({"base_url": "https://mac-studio.taild8f5ba.ts.net:8317", "token_file": str(open_tok)}))
            os.chmod(open_cfg, 0o600)
            with self.assertRaises(SystemExit):
                bench_vault.claude_proxy_env(self.training, open_cfg)
        finally:
            for k, v in old_env.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v


if __name__ == "__main__":
    unittest.main()
