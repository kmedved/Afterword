"""The hub-only private gold set (docs/ASR_BENCH.md, "Private gold set (P4)").

Recordings the owner marks **Use for testing** (manifest v3 `testing == true`) are sampled into 3-minute excerpts
kept in `~/Library/Application Support/Afterword/BenchVault/` (mode 0700, excluded from Time Machine and
Spotlight, outside `Recordings/` so sync never sees it, never in git). The live library is only ever read.

Layout:

    vault.json                      schema, created, the random salt (never printed), prune totals
    index.json                      per source (salted hash): sampled / skipped and why, so re-runs don't re-decode
    excerpts/<excerpt_id>/
        excerpt.json                metadata (salted source hash as cluster_id, offset, device, origin, month, ...)
        audio.wav                   16 kHz mono 16-bit PCM
        hyps/<engine>.json          an engine's transcript (private; names the engine)
        draft.json                  the label task: agreement text + anonymized, shuffled span options (no engines)
        draft-meta.json             which families seeded the draft (never served to the labeling page)
        reference.json              the human reference and its provenance
    suites/private-gold-v1/         the bench suite (hard links to labeled excerpts' audio)
    ledger/                         bench runs on the private suite (so a deletion can reach them)
    cache/ tmp/ logs/               private scratch, wiped whenever anything is deleted

Identifiers are salted: `hid` = HMAC-SHA256(salt, recording UUID) truncated; excerpt ids derive from it. The vault
never stores a recording UUID, title, filename or path; prune finds an excerpt's source by hashing the library's
recording folder names with the same salt. Nothing here prints private text.
"""

import contextlib
import datetime
import fcntl
import hashlib
import hmac
import json
import os
import plistlib
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
from collections import Counter, namedtuple
from pathlib import Path

from . import audio
from .suite import UNSURE_TOKEN, write_suite
from .util import HOME, canonical_json, read_jsonl, sha256_file, sha256_text

SCHEMA = "afterword.bench-vault/1"
EXCERPT_SCHEMA = "afterword.bench-vault.excerpt/1"
REFERENCE_SCHEMA = "afterword.bench-vault.reference/1"
SAMPLER_VERSION = 1
DEFAULT_SEED = 20261214
DEFAULT_EXCERPT_S = 180
DEFAULT_MIN_ACTIVE = 0.5
MIN_SOURCE_S = 5.0
TRASH_RETENTION_DAYS = 30
DEFAULT_MAX_DELETE_SHARE = 0.5
MIN_BRAKE_EXCERPTS = 3
JOURNAL = "prune-journal.json"
AUDIT_FRACTION = 0.10
AUDIT_MIN_EXCERPTS = 3
SUITE_ID = "private-gold"
SUITE_VERSION = 1
SUITE_DIRNAME = f"{SUITE_ID}-v{SUITE_VERSION}"
UNSURE_MARK = "[?]"
SPAN_METHOD = "disagreement-spans"
SCRATCH_METHOD = "from-scratch"
SPAN_PROVENANCE = "human-checked"
SCRATCH_PROVENANCE = "human-transcribed"
AGREEMENT_BIAS_NOTE = (
    "Span-method references (human-checked, label_method disagreement-spans): a person resolved only where the seed "
    "engine families disagreed and could edit the rest. Families share a known agreement bias: words they all got "
    "wrong the same way can survive into the reference, which flatters every seed family. Read these numbers with "
    "the human-transcribed audit subset as the unbiased check.")
AUDIT_NOTE = (
    "From-scratch audit subset (human-transcribed, label_method from-scratch): typed from the audio alone with no "
    "engine text in view; the unbiased check on the span-method numbers (small, so wide intervals).")
EXCERPT_ID_RE = re.compile(r"x[0-9a-f]{12}")
UUID_RE = re.compile(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
# The vault may never sit inside these library folders (sync, import and capture own them).
LIBRARY_OWNED = ("Recordings", "Imports", "ImportStaging", "InProgress", "CloudKit", "TrainingVault", "Models")

Recording = namedtuple("Recording", "id state testing trashed_at audio_path audio_sha256 duration_s created_at "
                                    "capture_device origin_app via")


class VaultError(RuntimeError):
    pass


def default_vault_root():
    return Path(os.environ.get("AFTERWORD_BENCH_VAULT") or HOME / "Library/Application Support/Afterword/BenchVault")


def default_library_root():
    return Path(os.environ.get("AFTERWORD_LIBRARY_ROOT") or HOME / "Library/Application Support/Afterword")


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc)


def iso(moment):
    return moment.astimezone(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def parse_date(text):
    """An ISO 8601 timestamp as the app writes it (fractional seconds, `Z`), timezone-aware, or None."""
    if not isinstance(text, str) or not text:
        return None
    value = text.strip().replace("Z", "+00:00")
    match = re.match(r"^(.*T\d{2}:\d{2}:\d{2})(\.\d+)?(.*)$", value)
    if match:  # Python 3.9 accepts only 3 or 6 fraction digits
        fraction = (match.group(2) or "")[1:]
        value = match.group(1) + (f".{(fraction + '000000')[:6]}" if fraction else "") + match.group(3)
    try:
        moment = datetime.datetime.fromisoformat(value)
    except ValueError:
        return None
    return moment if moment.tzinfo else moment.replace(tzinfo=datetime.timezone.utc)


def _safe_filename(name):
    return isinstance(name, str) and name not in ("", ".", "..") and "/" not in name and "\\" not in name


def capture_device(manifest):
    origin = manifest.get("origin") or {}
    if origin:
        device = origin.get("captureDevice")
        return device if device in ("appleWatch", "iPhone", "mac") else "unknown"
    return manifest.get("sourceDevice") if manifest.get("sourceDevice") in ("appleWatch", "iPhone", "mac") else "unknown"


def scan_library(library_root):
    """{recording UUID (lowercase): Recording} from `Recordings/*/manifest.json`, read-only. A folder whose
    manifest can't be read is reported as state "unreadable" (never as missing). Raises VaultError when there is
    no Recordings folder at all, so a wrong root can't look like "everything was deleted"."""
    folder = Path(library_root) / "Recordings"
    if not folder.is_dir():
        raise VaultError("the library has no Recordings folder (wrong --library-root?)")
    out = {}
    for entry in os.scandir(folder):
        if not entry.is_dir(follow_symlinks=False) or not UUID_RE.fullmatch(entry.name):
            continue
        rid = entry.name.lower()
        try:
            with open(os.path.join(entry.path, "manifest.json"), "rb") as handle:
                manifest = json.loads(handle.read().decode("utf-8"))
            if not isinstance(manifest, dict):
                raise ValueError("not an object")
        except (OSError, ValueError):
            out[rid] = Recording(rid, "unreadable", None, None, None, None, None, None, "unknown", None, None)
            continue
        if manifest.get("deletedAt"):
            state = "tombstoned"
        elif manifest.get("trashedAt"):
            state = "trashed"
        else:
            state = "live"
        name = manifest.get("audioFilename")
        path = Path(entry.path) / name if _safe_filename(name) else None
        origin = manifest.get("origin") or {}
        out[rid] = Recording(
            id=rid, state=state, testing=manifest.get("testing") is True, trashed_at=parse_date(manifest.get("trashedAt")),
            audio_path=path if path is not None and path.is_file() else None,
            audio_sha256=(manifest.get("audioSHA256") or "").lower() or None,
            duration_s=(manifest.get("durationMs") or 0) / 1000.0, created_at=manifest.get("createdAt"),
            capture_device=capture_device(manifest), origin_app=origin.get("app") or "afterword", via=origin.get("via"))
    return out


def _stderr(message):
    print(message, file=sys.stderr)


def _write_json(path, value):
    path = Path(path)
    tmp = path.with_name(f".{path.name}.{secrets.token_hex(4)}.tmp")
    with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as handle:
        json.dump(value, handle, indent=2, sort_keys=True, ensure_ascii=False)
        handle.write("\n")
    os.replace(tmp, path)


def _read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


BACKUP_XATTR = "com.apple.metadata:com_apple_backup_excludeItem"


def exclude_from_backup(path):
    """Time Machine's sticky exclusion (the xattr `tmutil addexclusion` writes, which survives moves) plus a
    Spotlight opt-out. Writes the xattr directly (tmutil takes ~10 s); falls back to tmutil. Returns whether the
    folder is excluded."""
    path = Path(path)
    try:
        (path / ".metadata_never_index").touch(exist_ok=True)
    except OSError:
        pass
    if is_excluded_from_backup(path):
        return True
    value = plistlib.dumps("com.apple.backupd", fmt=plistlib.FMT_BINARY).hex()
    try:
        subprocess.run(["/usr/bin/xattr", "-wx", BACKUP_XATTR, value, str(path)], capture_output=True, timeout=30)
        if not is_excluded_from_backup(path):
            subprocess.run(["/usr/bin/tmutil", "addexclusion", str(path)], capture_output=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        pass
    return is_excluded_from_backup(path)


def is_excluded_from_backup(path):
    try:
        out = subprocess.run(["/usr/bin/xattr", "-p", BACKUP_XATTR, str(path)],
                             capture_output=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return False
    return out.returncode == 0


def check_vault_location(root, library_root):
    """Refuses a vault (real path) inside a git checkout, at or above a library root, or inside a library folder
    that sync, import or capture own, for the given library root and the default one."""
    from .ledger import inside_git_checkout
    root = Path(os.path.realpath(root))
    if inside_git_checkout(root):
        raise VaultError("the vault may not live inside a git checkout")
    libraries = {Path(os.path.realpath(library_root)), Path(os.path.realpath(default_library_root()))}
    for library in libraries:
        if root == library or root in library.parents:
            raise VaultError("the vault may not be a library root or contain one")
        for name in LIBRARY_OWNED:
            owned = Path(os.path.realpath(library / name))
            if root == owned or owned in root.parents:
                raise VaultError(f"the vault may not live inside the library's {name}/ folder")


class Vault:
    def __init__(self, root=None, library_root=None, salt=None, now=None, exclude=True):
        # Real paths before any guard: a symlinked --vault or library root can't sneak past them.
        self.root = Path(os.path.realpath(Path(root or default_vault_root()).expanduser()))
        self.library_root = Path(os.path.realpath(Path(library_root or default_library_root()).expanduser()))
        self.now = now or utc_now
        self._check_location()
        created = not (self.root / "vault.json").exists()
        os.makedirs(self.root, mode=0o700, exist_ok=True)
        os.chmod(self.root, 0o700)
        for sub in ("excerpts", "suites", "ledger", "cache", "tmp", "logs"):
            os.makedirs(self.root / sub, mode=0o700, exist_ok=True)
        if created:
            _write_json(self.root / "vault.json", {"schema": SCHEMA, "created": iso(self.now()),
                                                   "salt": salt or secrets.token_hex(32), "pruned": {}})
        self.meta = _read_json(self.root / "vault.json")
        if not isinstance(self.meta, dict) or self.meta.get("schema") != SCHEMA or not self.meta.get("salt"):
            raise VaultError("vault.json is unreadable or not a bench vault")
        self.backup_excluded = exclude_from_backup(self.root) if exclude else None

    def _check_location(self):
        check_vault_location(self.root, self.library_root)

    # Paths
    @property
    def excerpts_dir(self):
        return self.root / "excerpts"

    @property
    def suite_dir(self):
        return self.root / "suites" / SUITE_DIRNAME

    @property
    def ledger_dir(self):
        return self.root / "ledger"

    @property
    def tmp_dir(self):
        return self.root / "tmp"

    @property
    def cache_dir(self):
        return self.root / "cache"

    @property
    def logs_dir(self):
        return self.root / "logs"

    def excerpt_dir(self, excerpt_id):
        if not EXCERPT_ID_RE.fullmatch(str(excerpt_id)):
            raise VaultError("not an excerpt id")
        return self.excerpts_dir / excerpt_id

    # Salted identifiers
    def _mac(self, text):
        return hmac.new(bytes.fromhex(self.meta["salt"]), text.encode("utf-8"), hashlib.sha256).hexdigest()

    def hid(self, recording_id):
        return self._mac(f"recording:{recording_id.lower()}")[:16]

    @staticmethod
    def cluster_id(hid):
        return f"rec-{hid[:12]}"

    def excerpt_id(self, hid, offset_ms, length_ms):
        return "x" + self._mac(f"excerpt:{hid}:{offset_ms}:{length_ms}:{SAMPLER_VERSION}")[:12]

    def audit_score(self, excerpt_id):
        return self._mac(f"audit:{excerpt_id}")

    def shuffle_seed(self, excerpt_id):
        return self._mac(f"shuffle:{excerpt_id}")

    # Excerpts
    def excerpts(self):
        out = []
        for entry in sorted(os.scandir(self.excerpts_dir), key=lambda e: e.name):
            if not entry.is_dir() or not EXCERPT_ID_RE.fullmatch(entry.name):
                continue
            meta = _read_json(Path(entry.path) / "excerpt.json")
            if isinstance(meta, dict) and meta.get("excerpt_id") == entry.name:
                out.append(meta)
        return out

    def save_excerpt(self, meta):
        _write_json(self.excerpt_dir(meta["excerpt_id"]) / "excerpt.json", meta)

    def has(self, excerpt_id, name):
        return (self.excerpt_dir(excerpt_id) / name).exists()

    def read(self, excerpt_id, name):
        return _read_json(self.excerpt_dir(excerpt_id) / name)

    def write(self, excerpt_id, name, value):
        """Writes a file inside an existing excerpt (never recreates one that retention deleted)."""
        folder = self.excerpt_dir(excerpt_id)
        if not (folder / "excerpt.json").exists():
            raise VaultError("no such excerpt (deleted?)")
        path = folder / name
        if path.parent != folder:
            path.parent.mkdir(mode=0o700, exist_ok=True)
        _write_json(path, value)

    def index(self):
        return _read_json(self.root / "index.json", {}) or {}

    def save_index(self, index):
        _write_json(self.root / "index.json", index)

    def library_identity(self):
        """A salted fingerprint of the library root (real path + the Recordings folder's inode); no path stored."""
        try:
            inode = os.stat(self.library_root / "Recordings").st_ino
        except OSError:
            raise VaultError("the library has no Recordings folder (wrong --library-root?)") from None
        return self._mac(f"library:{self.library_root}:{inode}")[:24]

    def check_library(self):
        """Refuses (VaultError, nothing changed) when this vault belongs to another library root. A vault that
        never recorded its library adopts the current one only while it holds nothing."""
        current = self.library_identity()
        recorded = self.meta.get("library_id")
        if recorded == current:
            return
        if recorded is None and not self.excerpts() and not self.index():
            self.meta["library_id"] = current
            _write_json(self.root / "vault.json", self.meta)
            return
        raise VaultError("this vault belongs to a different library root than --library-root (or never recorded "
                         "one); nothing was changed. If the library really moved, run: vault.py adopt-library")

    def adopt_library(self):
        """Records the current library root as this vault's (the next prune then judges against it)."""
        self.meta["library_id"] = self.library_identity()
        _write_json(self.root / "vault.json", self.meta)

    def scan(self):
        self.check_library()
        return scan_library(self.library_root)

    # Sampling
    def sample(self, per_recording=1, excerpt_s=DEFAULT_EXCERPT_S, min_active=DEFAULT_MIN_ACTIVE, seed=DEFAULT_SEED,
               top_up=False, limit=None, library=None, progress=None):
        """Samples excerpts from live recordings marked for testing. Deterministic for a given seed and audio;
        idempotent (a sampled recording gets nothing new unless `top_up` and it has fewer than `per_recording`;
        a recording skipped as silent or short isn't decoded again until its audio or the settings change).
        Returns counts."""
        library = self.scan() if library is None else library
        counts = Counter()
        index = self.index()
        existing = {}
        for meta in self.excerpts():
            existing.setdefault(meta["source_hid"], []).append(meta)
        marked = sorted((r for r in library.values() if r.testing and r.state == "live"), key=lambda r: self.hid(r.id))
        counts["marked"] = len(marked)
        settings = {"sampler_version": SAMPLER_VERSION, "excerpt_s": excerpt_s, "min_active": min_active, "seed": seed}
        for record in marked:
            if limit is not None and counts["new excerpts"] >= limit:
                counts["left for later (--limit)"] += 1
                continue
            hid = self.hid(record.id)
            have = existing.get(hid, [])
            if have and (not top_up or len(have) >= per_recording):
                counts["already sampled"] += 1
                continue
            if record.audio_path is None:
                counts["skipped: audio not on this Mac"] += 1
                continue
            previous = index.get(hid) or {}
            if not have and previous.get("status") in ("silent", "short") and previous.get("audio_sha256") == record.audio_sha256 \
                    and all(previous.get(k) == v for k, v in settings.items()):
                counts[f"skipped earlier: {previous['status']}"] += 1
                continue
            try:
                status, made = self._sample_one(record, hid, have, per_recording, excerpt_s, min_active, seed)
            except Exception as error:  # noqa: BLE001 - one bad recording must not stop the rest
                # Messages can name library paths (recording IDs): only the salted hash and the error type.
                counts[f"skipped: error ({type(error).__name__})"] += 1
                (progress or _stderr)(f"sample: source {hid[:8]} skipped ({type(error).__name__})")
                continue
            index[hid] = dict(settings, status=status, audio_sha256=record.audio_sha256, excerpts=len(have) + made,
                              at=iso(self.now()))
            if made:
                counts["new excerpts"] += made
                counts["recordings sampled"] += 1
            elif status == "sampled":
                counts["already sampled"] += 1
            else:
                counts[f"skipped: {status}"] += 1
        self.save_index(index)
        return counts

    def _sample_one(self, record, hid, have, per_recording, excerpt_s, min_active, seed):
        work = Path(tempfile.mkdtemp(prefix="sample-", dir=self.tmp_dir))
        try:
            source_sha = sha256_file(record.audio_path)
            if record.audio_sha256 and source_sha != record.audio_sha256:
                return "audio hash mismatch", 0
            try:
                pcm, frames = audio.read_wav(audio.decode_to_wav(record.audio_path, work / "decoded.wav"))
            except audio.AudioError:
                return "decode failed", 0
            duration = frames / audio.RATE
            if duration < MIN_SOURCE_S:
                return "short", 0
            active = audio.active_seconds(audio.second_levels(pcm))
            rng = audio.seeded_rng("afterword-private-gold", seed, source_sha, SAMPLER_VERSION, excerpt_s)
            if duration <= excerpt_s:
                if have:
                    return "sampled", 0
                fraction = sum(active) / len(active) if active else 0.0
                if fraction < min_active:
                    return "silent", 0
                windows = [(0, fraction, frames)]
            else:
                picked = audio.choose_windows(active, excerpt_s, per_recording - len(have), min_active, rng,
                                              avoid=[(int(m["offset_s"]), int(round(m["dur_s"]))) for m in have])
                if not picked:
                    return ("sampled" if have else "silent"), 0
                windows = [(start, fraction, excerpt_s * audio.RATE) for start, fraction in picked]
            made = 0
            for start, fraction, length in windows:
                offset = start * audio.RATE
                clip = pcm[offset * audio.SAMPLE_BYTES:(offset + length) * audio.SAMPLE_BYTES]
                self._store_excerpt(record, hid, start, len(clip) // audio.SAMPLE_BYTES, clip, fraction, duration,
                                    source_sha, seed, excerpt_s, min_active)
                made += 1
            return "sampled", made
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def _store_excerpt(self, record, hid, start_s, frames, pcm, fraction, source_dur, source_sha, seed, excerpt_s,
                       min_active):
        excerpt_id = self.excerpt_id(hid, start_s * 1000, round(frames * 1000 / audio.RATE))
        final = self.excerpts_dir / excerpt_id
        if final.exists():
            return excerpt_id
        staging = Path(tempfile.mkdtemp(prefix=".new-", dir=self.excerpts_dir))
        audio.write_wav(staging / "audio.wav", pcm)
        os.chmod(staging / "audio.wav", 0o600)
        meta = {
            "schema": EXCERPT_SCHEMA, "excerpt_id": excerpt_id, "source_hid": hid, "cluster_id": self.cluster_id(hid),
            "offset_s": start_s, "dur_s": round(frames / audio.RATE, 3), "source_dur_s": round(source_dur, 3),
            "active_fraction": round(fraction, 3), "capture_device": record.capture_device,
            "origin_app": record.origin_app, "via": record.via, "month": (record.created_at or "")[:7] or None,
            "source_audio_sha256": source_sha, "audio_sha256": sha256_file(staging / "audio.wav"),
            "sampler_version": SAMPLER_VERSION, "seed": seed, "excerpt_s": excerpt_s, "min_active": min_active,
            "created": iso(self.now()), "visibility": "visible", "hidden_reason": None,
            "audit": False, "audit_assigned_at": None, "seen_at": None}
        _write_json(staging / "excerpt.json", meta)
        os.rename(staging, final)
        return excerpt_id

    # Prune (the deletion cascade)
    def prune(self, library=None, force=False, max_delete_share=DEFAULT_MAX_DELETE_SHARE):
        """Applies retention to every excerpt. Deletes an excerpt and everything derived from it (private ledger
        runs, caches, suite row, sampler index entry, reference, draft, transcripts, then the excerpt itself) when
        its recording is tombstoned, gone, no longer marked for testing, has different audio, or has been in Trash
        30 days; hides it (kept, left out of suites and the labeling queue) while it is in Trash or its manifest is
        unreadable. Deletions are journaled first, so an interrupted prune finishes them next time.

        Refuses (VaultError, nothing deleted) when the library can't be read, belongs to another root, or when one
        pass would delete more than `max_delete_share` of the excerpts (at least MIN_BRAKE_EXCERPTS of them)
        unless `force`."""
        self._sweep_staging()
        excerpts = self.excerpts()
        index = self.index()
        journal = self._journal()
        result = {"deleted": Counter(), "hidden": 0, "visible": 0, "runs_deleted": 0, "suite": None}
        if library is None:
            library = self.scan() if (excerpts or index) else {}
        by_hid = {self.hid(rid): rec for rid, rec in library.items()}
        now = self.now()
        doomed, updates = {}, []
        for meta in excerpts:
            if meta["excerpt_id"] in journal:
                continue
            verdict, reason = self._judge(meta, by_hid.get(meta["source_hid"]), now)
            if verdict == "delete":
                doomed[meta["excerpt_id"]] = {"reason": reason, "source_hid": meta["source_hid"]}
            else:
                updates.append((meta, verdict, reason))
        if (not force and len(doomed) >= MIN_BRAKE_EXCERPTS and excerpts
                and len(doomed) / len(excerpts) > max_delete_share):
            raise VaultError(f"retention would delete {len(doomed)} of {len(excerpts)} excerpts at once (more than "
                             f"{max_delete_share:.0%}); nothing was deleted. Check --library-root and the marks, then "
                             "run: vault.py prune --force")
        for meta, verdict, reason in updates:
            if (meta.get("visibility"), meta.get("hidden_reason")) != (verdict, reason):
                meta["visibility"], meta["hidden_reason"] = verdict, reason
                self.save_excerpt(meta)
            result[verdict] += 1
        doomed.update(journal)
        if doomed:
            _write_json(self.root / JOURNAL, doomed)  # journal first: a retry completes every step below
        # Derived data goes before the excerpt itself.
        result["runs_deleted"] = self._delete_runs(set(doomed))
        if doomed or result["runs_deleted"]:
            self._clear_private_outputs()
        # The sampler's index is derived too: forget deleted sources and recordings no longer marked (or gone).
        marked = {hid for hid, rec in by_hid.items() if rec.testing and rec.state in ("live", "trashed", "unreadable")}
        gone = {entry["source_hid"] for entry in doomed.values()}
        stale = [hid for hid in index if hid not in marked or hid in gone]
        for hid in stale:
            del index[hid]
        if stale:
            self.save_index(index)
        if self.suite_dir.exists() or doomed:
            result["suite"] = self.build_suite(only_if_exists=True, exclude=set(doomed))
        for excerpt_id in doomed:
            folder = self.excerpt_dir(excerpt_id)
            for name in ("reference.json", "draft.json", "draft-meta.json"):
                with contextlib.suppress(OSError):
                    (folder / name).unlink()
            shutil.rmtree(folder / "hyps", ignore_errors=True)
            shutil.rmtree(folder, ignore_errors=True)
        if doomed:
            pruned = self.meta.setdefault("pruned", {})
            for entry in doomed.values():
                pruned[entry["reason"]] = pruned.get(entry["reason"], 0) + 1
                result["deleted"][entry["reason"]] += 1
            _write_json(self.root / "vault.json", self.meta)
            (self.root / JOURNAL).unlink()
        return result

    def _journal(self):
        journal = _read_json(self.root / JOURNAL, {}) or {}
        return {k: v for k, v in journal.items() if EXCERPT_ID_RE.fullmatch(k) and isinstance(v, dict)}

    def _clear_private_outputs(self):
        """Caches, logs and frontier outputs can hold anything derived from deleted excerpts: rebuilt on demand."""
        for folder in (self.cache_dir, self.logs_dir):
            shutil.rmtree(folder, ignore_errors=True)
            os.makedirs(folder, mode=0o700, exist_ok=True)
        for entry in os.scandir(self.ledger_dir):
            if entry.is_file(follow_symlinks=False):  # frontier.json, Markdown, anything but runs/ and cache/
                os.unlink(entry.path)

    @contextlib.contextmanager
    def scratch(self, prefix="scratch-"):
        """A private scratch folder under tmp/, held (flock) while in use so retention never removes it mid-run;
        removed on exit, and by the next prune if its owner died."""
        folder = Path(tempfile.mkdtemp(prefix=prefix, dir=self.tmp_dir))
        handle = open(folder / ".in-use", "a")
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield folder
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)
            handle.close()
            shutil.rmtree(folder, ignore_errors=True)

    def _sweep_scratch(self):
        for entry in os.scandir(self.tmp_dir):
            path = Path(entry.path)
            if entry.is_dir(follow_symlinks=False) and (path / ".in-use").exists():
                with open(path / ".in-use", "a") as handle:
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except OSError:
                        continue  # a live run owns it
                    fcntl.flock(handle, fcntl.LOCK_UN)
            if entry.is_dir(follow_symlinks=False):
                shutil.rmtree(path, ignore_errors=True)
            else:
                with contextlib.suppress(OSError):
                    os.unlink(path)

    def _sweep_staging(self, older_than_s=3600):
        """Removes half-written excerpt or suite folders an interrupted command left behind, and scratch folders
        no live process holds."""
        self._sweep_scratch()
        cutoff = self.now().timestamp() - older_than_s
        for parent, prefix in ((self.excerpts_dir, ".new-"), (self.root / "suites", f".{SUITE_DIRNAME}.")):
            for entry in os.scandir(parent):
                if entry.name.startswith(prefix) and entry.stat(follow_symlinks=False).st_mtime < cutoff:
                    shutil.rmtree(entry.path, ignore_errors=True)
        # An excerpt folder without a readable excerpt.json can't be judged by retention: never keep one.
        for entry in os.scandir(self.excerpts_dir):
            if EXCERPT_ID_RE.fullmatch(entry.name):
                meta = _read_json(Path(entry.path) / "excerpt.json")
                if not isinstance(meta, dict) or meta.get("excerpt_id") != entry.name or not meta.get("source_hid"):
                    shutil.rmtree(entry.path, ignore_errors=True)

    @contextlib.contextmanager
    def locked(self):
        """One vault command at a time (the hourly prune agent waits for a running command)."""
        handle = open(self.root / ".lock", "a")
        try:
            fcntl.flock(handle, fcntl.LOCK_EX)
            yield self
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)
            handle.close()

    @staticmethod
    def _judge(meta, rec, now):
        if rec is None:
            return "delete", "recording gone"
        if rec.state == "tombstoned":
            return "delete", "recording deleted"
        if rec.state == "unreadable":
            return "hidden", "manifest unreadable"
        if not rec.testing:
            return "delete", "no longer marked for testing"
        if rec.audio_sha256 and meta.get("source_audio_sha256") and rec.audio_sha256 != meta["source_audio_sha256"]:
            return "delete", "recording audio changed"
        if rec.state == "trashed":
            trashed = rec.trashed_at or now
            if now - trashed >= datetime.timedelta(days=TRASH_RETENTION_DAYS):
                return "delete", f"in Trash {TRASH_RETENTION_DAYS}+ days"
            return "hidden", "in Trash"
        return "visible", None

    def _delete_runs(self, doomed):
        """Deletes private-ledger runs (whole) that used a doomed excerpt or one that no longer exists (a run that
        finished after its excerpt was deleted, or an interrupted prune), and runs that name no excerpts."""
        root = self.ledger_dir / "runs"
        if not root.exists():
            return 0
        existing = {m["excerpt_id"] for m in self.excerpts()} - set(doomed)
        deleted = 0
        for folder in sorted(root.iterdir()):
            if not folder.is_dir():
                continue
            if run_excerpt_ids(folder) - existing or not run_excerpt_ids(folder):
                shutil.rmtree(folder, ignore_errors=True)
                deleted += 1
        return deleted

    # Audit assignment
    def assign_audit(self):
        """Keeps at least AUDIT_FRACTION of visible excerpts (and at least one once there are AUDIT_MIN_EXCERPTS) in
        the from-scratch audit. Promotes the lowest salted audit score among excerpts nobody has labeled or opened
        (so nobody has seen engine text for them); never demotes. Returns the number promoted."""
        visible = [m for m in self.excerpts() if m.get("visibility") == "visible"]
        n = len(visible)
        target = 0 if n < AUDIT_MIN_EXCERPTS else max(1, int(AUDIT_FRACTION * n + 0.5))
        have = sum(1 for m in visible if m.get("audit"))
        candidates = sorted((m for m in visible if not m.get("audit") and not m.get("seen_at")
                             and not self.has(m["excerpt_id"], "reference.json")),
                            key=lambda m: self.audit_score(m["excerpt_id"]))
        promoted = 0
        for meta in candidates[:max(0, target - have)]:
            meta["audit"], meta["audit_assigned_at"] = True, iso(self.now())
            self.save_excerpt(meta)
            promoted += 1
        return promoted

    def mark_seen(self, excerpt_id):
        meta = self.read(excerpt_id, "excerpt.json")
        if meta and not meta.get("seen_at"):
            meta["seen_at"] = iso(self.now())
            self.save_excerpt(meta)

    # References
    def save_span_reference(self, excerpt_id, items, reviewer, time_spent_s):
        """Composes and saves a span-method reference. `items` mirrors the draft's items: text items carry the
        (possibly edited) agreement text; span items carry {"choice": "option", "option": k} | {"choice": "typed",
        "typed": text} | {"choice": "unsure"}. Option text comes from the draft, never from the page."""
        meta = self._labelable(excerpt_id)
        if meta.get("audit"):
            raise VaultError("this excerpt is in the from-scratch audit")
        draft = self.read(excerpt_id, "draft.json")
        if not draft:
            raise VaultError("this excerpt has no draft yet")
        text, stats = compose_span_reference(draft, items)
        families = (self.read(excerpt_id, "draft-meta.json") or {}).get("families") or []
        reference = {
            "schema": REFERENCE_SCHEMA, "excerpt_id": excerpt_id, "provenance": SPAN_PROVENANCE,
            "label_method": SPAN_METHOD, "seed_families": sorted(families),
            "draft_sha256": sha256_text(canonical_json(draft)), "text": text, "reviewer": reviewer,
            "time_spent_s": round(float(time_spent_s or 0), 1), "saved_at": iso(self.now()), **stats}
        return self._store_reference(excerpt_id, reference)

    def save_scratch_reference(self, excerpt_id, text, reviewer, time_spent_s):
        meta = self._labelable(excerpt_id)
        if not meta.get("audit"):
            raise VaultError("only audit excerpts are transcribed from scratch")
        composed = compose_text(text)
        if not composed.replace(UNSURE_TOKEN, "").strip():
            raise VaultError("the transcript is empty")
        reference = {
            "schema": REFERENCE_SCHEMA, "excerpt_id": excerpt_id, "provenance": SCRATCH_PROVENANCE,
            "label_method": SCRATCH_METHOD, "seed_families": [], "text": composed, "reviewer": reviewer,
            "time_spent_s": round(float(time_spent_s or 0), 1), "saved_at": iso(self.now()),
            "unsure_marks": composed.split().count(UNSURE_TOKEN)}
        return self._store_reference(excerpt_id, reference)

    def revise_reference(self, excerpt_id, text, reviewer, time_spent_s):
        """Edits a saved reference's text, keeping its method and provenance."""
        self._labelable(excerpt_id)
        reference = self.read(excerpt_id, "reference.json")
        if not reference:
            raise VaultError("nothing saved yet")
        composed = compose_text(text)
        if not composed.replace(UNSURE_TOKEN, "").strip():
            raise VaultError("the transcript is empty")
        reference.update(text=composed, reviewer=reviewer, saved_at=iso(self.now()),
                         time_spent_s=round(float(reference.get("time_spent_s") or 0) + float(time_spent_s or 0), 1),
                         revisions=int(reference.get("revisions") or 0) + 1,
                         unsure_marks=composed.split().count(UNSURE_TOKEN))
        return self._store_reference(excerpt_id, reference)

    def _labelable(self, excerpt_id):
        meta = self.read(excerpt_id, "excerpt.json")
        if not meta:
            raise VaultError("no such excerpt")
        if meta.get("visibility") != "visible":
            raise VaultError("this excerpt is hidden (its recording is in Trash)")
        return meta

    def _store_reference(self, excerpt_id, reference):
        self.write(excerpt_id, "reference.json", reference)
        return reference

    # Suite
    def build_suite(self, only_if_exists=False, exclude=()):
        """Writes suites/private-gold-v1 from visible, labeled excerpts (hard links to their audio). Rewrites it
        only when its rows change; removes it when nothing is labeled. Returns a summary (counts only)."""
        if only_if_exists and not self.suite_dir.exists():
            return None
        rows, links = [], {}
        for meta in self.excerpts():
            if meta.get("visibility") != "visible" or meta["excerpt_id"] in exclude:
                continue
            reference = self.read(meta["excerpt_id"], "reference.json")
            if not reference or reference.get("provenance") not in (SPAN_PROVENANCE, SCRATCH_PROVENANCE):
                continue
            excerpt_id = meta["excerpt_id"]
            row = {"id": excerpt_id, "audio": f"audio/{excerpt_id}.wav", "codec": "wav", "dur_s": meta["dur_s"],
                   "ref_text": reference["text"], "ref_provenance": reference["provenance"],
                   "cluster_id": meta["cluster_id"], "stratum": f"{meta['capture_device']}/{meta['origin_app']}",
                   "audio_sha256": meta["audio_sha256"], "label_method": reference["label_method"],
                   "capture_device": meta["capture_device"], "origin_app": meta["origin_app"], "month": meta.get("month"),
                   "audit": bool(meta.get("audit"))}
            if reference.get("seed_families"):
                row["ref_seed_families"] = reference["seed_families"]
            rows.append(row)
            links[row["audio"]] = self.excerpt_dir(excerpt_id) / "audio.wav"
        folder = self.suite_dir
        if not rows:
            existed = folder.exists()
            shutil.rmtree(folder, ignore_errors=True)
            return {"clips": 0, "removed": existed}
        from .suite import finish_row
        desired = sorted((finish_row(r) for r in rows), key=lambda r: r["id"])
        try:
            current = read_jsonl(folder / "corpus.jsonl")
        except (OSError, ValueError):
            current = None
        if current == desired and (folder / "suite.json").exists():
            changed = False
        else:
            changed = True
            staging = folder.with_name(f".{folder.name}.{secrets.token_hex(4)}")
            os.makedirs(staging / "audio", mode=0o700)
            for rel, source in links.items():
                try:
                    os.link(source, staging / rel)
                except OSError:
                    shutil.copy2(source, staging / rel)
            write_suite(staging, self._suite_meta(), desired)
            old = folder.with_name(f".{folder.name}.old-{secrets.token_hex(4)}")
            if folder.exists():
                os.rename(folder, old)
            os.rename(staging, folder)
            shutil.rmtree(old, ignore_errors=True)
        provenance = Counter(r["ref_provenance"] for r in desired)
        return {"clips": len(desired), "clusters": len({r["cluster_id"] for r in desired}), "changed": changed,
                "provenance": dict(provenance), "hours": round(sum(r["dur_s"] for r in desired) / 3600, 3)}

    def _suite_meta(self):
        return {
            "suite_id": SUITE_ID, "version": SUITE_VERSION, "created": iso(self.now()),
            "license": "private: the owner's own recordings; hub only, never synced, never committed",
            "sources": [{"name": "Afterword library recordings marked Use for testing", "sampler_version": SAMPLER_VERSION}],
            "privacy_tier": "private", "kind": "long-form", "vault": True,
            "encoder": {"name": "afconvert", "note": "16 kHz mono 16-bit PCM WAV decoded from the original capture"},
            "normalizers": ["keyboard-bench", "whisper-en"],
            "provenance_notes": {SPAN_PROVENANCE: AGREEMENT_BIAS_NOTE, SCRATCH_PROVENANCE: AUDIT_NOTE}}

    # Status
    def status(self, library=None, library_error=None):
        """Counts only."""
        excerpts = self.excerpts()
        out = Counter()
        months, devices, origins = Counter(), Counter(), Counter()
        seconds = 0.0
        for meta in excerpts:
            excerpt_id = meta["excerpt_id"]
            out["excerpts"] += 1
            out[f"excerpts {meta.get('visibility')}"] += 1
            seconds += meta.get("dur_s") or 0
            months[meta.get("month") or "unknown"] += 1
            devices[meta.get("capture_device") or "unknown"] += 1
            origins[meta.get("origin_app") or "unknown"] += 1
            if meta.get("audit"):
                out["audit assigned"] += 1
            reference = self.read(excerpt_id, "reference.json")
            if reference:
                out[f"labeled ({reference.get('label_method')})"] += 1
                if meta.get("audit") and reference.get("label_method") == SCRATCH_METHOD:
                    out["audit done"] += 1
            if self.has(excerpt_id, "draft.json"):
                out["drafted"] += 1
        if library is not None:
            marked = [r for r in library.values() if r.testing and r.state != "tombstoned"]
            out["marked recordings"] = len(marked)
            out["marked live with audio here"] = sum(1 for r in marked if r.state == "live" and r.audio_path is not None)
            out["marked in Trash"] = sum(1 for r in marked if r.state == "trashed")
            out["library recordings"] = len(library)
        return {"counts": dict(out), "hours": round(seconds / 3600, 3), "months": dict(sorted(months.items())),
                "devices": dict(devices), "origins": dict(origins), "pruned_total": self.meta.get("pruned") or {},
                "library_error": library_error, "backup_excluded": self.backup_excluded,
                "suite_clips": len(read_jsonl(self.suite_dir / "corpus.jsonl")) if (self.suite_dir / "corpus.jsonl").exists() else 0}


def vault_for_suite(suite_dir):
    """The Vault a vault-built suite folder belongs to (suites/<name> inside a vault), else None."""
    root = Path(suite_dir).resolve().parent.parent
    return root if (root / "vault.json").exists() and Path(suite_dir).resolve().parent.name == "suites" else None


def prune_before_run(suite_dir, library_root=None):
    """Retention for a private vault suite before any run or re-score; raises VaultError (fail closed) when the
    library can't be read. Returns the Vault."""
    root = vault_for_suite(suite_dir)
    if root is None:
        raise VaultError("this private suite isn't inside a bench vault, so retention can't be applied")
    vault = Vault(root, library_root)
    with vault.locked():
        vault.prune()
    return vault


def prune_if_vault_ledger(ledger_dir):
    """compare.py / frontier.py on a vault's ledger apply retention first (a deleted excerpt's runs go with it)."""
    return prune_for_path(ledger_dir)


def run_excerpt_ids(folder):
    """Every excerpt id a private ledger run names: run.json's (or unscored.json's) private_clip_ids, scores.json's
    clips, rows."""
    folder = Path(folder)
    ids = set((_read_json(folder / "run.json") or _read_json(folder / "unscored.json") or {}).get("private_clip_ids") or [])
    ids.update(((_read_json(folder / "scores.json") or {}).get("clips") or {}).keys())
    try:
        ids.update(row.get("id") for row in read_jsonl(folder / "rows.jsonl"))
    except (OSError, ValueError):
        pass
    ids.discard(None)
    return ids


def vault_root_for(path):
    """The vault a path lives in (any ancestor holding vault.json), by real path, else None."""
    current = Path(os.path.realpath(path))
    for folder in (current, *current.parents):
        meta = _read_json(folder / "vault.json")
        if isinstance(meta, dict) and meta.get("schema") == SCHEMA:
            return folder
    return None


def inside(path, root):
    path, root = Path(os.path.realpath(path)), Path(os.path.realpath(root))
    return path == root or root in path.parents


def prune_for_path(path, library_root=None):
    """Retention for the vault a path (a run directory, a ledger) belongs to; no-op outside a vault. Raises
    VaultError (fail closed)."""
    root = vault_root_for(path)
    if root is None:
        return None
    vault = Vault(root, library_root)
    with vault.locked():
        vault.prune()
    return vault


def compose_text(text):
    """A typed transcript: `[?]` marks become UNSURE_TOKEN (runs collapse to one); whitespace collapses."""
    words = []
    for word in (text or "").replace(UNSURE_MARK, f" {UNSURE_TOKEN} ").split():
        if word == UNSURE_TOKEN and words and words[-1] == UNSURE_TOKEN:
            continue
        words.append(word)
    return " ".join(words)


def compose_span_reference(draft, items):
    """(reference text, stats) from a draft and the page's answers; raises VaultError listing what's unresolved."""
    expected = draft["items"]
    if not isinstance(items, list) or len(items) != len(expected):
        raise VaultError("the answers don't match this draft (reload the page)")
    pieces, unresolved = [], []
    stats = Counter()
    for want, got in zip(expected, items):
        got = got if isinstance(got, dict) else {}
        if want["type"] == "text":
            text = str(got.get("text") if got.get("text") is not None else want["text"])
            if " ".join(text.split()) != " ".join(want["text"].split()):
                stats["edited_agreement_items"] += 1
            pieces.append(text)
            continue
        choice = got.get("choice")
        if choice == "option" and isinstance(got.get("option"), int) and 0 <= got["option"] < len(want["options"]):
            pieces.append(want["options"][got["option"]])
            stats["spans_picked"] += 1
        elif choice == "typed" and isinstance(got.get("typed"), str):
            pieces.append(got["typed"])
            stats["spans_typed"] += 1
        elif choice == "unsure":
            pieces.append(UNSURE_MARK)
            stats["spans_unsure"] += 1
        else:
            unresolved.append(want["n"] + 1)
    if unresolved:
        raise VaultError(f"{len(unresolved)} spans not resolved yet (span {', '.join(map(str, unresolved[:10]))})")
    text = compose_text(" ".join(pieces))
    if not text.replace(UNSURE_TOKEN, "").strip():
        raise VaultError("the transcript is empty")
    stats["spans"] = sum(1 for item in expected if item["type"] == "span")
    stats["unsure_marks"] = text.split().count(UNSURE_TOKEN)
    for key in ("edited_agreement_items", "spans_picked", "spans_typed", "spans_unsure"):
        stats.setdefault(key, 0)
    return text, dict(stats)
