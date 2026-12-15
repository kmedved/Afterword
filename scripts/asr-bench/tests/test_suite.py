import json
import tempfile
import unittest
from pathlib import Path

from asrbench import suite as S
from asrbench.util import sha256_bytes
from tests.helpers import row


class SuiteHashTests(unittest.TestCase):
    def test_hash_is_order_independent_and_tracks_audio_and_reference(self):
        rows = [row("a", "hello world"), row("b", "good night")]
        self.assertEqual(S.suite_sha256(rows), S.suite_sha256(list(reversed(rows))))
        changed_audio = [rows[0], dict(rows[1], audio_sha256="b" * 64)]
        self.assertNotEqual(S.suite_sha256(rows), S.suite_sha256(changed_audio))
        changed_ref = [rows[0], row("b", "good morning")]
        self.assertNotEqual(S.suite_sha256(rows), S.suite_sha256(changed_ref))
        # Fields outside the reference (stratum, duration) don't change identity.
        self.assertEqual(S.suite_sha256(rows), S.suite_sha256([rows[0], dict(rows[1], stratum="other")]))

    def test_reference_hash_covers_segments_and_provenance(self):
        base = row("a", "hi")
        self.assertNotEqual(base["ref_sha256"], row("a", "hi", provenance="silver")["ref_sha256"])
        seg = [{"speaker": "A", "start": 0.0, "end": 1.0, "text": "hi"}]
        self.assertNotEqual(base["ref_sha256"], row("a", "hi", segments=seg)["ref_sha256"])

    def test_selection_hash_is_order_independent(self):
        self.assertEqual(S.selection_sha256(["a", "b"]), S.selection_sha256(["b", "a"]))
        self.assertNotEqual(S.selection_sha256(["a"]), S.selection_sha256(["a", "b"]))


class SuiteValidationTests(unittest.TestCase):
    def problems(self, rows):
        return " | ".join(S.validate_rows(rows))

    def test_rejects_duplicate_ids(self):
        self.assertIn("duplicate id", self.problems([row("a", "x"), row("a", "y")]))

    def test_rejects_missing_or_bad_hashes(self):
        missing = row("a", "x")
        del missing["audio_sha256"]
        self.assertIn("missing audio_sha256", self.problems([missing]))
        self.assertIn("not a SHA-256", self.problems([dict(row("a", "x"), audio_sha256="xyz")]))
        self.assertIn("does not match the reference", self.problems([dict(row("a", "x"), ref_text="y")]))

    def test_rejects_unknown_provenance_and_bad_family(self):
        self.assertIn("unknown ref_provenance", self.problems([row("a", "x", provenance="vibes")]))
        self.assertIn("lowercase model family", self.problems([row("a", "x", ref_produced_by="Whisper Large")]))

    def test_rejects_audio_outside_the_suite(self):
        self.assertIn("inside the suite folder", self.problems([dict(row("a", "x"), audio="/etc/passwd")]))
        self.assertIn("inside the suite folder", self.problems([dict(row("a", "x"), audio="../x.aac")]))

    def test_accepts_a_clean_suite(self):
        self.assertEqual(S.validate_rows([row("a", "x"), row("b", "", provenance="script")]), [])

    def test_write_and_load_round_trip_with_audio_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "suite-v1"
            (folder / "audio").mkdir(parents=True)
            (folder / "audio/a.aac").write_bytes(b"one")
            meta = {"suite_id": "t", "version": 1, "created": "now", "license": "CC BY 4.0", "sources": [],
                    "privacy_tier": "public", "encoder": {}, "normalizers": []}
            written = S.write_suite(folder, meta, [dict(row("a", "x"), audio_sha256=sha256_bytes(b"one"))])
            self.assertEqual(written["clips"], 1)
            loaded = S.Suite.load(folder, verify_audio=True)
            self.assertEqual(loaded.sha256, written["suite_sha256"])
            (folder / "audio/a.aac").write_bytes(b"two")
            with self.assertRaises(S.SuiteError):
                S.Suite.load(folder, verify_audio=True)
            data = json.loads((folder / "suite.json").read_text())
            data["suite_sha256"] = "0" * 64
            (folder / "suite.json").write_text(json.dumps(data))
            with self.assertRaisesRegex(S.SuiteError, "suite_sha256 does not match"):
                S.Suite.load(folder)

    def test_load_requires_suite_sha256_and_verifies_audio_through_the_cache(self):
        # Fix 11: no suite hash, no run; tampered audio is caught on load even with a warm hash cache.
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "suite-v1"
            (folder / "audio").mkdir(parents=True)
            (folder / "audio/a.aac").write_bytes(b"one")
            meta = {"suite_id": "t", "version": 1, "created": "now", "license": "CC BY 4.0", "sources": [],
                    "privacy_tier": "public", "encoder": {}, "normalizers": []}
            S.write_suite(folder, meta, [dict(row("a", "x"), audio_sha256=sha256_bytes(b"one"))])
            cache = S.AudioHashCache(Path(tmp) / "cache/audio-sha256.json")
            S.Suite.load(folder, verify_audio=True, hash_cache=cache)
            self.assertEqual(len(json.loads((Path(tmp) / "cache/audio-sha256.json").read_text())), 1)
            (folder / "audio/a.aac").write_bytes(b"tampered")
            with self.assertRaisesRegex(S.SuiteError, "audio_sha256 does not match"):
                S.Suite.load(folder, verify_audio=True, hash_cache=S.AudioHashCache(Path(tmp) / "cache/audio-sha256.json"))
            data = json.loads((folder / "suite.json").read_text())
            del data["suite_sha256"]
            (folder / "suite.json").write_text(json.dumps(data))
            with self.assertRaisesRegex(S.SuiteError, "missing suite_sha256"):
                S.Suite.load(folder)

    def test_corpus_hash_tracks_clusters_the_suite_hash_ignores(self):
        # Fix 11: moving a clip to another cluster changes pairing, so the corpus hash (in the cache key) changes.
        rows = [row("a", "x"), row("b", "y", cluster="c2")]
        moved = [rows[0], dict(rows[1], cluster_id="c1")]
        self.assertEqual(S.suite_sha256(rows), S.suite_sha256(moved))
        self.assertNotEqual(S.corpus_sha256(rows), S.corpus_sha256(moved))
        self.assertEqual(S.corpus_sha256(rows), S.corpus_sha256(list(reversed(rows))))

    def test_meta_requires_known_privacy_tier(self):
        with self.assertRaises(S.SuiteError):
            S.write_suite(tempfile.mkdtemp(), {"suite_id": "t", "version": 1, "created": "", "license": "", "sources": [],
                                               "privacy_tier": "secret", "encoder": {}, "normalizers": []}, [])


if __name__ == "__main__":
    unittest.main()
