"""Audio helpers for the private gold set: decode with macOS `afconvert`, per-second loudness, and seeded choice
of excerpt windows that are mostly speech. Standard library only.

Every decoded file is 16 kHz mono 16-bit little-endian PCM WAV, the rate every engine resamples to anyway, so an
excerpt is the original capture minus nothing the engines would have heard.
"""

import array
import hashlib
import math
import random
import struct
import subprocess
import sys
import wave
from pathlib import Path

RATE = 16_000
SAMPLE_BYTES = 2
SILENCE_FLOOR_DBFS = -90.0
# A second is "active" if it is this much louder than the recording's quiet floor (10th percentile) and at least
# ACTIVE_MIN_DBFS loud, or louder than ACTIVE_CEILING_DBFS whatever the floor (so a recording of continuous speech
# with no quiet seconds isn't judged silent). Room tone and wrist rustle sit near the floor; speech is above it.
ACTIVE_MARGIN_DB = 6.0
ACTIVE_MIN_DBFS = -55.0
ACTIVE_CEILING_DBFS = -35.0

try:  # deprecated in 3.11, removed in 3.13; the system python3 here is 3.9
    import audioop  # noqa: F401
except ImportError:  # pragma: no cover - only on newer Pythons
    audioop = None


class AudioError(RuntimeError):
    """Decoding or reading failed. Messages never include source paths (they can hold recording IDs)."""


def decode_to_wav(source, out, timeout=600):
    """Decodes any audio file Core Audio reads (ADTS AAC, M4A, CAF, AIFF, MP3, WAV) to 16 kHz mono 16-bit WAV."""
    cmd = ["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", str(source), str(out)]
    try:
        proc = subprocess.run(cmd, capture_output=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as error:
        raise AudioError(f"afconvert could not run ({type(error).__name__})") from None
    if proc.returncode != 0 or not Path(out).is_file():
        # afconvert's stderr names the input path: never pass it on.
        raise AudioError(f"afconvert exit {proc.returncode}")
    return Path(out)


def read_wav(path):
    """(PCM bytes, frame count) of a 16 kHz mono 16-bit WAV, refusing anything else. Reads RIFF chunks directly:
    afconvert writes WAVE_FORMAT_EXTENSIBLE headers, which Python 3.9's `wave` rejects."""
    try:
        data = Path(path).read_bytes()
    except OSError as error:
        raise AudioError(f"unreadable WAV ({type(error).__name__})") from None
    if len(data) < 12 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        raise AudioError("not a WAV file")
    fmt = pcm = None
    position = 12
    while position + 8 <= len(data):
        chunk, size = data[position:position + 4], struct.unpack("<I", data[position + 4:position + 8])[0]
        body = data[position + 8:position + 8 + size]
        if chunk == b"fmt ":
            fmt = body
        elif chunk == b"data":
            pcm = body
        position += 8 + size + (size & 1)
    if fmt is None or pcm is None or len(fmt) < 16:
        raise AudioError("WAV without fmt or data")
    tag, channels, rate, _, _, bits = struct.unpack("<HHIIHH", fmt[:16])
    if tag == 0xFFFE and len(fmt) >= 26:
        tag = struct.unpack("<H", fmt[24:26])[0]  # the subformat GUID starts with the format tag
    if (tag, channels, rate, bits) != (1, 1, RATE, 8 * SAMPLE_BYTES):
        raise AudioError("expected 16 kHz mono 16-bit PCM WAV")
    pcm = pcm[:len(pcm) - len(pcm) % SAMPLE_BYTES]
    return pcm, len(pcm) // SAMPLE_BYTES


def write_wav(path, pcm):
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(SAMPLE_BYTES)
        handle.setframerate(RATE)
        handle.writeframes(pcm)


def _rms(chunk):
    if audioop is not None:
        return audioop.rms(chunk, SAMPLE_BYTES)
    samples = array.array("h")
    samples.frombytes(chunk)
    if sys.byteorder == "big":  # pragma: no cover
        samples.byteswap()
    return math.sqrt(sum(s * s for s in samples) / len(samples)) if samples else 0.0


def second_levels(pcm):
    """Loudness of each whole second, in dBFS (a trailing partial second is dropped)."""
    step = RATE * SAMPLE_BYTES
    levels = []
    for start in range(0, len(pcm) - step + 1, step):
        rms = _rms(pcm[start:start + step])
        levels.append(20 * math.log10(rms / 32768) if rms > 0 else SILENCE_FLOOR_DBFS)
    return levels


def active_seconds(levels, margin_db=ACTIVE_MARGIN_DB, min_dbfs=ACTIVE_MIN_DBFS, ceiling_dbfs=ACTIVE_CEILING_DBFS):
    """1 for seconds that are likely speech (or other sound), else 0. Deliberately simple: it only has to keep
    mostly-silent windows out of the gold set."""
    if not levels:
        return []
    ordered = sorted(levels)
    floor = ordered[int(0.1 * (len(ordered) - 1))]
    threshold = min(max(floor + margin_db, min_dbfs), ceiling_dbfs)
    return [1 if level >= threshold else 0 for level in levels]


def choose_windows(active, window_s, count, min_active, rng, avoid=()):
    """Up to `count` non-overlapping whole-second windows of `window_s` seconds whose active fraction is at least
    `min_active`, chosen uniformly at random (with `rng`) among the qualifying starts. `avoid` lists (start, length)
    windows already taken. Returns [(start_s, active_fraction)], sorted by start."""
    total = len(active)
    if total < window_s:
        return []
    prefix = [0]
    for value in active:
        prefix.append(prefix[-1] + value)
    taken = list(avoid)
    chosen = []

    def free(start):
        return all(start + window_s <= s or start >= s + length for s, length in taken)

    for _ in range(count):
        starts = [s for s in range(0, total - window_s + 1)
                  if (prefix[s + window_s] - prefix[s]) / window_s >= min_active and free(s)]
        if not starts:
            break
        start = rng.choice(starts)
        taken.append((start, window_s))
        chosen.append((start, (prefix[start + window_s] - prefix[start]) / window_s))
    return sorted(chosen)


def seeded_rng(*parts):
    """A Random seeded from text parts (stable across Python versions and processes)."""
    digest = hashlib.sha256("\x1f".join(str(p) for p in parts).encode("utf-8")).hexdigest()
    return random.Random(int(digest[:16], 16))
