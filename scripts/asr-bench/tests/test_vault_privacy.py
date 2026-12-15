"""Private gold set privacy: the CLI end to end on a synthetic library prints counts, salted ids and engine names
only (no recording ID, title, transcript text, library path or salt), and the vault never stores a recording ID."""

import json
import os
import plistlib
import subprocess
import sys
import unittest
from pathlib import Path

from asrbench import vault as V
from tests import vault_fixtures as fx
from tests.test_vault_sampler import AudioFixtures

HERE = Path(__file__).resolve().parents[1]
PRIVATE_WORDS = "zebra quantum marmalade"


class CLIPrivacyTests(AudioFixtures, unittest.TestCase):
    def cli(self, *args, env=None, check=True):
        cmd = [sys.executable, "-I", "-B", str(HERE / "vault.py"), "--vault", str(self.tmp / "vault"),
               "--library-root", str(self.library), *args]
        proc = subprocess.run(cmd, capture_output=True, text=True, env=dict(os.environ, **(env or {})), timeout=300)
        if check:
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.outputs.append(proc.stdout + proc.stderr)
        return proc

    def setUp(self):
        super().setUp()
        self.outputs = []

    def test_end_to_end_output_has_no_private_data(self):
        rids = [fx.add_recording(self.library, self.middle) for _ in range(3)]
        rids.append(fx.add_recording(self.library, self.short, origin_app="afterword", device="iPhone"))
        app, env = fx.fake_app(self.tmp, {"cohere-2b": f"so {PRIVATE_WORDS} met", "parakeet": f"so {PRIVATE_WORDS} sat",
                                          "large-v3-v20240930_turbo": f"so {PRIVATE_WORDS} met"})
        env["FAKE_NOT_INSTALLED"] = "apple-speech"
        self.assertIn("marked for testing 4", self.cli("status").stdout)
        self.assertIn("new excerpts 4", self.cli("sample", "--excerpt-seconds", "10").stdout)
        self.assertIn("drafted 4", self.cli("draft", "--app", str(app), env=env).stdout)
        vault = V.Vault(self.tmp / "vault", self.library, exclude=False)
        for meta in vault.excerpts():
            draft = vault.read(meta["excerpt_id"], "draft.json")
            if meta["audit"]:
                vault.save_scratch_reference(meta["excerpt_id"], f"so {PRIVATE_WORDS} met", "owner", 30)
                continue
            answers = [{"text": i["text"]} if i["type"] == "text" else {"choice": "option", "option": 0} for i in draft["items"]]
            vault.save_span_reference(meta["excerpt_id"], answers, "owner", 10)
        self.assertIn("4 clips from 4 recordings", self.cli("build-suite").stdout)
        self.assertIn("audit:", self.cli("audit-report").stdout)
        status = json.loads(self.cli("status", "--json").stdout)
        self.assertEqual(status["counts"]["labeled (from-scratch)"], 1)
        self.assertEqual(status["suite_clips"], 4)
        fx.update_manifest(self.library, rids[0], testing=False)
        self.assertIn("deleted 1 (no longer marked for testing 1)", self.cli("prune").stdout)
        self.assertEqual(self.cli("prune", "--quiet").stdout, "")
        plist = plistlib.loads(self.cli("install-agent", "--dry-run").stdout.encode())
        self.assertEqual(plist["ProgramArguments"][-2:], ["prune", "--quiet"])
        self.assertEqual(plist["StartInterval"], 3600)

        printed = "\n".join(self.outputs)
        salt = json.loads((self.tmp / "vault" / "vault.json").read_text())["salt"]
        for secret in rids + [r.lower() for r in rids] + [fx.TITLE_MARK, salt, str(self.library / "Recordings")] \
                + PRIVATE_WORDS.split():
            self.assertNotIn(secret, printed)
        stored = "".join(p.read_text(errors="ignore") for p in (self.tmp / "vault").rglob("*") if p.is_file()
                         and p.suffix in (".json", ".jsonl", ".log"))
        for rid in rids:
            self.assertNotIn(rid.lower(), stored.lower())
        self.assertNotIn(fx.TITLE_MARK, stored)
        self.assertNotIn(str(self.library / "Recordings"), stored)

    def test_refuses_to_run_when_the_library_is_unreadable(self):
        fx.add_recording(self.library, self.middle)
        self.cli("sample", "--excerpt-seconds", "10")
        (self.library / "Recordings").rename(self.library / "Elsewhere")
        proc = self.cli("status", check=False)
        self.assertEqual(proc.returncode, 1)
        self.assertIn("refusing to continue", proc.stderr)
        self.assertEqual(len(list((self.tmp / "vault" / "excerpts").iterdir())), 1)


if __name__ == "__main__":
    unittest.main()
