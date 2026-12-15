"""WildASR (English far-field, reverberation, phone-codec) and Earnings-21 (long-form subset) from Hugging Face
parquet shards. Needs pyarrow: run with the bench venv (scripts/asr-bench/setup-env.sh)."""

import hashlib
import re

from common import (PrepError, check_disk, download, encode_clips, hf_resolve, hf_tree, log, now_utc, suite_dir,
                    DOWNLOADS, WORK)

WILDASR = {"repo": "bosonai/WildASR", "revision": "d479b623fbb8fbdfb889fcff4ed85b1a71354575",
           "splits": {"far_field": "environment_degradation__en__fleurs_far_field_en",
                      "reverberation": "environment_degradation__en__fleurs_reverberation_en",
                      "phone_codec": "environment_degradation__en__fleurs_phone_codec_en"}}
EARNINGS = {"repo": "hf-audio/asr-leaderboard-longform", "revision": "d6797370d3189c618e722721ab5b6c9be78c022c",
            "config": "earnings21"}


def _pyarrow():
    try:
        import pyarrow.parquet as pq
    except ImportError:
        raise PrepError("pyarrow missing: run this with ~/Library/Caches/afterword-bench/venv/bin/python "
                        "(scripts/asr-bench/setup-env.sh)") from None
    return pq


def _extension(blob, path):
    if blob[:4] == b"RIFF":
        return "wav"
    if blob[:4] == b"fLaC":
        return "flac"
    if blob[:3] == b"ID3" or blob[:2] in (b"\xff\xfb", b"\xff\xf3", b"\xff\xf2"):
        return "mp3"
    suffix = (path or "").rsplit(".", 1)[-1].lower()
    if suffix in ("wav", "flac", "mp3", "ogg"):
        return suffix
    raise PrepError(f"unknown audio container for {path!r}")


def _fetch_parquet(spec, path, info):
    dest = DOWNLOADS / spec["repo"].replace("/", "__") / spec["revision"][:12] / path
    digest = download(hf_resolve(spec["repo"], spec["revision"], path), dest,
                      sha256=(info.get("lfs") or {}).get("oid"), size=info.get("size"))
    return dest, {"path": path, "sha256": digest, "size": info.get("size")}


def _materialize(blob, path, folder, stem):
    """Writes one parquet audio blob to a file AVFoundation can read, for the encoder."""
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{stem}.{_extension(blob, path)}"
    if not target.exists():
        target.write_bytes(blob)
    return target


def run_wildasr(args):
    spec = WILDASR
    tree = {f["path"]: f for f in hf_tree(spec["repo"], spec["revision"], "data")}
    check_disk(sum(f.get("size", 0) for p, f in tree.items() if any(s in p for s in spec["splits"].values())) * 3)
    parquet, sources = {}, []
    for short, split in spec["splits"].items():
        path = next(p for p in tree if p.startswith(f"data/{split}-"))
        parquet[short], source = _fetch_parquet(spec, path, tree[path])
        sources.append(source)
    if args.download_only:
        return None
    pq = _pyarrow()
    suite_id = "wildasr-en"
    out = suite_dir(suite_id)
    work = WORK / suite_id
    jobs, rows, dropped = [], [], {}
    for short, file in parquet.items():
        table = pq.read_table(file)
        count = 0
        seen = {}
        for record in table.to_pylist():
            if args.limit and count >= args.limit:
                break
            clip_id = f'{short}-{record["audio_hash_id"]}'
            if record.get("language") not in (None, "en"):
                raise PrepError(f"{clip_id}: language {record.get('language')}")
            audio = record["audio"]
            # The splits repeat some rows verbatim (same id, byte-identical audio, same transcript): keep one.
            digest = hashlib.sha256(audio["bytes"]).hexdigest()
            if clip_id in seen:
                if seen[clip_id] != (digest, record["transcript"]):
                    raise PrepError(f"{clip_id}: two different rows share this id")
                dropped[short] = dropped.get(short, 0) + 1
                continue
            seen[clip_id] = (digest, record["transcript"])
            count += 1
            source = _materialize(audio["bytes"], audio.get("path"), work / short, record["audio_hash_id"])
            jobs.append((clip_id, source, out / "audio" / short / f'{record["audio_hash_id"]}.aac'))
            condition = record.get("subset") or record.get("category") or ""
            rows.append({"id": clip_id, "audio": f'audio/{short}/{record["audio_hash_id"]}.aac', "codec": "aac-adts",
                         "dur_s": round(float(record["duration"]), 3), "ref_text": record["transcript"],
                         "ref_provenance": "script", "cluster_id": "sent-" + hashlib.sha256(
                             " ".join(record["transcript"].lower().split()).encode()).hexdigest()[:12],
                         "stratum": short, "condition": condition, "gender": record.get("gender")})
        log(f"WildASR {short}: {count} clips, {dropped.get(short, 0)} verbatim duplicate rows dropped")
    encoder = encode_clips(jobs, app=args.app, encoder=args.encoder)
    return out, {
        "suite_id": suite_id, "version": 1, "created": now_utc(),
        "description": "WildASR English environment-degradation splits (far-field, reverberation, phone codec) of FLEURS en_us.",
        "license": "Apache-2.0", "privacy_tier": "public",
        "sources": [{"name": spec["repo"], "url": f'https://huggingface.co/datasets/{spec["repo"]}',
                     "revision": spec["revision"], "files_sha256": sources}],
        "encoder": encoder, "kind": "short", "primary_metric": "wer", "duplicates_dropped": dropped,
        "notes": "Cluster = FLEURS sentence: every recording and degradation of one sentence is one cluster (the "
                 "dataset's speaker_id is 'spk0' on every row, so speakers can't be told apart). Rows repeated "
                 "verbatim in a split are kept once (duplicates_dropped). References are the FLEURS read-speech "
                 "scripts. The clean FLEURS en_us source overlaps the keyboard bench's fleurs set.",
    }, jobs, rows


def run_earnings21(args, calls=10):
    spec = EARNINGS
    tree = sorted((f for f in hf_tree(spec["repo"], spec["revision"], spec["config"]) if f["path"].endswith(".parquet")),
                  key=lambda f: f["path"])
    wanted = args.limit or calls
    pq = None if args.download_only else _pyarrow()
    sources, records = [], []
    for info in tree:
        if len(records) >= wanted:
            break
        check_disk(info.get("size", 0) * 3)
        file, source = _fetch_parquet(spec, info["path"], info)
        sources.append(source)
        if pq is None:
            # Download-only can't count calls without pyarrow: assume 4 per shard (44 calls in 10 shards).
            records += [None] * 4
            continue
        for record in pq.read_table(file).to_pylist():
            records.append(record)
            if len(records) >= wanted:
                break
    if args.download_only:
        return None
    suite_id = "earnings21-longform"
    out = suite_dir(suite_id)
    work = WORK / suite_id
    jobs, rows = [], []
    for record in records:
        audio = record["audio"]
        # The audio file name is Earnings-21's file id (e.g. 4320211.wav); curator_id is not per call.
        if not audio.get("path"):
            raise PrepError(f"Earnings-21 row {len(rows)} has no audio file name to identify the call")
        stem = re.sub(r"[^A-Za-z0-9_.-]", "_", audio["path"].rsplit("/", 1)[-1].rsplit(".", 1)[0])
        clip_id = f"e21-{stem}"
        if any(row["id"] == clip_id for row in rows):
            raise PrepError(f"two Earnings-21 rows are both {clip_id}")
        source = _materialize(audio["bytes"], audio.get("path"), work, stem)
        jobs.append((clip_id, source, out / "audio" / f"{stem}.aac"))
        rows.append({"id": clip_id, "audio": f"audio/{stem}.aac", "codec": "aac-adts",
                     "dur_s": round(float(record["audio_length"]), 3), "ref_text": record["text"],
                     "ref_provenance": "human-checked", "cluster_id": clip_id, "stratum": record.get("sector") or "unknown",
                     "company": record.get("company_name"), "unique_speakers": record.get("unique_speakers")})
    log(f"Earnings-21: {len(rows)} calls")
    encoder = encode_clips(jobs, app=args.app, encoder=args.encoder)
    return out, {
        "suite_id": suite_id, "version": 1, "created": now_utc(),
        "description": f"Earnings-21 long-form subset: the first {len(rows)} calls in shard order (whole calls).",
        "license": "CC-BY-SA-4.0", "privacy_tier": "public",
        "sources": [{"name": spec["repo"], "config": spec["config"], "url": f'https://huggingface.co/datasets/{spec["repo"]}',
                     "revision": spec["revision"], "files_sha256": sources}],
        "encoder": encoder, "kind": "long-form", "primary_metric": "mean_cluster_wer",
        "notes": "References as published by hf-audio/asr-leaderboard-longform (Rev's Earnings-21 transcripts).",
    }, jobs, rows
