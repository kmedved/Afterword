"""DiPCo (Dinner Party Corpus) far-field: one far-field channel per session, close-talk references.

CDLA-Permissive-1.0. Zenodo record 8122551 (`DipCo.tgz`, ~13.4 GB, MD5 checked, SHA-256 recorded). Each session's
device is picked by a hash of its id among U01-U05, channel CH1. References are the close-talk transcriptions,
timed with that far-field device's own start/end times (DiPCo gives per-device times because the close-talk and
far-field clocks are offset); bracketed tags like [noise] are removed.
"""

import hashlib
import json
import re
import tarfile

from common import (PrepError, check_disk, download, encode_clips, fetch_json, log, now_utc, suite_dir, wav_seconds,
                    DOWNLOADS)

SUITE_ID = "dipco-farfield"
RECORD = "8122551"
DEVICES = ("U01", "U02", "U03", "U04", "U05")
CHANNEL = "CH1"
TAG = re.compile(r"\[[^\]]*\]")
AUDIO = re.compile(r"(?:^|/)audio/(dev|eval)/(S\d+)_(U0\d)\.(CH\d)\.wav$")
TRANSCRIPT = re.compile(r"(?:^|/)transcriptions/(dev|eval)/(S\d+)\.json$")


def pick_device(session):
    return DEVICES[int(hashlib.sha256(session.encode()).hexdigest(), 16) % len(DEVICES)]


def seconds(stamp):
    hours, minutes, rest = stamp.split(":")
    return int(hours) * 3600 + int(minutes) * 60 + float(rest)


def reference(utterances, device):
    segments = []
    for utt in utterances:
        text = re.sub(r"\s+", " ", TAG.sub(" ", utt["words"])).strip()
        start = utt["start_time"].get(device) or utt["start_time"]["close-talk"]
        end = utt["end_time"].get(device) or utt["end_time"]["close-talk"]
        segments.append({"speaker": utt["speaker_id"], "start": round(seconds(start), 3), "end": round(seconds(end), 3),
                         "text": text})
    segments.sort(key=lambda seg: (seg["start"], seg["speaker"]))
    return " ".join(seg["text"] for seg in segments if seg["text"]), segments


def run(args):
    record, _ = fetch_json(f"https://zenodo.org/api/records/{RECORD}")
    entry = next(f for f in record["files"] if f["key"] == "DipCo.tgz")
    folder = DOWNLOADS / "dipco"
    archive = folder / "DipCo.tgz"
    md5 = entry["checksum"].split(":", 1)[1] if entry["checksum"].startswith("md5:") else None
    digest = download(entry["links"]["self"], archive, md5=md5, size=entry["size"])
    if args.download_only:
        return None
    extracted = folder / "extracted"
    if not (extracted / ".done").exists():
        check_disk(2 * 10**9)
        log("extracting transcriptions and the chosen far-field channels from DipCo.tgz")
        extracted.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive, "r:gz") as tar:
            for member in tar:
                if not member.isfile():
                    continue
                audio = AUDIO.search(member.name)
                transcript = TRANSCRIPT.search(member.name)
                if audio and not (audio.group(3) == pick_device(audio.group(2)) and audio.group(4) == CHANNEL):
                    continue
                if not (audio or transcript):
                    continue
                target = extracted / (f"{audio.group(2)}_{audio.group(3)}.{audio.group(4)}.wav" if audio
                                      else f"{transcript.group(2)}.json")
                source = tar.extractfile(member)
                with open(target, "wb") as handle:
                    while True:
                        block = source.read(1 << 22)
                        if not block:
                            break
                        handle.write(block)
                (extracted / f"{target.name}.split").write_text(audio.group(1) if audio else transcript.group(1))
        (extracted / ".done").write_text("ok\n")
    sessions = sorted(path.stem for path in extracted.glob("S*.json"))
    if args.limit:
        sessions = sessions[:args.limit]
    log(f"DiPCo: {len(sessions)} sessions")
    out = suite_dir(SUITE_ID)
    jobs, rows = [], []
    for session in sessions:
        device = pick_device(session)
        wav = extracted / f"{session}_{device}.{CHANNEL}.wav"
        if not wav.exists():
            raise PrepError(f"{session}: {wav.name} not in the archive")
        ref_text, segments = reference(json.loads((extracted / f"{session}.json").read_text()), device)
        split = (extracted / f"{session}.json.split").read_text()
        jobs.append((session, wav, out / "audio" / f"{session}.aac"))
        rows.append({"id": session, "audio": f"audio/{session}.aac", "codec": "aac-adts", "dur_s": round(wav_seconds(wav), 3),
                     "ref_text": ref_text, "ref_provenance": "human-checked", "cluster_id": session,
                     "stratum": f"{split}-{device}", "segments": segments, "speakers": sorted({s["speaker"] for s in segments}),
                     "source_audio": wav.name})
    encoder = encode_clips(jobs, app=args.app, encoder=args.encoder)
    return out, {
        "suite_id": SUITE_ID, "version": 1, "created": now_utc(),
        "description": "DiPCo dinner-party sessions (dev + eval), one far-field channel per session, close-talk references.",
        "license": "CDLA-Permissive-1.0", "privacy_tier": "public",
        "sources": [{"name": "DiPCo (Zenodo)", "url": f"https://zenodo.org/records/{RECORD}", "file": "DipCo.tgz",
                     "md5": md5, "sha256": digest, "size": entry["size"]}],
        "encoder": encoder, "kind": "meeting", "primary_metric": "mean_cluster_wer",
        "notes": f"Device per session: U01-U05 indexed by SHA-256(session id), channel {CHANNEL}. Segment times are the "
                 "far-field device's own (close-talk and far-field clocks are offset). [tags] removed.",
    }, jobs, rows
