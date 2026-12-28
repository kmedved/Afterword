"""Where the speech is in a recording and where to cut it into clips, for bench_vault.py: loudness and times only.

Everything counts in frames of 100 ms. A frame is speech when it is loud against the room around it, or when an
engine's transcript has a segment there. Transcripts lend their times and nothing else (`transcript_times`), so what
an engine heard can't reach a reference, but quiet speech that an engine caught and loudness didn't isn't lost.

- Dead air longer than MAX_GAP_S is left out, except PAD_S at each side of the speech, so no word is clipped.
- What remains is cut at pauses of at least PAUSE_S into clips of 30 to 60 s. Speech with no pause to cut at runs up to
  90 s, then is cut at its quietest moment. A shorter stretch stays one clip.
- Every clip is one unbroken piece of the source: nothing is spliced together.
"""

import array
import json
import math
import operator

from .util import percentile

FRAME_S = 0.1
FLOOR_BLOCK_S = 60  # the room's loudness is measured anew this often, over this much on each side too
ACTIVE_MARGIN_DB = 6.0
ACTIVE_MIN_DBFS = -60.0
ACTIVE_ALWAYS_DBFS = -45.0  # in a loud room speech barely rises above the noise, so anything over this counts
TRANSCRIPT_PAD_S = 0.5
PAD_S = 0.4
MAX_GAP_S = 2.5
PAUSE_S = 0.35  # in whole quiet frames, so four of them: 0.4 s at the least
MIN_S, TARGET_S, MAX_S = 30, 60, 90
BLIP_S = 0.3  # a stretch with less sound than this, and in no transcript, is a click, not an utterance
QUIET_MIN_S, QUIET_MAX_S = 10, 30


def frames(seconds):
    """Whole frames that cover `seconds`."""
    return math.ceil(round(seconds / FRAME_S, 6))


def frame_levels(pcm, rate):
    """dBFS of each 100 ms of 16-bit mono PCM (the last may be shorter)."""
    samples = array.array("h")
    samples.frombytes(pcm)
    step = int(rate * FRAME_S)
    levels = []
    for start in range(0, len(samples), step):
        block = samples[start:start + step]
        power = sum(map(operator.mul, block, block)) / len(block)
        levels.append(10 * math.log10(power / 32768 ** 2) if power else -120.0)
    return levels


def loud_frames(levels):
    """Whether each frame stands out from the room: its quiet tenth over the three minutes around, so a walk from the
    street into a quiet room is judged by the street and then by the room."""
    block, out = frames(FLOOR_BLOCK_S), []
    for start in range(0, len(levels), block):
        floor = percentile(levels[max(0, start - block):start + 2 * block], 0.1)
        threshold = min(max(floor + ACTIVE_MARGIN_DB, ACTIVE_MIN_DBFS), ACTIVE_ALWAYS_DBFS)
        out += [level >= threshold for level in levels[start:start + block]]
    return out


def transcript_times(path):
    """[(start, end)] in seconds of a transcript's segments. The parser keeps only the times: the words are dropped as
    they are read."""
    def only_times(pairs):
        return {key: value for key, value in pairs if key in ("segments", "startMs", "endMs")}
    with open(path, encoding="utf-8") as handle:
        transcript = json.load(handle, object_pairs_hook=only_times)
    segments = transcript.get("segments") if isinstance(transcript, dict) else None
    return [(s["startMs"] / 1000, s["endMs"] / 1000) for s in (segments if isinstance(segments, list) else [])
            if isinstance(s, dict) and all(isinstance(s.get(k), (int, float)) for k in ("startMs", "endMs"))
            and s["endMs"] > s["startMs"]]


def runs(flags, wanted=True):
    """[(first, one past the last)] of each run of `wanted`."""
    out, start = [], None
    for i, flag in enumerate(flags):
        if (flag == wanted) != (start is not None):
            if start is None:
                start = i
            else:
                out.append((start, i))
                start = None
    return out + ([(start, len(flags))] if start is not None else [])


def plan(levels, times=()):
    """(clips, quiet): the frame ranges to cut out as clips, in order, and the dead air of at least QUIET_MIN_S that
    neither loudness nor any of `times` (seconds) has speech in, trimmed of PAD_S and to QUIET_MAX_S."""
    loud, total = loud_frames(levels), len(levels)
    heard = [False] * total
    for start, end in times:
        a, b = max(0, int((start - TRANSCRIPT_PAD_S) / FRAME_S)), min(total, frames(end + TRANSCRIPT_PAD_S))
        heard[a:b] = [True] * max(0, b - a)
    speech = [a or b for a, b in zip(loud, heard)]
    pad, stretches = frames(PAD_S), []
    for start, end in runs(speech):
        if stretches and start - stretches[-1][1] <= frames(MAX_GAP_S):
            stretches[-1][1] = end
        else:
            stretches.append([start, end])
    pauses = [run for run in runs(loud, wanted=False) if run[1] - run[0] >= frames(PAUSE_S)]
    clips = []
    for start, end in stretches:
        if any(heard[start:end]) or sum(loud[start:end]) >= frames(BLIP_S):
            clips += cut(max(0, start - pad), min(total, end + pad), pauses, levels)
    quiet = []
    for start, end in runs(speech, wanted=False):
        start, end = start + pad, end - pad
        if end - start >= frames(QUIET_MIN_S):
            spare = max(0, end - start - frames(QUIET_MAX_S)) // 2
            quiet.append((start + spare, min(end, start + spare + frames(QUIET_MAX_S))))
    return clips, quiet


def cut(start, end, pauses, levels):
    """One stretch of speech as clips of 30 to 60 s, cut in the middle of its longest pauses (see the module's docstring)."""
    out, low, target, most = [], frames(MIN_S), frames(TARGET_S), frames(MAX_S)

    def longest_pause(first, last):
        middles = [(b - a, -((a + b) // 2)) for a, b in pauses if start + first <= (a + b) // 2 <= start + last]
        return -max(middles)[1] if middles else None

    while end - start > target:
        at = longest_pause(low, min(target, end - start - low)) or longest_pause(low, target)  # no short end, if possible
        if at is None and end - start <= most:
            break
        at = at or longest_pause(target, most) or min(range(start + target, start + most), key=levels.__getitem__)
        out.append((start, at))
        start = at
    return out + [(start, end)]
