"""AMI single distant microphone (Array1-01), the 16 standard full-corpus-ASR test meetings, whole meetings.

CC BY 4.0. Audio from the AMI download mirror (groups.inf.ed.ac.uk/ami); references from the manual
annotations v1.6.2: each speaker's words file, grouped into that speaker's annotated segments, punctuation
attached, vocal sounds and other non-word tags dropped (as Lhotse's prepare_ami does).
"""

import re
import xml.etree.ElementTree as ET
import zipfile

from common import (PrepError, check_disk, download, encode_clips, log, now_utc, suite_dir, wav_seconds, DOWNLOADS)

SUITE_ID = "ami-sdm-test"
TEST_MEETINGS = [f"{series}{part}" for series in ("ES2004", "IS1009", "TS3003", "EN2002") for part in "abcd"]
AUDIO_URL = "https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/{m}/audio/{m}.Array1-01.wav"
ANNOTATIONS_URL = "https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip"
NITE = "{http://nite.sourceforge.net/}"
HREF = re.compile(r"id\(([^)]+)\)(?:\.\.id\(([^)]+)\))?")


def parse_words(xml_bytes):
    """[(element id, kind, text, start, end, punc)] in document order; kind is the tag ("w", "vocalsound", ...)."""
    root = ET.fromstring(xml_bytes)
    out = []
    for element in root:
        tag = element.tag.split("}")[-1]
        start = element.get("starttime")
        end = element.get("endtime")
        out.append((element.get(f"{NITE}id"), tag, (element.text or "").strip(),
                    float(start) if start else None, float(end) if end else None, element.get("punc") == "true"))
    return out


def join_words(words):
    text = ""
    for _, tag, token, _, _, punc in words:
        if tag != "w" or not token:
            continue
        text += token if (punc or not text) else " " + token
    return text.strip()


def parse_segments(xml_bytes, words):
    """Groups a speaker's words into its annotated segments: [(start, end, text)]."""
    index = {word[0]: position for position, word in enumerate(words)}
    root = ET.fromstring(xml_bytes)
    out = []
    for segment in root:
        child = next((c for c in segment if c.tag.endswith("child")), None)
        if child is None:
            continue
        match = HREF.search(child.get("href", ""))
        if not match or match.group(1) not in index:
            continue
        first = index[match.group(1)]
        last = index.get(match.group(2) or match.group(1), first)
        span = words[first:last + 1]
        text = join_words(span)
        if not text:
            continue
        times = [t for _, tag, _, s, e, _ in span if tag == "w" for t in (s, e) if t is not None]
        start = float(segment.get("transcriber_start") or segment.get("starttime") or min(times))
        end = float(segment.get("transcriber_end") or segment.get("endtime") or max(times))
        out.append((round(start, 3), round(end, 3), text))
    return out


def meeting_reference(archive, meeting):
    segments = []
    speakers = sorted({re.match(rf"words/{meeting}\.([A-Z])\.words\.xml$", name).group(1)
                       for name in archive.namelist() if re.match(rf"words/{meeting}\.[A-Z]\.words\.xml$", name)})
    for letter in speakers:
        words = parse_words(archive.read(f"words/{meeting}.{letter}.words.xml"))
        for start, end, text in parse_segments(archive.read(f"segments/{meeting}.{letter}.segments.xml"), words):
            segments.append({"speaker": f"{meeting}.{letter}", "start": start, "end": end, "text": text})
    segments.sort(key=lambda seg: (seg["start"], seg["speaker"]))
    return " ".join(seg["text"] for seg in segments), segments, [f"{meeting}.{letter}" for letter in speakers]


def run(args):
    meetings = TEST_MEETINGS[:args.limit] if args.limit else TEST_MEETINGS
    check_disk(len(meetings) * 80 * 10**6)
    folder = DOWNLOADS / "ami"
    annotations = folder / "ami_public_manual_1.6.2.zip"
    sources = [{"url": ANNOTATIONS_URL, "sha256": download(ANNOTATIONS_URL, annotations)}]
    for meeting in meetings:
        url = AUDIO_URL.format(m=meeting)
        sources.append({"url": url, "sha256": download(url, folder / f"{meeting}.Array1-01.wav")})
    log(f"AMI: {len(meetings)} meetings")
    if args.download_only:
        return None
    out = suite_dir(SUITE_ID)
    jobs, rows = [], []
    with zipfile.ZipFile(annotations) as archive:
        for meeting in meetings:
            ref_text, segments, speakers = meeting_reference(archive, meeting)
            if not ref_text:
                raise PrepError(f"{meeting}: empty reference")
            wav = folder / f"{meeting}.Array1-01.wav"
            jobs.append((meeting, wav, out / "audio" / f"{meeting}.aac"))
            rows.append({"id": meeting, "audio": f"audio/{meeting}.aac", "codec": "aac-adts", "dur_s": round(wav_seconds(wav), 3),
                         "ref_text": ref_text, "ref_provenance": "human-checked", "cluster_id": meeting,
                         "stratum": meeting[:6], "segments": segments, "speakers": speakers})
    encoder = encode_clips(jobs, app=args.app, encoder=args.encoder)
    return out, {
        "suite_id": SUITE_ID, "version": 1, "created": now_utc(),
        "description": "AMI Meeting Corpus, single distant mic (Array1-01), full-corpus-ASR test meetings, whole meetings.",
        "license": "CC-BY-4.0", "privacy_tier": "public",
        "sources": [{"name": "AMI Meeting Corpus", "url": "https://groups.inf.ed.ac.uk/ami/corpus/",
                     "annotations": "ami_public_manual_1.6.2", "files_sha256": sources}],
        "encoder": encoder, "kind": "meeting", "primary_metric": "mean_cluster_wer",
        "notes": "Stratum = meeting series (same participants); cluster = meeting, so the 4 meetings of a series are "
                 "not independent: treat AMI-only rankings with care (16 clusters is below the default ranking threshold).",
    }, jobs, rows
