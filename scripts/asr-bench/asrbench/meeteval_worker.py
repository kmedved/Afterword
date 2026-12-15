"""Runs in the bench venv: cpWER, tcpWER and DER with MeetEval for one or more sessions.

stdin: {"ref": [segments], "hyp": [segments], "turns": [segments], "collar": 5.0, "der_collar": 0.25}
where a segment is {"session_id", "speaker", "start_time", "end_time", "words"} (words already normalized).
stdout: {"meeteval": version, "sessions": {session: {"cpwer": {...}, "tcpwer": {...}, "der": {...}}}}
"""

import json
import logging
import sys

logging.disable(logging.WARNING)

import meeteval  # noqa: E402
from meeteval.der import api as der_api  # noqa: E402
from meeteval.io import SegLST  # noqa: E402
from meeteval.wer import api  # noqa: E402


def wer_fields(result):
    return {"errors": result.errors, "length": result.length, "insertions": result.insertions,
            "deletions": result.deletions, "substitutions": result.substitutions,
            "wer": None if result.error_rate is None else float(result.error_rate),
            "missed_speaker": result.missed_speaker, "falarm_speaker": result.falarm_speaker,
            "scored_speaker": result.scored_speaker}


payload = json.load(sys.stdin)
ref = SegLST(payload["ref"])
hyp = SegLST(payload["hyp"])
out = {}
for session, result in api.cpwer(ref, hyp).items():
    out.setdefault(session, {})["cpwer"] = wer_fields(result)
for session, result in api.tcpwer(ref, hyp, collar=payload.get("collar", 5.0)).items():
    out.setdefault(session, {})["tcpwer"] = wer_fields(result)
if payload.get("turns"):
    try:
        for session, result in der_api.md_eval_22(ref, SegLST(payload["turns"]), collar=payload.get("der_collar", 0.25)).items():
            out.setdefault(session, {})["der"] = {
                "der": float(result.error_rate), "scored_speaker_s": float(result.scored_speaker_time),
                "missed_speaker_s": float(result.missed_speaker_time), "falarm_speaker_s": float(result.falarm_speaker_time),
                "speaker_error_s": float(result.speaker_error_time)}
    except Exception as error:  # md-eval needs perl; report rather than fail the whole score
        for session in out:
            out[session]["der"] = {"error": repr(error)[:500]}
json.dump({"meeteval": getattr(meeteval, "__version__", "?"), "sessions": out}, sys.stdout)
