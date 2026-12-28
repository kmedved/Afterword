"""The two text normalizers every score is computed under; a "win" has to hold under both.

- `keyboard-bench`: scripts/keyboard-bench/score.py's `normalize` (numbers spelled out, fillers dropped), the
  house normalizer every earlier Afterword WER used (DECISIONS §10, §14).
- `whisper-en`: OpenAI Whisper's EnglishTextNormalizer, taken unmodified from the pinned `openai-whisper==20250625`
  sdist (SHA-256 checked) by setup-env.sh into the bench cache, and run in the bench venv. Its results are cached
  by text hash so scoring stays fast and the stdlib side never imports third-party code.

Each normalizer's `version` names its exact code (source hashes), and goes into every score and cache key.
"""

import hashlib
import importlib.util
import inspect
import json
import subprocess
from pathlib import Path

from .util import CACHE, REPO, VENV_PYTHON, sha256_text

KEYBOARD = "keyboard-bench"
WHISPER = "whisper-en"
DEFAULT = (KEYBOARD, WHISPER)
WHISPER_PACKAGE = "openai-whisper==20250625"
WHISPER_SDIST_SHA256 = "37a91a3921809d9f44748ffc73c0a55c9f366c85a3ef5c2ae0cc09540432eb96"
WHISPER_DIR = CACHE / "tools/openai-whisper-normalizers-20250625"
# Unmodified files from the sdist (setup-env.sh checks them on extraction).
WHISPER_FILES = {
    "english.py": "2898e4672aeefc9f44cb4de38c115cdf286f5b35ae321433467a7674ce8841d0",
    "english.json": "6607f948be9824d2e1b2fa2223cd94c06c45afa4e05ea0e3d5e1f2bdffde2465",
    "basic.py": "4742eaa040e0657fa1247a1361e0d856c62317a43326ea59a40c2e9edd8d2c38",
}


class NormalizerUnavailable(RuntimeError):
    pass


def _load_keyboard_module():
    path = REPO / "scripts/keyboard-bench/score.py"
    spec = importlib.util.spec_from_file_location("afterword_keyboard_score", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _canonical(value):
    def plain(v):
        if isinstance(v, (set, frozenset)):
            return sorted(plain(x) for x in v)
        if isinstance(v, dict):
            return [[plain(k), plain(x)] for k, x in sorted(v.items())]
        if isinstance(v, (list, tuple)):
            return [plain(x) for x in v]
        return v
    return json.dumps(plain(value), ensure_ascii=False)


class KeyboardBenchNormalizer:
    name = KEYBOARD

    def __init__(self):
        module = _load_keyboard_module()
        self._normalize = module.normalize
        parts = [inspect.getsource(getattr(module, fn)) for fn in ("normalize", "spell_number", "number_words", "ordinal_words")]
        # Sets print in a per-process order (string hash randomization), so constants are encoded canonically.
        parts += [_canonical(getattr(module, const)) for const in ("ONES", "TENS", "ORDINALS", "FILLERS")]
        self.version = f"{KEYBOARD}/{sha256_text(''.join(parts))[:12]}"

    def normalize_many(self, texts):
        return [self._normalize(text or "") for text in texts]


class WhisperEnglishNormalizer:
    """OpenAI's normalizer in a venv subprocess, with a persistent cache keyed by version and text hash."""

    name = WHISPER

    def __init__(self, python=VENV_PYTHON, folder=WHISPER_DIR, cache_dir=CACHE / "norm-cache"):
        package = Path(folder) / "openai_whisper_normalizers"
        for file, expected in WHISPER_FILES.items():
            path = package / file
            if not path.exists():
                raise NormalizerUnavailable(f"{path} missing: run scripts/asr-bench/setup-env.sh")
            if hashlib.sha256(path.read_bytes()).hexdigest() != expected:
                raise NormalizerUnavailable(f"{path} does not match {WHISPER_PACKAGE}")
        if not Path(python).exists():
            raise NormalizerUnavailable(f"{python} missing: run scripts/asr-bench/setup-env.sh")
        self.python = str(python)
        self.folder = str(folder)
        self.version = f"{WHISPER}/{WHISPER_PACKAGE}/{WHISPER_FILES['english.py'][:12]}"
        self.cache_path = (Path(cache_dir) / f"{sha256_text(self.version)[:16]}.jsonl") if cache_dir is not None else None
        self._cache = {}
        if self.cache_path is not None and self.cache_path.exists():
            for line in self.cache_path.read_text(encoding="utf-8").splitlines():
                if line:
                    key, value = json.loads(line)
                    self._cache[key] = value

    def normalize_many(self, texts):
        texts = [text or "" for text in texts]
        keys = [sha256_text(text) for text in texts]
        missing = {}
        for key, text in zip(keys, texts):
            if key not in self._cache:
                missing[key] = text
        if missing:
            worker = Path(__file__).with_name("whisper_norm_worker.py")
            proc = subprocess.run([self.python, "-I", str(worker), self.folder], input=json.dumps(list(missing.values())),
                                  capture_output=True, text=True, check=False)
            if proc.returncode != 0:
                raise NormalizerUnavailable(f"whisper-en worker failed: {proc.stderr[-2000:]}")
            normalized = json.loads(proc.stdout)
            if self.cache_path is not None:
                self.cache_path.parent.mkdir(parents=True, exist_ok=True)
                with open(self.cache_path, "a", encoding="utf-8") as handle:
                    for key, value in zip(missing, normalized):
                        self._cache[key] = value
                        handle.write(json.dumps([key, value], ensure_ascii=False) + "\n")
            else:
                for key, value in zip(missing, normalized):
                    self._cache[key] = value
        return [self._cache[key].split() for key in keys]


def load(names=DEFAULT, persist_cache=True):
    out = {}
    for name in names:
        if name == KEYBOARD:
            out[name] = KeyboardBenchNormalizer()
        elif name == WHISPER:
            out[name] = WhisperEnglishNormalizer(cache_dir=CACHE_DIR if persist_cache else None)
        else:
            raise ValueError(f"unknown normalizer {name}")
    return out
