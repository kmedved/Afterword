#!/usr/bin/env python3
"""Builds the keyboard bench's fixture set: speech with known transcripts as 16 kHz mono 16-bit WAV.

Sets (every reference is fixed in advance, so scoring needs no human judgment):
  librispeech-clean / librispeech-other  read audiobook speech (OpenSLR 12, CC BY 4.0)
  fleurs                                 short read sentences, many speakers (google/fleurs en_us, CC BY 4.0)
  noisy-babble-10db / -5db, noisy-pink-10db
                                         librispeech-clean utterances mixed with café babble (other
                                         LibriSpeech speakers) or fan-like pink noise at a fixed SNR
  dictation-tts                          dictation-style sentences (names, numbers, coding terms,
                                         self-corrections) in several macOS voices; synthetic speech is
                                         easier than real voices, so this set compares engines only
  long                                   one speaker's consecutive utterances joined to ~45 s and ~85 s
  silence                                silence and quiet noise that must produce no text

    python3 -I scripts/keyboard-bench/fixtures.py [--out DIR] [--per-set 100]

Downloads are cached in ~/Library/Caches/afterword-keyboard-bench/downloads and treated as data:
only expected audio and transcript members are read from the archives, by name, never executed.
"""

import argparse
import array
import io
import json
import math
from pathlib import Path
import random
import subprocess
import tarfile
import tempfile
import urllib.request
import wave

CACHE = Path.home() / "Library/Caches/afterword-keyboard-bench"
DOWNLOADS = {
    "test-clean.tar.gz": "https://www.openslr.org/resources/12/test-clean.tar.gz",
    "test-other.tar.gz": "https://www.openslr.org/resources/12/test-other.tar.gz",
    "fleurs-en_us-test.tsv": "https://huggingface.co/datasets/google/fleurs/resolve/main/data/en_us/test.tsv",
    "fleurs-en_us-test.tar.gz": "https://huggingface.co/datasets/google/fleurs/resolve/main/data/en_us/audio/test.tar.gz",
}
RATE = 16_000

# Dictation-style sentences, spoken as written. `terms` must appear with exactly this spelling and
# case in the formatted text (names, products, coding words), scored separately from WER.
DICTATION = [
    ("I can meet at the coffee shop after work.", []),
    ("Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder.", ["Maya"]),
    ("Ask Priya to send one hundred and twenty five dollars to Jordan before Thursday.", ["Priya", "Jordan"]),
    ("Open CloudKit and check why the PostgreSQL migration broke in FastAPI.", ["CloudKit", "PostgreSQL", "FastAPI"]),
    ("Can you push the branch to GitHub and open a pull request for review?", ["GitHub"]),
    ("Running late, be there in ten minutes.", []),
    ("The meeting moved to three thirty on Friday in the main conference room.", ["Friday"]),
    ("Remind me to call the dentist tomorrow morning at nine.", []),
    ("Refactor the transcription coordinator so dictation never waits behind library jobs.", []),
    ("The Kubernetes pod keeps crashing because the memory limit is too low.", ["Kubernetes"]),
    ("Let's grab dinner at the Thai place on Elm Street around seven.", ["Elm Street"]),
    ("Please review the JSON schema and make sure every field is optional.", ["JSON"]),
    ("I think we should use SwiftUI for the settings screen and UIKit for the keyboard.", ["SwiftUI", "UIKit"]),
    ("Happy birthday Sarah, hope you have an amazing day.", ["Sarah"]),
    ("The flight lands at Newark at six fifteen, so pick me up at terminal C.", ["Newark"]),
    ("Um, so I was thinking, uh, maybe we could move the launch to next week.", []),
    ("We need two point five gigabytes of free space for the model download.", []),
    ("Send the invoice to Daniel at Acme and copy the finance team.", ["Daniel", "Acme"]),
    ("Turn off the feature flag, wait, no, leave it on but lower the rollout to ten percent.", []),
    ("The API returns a four oh four when the user ID is missing.", ["API"]),
    ("Grab milk, eggs, bread, and coffee on the way home.", []),
    ("Our quarterly revenue grew by eighteen percent compared to last year.", []),
    ("Check whether the Xcode build fails on the iPhone simulator too.", ["Xcode", "iPhone"]),
    ("I'll be out of office from December twentieth to January third.", ["December", "January"]),
    ("Write a unit test for the parser that covers empty input and trailing commas.", []),
    ("The doctor said to take the medication twice a day with food.", []),
    ("Can we switch the database from SQLite to Postgres before the beta?", ["SQLite", "Postgres"]),
    ("Thanks so much for your help today, I really appreciate it.", []),
    ("Merge the hotfix into main, then tag version two point one point three.", []),
    ("Let me know if Saturday works for the hike with Alex and Jamie.", ["Saturday", "Alex", "Jamie"]),
]
VOICES = ["Samantha", "Daniel", "Karen", "Rishi"]


def download(name, downloads):
    path = downloads / name
    if path.exists() and path.stat().st_size > 0:
        return path
    print(f"Downloading {name}", flush=True)
    partial = path.with_suffix(path.suffix + ".partial")
    with urllib.request.urlopen(DOWNLOADS[name], timeout=60) as response, partial.open("wb") as out:
        while chunk := response.read(1 << 20):
            out.write(chunk)
    partial.rename(path)
    return path


def read_wav(path):
    """16 kHz mono 16-bit PCM samples from a RIFF WAV, plain or WAVE_FORMAT_EXTENSIBLE (which
    afconvert writes for some sources and Python 3.9's `wave` rejects)."""
    data = Path(path).read_bytes()
    assert data[:4] == b"RIFF" and data[8:12] == b"WAVE", path
    position, fmt, pcm = 12, None, None
    while position + 8 <= len(data):
        chunk, size = data[position:position + 4], int.from_bytes(data[position + 4:position + 8], "little")
        body = data[position + 8:position + 8 + size]
        if chunk == b"fmt ":
            fmt = body
        elif chunk == b"data":
            pcm = body
        position += 8 + size + (size & 1)
    assert fmt is not None and pcm is not None, path
    tag = int.from_bytes(fmt[0:2], "little")
    channels = int.from_bytes(fmt[2:4], "little")
    rate = int.from_bytes(fmt[4:8], "little")
    bits = int.from_bytes(fmt[14:16], "little")
    assert tag in (1, 0xFFFE) and channels == 1 and rate == RATE and bits == 16, (path, tag, channels, rate, bits)
    samples = array.array("h")
    samples.frombytes(pcm[: len(pcm) // 2 * 2])
    return samples


def write_wav(path, samples):
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        audio.writeframes(samples.tobytes())


def to_wav(source, destination):
    """Any CoreAudio-readable file (FLAC, AIFF, WAV) to 16 kHz mono 16-bit WAV."""
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", str(source), str(destination)],
                   check=True, capture_output=True)


def rms(samples):
    if not samples:
        return 0.0
    return math.sqrt(sum(value * value for value in samples) / len(samples))


def fit(samples, length, rng):
    """`samples` looped or cut to `length`, from a random offset."""
    out = array.array("h", bytes(2 * length))
    if not samples:
        return out
    start = rng.randrange(len(samples))
    for index in range(length):
        out[index] = samples[(start + index) % len(samples)]
    return out


def level(samples, target_rms=1600, peak=30000):
    """`samples` at `target_rms` (about -26 dBFS, a phone microphone's speech level), without
    letting the loudest sample pass `peak`."""
    current = rms(samples)
    if current <= 0:
        return samples
    gain = min(target_rms / current, peak / max(1, max(abs(v) for v in samples)))
    return array.array("h", (max(-32768, min(32767, int(round(v * gain)))) for v in samples))


def mix(speech, noise, snr_db):
    scale = rms(speech) / max(1e-9, rms(noise)) / (10 ** (snr_db / 20))
    out = array.array("h", bytes(2 * len(speech)))
    for index, value in enumerate(speech):
        out[index] = max(-32768, min(32767, int(round(value + noise[index] * scale))))
    return out


def pink(length, rng, level):
    """Pink-ish noise (Paul Kellett's filter) at `level` RMS (int16 units)."""
    b = [0.0] * 7
    values = []
    for _ in range(length):
        white = rng.uniform(-1, 1)
        b[0] = 0.99886 * b[0] + white * 0.0555179
        b[1] = 0.99332 * b[1] + white * 0.0750759
        b[2] = 0.96900 * b[2] + white * 0.1538520
        b[3] = 0.86650 * b[3] + white * 0.3104856
        b[4] = 0.55000 * b[4] + white * 0.5329522
        b[5] = -0.7616 * b[5] - white * 0.0168980
        values.append(sum(b[:6]) + b[6] + white * 0.5362)
        b[6] = white * 0.115926
    scale = level / max(1e-9, math.sqrt(sum(v * v for v in values) / length))
    return array.array("h", (max(-32768, min(32767, int(v * scale))) for v in values))


def librispeech(archive, scratch):
    """{utterance id: (speaker, flac member, transcript)} from a LibriSpeech tarball."""
    transcripts, members = {}, {}
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            if not member.isfile():
                continue
            name = member.name
            if name.endswith(".trans.txt"):
                for line in tar.extractfile(member).read().decode().splitlines():
                    utterance, _, text = line.partition(" ")
                    transcripts[utterance] = text.strip()
            elif name.endswith(".flac"):
                members[Path(name).stem] = name
    return {utt: (utt.split("-")[0], members[utt], text) for utt, text in transcripts.items() if utt in members}


def extract(archive, names, scratch):
    """Extracts the named members of `archive` into `scratch` by base name; returns {member: path}."""
    wanted, out = set(names), {}
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            if member.isfile() and member.name in wanted:
                path = scratch / Path(member.name).name
                path.write_bytes(tar.extractfile(member).read())
                out[member.name] = path
    return out


def pick_spread(items, count, rng, key):
    """`count` items round-robin across `key` groups (speakers), in a seeded order."""
    groups = {}
    for item in items:
        groups.setdefault(key(item), []).append(item)
    for group in groups.values():
        rng.shuffle(group)
    order = sorted(groups)
    rng.shuffle(order)
    picked = []
    while len(picked) < count and any(groups.values()):
        for name in order:
            if groups[name] and len(picked) < count:
                picked.append(groups[name].pop())
    return picked


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=CACHE / "fixtures-v1")
    parser.add_argument("--per-set", type=int, default=100)
    parser.add_argument("--noisy", type=int, default=40, help="utterances per noise condition")
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--quick", action="store_true",
                        help="only a few dictation sentences and silence (no downloads), for a smoke test")
    args = parser.parse_args()
    rng = random.Random(args.seed)
    downloads = CACHE / "downloads"
    downloads.mkdir(parents=True, exist_ok=True)
    out = args.out
    if out.exists() and any(out.iterdir()):
        raise SystemExit(f"{out} is not empty; pass --out for a new fixture set.")
    out.mkdir(parents=True, exist_ok=True)
    index = []

    def add(set_name, fixture_id, samples, reference, terms=()):
        path = out / f"{fixture_id}.wav"
        write_wav(path, samples)
        index.append({"id": fixture_id, "set": set_name, "file": path.name,
                      "seconds": round(len(samples) / RATE, 3), "reference": reference, "terms": list(terms)})

    with tempfile.TemporaryDirectory(prefix="afterword-bench-extract-") as scratch_name:
        scratch = Path(scratch_name)
        clean_pool = None
        for set_name, archive_name in () if args.quick else (("librispeech-clean", "test-clean.tar.gz"), ("librispeech-other", "test-other.tar.gz")):
            archive = download(archive_name, downloads)
            utterances = librispeech(archive, scratch)
            print(f"{set_name}: {len(utterances)} utterances in the archive", flush=True)
            # Dictation-length clips: 2 to 20 s (LibriSpeech FLAC is about 30 KB a second).
            candidates = sorted(utterances.items())
            picked = pick_spread(candidates, 2 * args.per_set, rng, key=lambda item: item[1][0])
            files = extract(archive, [member for _, (_, member, _) in picked], scratch)
            kept = 0
            for utt, (speaker, member, text) in picked:
                if kept == args.per_set:
                    break
                wav = scratch / f"{utt}.wav"
                to_wav(files[member], wav)
                samples = read_wav(wav)
                if not 2 * RATE <= len(samples) <= 20 * RATE:
                    continue
                add(set_name, f"{set_name}-{utt}", samples, text.lower())
                kept += 1
            if set_name == "librispeech-clean":
                # Babble and long clips come from the same archive.
                clean_pool = (archive, utterances)

        if not args.quick:
            build_downloaded_sets(args, rng, downloads, scratch, out, index, add, clean_pool)

        # Dictation-style sentences in several voices.
        sentences = DICTATION[:6] if args.quick else DICTATION
        voices = VOICES[:2] if args.quick else VOICES
        for number, (text, terms) in enumerate(sentences, 1):
            for voice in voices:
                aiff = scratch / f"tts-{number}-{voice}.aiff"
                subprocess.run(["say", "-v", voice, "-r", "185", "-o", str(aiff), text], check=True)
                wav = scratch / f"tts-{number}-{voice}.wav"
                to_wav(aiff, wav)
                add("dictation-tts", f"tts-{number:02d}-{voice.lower()}", read_wav(wav), text, terms)

        # Silence and quiet noise: the right answer is no text.
        add("silence", "silence-digital-5s", array.array("h", bytes(2 * 5 * RATE)), "")
        add("silence", "silence-room-tone-5s", pink(5 * RATE, rng, 10), "")
        add("silence", "silence-fan-5s", pink(5 * RATE, rng, 300), "")

    (out / "index.json").write_text(json.dumps(index, indent=1) + "\n")
    counts = {}
    for item in index:
        counts[item["set"]] = counts.get(item["set"], 0) + 1
    seconds = sum(item["seconds"] for item in index)
    print(f"{len(index)} fixtures, {seconds / 60:.1f} min of audio in {out}")
    for name, count in counts.items():
        print(f"  {name}: {count}")


def build_downloaded_sets(args, rng, downloads, scratch, out, index, add, clean_pool):
    """The noisy, long, and FLEURS sets (LibriSpeech's two sets are already in `index`)."""
    if True:
        # Noisy: clean utterances already in the set, mixed at fixed SNRs.
        archive, utterances = clean_pool
        clean = [item for item in index if item["set"] == "librispeech-clean"]
        noisy_base = clean[: args.noisy]
        babble_ids = rng.sample(sorted(utterances), 60)
        babble_files = extract(archive, [utterances[u][1] for u in babble_ids], scratch)
        babble_sources = []
        for utt in babble_ids:
            wav = scratch / f"babble-{utt}.wav"
            to_wav(babble_files[utterances[utt][1]], wav)
            samples = read_wav(wav)
            babble_sources.append((utterances[utt][0], samples))
        for item in noisy_base:
            speech = read_wav(out / item["file"])
            speaker = item["id"].split("-")[2]
            others = [samples for spk, samples in babble_sources if spk != speaker]
            voices = [fit(samples, len(speech), rng) for samples in rng.sample(others, 6)]
            levels = [max(1e-9, rms(v)) for v in voices]
            babble = array.array("h", (max(-32768, min(32767, int(sum(v[i] / levels[k] * 1000 for k, v in enumerate(voices)))))
                                       for i in range(len(speech))))
            base = item["id"].replace("librispeech-clean-", "")
            add("noisy-babble-10db", f"babble10-{base}", mix(speech, babble, 10), item["reference"])
            add("noisy-babble-5db", f"babble5-{base}", mix(speech, babble, 5), item["reference"])
            add("noisy-pink-10db", f"pink10-{base}", mix(speech, pink(len(speech), rng, 1000), 10), item["reference"])

        # Long: one speaker's consecutive utterances joined with 0.4 s gaps.
        by_chapter = {}
        for utt, (speaker, member, text) in utterances.items():
            by_chapter.setdefault("-".join(utt.split("-")[:2]), []).append(utt)
        chapter = max(sorted(by_chapter), key=lambda c: len(by_chapter[c]))
        ordered = sorted(by_chapter[chapter])
        files = extract(archive, [utterances[u][1] for u in ordered], scratch)
        gap = array.array("h", bytes(2 * int(0.4 * RATE)))
        for target in (45, 85):
            joined, words = array.array("h"), []
            for utt in ordered:
                wav = scratch / f"long-{utt}.wav"
                if not wav.exists():
                    to_wav(files[utterances[utt][1]], wav)
                samples = read_wav(wav)
                if len(joined) + len(samples) > target * RATE:
                    if len(joined) >= (target - 15) * RATE:
                        break
                    continue
                joined.extend(samples)
                joined.extend(gap)
                words.append(utterances[utt][2].lower())
            add("long", f"long-{target}s", joined, " ".join(words))

        # FLEURS en_us test: short read sentences from many speakers.
        tsv = download("fleurs-en_us-test.tsv", downloads)
        archive = download("fleurs-en_us-test.tar.gz", downloads)
        rows = []
        for line in tsv.read_text().splitlines():
            fields = line.split("\t")
            if len(fields) >= 7 and fields[1].endswith(".wav"):
                rows.append((fields[1], fields[2], fields[6]))  # file, raw transcription, speaker gender
        # One recording per sentence (FLEURS has several speakers read each one).
        seen, unique = set(), []
        for row in rows:
            if row[1] not in seen:
                seen.add(row[1])
                unique.append(row)
        picked = rng.sample(unique, min(args.per_set, len(unique)))
        with tarfile.open(archive, "r:gz") as tar:
            members = {Path(m.name).name: m for m in tar if m.isfile() and m.name.endswith(".wav")}
            for name, text, _ in picked:
                member = members.get(name)
                if member is None:
                    continue
                raw = scratch / f"fleurs-{name}"
                raw.write_bytes(tar.extractfile(member).read())
                wav = scratch / f"fleurs-16k-{name}"
                to_wav(raw, wav)
                samples = read_wav(wav)
                if len(samples) > 30 * RATE:
                    continue
                # FLEURS was recorded at very low levels (often -60 dBFS); a phone's microphone
                # delivers speech near -26 dBFS.
                add("fleurs", f"fleurs-{Path(name).stem}", level(samples), text)



if __name__ == "__main__":
    main()
