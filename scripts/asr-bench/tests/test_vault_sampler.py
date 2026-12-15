"""Private gold set: sampling from a synthetic library (selection, silence avoidance, determinism, idempotence)."""

import datetime
import hashlib
import json
import os
import shutil
import stat
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from asrbench import audio
from asrbench import vault as V
from tests import vault_fixtures as fx

SALT = "ab" * 32


class AudioFixtures:
    """Generated once per test class: a 60 s file with speech only in the middle, 12 s of speech, 40 s of silence."""

    @classmethod
    def setUpClass(cls):
        media = fx.shared_media()
        cls.middle, cls.short, cls.silent = media["middle"], media["short"], media["silent"]

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vault-test-"))
        self.library = self.tmp / "library"
        (self.library / "Recordings").mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def vault(self, name="vault", salt=SALT, now=None):
        return V.Vault(self.tmp / name, self.library, salt=salt, now=now, exclude=False)


def tree_fingerprint(root):
    out = {}
    for path in sorted(Path(root).rglob("*")):
        st = path.stat()
        out[str(path)] = (st.st_mtime_ns, st.st_size, hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None)
    return out


class SamplerTests(AudioFixtures, unittest.TestCase):
    def test_selects_only_live_marked_recordings_with_audio(self):
        live = fx.add_recording(self.library, self.middle)
        fx.add_recording(self.library, self.middle, testing=False)
        fx.add_recording(self.library, self.middle, testing=None)  # never marked (no field)
        fx.add_recording(self.library, self.middle, trashed_at=datetime.datetime.now(datetime.timezone.utc))
        fx.add_recording(self.library, self.middle, deleted_at=datetime.datetime.now(datetime.timezone.utc))
        gone = fx.add_recording(self.library, self.middle)
        manifest = json.loads((self.library / "Recordings" / gone / "manifest.json").read_text())
        (self.library / "Recordings" / gone / manifest["audioFilename"]).unlink()
        v = self.vault()
        counts = v.sample(excerpt_s=20)
        self.assertEqual(counts["new excerpts"], 1)
        self.assertEqual(counts["skipped: audio not on this Mac"], 1)
        (excerpt,) = v.excerpts()
        self.assertEqual(excerpt["source_hid"], v.hid(live))
        self.assertEqual(excerpt["cluster_id"], f"rec-{v.hid(live)[:12]}")

    def test_window_avoids_silence_and_meets_the_active_fraction(self):
        fx.add_recording(self.library, self.middle)
        v = self.vault()
        v.sample(excerpt_s=20, min_active=0.8)
        (excerpt,) = v.excerpts()
        self.assertGreaterEqual(excerpt["active_fraction"], 0.8)
        # Speech is 25-50 s: an 80%-active 20 s window starts between 21 and 34.
        self.assertTrue(21 <= excerpt["offset_s"] <= 34, excerpt["offset_s"])
        self.assertEqual(excerpt["dur_s"], 20.0)
        pcm, frames = audio.read_wav(v.excerpt_dir(excerpt["excerpt_id"]) / "audio.wav")
        self.assertEqual(frames, 20 * audio.RATE)
        active = audio.active_seconds(audio.second_levels(pcm))
        self.assertGreaterEqual(sum(active) / len(active), 0.75)

    def test_silent_recording_is_skipped_and_not_decoded_again(self):
        fx.add_recording(self.library, self.silent)
        v = self.vault()
        self.assertEqual(v.sample(excerpt_s=20)["skipped: silent"], 1)
        with mock.patch.object(audio, "decode_to_wav", side_effect=AssertionError("decoded again")):
            self.assertEqual(v.sample(excerpt_s=20)["skipped earlier: silent"], 1)
        # Different settings are a new decision.
        self.assertEqual(v.sample(excerpt_s=20, min_active=0.0)["new excerpts"], 1)

    def test_short_recording_becomes_one_whole_excerpt(self):
        fx.add_recording(self.library, self.short, origin_app="afterword", device="mac")
        v = self.vault()
        v.sample(excerpt_s=180, per_recording=3)
        (excerpt,) = v.excerpts()
        self.assertEqual(excerpt["offset_s"], 0)
        self.assertAlmostEqual(excerpt["dur_s"], 12.0, delta=0.2)
        self.assertEqual((excerpt["capture_device"], excerpt["origin_app"]), ("mac", "afterword"))
        self.assertEqual(v.sample(excerpt_s=180, per_recording=3, top_up=True)["already sampled"], 1)

    def test_deterministic_across_vaults_and_idempotent(self):
        fx.add_recording(self.library, self.middle)
        one, two = self.vault("one"), self.vault("two", salt="cd" * 32)
        one.sample(excerpt_s=20, seed=7)
        two.sample(excerpt_s=20, seed=7)
        self.assertEqual([e["offset_s"] for e in one.excerpts()], [e["offset_s"] for e in two.excerpts()])
        # Different salts: different identifiers for the same recording.
        self.assertNotEqual(one.excerpts()[0]["cluster_id"], two.excerpts()[0]["cluster_id"])
        before = [e["excerpt_id"] for e in one.excerpts()]
        self.assertEqual(one.sample(excerpt_s=20, seed=7)["already sampled"], 1)
        self.assertEqual([e["excerpt_id"] for e in one.excerpts()], before)

    def test_top_up_adds_non_overlapping_windows(self):
        fx.add_recording(self.library, self.middle)
        v = self.vault()
        v.sample(excerpt_s=10, min_active=0.5)
        self.assertEqual(v.sample(excerpt_s=10, min_active=0.5, per_recording=2)["already sampled"], 1)
        self.assertEqual(v.sample(excerpt_s=10, min_active=0.5, per_recording=2, top_up=True)["new excerpts"], 1)
        a, b = sorted(e["offset_s"] for e in v.excerpts())
        self.assertGreaterEqual(b, a + 10)

    def test_metadata_and_permissions_without_clear_identifiers(self):
        rid = fx.add_recording(self.library, self.middle, created="2024-11-02T08:00:00.000Z")
        v = self.vault()
        v.sample(excerpt_s=20)
        (excerpt,) = v.excerpts()
        for key in ("offset_s", "dur_s", "capture_device", "origin_app", "month", "source_audio_sha256", "sampler_version",
                    "seed", "cluster_id", "audio_sha256"):
            self.assertIn(key, excerpt)
        self.assertEqual(excerpt["month"], "2024-11")
        self.assertEqual(stat.S_IMODE(os.stat(v.root).st_mode), 0o700)
        folder = v.excerpt_dir(excerpt["excerpt_id"])
        self.assertEqual(stat.S_IMODE(os.stat(folder / "excerpt.json").st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(folder / "audio.wav").st_mode), 0o600)
        everything = "".join(p.read_text(errors="ignore") for p in v.root.rglob("*.json"))
        self.assertNotIn(rid.lower(), everything.lower())
        self.assertNotIn(fx.TITLE_MARK, everything)
        self.assertNotIn(str(self.library), everything)

    def test_library_is_only_read(self):
        fx.add_recording(self.library, self.middle)
        fx.add_recording(self.library, self.short)
        before = tree_fingerprint(self.library)
        v = self.vault()
        v.sample(excerpt_s=20)
        v.prune()
        v.status(v.scan())
        self.assertEqual(tree_fingerprint(self.library), before)

    def test_vault_location_rules(self):
        with self.assertRaisesRegex(V.VaultError, "Recordings"):
            V.Vault(self.library / "Recordings" / "vault", self.library, exclude=False)
        with self.assertRaisesRegex(V.VaultError, "Imports"):
            V.Vault(self.library / "Imports" / "x", self.library, exclude=False)
        (self.tmp / "repo").mkdir()
        (self.tmp / "repo" / ".git").mkdir()
        with self.assertRaisesRegex(V.VaultError, "git checkout"):
            V.Vault(self.tmp / "repo" / "vault", self.library, exclude=False)

    def test_backup_exclusion(self):
        v = V.Vault(self.tmp / "excluded", self.library, salt=SALT)
        self.assertTrue((v.root / ".metadata_never_index").exists())
        self.assertTrue(V.is_excluded_from_backup(v.root))


class ChooseWindowTests(unittest.TestCase):
    def test_choice_is_seeded_and_respects_the_fraction(self):
        active = [0] * 30 + [1] * 30 + [0] * 30
        one = audio.choose_windows(active, 20, 2, 0.9, audio.seeded_rng("x", 1))
        two = audio.choose_windows(active, 20, 2, 0.9, audio.seeded_rng("x", 1))
        self.assertEqual(one, two)
        for start, fraction in one:
            self.assertGreaterEqual(fraction, 0.9)
            self.assertTrue(28 <= start <= 42)
        self.assertEqual(audio.choose_windows([0] * 100, 20, 1, 0.5, audio.seeded_rng("y")), [])

    def test_continuous_loud_speech_is_active(self):
        self.assertEqual(audio.active_seconds([-20.0] * 10), [1] * 10)
        self.assertEqual(audio.active_seconds([-80.0] * 5 + [-30.0] * 5), [0] * 5 + [1] * 5)

    def test_reads_extensible_wav_from_afconvert(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = fx.synth_wav(Path(tmp) / "a.wav", [(2, "speech")], rate=24_000)
            pcm, frames = audio.read_wav(audio.decode_to_wav(src, Path(tmp) / "b.wav"))
            self.assertAlmostEqual(frames / audio.RATE, 2.0, delta=0.05)
            with self.assertRaises(audio.AudioError):
                audio.read_wav(src)  # 24 kHz is refused


if __name__ == "__main__":
    unittest.main()
