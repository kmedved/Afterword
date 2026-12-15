#!/bin/zsh
# Sets up the ASR bench's pinned tools outside the repo (idempotent):
#   ~/Library/Caches/afterword-bench/venv                      Python 3.12 venv from requirements.txt (uv)
#   ~/Library/Caches/afterword-bench/tools/openai-whisper-normalizers-20250625/
#                                                              Whisper's normalizers, unmodified, from the
#                                                              openai-whisper==20250625 sdist (SHA-256 checked)
# Needs uv (brew install uv). Nothing here is vendored into the repo.
set -euo pipefail
HERE="${0:A:h}"
CACHE="${AFTERWORD_BENCH_CACHE:-$HOME/Library/Caches/afterword-bench}"
UV="${UV:-$(command -v uv || echo /opt/homebrew/bin/uv)}"
SDIST_URL="https://files.pythonhosted.org/packages/35/8e/d36f8880bcf18ec026a55807d02fe4c7357da9f25aebd92f85178000c0dc/openai_whisper-20250625.tar.gz"
SDIST_SHA256="37a91a3921809d9f44748ffc73c0a55c9f366c85a3ef5c2ae0cc09540432eb96"

mkdir -p "$CACHE/downloads/pypi" "$CACHE/tools"
[[ -x $CACHE/venv/bin/python ]] || "$UV" venv --python 3.12 "$CACHE/venv"
"$UV" pip install --quiet --python "$CACHE/venv/bin/python" -r "$HERE/requirements.txt"

sdist="$CACHE/downloads/pypi/openai_whisper-20250625.tar.gz"
[[ -f $sdist ]] || curl -fsSL -o "$sdist" "$SDIST_URL"
[[ $(shasum -a 256 "$sdist" | cut -d' ' -f1) == "$SDIST_SHA256" ]] || { print -u2 "openai-whisper sdist SHA-256 mismatch"; exit 1; }
target="$CACHE/tools/openai-whisper-normalizers-20250625/openai_whisper_normalizers"
mkdir -p "$target"
for f in __init__.py basic.py english.json english.py; do
  tar -xzOf "$sdist" "openai_whisper-20250625/whisper/normalizers/$f" > "$target/$f"
done
# textnorm.py re-checks these hashes before every use.
"$CACHE/venv/bin/python" -I -c "
import sys; sys.path.insert(0, '$target/..')
from openai_whisper_normalizers import EnglishTextNormalizer
assert EnglishTextNormalizer()('Mr. Smith paid \$20 million.') == 'mister smith paid \$20000000'
print('[OK] bench venv and Whisper normalizer ready')"
