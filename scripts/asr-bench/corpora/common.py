"""Shared corpus-prep plumbing: disk check, cached downloads with SHA-256, Hugging Face listings, and
re-encoding every clip to the app's capture format (ADTS AAC, 24 kHz, mono, 48 kbps).

Downloads are cached under ~/Library/Caches/afterword-bench/downloads/<corpus>/ with a `<file>.sha256`
sidecar; suites go to ~/Library/Caches/afterword-bench/suites/<suite_id>-v1/. Everything downloaded is
data: archives are read member by member, by name, and nothing in them is executed.
"""

import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from asrbench.util import CACHE, SUITES, sha256_file  # noqa: E402

DOWNLOADS = CACHE / "downloads"
WORK = CACHE / "work"
MIN_FREE_BYTES = 50 * 10**9
HF_TOKEN_FILE = Path.home() / ".cache/huggingface/token"
CAPTURE = {"codec": "aac-adts", "sample_rate_hz": 24000, "channels": 1, "bitrate_bps": 48000}


class PrepError(RuntimeError):
    pass


def log(message):
    print(f"[{datetime.datetime.now():%H:%M:%S}] {message}", flush=True)


def check_disk(need_bytes, where=CACHE):
    """Refuses a download that would leave less than 50 GB free."""
    Path(where).mkdir(parents=True, exist_ok=True)
    free = shutil.disk_usage(where).free
    if free - need_bytes < MIN_FREE_BYTES:
        raise PrepError(f"refusing: {need_bytes / 1e9:.1f} GB more would leave {(free - need_bytes) / 1e9:.1f} GB free "
                        f"(< {MIN_FREE_BYTES / 1e9:.0f} GB) on {where}")
    return free


def _hf_headers(url):
    if "huggingface.co" in url and HF_TOKEN_FILE.exists():
        return {"Authorization": "Bearer " + HF_TOKEN_FILE.read_text().strip()}
    return {}


def fetch_json(url):
    request = urllib.request.Request(url, headers={"User-Agent": "afterword-bench", **_hf_headers(url)})
    with urllib.request.urlopen(request, timeout=120) as response:
        return json.loads(response.read().decode("utf-8")), response.headers


def download(url, dest, sha256=None, md5=None, size=None):
    """Idempotent cached download. Verifies `sha256`/`md5` when known and records the SHA-256 in a sidecar.
    Resumes a partial `.part` file. Returns the file's SHA-256."""
    dest = Path(dest)
    sidecar = dest.with_name(dest.name + ".sha256")
    if dest.exists() and sidecar.exists():
        recorded = sidecar.read_text().split()[0]
        if sha256 is None or recorded == sha256:
            return recorded
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    if size:
        check_disk(max(0, size - (part.stat().st_size if part.exists() else 0)))
    if size and size >= PARALLEL_MIN_BYTES and not part.exists():
        _download_ranges(url, part, size)
        return _verify_and_keep(url, part, dest, sidecar, sha256, md5)
    offset = part.stat().st_size if part.exists() else 0
    headers = {"User-Agent": "afterword-bench", **_hf_headers(url)}
    if offset:
        headers["Range"] = f"bytes={offset}-"
    request = urllib.request.Request(url, headers=headers)
    log(f"download {url} -> {dest}" + (f" (resume at {offset})" if offset else ""))
    with urllib.request.urlopen(request, timeout=300) as response:
        if offset and response.status != 206:
            offset = 0
        with open(part, "ab" if offset else "wb") as handle:
            shutil.copyfileobj(response, handle, 1 << 22)
    return _verify_and_keep(url, part, dest, sidecar, sha256, md5)


PARALLEL_MIN_BYTES = 1 << 30
CHUNK_BYTES = 256 << 20


def _download_ranges(url, part, size, workers=12):
    """Big files (Zenodo serves ~0.7 MB/s per connection): byte ranges in parallel, each chunk resumable."""
    from concurrent.futures import ThreadPoolExecutor
    chunks_dir = part.with_name(part.name + ".chunks")
    chunks_dir.mkdir(exist_ok=True)
    ranges = [(k, start, min(size, start + CHUNK_BYTES) - 1) for k, start in enumerate(range(0, size, CHUNK_BYTES))]

    def fetch(item):
        k, start, end = item
        chunk = chunks_dir / f"{k:05d}"
        have = chunk.stat().st_size if chunk.exists() else 0
        want = end - start + 1
        for attempt in range(8):
            if have >= want:
                return
            request = urllib.request.Request(url, headers={"User-Agent": "afterword-bench", **_hf_headers(url),
                                                           "Range": f"bytes={start + have}-{end}"})
            try:
                with urllib.request.urlopen(request, timeout=300) as response, open(chunk, "ab") as handle:
                    if response.status != 206:
                        raise PrepError(f"{url}: server ignored the byte range")
                    shutil.copyfileobj(response, handle, 1 << 20)
            except (OSError, urllib.error.URLError) as error:
                log(f"chunk {k} attempt {attempt + 1}: {error}")
            have = chunk.stat().st_size
        if have != want:
            raise PrepError(f"{url}: chunk {k} has {have} of {want} bytes")

    log(f"download {url} -> {part.with_suffix('')} in {len(ranges)} ranges, {workers} at a time")
    with ThreadPoolExecutor(workers) as pool:
        list(pool.map(fetch, ranges))
    with open(part, "wb") as handle:
        for k, _, _ in ranges:
            with open(chunks_dir / f"{k:05d}", "rb") as chunk:
                shutil.copyfileobj(chunk, handle, 1 << 22)
    shutil.rmtree(chunks_dir)


def _verify_and_keep(url, part, dest, sidecar, sha256, md5):
    digest = sha256_file(part)
    if sha256 and digest != sha256:
        part.unlink()
        raise PrepError(f"{url}: SHA-256 {digest} != expected {sha256}")
    if md5:
        h = hashlib.md5()
        with open(part, "rb") as handle:
            for block in iter(lambda: handle.read(1 << 22), b""):
                h.update(block)
        if h.hexdigest() != md5:
            part.unlink()
            raise PrepError(f"{url}: MD5 {h.hexdigest()} != expected {md5}")
    os.replace(part, dest)
    sidecar.write_text(f"{digest}  {dest.name}\n")
    return digest


def hf_resolve(repo, revision, path):
    return f"https://huggingface.co/datasets/{repo}/resolve/{revision}/{urllib.parse.quote(path)}"


def hf_tree(repo, revision, path):
    """Every file under `path` with size and LFS SHA-256 (following the API's pagination)."""
    url = f"https://huggingface.co/api/datasets/{repo}/tree/{revision}/{urllib.parse.quote(path)}?recursive=true"
    files = []
    while url:
        page, headers = fetch_json(url)
        files += [item for item in page if item.get("type") == "file"]
        match = re.search(r'<([^>]+)>;\s*rel="next"', headers.get("Link", "") or "")
        url = match.group(1) if match else None
    return files


def hf_revision(repo):
    info, _ = fetch_json(f"https://huggingface.co/api/datasets/{repo}")
    return info["sha"]


def wav_seconds(path):
    with wave.open(str(path), "rb") as handle:
        return handle.getnframes() / handle.getframerate()


def encode_clips(jobs, app=None, encoder="app"):
    """Re-encodes (id, source, dest) jobs to ADTS AAC 24 kHz mono 48 kbps; skips dests that exist.

    encoder="app" runs the Mac app's `--bench-encode`, i.e. AudioImportService's real transcoder (preferred);
    encoder="afconvert" uses macOS afconvert with the same settings. Returns the encoder record for suite.json."""
    todo = [(clip_id, Path(src), Path(dst)) for clip_id, src, dst in jobs if not Path(dst).exists()]
    if encoder == "app":
        if not app:
            raise PrepError("pass --app <Afterword-Mac binary> (or --encoder afconvert)")
        record = {"tool": "Afterword-Mac --verify-asr-bench --bench-encode (AudioImportService.transcodeAudioFileToADTS)",
                  "app_binary_sha256": sha256_file(app), **CAPTURE}
    elif encoder == "afconvert":
        record = {"tool": "afconvert -f adts -d aac@24000 -c 1 -b 48000", **CAPTURE}
    else:
        raise PrepError(f"unknown encoder {encoder}")
    if not todo:
        return record
    WORK.mkdir(parents=True, exist_ok=True)
    for _, _, dst in todo:
        dst.parent.mkdir(parents=True, exist_ok=True)
    if encoder == "afconvert":
        for clip_id, src, dst in todo:
            tmp = dst.with_name(dst.name + ".part.aac")
            subprocess.run(["afconvert", "-f", "adts", "-d", "aac@24000", "-c", "1", "-b", "48000", str(src), str(tmp)],
                           check=True)
            os.replace(tmp, dst)
        return record
    stamp = datetime.datetime.utcnow().strftime("%Y%m%dT%H%M%S%f")
    manifest = WORK / f"encode-{stamp}.jsonl"
    results = WORK / f"encode-{stamp}.out.jsonl"
    with open(manifest, "w") as handle:
        for clip_id, src, dst in todo:
            handle.write(json.dumps({"id": clip_id, "wav": str(src), "out": str(dst)}) + "\n")
    log(f"encoding {len(todo)} clips with the app's importer")
    # --seed-demo: the app opens its demo library, never the real one.
    proc = subprocess.run([str(app), "--seed-demo", "-ApplePersistenceIgnoreState", "YES", "--verify-asr-bench",
                           str(manifest), "--bench-encode", "--json-out", str(results)], capture_output=True, text=True)
    failures = []
    if results.exists():
        for line in results.read_text().splitlines():
            row = json.loads(line)
            if row.get("error"):
                failures.append(f'{row["id"]}: {row["error"]}')
    missing = [str(dst) for _, _, dst in todo if not dst.exists()]
    if failures or missing or proc.returncode != 0:
        raise PrepError(f"encode failed (exit {proc.returncode}): {failures[:5]} missing {missing[:5]}\n{proc.stdout[-2000:]}")
    manifest.unlink()
    results.unlink()
    return record


# prep.py --limit builds a slice as its own "-smoke" suite, so it can never be mistaken for the full one.
SUITE_SUFFIX = ""


def suite_dir(suite_id, version=1):
    return SUITES / (f"{suite_id}{SUITE_SUFFIX}" if SUITE_SUFFIX else f"{suite_id}-v{version}")


def now_utc():
    return datetime.datetime.utcnow().replace(microsecond=0).isoformat() + "Z"


def common_args(parser):
    parser.add_argument("--app", help="Afterword-Mac binary (Debug) for --bench-encode")
    parser.add_argument("--encoder", choices=("app", "afconvert"), default="app")
    parser.add_argument("--download-only", action="store_true", help="fetch and verify the sources, build nothing")
    parser.add_argument("--limit", type=int, help="prepare only the first N recordings (a smoke slice)")
    return parser


def du_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total
