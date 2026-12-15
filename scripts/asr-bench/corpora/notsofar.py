"""NOTSOFAR-1 eval (240825.1 full, with ground truth): whole meetings, one single-channel device per meeting.

CC BY 4.0. Hugging Face `microsoft/NOTSOFAR` (pinned revision below); challenge code github.com/microsoft/NOTSOFAR1-Challenge.
Each meeting's device is picked by a hash of its id among the `sc_*` devices it has, so every device type
appears and the choice never changes. References are the human transcription (`gt_transcription.json`) with
NOTSOFAR's inline tags (<ST/>, <FILL/>, ...) removed; segments keep speaker and timing for MeetEval.
"""

import hashlib
import json
import re

from common import (PrepError, check_disk, download, encode_clips, hf_resolve, hf_tree, log, now_utc, suite_dir,
                    wav_seconds, DOWNLOADS)

REPO = "microsoft/NOTSOFAR"
REVISION = "ba8fd0f034ce185fe4d24f47e53b4b8194795f07"
BASE = "benchmark-datasets/eval_set/240825.1_eval_full_with_GT/MTG"
SUITE_ID = "notsofar1-eval-sc"
TAG = re.compile(r"<[^>]*>")


def clean(text):
    return re.sub(r"\s+", " ", TAG.sub(" ", text)).strip()


def pick_device(meeting_id, devices):
    devices = sorted(devices)
    return devices[int(hashlib.sha256(meeting_id.encode()).hexdigest(), 16) % len(devices)]


def reference(transcription):
    """Segments sorted by start (ties by speaker), and the single-stream reference in that order."""
    segments = sorted(
        ({"speaker": seg["speaker_id"], "start": round(float(seg["start_time"]), 3), "end": round(float(seg["end_time"]), 3),
          "text": clean(seg["text"])} for seg in transcription),
        key=lambda seg: (seg["start"], seg["speaker"]))
    return " ".join(seg["text"] for seg in segments if seg["text"]), segments


def plan():
    files = {f["path"]: f for f in hf_tree(REPO, REVISION, BASE)}
    meetings = {}
    for path in files:
        parts = path[len(BASE) + 1:].split("/")
        if len(parts) >= 2:
            meetings.setdefault(parts[0], set()).add("/".join(parts[1:]))
    out = []
    for meeting in sorted(meetings):
        names = meetings[meeting]
        devices = [name.split("/")[0] for name in names if name.startswith("sc_") and name.endswith("/ch0.wav")]
        needed = {"gt_transcription.json", "gt_meeting_metadata.json"}
        if not devices or not needed <= names:
            log(f"skip {meeting}: no single-channel device or ground truth")
            continue
        device = pick_device(meeting, devices)
        out.append((meeting, device, {name: files[f"{BASE}/{meeting}/{name}"]
                                      for name in (*sorted(needed), f"{device}/ch0.wav")}))
    return out


def fetch(meetings):
    check_disk(sum(f.get("size", 0) for _, _, fs in meetings for f in fs.values()))
    sources = []
    for meeting, _, files in meetings:
        for name, info in files.items():
            dest = DOWNLOADS / "notsofar" / REVISION[:12] / meeting / name
            lfs = (info.get("lfs") or {}).get("oid")
            digest = download(hf_resolve(REPO, REVISION, info["path"]), dest, sha256=lfs, size=info.get("size"))
            sources.append({"path": info["path"], "sha256": digest})
    return sources


def run(args):
    meetings = plan()
    if args.limit:
        meetings = meetings[:args.limit]
    log(f"NOTSOFAR: {len(meetings)} meetings")
    sources = fetch(meetings)
    if args.download_only:
        return None
    out = suite_dir(SUITE_ID)
    jobs, rows = [], []
    for meeting, device, _ in meetings:
        folder = DOWNLOADS / "notsofar" / REVISION[:12] / meeting
        wav = folder / device / "ch0.wav"
        transcription = json.loads((folder / "gt_transcription.json").read_text())
        metadata = json.loads((folder / "gt_meeting_metadata.json").read_text())
        ref_text, segments = reference(transcription)
        if not ref_text:
            raise PrepError(f"{meeting}: empty reference")
        jobs.append((meeting, wav, out / "audio" / f"{meeting}.aac"))
        rows.append({"id": meeting, "audio": f"audio/{meeting}.aac", "codec": "aac-adts", "dur_s": round(wav_seconds(wav), 3),
                     "ref_text": ref_text, "ref_provenance": "human-checked", "cluster_id": meeting, "stratum": device,
                     "segments": segments, "speakers": metadata.get("ParticipantAliases") or sorted({s["speaker"] for s in segments}),
                     "source_audio": f"{meeting}/{device}/ch0.wav"})
    encoder = encode_clips(jobs, app=args.app, encoder=args.encoder)
    return out, {
        "suite_id": SUITE_ID, "version": 1, "created": now_utc(),
        "description": "NOTSOFAR-1 eval (full, with GT): whole meetings, one single-channel far-field device per meeting.",
        "license": "CC-BY-4.0", "privacy_tier": "public",
        "sources": [{"name": "microsoft/NOTSOFAR", "url": f"https://huggingface.co/datasets/{REPO}", "revision": REVISION,
                     "subset": BASE, "files": len(sources), "files_sha256": sources},
                    {"name": "NOTSOFAR1-Challenge", "url": "https://github.com/microsoft/NOTSOFAR1-Challenge"}],
        "encoder": encoder, "kind": "meeting", "primary_metric": "mean_cluster_wer",
        "notes": "Device per meeting: sorted sc_* devices indexed by SHA-256(meeting id). Tags like <ST/> removed from references.",
    }, jobs, rows
