"""Runs in the bench venv: JSON list of texts on stdin -> JSON list of Whisper-normalized texts on stdout.

    venv/bin/python -I whisper_norm_worker.py <folder holding openai_whisper_normalizers/>
"""

import json
import sys

sys.path.insert(0, sys.argv[1])
from openai_whisper_normalizers import EnglishTextNormalizer  # noqa: E402

normalizer = EnglishTextNormalizer()
json.dump([normalizer(text) for text in json.load(sys.stdin)], sys.stdout, ensure_ascii=False)
