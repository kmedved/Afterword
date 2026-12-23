import unittest
from pathlib import Path

from asrbench import textnorm


class TextNormTests(unittest.TestCase):
    def test_keyboard_normalizer_matches_the_keyboard_bench(self):
        norm = textnorm.load([textnorm.KEYBOARD])[textnorm.KEYBOARD]
        self.assertRegex(norm.version, r"^keyboard-bench/[0-9a-f]{12}$")
        self.assertEqual(norm.normalize_many(["Hello, World!", None]), [["hello", "world"], []])

    def test_keyboard_normalizer_spells_every_number_format(self):
        normalize = textnorm.load([textnorm.KEYBOARD])[textnorm.KEYBOARD].normalize_many
        cases = {
            "$1,234.56": "one thousand two hundred thirty four point five six dollars",
            "2,000.0": "two thousand point zero",
            "3.5th": "three point five",
            "1,000th": "one thousandth",
            "12,500": "twelve thousand five hundred",
            "5:00": "five",
            "10:30": "ten thirty",
            "1:23.5": "one twenty three point five",
        }
        self.assertEqual({text: " ".join(normalize([text])[0]) for text in cases}, cases)
        self.assertEqual(*normalize(["at 10:00 p.m.", "at 10 p.m."]))

    def test_keyboard_version_is_stable_across_processes(self):
        import subprocess
        import sys
        code = "from asrbench import textnorm; print(textnorm.load(['keyboard-bench'])['keyboard-bench'].version)"
        root = str(Path(__file__).resolve().parents[1])
        versions = {subprocess.run([sys.executable, "-I", "-B", "-c", f"import sys; sys.path.insert(0, {root!r}); {code}"],
                                   capture_output=True, text=True, check=True).stdout for _ in range(4)}
        self.assertEqual(len(versions), 1, versions)

    def test_both_normalizers_are_the_default(self):
        self.assertEqual(textnorm.DEFAULT, ("keyboard-bench", "whisper-en"))

    def test_unknown_normalizer_is_refused(self):
        with self.assertRaises(ValueError):
            textnorm.load(["vibes"])

    def test_whisper_normalizer_is_pinned_by_file_hash(self):
        self.assertLessEqual({"basic.py", "english.py", "english.json"}, set(textnorm.WHISPER_FILES))
        self.assertTrue(all(len(h) == 64 for h in textnorm.WHISPER_FILES.values()))


if __name__ == "__main__":
    unittest.main()
