#!/usr/bin/env python3
"""Afterword Training Capture on the hub (M5 Hub, the collector): collect iPhones' Training folders by
`devicectl` and the Macs' push-to-talk captures by SSH handoff (`serve`, a restricted key's forced command set up
by `authorize-mac`) into the vault, run the nightly analysis (through the Afterword Mac app), read the reports,
and approve text-only test cases.

The format is specified in docs/TRAINING_CAPTURE.md. Stdlib only; runs under `/usr/bin/python3 -I`.
"""
import argparse
import base64
import calendar
import contextlib
import datetime
import fcntl
import hashlib
import io
import json
import math
import os
import plistlib
import re
import select
import shlex
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest

LABEL = "com.kmedved.afterword.training-pull"
NIGHTLY_LABEL = "com.kmedved.afterword.training-nightly"
DEFAULT_APP = "/Applications/Afterword.app"
G2_CORPUS = "dictation-g2-corpus.tsv"
TRENDS = "trends.jsonl"
FIXTURES_LOCK = ".fixtures.lock"  # held briefly around test-case changes (the Mac takes it too; see TrainingVault)
REPORT_SCHEMA = "afterword.training.report"
# The nightly run's own time limit (re-transcribing a long backlog can take a while).
NIGHTLY_TIMEOUT = 3 * 3600
PHONE_DIR = "Library/Application Support/Training"
DEFAULT_VAULT = "~/Library/Application Support/Afterword/TrainingVault"
# `keystrokes`: every event of stretches of typing with the field's text (owner builds, DEC-22).
KINDS = (("dictation", "dictations.jsonl"), ("outcome", "outcomes.jsonl"), ("typing", "typing.jsonl"),
         ("keystrokes", "keystrokes.jsonl"))
UUID_RE = re.compile(r"\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\Z")
DAY_RE = re.compile(r"\A\d{4}-\d{2}-\d{2}\Z")
DAY = 86400.0
KEEP_PURGED = KEEP_PULLS = 90 * DAY
# A WAV whose header still disagrees with its size this long after capture is broken, not mid-write.
AUDIO_PENDING_GRACE = 3600.0
# A Mac's handoff over SSH: received into `.handoff/` before the vault lock is taken, then filed like a phone pull.
HANDOFF_DIR = ".handoff"
STAGING_DIR = ".staging"
HANDOFF_LIMITS = {"idle": 120.0, "deadline": 30 * 60.0, "max_bytes": 2 << 30, "max_file": 512 << 20,
                  "max_members": 100000}
HANDOFF_STALE = 3600.0  # a `.handoff` entry this old is no upload in progress (one gives up after 30 min)
STORE_FILES = ("device.json", "tombstones.jsonl")
DAY_FILES = tuple(fname for _, fname in KINDS)
TRAINING_KEY_COMMENT = "afterword-training:"
PUBKEY_RE = re.compile(r"\A[A-Za-z0-9+/]+={0,2}\Z")
# The last `<key type> <base64> [comment]` on an authorized_keys line (options, if any, come first).
AUTH_KEY_RE = re.compile(r"\A.*(?:\A|\s)((?:ssh|ecdsa|sk)-\S+)\s+([A-Za-z0-9+/]+={0,2})(?:[ \t]+(.*?))?\s*\Z")


class PullError(Exception):
    pass


# ---------------------------------------------------------------------------------------------- helpers

def is_uuid(x):
    return isinstance(x, str) and bool(UUID_RE.match(x))


def is_num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


def is_int(x):
    return isinstance(x, int) and not isinstance(x, bool)


def clamp_days(x):
    return max(1, min(90, int(x)))


def utc_day(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%d")


def day_start(name):
    return float(calendar.timegm(time.strptime(name, "%Y-%m-%d")))


def _mode(path):
    try:
        return os.lstat(path).st_mode
    except OSError:
        return None


def is_file(path):
    m = _mode(path)
    return m is not None and stat.S_ISREG(m)


def is_dir(path):
    m = _mode(path)
    return m is not None and stat.S_ISDIR(m)


def read_bytes(path):
    if not is_file(path):
        return b""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as f:
        return f.read()


def read_json(path):
    try:
        obj = json.loads(read_bytes(path).decode("utf-8"))
    except ValueError:
        return None
    return obj if isinstance(obj, dict) else None


def jsonl(data):
    """[(raw line bytes incl. its newline, dict or None, newline-terminated)]."""
    out, parts = [], data.split(b"\n")
    for i, part in enumerate(parts):
        last = i == len(parts) - 1
        if last and not part:
            break
        try:
            obj = json.loads(part.decode("utf-8"))
        except ValueError:
            obj = None
        out.append((part if last else part + b"\n", obj if isinstance(obj, dict) else None, not last))
    return out


def dump_line(obj):
    return (json.dumps(obj, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_write(path, data):
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tmp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    fsync_dir(d)


def append_lines(path, lines):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+b") as f:
        if f.seek(0, 2):
            f.seek(-1, 2)
            if f.read(1) != b"\n":  # a crash left half a line behind: cut it
                f.seek(0)
                f.truncate(f.read().rfind(b"\n") + 1)
        f.seek(0, 2)
        f.write(b"".join(lines))
        f.flush()
        os.fsync(f.fileno())


def rewrite_lines(path, keep):
    if keep:
        atomic_write(path, b"".join(keep))
    else:
        os.unlink(path)


@contextlib.contextmanager
def flocked(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def ensure_dir(root, *parts):
    """Creates root/parts..., refusing any component that is a symlink or not a directory."""
    path = root
    for part in parts:
        path = os.path.join(path, part)
        if not is_dir(path):
            if _mode(path) is not None:
                raise PullError(f"refusing to write through non-directory or symlink {path}")
            os.mkdir(path, 0o700)
    return path


_HUB_NAME = None


def hub_name():
    """This Mac's name as the collector: $AFTERWORD_TRAINING_HUB_NAME, else its ComputerName, else the host name."""
    global _HUB_NAME
    if _HUB_NAME is None:
        name = os.environ.get("AFTERWORD_TRAINING_HUB_NAME", "").strip()
        if not name and sys.platform == "darwin":
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                r = subprocess.run(["/usr/sbin/scutil", "--get", "ComputerName"], capture_output=True, text=True,
                                   timeout=5, check=False)
                name = r.stdout.strip() if r.returncode == 0 else ""
        _HUB_NAME = name or socket.gethostname()
    return _HUB_NAME


def exclude_from_backup(path):
    """Keeps the vault out of Time Machine: the sticky exclusion the app's `isExcludedFromBackup` sets."""
    if sys.platform != "darwin" or os.environ.get("AFTERWORD_TRAINING_SKIP_TMUTIL"):
        return
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(["/usr/bin/tmutil", "addexclusion", path], capture_output=True, timeout=15, check=False)


def remove_path(path):
    if is_dir(path):
        shutil.rmtree(path)  # never follows symlinks inside
    elif _mode(path) is not None:
        os.unlink(path)  # a file or a symlink itself, never its target


def list_days(root):
    out = []
    if is_dir(root):
        for name in sorted(os.listdir(root)):
            path = os.path.join(root, name)
            if DAY_RE.match(name) and is_dir(path):
                with contextlib.suppress(ValueError):
                    out.append((name, day_start(name), path))
    return out


def tree_size(path):
    total = 0
    for dirpath, _, files in os.walk(path):
        for f in files:
            with contextlib.suppress(OSError):
                total += os.lstat(os.path.join(dirpath, f)).st_size
    return total


def wav_state(path):
    """'ok', 'bad' (not a WAV) or 'partial' (header and size disagree: probably still being written)."""
    size = os.lstat(path).st_size
    with open(path, "rb") as f:
        head = f.read(12)
        if len(head) < 12:
            return "partial"
        if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
            return "bad"
        if struct.unpack("<I", head[4:8])[0] + 8 == size:
            return "ok"
        pos = 12
        while pos + 8 <= size:
            f.seek(pos)
            cid, csize = struct.unpack("<4sI", f.read(8))
            if cid == b"data":
                return "ok" if csize > 0 and pos + 8 + csize <= size else "partial"
            pos += 8 + csize + (csize & 1)
    return "partial"


def valid_record(kind, o, now):
    return (o is not None and o.get("schema") == f"afterword.training.{kind}" and o.get("v") == 1
            and is_uuid(o.get("id")) and is_num(o.get("capturedAt")) and 0 < o["capturedAt"] <= now + DAY
            and (kind == "outcome" or (is_int(o.get("generation")) and o["generation"] >= 0)))


def generation_dropped(gen, at, current, alls):
    # An `all` tombstone forgets its generation and older. A same-generation record survives only if it was
    # captured after the tombstone, which is right whichever generation the phone stamps on the tombstone.
    if gen < current:
        return True
    return any(gen < t["generation"] or (gen == t["generation"] and not (is_num(at) and at > t["at"]))
               for t in alls)


def parse_tombstones(data):
    out = []
    for _, o, term in jsonl(data):
        if (term and o and o.get("schema") == "afterword.training.tombstone" and o.get("v") == 1
                and is_int(o.get("generation")) and is_num(o.get("at"))):
            if o.get("all") is True:
                out.append({"all": True, "generation": o["generation"], "at": float(o["at"])})
            elif is_uuid(o.get("id")):
                out.append({"id": o["id"], "generation": o["generation"], "at": float(o["at"])})
    return out


def rewrite_records(dev_dir, decide):
    """Rewrites a store's day files. decide(kind, obj, dropped dictation ids) -> None (keep), 'purge' or
    'drop'. Junk and unterminated lines are dropped too. Removes dropped dictations' audio and derived files.
    Returns [(kind, id, why)] for records with an id."""
    out = []
    for _, _, day in list_days(dev_dir):
        dropped = set()
        for kind, fname in KINDS:
            path = os.path.join(day, fname)
            if not is_file(path):
                continue
            keep, changed = [], False
            for raw, o, term in jsonl(read_bytes(path)):
                why = "drop" if o is None or not term else decide(kind, o, dropped)
                if why is None:
                    keep.append(raw)
                    continue
                changed = True
                if o is not None and is_uuid(o.get("id")):
                    out.append((kind, o["id"], why))
                    if kind == "dictation":
                        dropped.add(o["id"])
            if changed:
                rewrite_lines(path, keep)
        remove_files_for(day, dropped)
    return out


def remove_files_for(day, ids):
    """Removes these dictations' audio and derived files from a day folder."""
    if not ids:
        return
    for rid in ids:
        remove_path(os.path.join(day, "audio", f"{rid}.wav"))
    derived = os.path.join(day, "derived")
    if is_dir(derived):
        for name in os.listdir(derived):
            if any(name.startswith(rid) for rid in ids):
                remove_path(os.path.join(derived, name))


def remove_orphan_audio(day):
    """Removes audio (a pull cut short between the two) and derived files (re-transcriptions,
    attributions) with no dictation line in their day."""
    kept = {o.get("id") for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))) if term and o}
    audio = os.path.join(day, "audio")
    if is_dir(audio):
        for name in os.listdir(audio):
            if not (name.endswith(".wav") and name[:-4] in kept):
                remove_path(os.path.join(audio, name))
    derived = os.path.join(day, "derived")
    if is_dir(derived):
        for name in os.listdir(derived):
            if name.split(".", 1)[0] not in kept:
                remove_path(os.path.join(derived, name))


def store_generations(dev_dir):
    gens = {}
    for _, _, day in list_days(dev_dir):
        for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))):
            if term and o and is_uuid(o.get("id")) and is_int(o.get("generation")):
                gens[o["id"]] = o["generation"]
    return gens


# ---------------------------------------------------------------------------------------------- vault

class Vault:
    def __init__(self, root):
        self.root = os.path.abspath(os.path.expanduser(root))

    def p(self, *parts):
        return os.path.join(self.root, *parts)

    def settings(self):
        s = read_json(self.p("settings.json")) or {}
        ret = clamp_days(s["retentionDays"]) if is_num(s.get("retentionDays")) else 21
        cap = int(s["fixtureCap"]) if is_num(s.get("fixtureCap")) and s["fixtureCap"] >= 0 else 500
        pb = float(s["purgeBefore"]) if is_num(s.get("purgeBefore")) else None
        return ret, cap, pb

    def local_device_id(self):
        """The hub's own capture (settings.json `localDeviceID`, written by its Mac app), or None."""
        s = read_json(self.p("settings.json")) or {}
        return s["localDeviceID"] if is_uuid(s.get("localDeviceID")) else None

    def floor(self, now, device_retention=None):
        """(threshold, days): every record captured at or before the threshold is refused and deleted."""
        ret, _, pb = self.settings()
        if is_num(device_retention) and device_retention > 0:
            ret = clamp_days(min(ret, device_retention))
        return max(now - ret * DAY, pb if pb is not None else -math.inf), ret

    def ledger(self):
        ingested, purged = set(), set()
        for _, o, term in jsonl(read_bytes(self.p("ledger.jsonl"))):
            if not (term and o):
                continue
            dev, kind, rid = o.get("deviceID"), o.get("kind"), o.get("id")
            if "purgedAt" in o:
                purged.add((dev, rid))
            elif "sha256" in o:
                ingested.update({(dev, kind, rid), (dev, kind, rid, o["sha256"])})
        return ingested, purged


# ---------------------------------------------------------------------------------------------- devicectl

class Devicectl:
    def __init__(self, device, group, transfer_timeout=600):
        self.device, self.group, self.transfer_timeout = device, group, transfer_timeout

    def _run(self, args, timeout):
        try:
            return subprocess.run(["xcrun", "devicectl", *args], capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise PullError(f"devicectl {' '.join(args[:3])} timed out after {timeout}s")

    def _json(self, args, timeout=45):
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "out.json")
            r = self._run([*args, "--json-output", out], timeout)
            obj = read_json(out) if r.returncode == 0 else None
            return obj.get("result") if obj else None

    def _domain(self):
        return ["--device", self.device, "--domain-type", "appGroupDataContainer", "--domain-identifier", self.group]

    def copy_from(self, rel, dest):
        """Copies a phone folder to dest. False when the folder doesn't exist (confirmed by a listing)."""
        t = self.transfer_timeout
        r = self._run(["device", "copy", "from", *self._domain(), "--source", rel, "--destination", dest,
                       "--timeout", str(t), "--quiet"], t + 60)
        if r.returncode == 0 and is_dir(dest):
            return True
        parent, name = rel.rsplit("/", 1)
        listing = self._json(["device", "info", "files", *self._domain(), "--subdirectory", parent,
                              "--no-recurse", "--timeout", "30"])
        if listing is not None and isinstance(listing.get("files"), list):
            if all(f.get("name") != name for f in listing["files"]):
                return False
        raise PullError(f"devicectl copy from failed: {(r.stderr or r.stdout).strip()[-600:]}")

    def copy_to(self, src, rel):
        r = self._run(["device", "copy", "to", *self._domain(), "--source", src, "--destination", rel,
                       "--timeout", "120", "--quiet"], 180)
        if r.returncode != 0:
            raise PullError(f"devicectl copy to failed: {(r.stderr or r.stdout).strip()[-600:]}")

    def probe(self):
        info = {"xcodeRunning": None, "transport": None, "locked": None, "unlockedSinceBoot": None,
                "bootedAt": None, "unattended": os.environ.get("XPC_SERVICE_NAME") in (LABEL, NIGHTLY_LABEL)}
        with contextlib.suppress(Exception):
            rc = subprocess.run(["pgrep", "-x", "Xcode"], capture_output=True, timeout=10).returncode
            info["xcodeRunning"] = {0: True, 1: False}.get(rc)
        with contextlib.suppress(Exception):
            want = self.device.lower()
            for d in (self._json(["list", "devices"]) or {}).get("devices", []):
                conn = d.get("connectionProperties") or {}
                names = [d.get("identifier"), (d.get("hardwareProperties") or {}).get("udid"),
                         (d.get("deviceProperties") or {}).get("name"), *conn.get("potentialHostnames", [])]
                if want in [str(n).lower() for n in names if n] and conn.get("transportType"):
                    info["transport"] = conn["transportType"]
                    break
        with contextlib.suppress(Exception):
            ls = self._json(["device", "info", "lockState", "--device", self.device, "--timeout", "20"]) or {}
            if isinstance(ls.get("passcodeRequired"), bool):
                info["locked"] = ls["passcodeRequired"]
            if isinstance(ls.get("unlockedSinceBoot"), bool):
                info["unlockedSinceBoot"] = ls["unlockedSinceBoot"]
        with contextlib.suppress(Exception):
            details = self._json(["device", "info", "details", "--device", self.device, "--timeout", "20"]) or {}
            info["transport"] = info["transport"] or (details.get("connectionProperties") or {}).get("transportType")
            info["bootedAt"] = find_boot_id(details)
        return info


def find_boot_id(obj):
    """A boot time or boot session id anywhere in `devicectl device info details` (none as of Xcode 27)."""
    skip = {"bootstate", "bootedfromsnapshot", "bootedsnapshotname"}
    stack = [obj]
    while stack:
        o = stack.pop()
        if isinstance(o, dict):
            for k, v in o.items():
                if isinstance(v, (dict, list)):
                    stack.append(v)
                elif "boot" in k.lower() and k.lower() not in skip and v not in (None, ""):
                    return v
        elif isinstance(o, list):
            stack.extend(o)
    return None


# ---------------------------------------------------------------------------------------------- pull

def new_record(device_arg, now):
    return {"at": now, "ok": False, "error": None, "durationSec": None, "device": device_arg, "deviceID": None,
            "noop": False, "ingested": {"dictation": 0, "outcome": 0, "typing": 0, "keystrokes": 0, "audio": 0},
            "skipped": {"dictation": 0, "outcome": 0, "typing": 0, "keystrokes": 0}, "reasons": {}, "bytesCopied": 0,
            "xcodeRunning": None, "transport": None, "locked": None, "unlockedSinceBoot": None,
            "bootedAt": None, "unattended": False}


def pull(vault, dev, device_arg, now=None, clock=time.time):
    started = clock()
    # Expiry is judged when the records are read, after the copy (a long transfer can cross it),
    # unless a fixed time is given (tests).
    refresh = (lambda: max(now, clock())) if now is None else (lambda: now)
    now = started if now is None else now
    rec = new_record(device_arg, now)
    os.makedirs(vault.root, exist_ok=True)
    exclude_from_backup(vault.root)
    with flocked(vault.p(".lock")):
        try:
            with contextlib.suppress(Exception):
                rec.update(dev.probe())
            sweep_locked(vault, now)
            pull_locked(vault, dev, now, rec, refresh)
            rec["ok"] = True
        except Exception as e:  # recorded as spike evidence, then reported by the exit code
            rec["error"] = str(e) if isinstance(e, PullError) else f"{type(e).__name__}: {e}"
        finally:
            rec["durationSec"] = round(clock() - started, 3)
            append_lines(vault.p("pulls.jsonl"), [dump_line(rec)])
    return rec


def pull_locked(vault, dev, now, rec, refresh=None):
    staging = ensure_dir(vault.root, STAGING_DIR)
    for leftover in os.listdir(staging):
        remove_path(os.path.join(staging, leftover))
    stage = tempfile.mkdtemp(dir=staging)
    try:
        src = os.path.join(stage, "Training")
        if not dev.copy_from(PHONE_DIR, src):
            rec["noop"] = True
            return
        if not is_dir(src):
            raise PullError("the copied Training folder is not a directory")
        if refresh is not None:
            now = refresh()
        rec["bytesCopied"] = tree_size(src)
        raw_device = read_bytes(os.path.join(src, "device.json"))
        device = read_json(os.path.join(src, "device.json"))
        if not (device and device.get("schema") == "afterword.training.device" and is_uuid(device.get("deviceID"))
                and is_int(device.get("generation")) and device["generation"] >= 0):
            raise PullError("the phone's device.json is missing or invalid")
        dev_id, gen_now = device["deviceID"], device["generation"]
        rec["deviceID"] = dev_id
        floor, _ = vault.floor(now, device.get("retentionDays"))
        tombs = parse_tombstones(read_bytes(os.path.join(src, "tombstones.jsonl")))
        dev_dir = ensure_dir(vault.root, "devices", dev_id)
        with flocked(os.path.join(dev_dir, ".lock")):
            known = (read_json(os.path.join(dev_dir, "device.json")) or {}).get("generation")
            if is_int(known) and known > gen_now:  # fail closed: older-generation records could come back
                raise PullError(f"the phone's generation went backwards ({known} -> {gen_now}); not ingesting")
            purge_device(vault, dev_dir, dev_id, gen_now, tombs, now)
            audio_ids = ingest(vault, src, dev_dir, dev_id, gen_now, tombs, floor, now, rec)
            atomic_write(os.path.join(dev_dir, "device.json"), raw_device)
            ret, _, pb = vault.settings()
            receipt = {"schema": "afterword.training.receipt", "v": 1, "collectedAt": now, "deviceID": dev_id,
                       "generation": gen_now, "audioIDs": audio_ids, "studioRetentionDays": ret,
                       "purgeBefore": pb, "collectorName": hub_name(), "collectorID": vault.local_device_id()}
            receipt_path = os.path.join(dev_dir, "collected.json")
            atomic_write(receipt_path, json.dumps(receipt, sort_keys=True).encode("utf-8"))
        dev.copy_to(receipt_path, PHONE_DIR + "/collected.json")
        sweep_locked(vault, now)
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def purge_device(vault, dev_dir, dev_id, gen_now, tombs, now):
    tomb_ids = {t["id"] for t in tombs if "id" in t}
    alls = [t for t in tombs if t.get("all")]
    gens = store_generations(dev_dir)

    def decide(kind, o, dropped):
        rid = o.get("id")
        if rid in tomb_ids or (kind == "outcome" and rid in dropped):
            return "purge"
        gen = gens.get(rid) if kind == "outcome" else o.get("generation")
        if not is_int(gen):
            return "drop"
        return "purge" if generation_dropped(gen, o.get("capturedAt"), gen_now, alls) else None

    _, purged = vault.ledger()
    lines, kinds = [], {}
    for kind, rid, why in rewrite_records(dev_dir, decide):
        if why == "purge":
            kinds.setdefault(rid, kind)
    for _, _, day in list_days(dev_dir):  # audio copied by a pull cut short before its record
        remove_files_for(day, tomb_ids)
    for rid in tomb_ids:
        kinds.setdefault(rid, "dictation")  # a later stale copy must be refused even if it never got here
    for rid, kind in sorted(kinds.items()):
        if (dev_id, rid) not in purged:
            lines.append(dump_line({"deviceID": dev_id, "kind": kind, "id": rid, "purgedAt": now}))
    if lines:
        append_lines(vault.p("ledger.jsonl"), lines)


def ingest(vault, src, dev_dir, dev_id, gen_now, tombs, floor, now, rec):
    ingested, purged = vault.ledger()
    tomb_ids = {t["id"] for t in tombs if "id" in t}
    alls = [t for t in tombs if t.get("all")]
    gens = store_generations(dev_dir)
    seen, appends, ledger_lines, candidates = {}, {}, [], []

    def note(reason):
        rec["reasons"][reason] = rec["reasons"].get(reason, 0) + 1

    for kind, fname in KINDS:
        for _, _, day in list_days(src):
            for raw, o, term in jsonl(read_bytes(os.path.join(day, fname))):
                reason = "unterminated" if not term else None if valid_record(kind, o, now) else "invalid"
                if reason is None:
                    rid, at = o["id"], float(o["capturedAt"])
                    staged_wav = os.path.join(day, "audio", f"{rid}.wav")
                    if kind == "dictation" and is_file(staged_wav):
                        candidates.append((rid, at, staged_wav))
                    sha = hashlib.sha256(raw).hexdigest()
                    # A dictation can gain a newer outcome line, so outcomes dedupe by content.
                    key = (dev_id, kind, rid, sha) if kind == "outcome" else (dev_id, kind, rid)
                    gen = gens.get(rid) if kind == "outcome" else o["generation"]
                    if at <= floor:
                        reason = "expired"
                    elif rid in tomb_ids or (dev_id, rid) in purged:
                        reason = "purged"
                    elif gen is None:
                        reason = "orphan"  # its dictation isn't in the vault (yet)
                    elif generation_dropped(gen, at, gen_now, alls):
                        reason = "generation"
                    elif key in ingested:
                        reason = "duplicate"
                    audio = None
                    if reason is None and kind == "dictation" and o.get("audioFile") is not None:
                        if o["audioFile"] != f"audio/{rid}.wav":
                            note("audioRejected")
                        elif not is_file(staged_wav):
                            if now - at < AUDIO_PENDING_GRACE:
                                reason = "audioPending"  # copied mid-write; retried next pull, not ledgered
                            else:
                                note("audioMissing")
                        else:
                            state = wav_state(staged_wav)
                            if state == "ok":
                                audio = staged_wav
                            elif state == "partial" and now - at < AUDIO_PENDING_GRACE:
                                reason = "audioPending"  # retried next pull; not ledgered
                            else:
                                note("audioBad")
                if reason:
                    note(reason)
                    if kind in rec["skipped"]:
                        rec["skipped"][kind] += 1
                    continue
                vday = ensure_dir(dev_dir, utc_day(at))
                if audio:
                    copy_file(audio, ensure_dir(vday, "audio"), f"{rid}.wav")
                    rec["ingested"]["audio"] += 1
                path = os.path.join(vday, fname)
                if path not in seen:
                    seen[path] = {r for r, _, t in jsonl(read_bytes(path)) if t}
                if raw not in seen[path]:  # already there after a crash between data and ledger writes
                    appends.setdefault(path, []).append(raw)
                    seen[path].add(raw)
                ingested.add(key)
                if kind == "dictation":
                    gens[rid] = gen
                ledger_lines.append(dump_line({"deviceID": dev_id, "kind": kind, "id": rid, "sha256": sha,
                                               "capturedAt": at, "ingestedAt": now}))
                rec["ingested"][kind] += 1
    for path, lines in appends.items():
        append_lines(path, lines)
    if ledger_lines:
        append_lines(vault.p("ledger.jsonl"), ledger_lines)
    safe = set()
    for rid, at, staged in candidates:
        kept = os.path.join(dev_dir, utc_day(at), "audio", f"{rid}.wav")
        if gens.get(rid) == gen_now and is_file(kept) and os.lstat(kept).st_size == os.lstat(staged).st_size:
            safe.add(rid)
    return sorted(safe)


def copy_file(src, dst_dir, name):
    fd, tmp = tempfile.mkstemp(dir=dst_dir, prefix=".tmp-")
    try:
        with os.fdopen(fd, "wb") as out, open(src, "rb") as inp:
            shutil.copyfileobj(inp, out)
            out.flush()
            os.fsync(out.fileno())
        os.replace(tmp, os.path.join(dst_dir, name))
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    fsync_dir(dst_dir)


# ---------------------------------------------------------------------------------------------- sweep

def device_floor(vault, dev_dir, now):
    """(threshold, device.json) for a device folder, as the Mac's TrainingStore applies it: the shortest of the vault's
    window, the device's, and the one the Studio last told the phone (collected.json), and the latest purge."""
    device = read_json(os.path.join(dev_dir, "device.json")) or {}
    receipt = read_json(os.path.join(dev_dir, "collected.json")) or {}
    days = [d for d in (device.get("retentionDays"), receipt.get("studioRetentionDays")) if is_num(d) and d > 0]
    floor, _ = vault.floor(now, min(days) if days else None)
    if is_num(receipt.get("purgeBefore")):
        floor = max(floor, receipt["purgeBefore"])
    return floor, device


def sweep(vault, now=None):
    now = time.time() if now is None else now
    os.makedirs(vault.root, exist_ok=True)
    exclude_from_backup(vault.root)
    with flocked(vault.p(".lock")):
        sweep_locked(vault, now)


def sweep_locked(vault, now):
    _, cap, _ = vault.settings()
    # No pull is running (the vault lock is held), so anything in `.staging` is a leftover. A handoff receives into
    # `.handoff` without the lock, so only entries older than any upload can take go.
    staging, handoff = vault.p(STAGING_DIR), vault.p(HANDOFF_DIR)
    for name in os.listdir(staging) if is_dir(staging) else []:
        remove_path(os.path.join(staging, name))
    for name in os.listdir(handoff) if is_dir(handoff) else []:
        path = os.path.join(handoff, name)
        with contextlib.suppress(OSError):
            if now - os.lstat(path).st_mtime > HANDOFF_STALE:
                remove_path(path)
    vault_floor, _ = vault.floor(now)
    floors = {}
    devroot = vault.p("devices")
    if is_dir(devroot):
        for name in sorted(os.listdir(devroot)):
            dev_dir = os.path.join(devroot, name)
            if not (is_uuid(name) and is_dir(dev_dir)):
                continue
            floor, _ = device_floor(vault, dev_dir, now)
            floors[name] = floor
            with flocked(os.path.join(dev_dir, ".lock")):
                for _, start, path in list_days(dev_dir):
                    if start + DAY <= floor:
                        shutil.rmtree(path)
                rewrite_records(dev_dir, lambda kind, o, dropped, floor=floor: "drop" if (
                    not is_num(o.get("capturedAt")) or o["capturedAt"] <= floor
                    or (kind == "outcome" and o.get("id") in dropped)) else None)
                for _, _, day in list_days(dev_dir):
                    remove_orphan_audio(day)

    def keep_ledger(o):
        if is_num(o.get("purgedAt")):
            return o["purgedAt"] > now - KEEP_PURGED
        return is_num(o.get("capturedAt")) and o["capturedAt"] > floors.get(o.get("deviceID"), vault_floor)

    filter_jsonl(vault.p("ledger.jsonl"), keep_ledger)
    filter_jsonl(vault.p("pulls.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    filter_jsonl(vault.p("nightly.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    sweep_reports(vault, now, vault_floor)

    fixtures_path = vault.p("fixtures", "fixtures.json")
    with flocked(vault.p(FIXTURES_LOCK)):
        fx = read_json(fixtures_path)
        if fx is not None and isinstance(fx.get("fixtures"), list) and len(fx["fixtures"]) > cap:
            items = [f for f in fx["fixtures"] if isinstance(f, dict)]
            items.sort(key=lambda f: f.get("approvedAt") if is_num(f.get("approvedAt")) else -math.inf, reverse=True)
            fx["fixtures"] = items[:cap]
            atomic_write(fixtures_path, json.dumps(fx, sort_keys=True).encode("utf-8"))


def live_source_keys(vault, now):
    """`kind/deviceID/id` of every dictation and typing record still kept (current generation, inside
    its window): what a report may quote."""
    keys = set()
    devroot = vault.p("devices")
    for name in sorted(os.listdir(devroot)) if is_dir(devroot) else []:
        dev_dir = os.path.join(devroot, name)
        if not (is_uuid(name) and is_dir(dev_dir)):
            continue
        floor, device = device_floor(vault, dev_dir, now)
        gen = device.get("generation") if is_int(device.get("generation")) else None
        for _, _, day in list_days(dev_dir):
            for kind, fname in (("dictation", "dictations.jsonl"), ("typing", "typing.jsonl")):
                for _, o, term in jsonl(read_bytes(os.path.join(day, fname))):
                    if (term and o and is_uuid(o.get("id")) and is_num(o.get("capturedAt")) and o["capturedAt"] > floor
                            and (gen is None or o.get("generation") == gen)):
                        keys.add(f"{kind}/{name}/{o['id']}")
    return keys


def sweep_reports(vault, now, floor):
    """A report (`<stem>.json` manifest + `<stem>.md`) quotes dictations, so it goes when it expires, when
    anything it quotes is no longer kept, when it is older than the window, or when its manifest is missing.
    `trends.jsonl` holds counts only and stays; anything else goes once older than the window."""
    reports = vault.p("reports")
    if not is_dir(reports):
        return
    live = None
    for name in sorted(os.listdir(reports)):
        path = os.path.join(reports, name)
        if name == TRENDS and is_file(path):
            continue
        stem, ext = os.path.splitext(name)
        if ext not in (".json", ".md") or not is_file(path):
            with contextlib.suppress(OSError):
                if os.lstat(path).st_mtime <= floor:
                    remove_path(path)
            continue
        m = read_json(os.path.join(reports, stem + ".json"))
        keep = False
        if well_formed_report(m):
            if live is None:
                live = live_source_keys(vault, now)
            keep = report_live(m, now, floor, live)
        if not keep:
            remove_path(path)


def well_formed_report(m):
    return bool(m and m.get("schema") == REPORT_SCHEMA and is_num(m.get("generatedAt")) and isinstance(m.get("sources"), list))


def report_live(m, now, floor, live):
    """Whether a report manifest may still be read: not expired, inside the window, quoting only what is kept."""
    expires = m.get("expiresAt")
    return ((expires is None or (is_num(expires) and expires > now)) and m["generatedAt"] > floor
            and all(isinstance(r, dict) and f"{r.get('kind', 'dictation')}/{r.get('deviceID')}/{r.get('id')}"
                    in live for r in m["sources"]))


def filter_jsonl(path, keep):
    if not is_file(path):
        return
    lines = jsonl(read_bytes(path))
    kept = [raw for raw, o, term in lines if term and o and keep(o)]
    if len(kept) != len(lines):
        rewrite_lines(path, kept)


# ---------------------------------------------------------------------------------------------- nightly & test cases

def app_binary(app=None):
    """The Afterword Mac app's executable (a personal build: `--training-nightly` is compiled out of others)."""
    path = os.path.expanduser(app or os.environ.get("AFTERWORD_APP") or DEFAULT_APP)
    if path.endswith(".app"):
        path = os.path.join(path, "Contents", "MacOS", "Afterword-Mac")
    return path


def g2_corpus(repo=None):
    """The G2 bench corpus next to this script (an installed agent's copy) or in the repo."""
    here = os.path.dirname(os.path.abspath(__file__))
    repo = repo or os.path.dirname(here)
    for path in (os.path.join(here, G2_CORPUS), os.path.join(repo, "scripts", G2_CORPUS)):
        if is_file(path):
            return path
    return None


def last_json_line(text):
    for line in reversed((text or "").strip().splitlines()):
        with contextlib.suppress(ValueError):
            obj = json.loads(line)
            if isinstance(obj, dict):
                return obj
    return None


def nightly(vault, devices, group, app=None, weekly=None, retranscribe=True, max_clips=None, now=None,
            clock=time.time, run=subprocess.run, make_device=None, corpus=None, out=sys.stdout):
    """Pulls each phone, then runs the app's analysis (re-transcribe, attribute, propose, report). One line
    per run in nightly.jsonl: counts only."""
    started = clock() if now is None else now
    rec = {"at": started, "ok": False, "error": None, "pulls": [], "unattended": os.environ.get("XPC_SERVICE_NAME") == NIGHTLY_LABEL}
    make_device = make_device or (lambda d: Devicectl(d, group))
    for device in devices:
        r = pull(vault, make_device(device), device, now=now, clock=clock)
        rec["pulls"].append({"device": device, "ok": r["ok"], "noop": r.get("noop"), "error": r.get("error"),
                             "ingested": r.get("ingested")})
    if weekly is None:  # the weekly report on Sundays (local time)
        weekly = datetime.datetime.fromtimestamp(started).weekday() == 6
    binary = app_binary(app)
    corpus = corpus if corpus is not None else g2_corpus()
    cmd = [binary, "--training-nightly", "--vault", vault.root]
    cmd += ["--weekly"] if weekly else []
    cmd += ["--g2-corpus", corpus] if corpus else []
    cmd += [] if retranscribe else ["--no-retranscribe"]
    cmd += ["--max-clips", str(int(max_clips))] if max_clips is not None else []
    rec["weekly"] = bool(weekly)
    if not os.access(binary, os.X_OK):
        rec["error"] = f"no Afterword app at {binary} (install a personal build, or pass --app)"
    else:
        os.makedirs(vault.root, exist_ok=True)
        try:
            p = run(cmd, capture_output=True, text=True, timeout=NIGHTLY_TIMEOUT)
            result = last_json_line(p.stdout)
            if p.returncode != 0 or not result or result.get("ok") is not True:
                tail = (p.stderr or p.stdout or "").strip().splitlines()[-1:] or ["no output"]
                rec["error"] = f"the app's analysis failed (exit {p.returncode}): {tail[0][:300]}"
            else:
                rec["ok"] = True
                for key in ("dictations", "typing", "transcribed", "failed", "skipped", "waiting", "candidates", "noop"):
                    if key in result:
                        rec[key] = result[key]
                rec["reports"] = [os.path.basename(r) for r in result.get("reports") or [] if isinstance(r, str)]
                rec["notes"] = [n for n in result.get("notes") or [] if isinstance(n, str)]
        except (OSError, subprocess.SubprocessError) as e:
            rec["error"] = f"{type(e).__name__}: {e}"
    rec["durationSec"] = round(clock() - started, 3) if now is None else 0.0
    if is_dir(vault.root):
        append_lines(vault.p("nightly.jsonl"), [dump_line(rec)])
    return rec


def latest_report(vault, kind="daily", now=None):
    """The newest report of `kind` that may still be read (checked against what is kept now, whether or not a
    sweep has run since), or None."""
    now = time.time() if now is None else now
    reports = vault.p("reports")
    names = sorted(n for n in os.listdir(reports) if n.startswith(kind + "-") and n.endswith(".md")) if is_dir(reports) else []
    floor, live = None, None
    for name in reversed(names):
        m = read_json(os.path.join(reports, name[:-3] + ".json"))
        if not well_formed_report(m):
            continue
        if live is None:
            floor, _ = vault.floor(now)
            live = live_source_keys(vault, now)
        if report_live(m, now, floor, live):
            return os.path.join(reports, name)
    return None


def kept_dictations(vault, now):
    """[(deviceID, record, latest outcome or None)] still kept and inside their window, newest first."""
    out = []
    devroot = vault.p("devices")
    for name in sorted(os.listdir(devroot)) if is_dir(devroot) else []:
        dev_dir = os.path.join(devroot, name)
        if not (is_uuid(name) and is_dir(dev_dir)):
            continue
        floor, device = device_floor(vault, dev_dir, now)
        gen = device.get("generation") if is_int(device.get("generation")) else None
        for _, _, day in list_days(dev_dir):
            outcomes = {}
            for _, o, term in jsonl(read_bytes(os.path.join(day, "outcomes.jsonl"))):
                if term and o and is_uuid(o.get("id")) and is_num(o.get("observedAt")):
                    if o["id"] not in outcomes or o["observedAt"] >= outcomes[o["id"]]["observedAt"]:
                        outcomes[o["id"]] = o
            for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))):
                if (term and o and valid_record("dictation", o, now) and o["capturedAt"] > floor
                        and (gen is None or o.get("generation") == gen)):
                    out.append((name, o, outcomes.get(o["id"])))
    out.sort(key=lambda t: t[1]["capturedAt"], reverse=True)
    return out


def produced(o):
    for key in ("insertedText", "cleanedText", "formattedText", "rawText"):
        if isinstance(o.get(key), str):
            return o[key]
    return ""


def expected_text(o, outcome):
    if outcome and outcome.get("outcome") == "edited" and isinstance(outcome.get("finalText"), str):
        return outcome["finalText"]
    if outcome and outcome.get("outcome") == "unchanged":
        return produced(o)
    return None


def cases(vault, days=None, include_unknown=False, now=None, out=sys.stdout):
    """Lists dictations that can become test cases: edited (what you changed it to) and kept as typed."""
    now = time.time() if now is None else now
    shown = 0
    for dev, o, outcome in kept_dictations(vault, now):
        if days is not None and o["capturedAt"] <= now - days * DAY:
            continue
        expected = expected_text(o, outcome)
        if expected is None and not include_unknown:
            continue
        kind = (outcome or {}).get("outcome", "unknown")
        print(f"{o['id']}  {utc_iso(o['capturedAt'])}  {o.get('source', '?')}  {kind}", file=out)
        print(f"    went in:   {produced(o)}", file=out)
        if expected is not None and expected != produced(o):
            print(f"    should be: {expected}", file=out)
        shown += 1
    if not shown:
        print("No dictations to promote (edited or kept as typed) inside the window.", file=out)
    return shown


def load_fixtures(vault):
    fx = read_json(vault.p("fixtures", "fixtures.json")) or {}
    return [f for f in fx.get("fixtures") or [] if isinstance(f, dict) and isinstance(f.get("id"), str)]


def save_fixtures(vault, items):
    path = vault.p("fixtures", "fixtures.json")
    if not items:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)
        return
    ensure_dir(vault.root, "fixtures")
    data = {"schema": "afterword.training.fixtures", "v": 1, "fixtures": items}
    atomic_write(path, json.dumps(data, sort_keys=True).encode("utf-8"))


def promote(vault, rid, expected=None, note=None, now=None):
    """Approves one kept dictation as a text-only test case (never its audio): what went in and what it should
    have been (`expected`, else your edit, else the text you kept). Keeps the newest under the cap. Returns the
    fixture."""
    if not is_uuid(rid):
        raise PullError(f"not a dictation id: {rid}")
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")):
        now = time.time() if now is None else now  # read once the lock is held: a wait can't outlast an expiry
        _, cap, _ = vault.settings()
        if cap <= 0:
            raise PullError("Approved Test Cases is set to 0 in the Mac's Settings › Dictation › Training")
        match = next(((d, o, oc) for d, o, oc in kept_dictations(vault, now) if o["id"].upper() == rid.upper()), None)
        if match is None:
            raise PullError(f"{rid} isn't kept in the vault (forgotten, expired, or not pulled yet)")
        _, o, outcome = match
        expected = expected if expected is not None else expected_text(o, outcome)
        if not expected:
            raise PullError(f"{rid} has no edit or kept text to go by: pass --expected TEXT")
        fixture = {"id": o["id"], "approvedAt": now, "source": str(o.get("source") or "?"),
                   "rawText": str(o.get("rawText") or ""), "producedText": produced(o), "expectedText": expected}
        if isinstance(o.get("style"), str):
            fixture["style"] = o["style"]
        if note:
            fixture["note"] = note
        with flocked(vault.p(FIXTURES_LOCK)):
            _, cap, _ = vault.settings()
            if cap <= 0:
                raise PullError("Approved Test Cases is set to 0 in the Mac's Settings › Dictation › Training")
            items = [f for f in load_fixtures(vault) if f["id"] != fixture["id"]] + [fixture]
            items.sort(key=lambda f: f.get("approvedAt") if is_num(f.get("approvedAt")) else -math.inf, reverse=True)
            save_fixtures(vault, items[:cap])
    return fixture


def remove_fixture(vault, fid):
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")), flocked(vault.p(FIXTURES_LOCK)):
        items = load_fixtures(vault)
        kept = [f for f in items if f["id"].upper() != fid.upper()]
        save_fixtures(vault, kept)
    return len(items) - len(kept)


# ---------------------------------------------------------------------------------------------- status

def qualifies(p):
    """A success that counts toward the spike: a real collection (the phone's folder was there and
    read), unattended (launchd), Xcode closed, over the network."""
    return (p.get("ok") is True and p.get("noop") is not True and is_uuid(p.get("deviceID"))
            and p.get("unattended") is True and p.get("xcodeRunning") is False
            and p.get("transport") not in (None, "wired"))


def spike(pulls, days, now):
    pulls = sorted((p for p in pulls if is_num(p.get("at"))), key=lambda p: p["at"])
    window = [utc_day(now - i * DAY) for i in range(days - 1, -1, -1)]
    rows = {d: {"attempts": 0, "ok": 0, "xcodeClosed": 0, "network": 0, "locked": 0, "qualifying": 0}
            for d in window}
    reboots, last_boot, pre_unlock = [], None, False
    for p in pulls:
        d, ok = utc_day(p["at"]), p.get("ok") is True
        r = rows.get(d)
        if r:
            r["attempts"] += 1
            if ok:
                r["ok"] += 1
                r["xcodeClosed"] += p.get("xcodeRunning") is False
                r["network"] += p.get("transport") not in (None, "wired")
                r["locked"] += p.get("locked") is True
                r["qualifying"] += qualifies(p)
        if p.get("unlockedSinceBoot") is False:
            pre_unlock = True  # seen before its first unlock: the phone rebooted
            continue
        if ok:
            boot = p.get("bootedAt")
            changed = boot is not None and last_boot is not None and boot != last_boot
            if changed or pre_unlock:
                reboots.append({"at": p["at"], "from": last_boot, "to": boot, "inWindow": d in rows,
                                "qualifying": qualifies(p), "via": "bootedAt" if changed else "unlockedSinceBoot"})
            last_boot = boot if boot is not None else last_boot
            pre_unlock = False
    missing = [d for d in window if rows[d]["qualifying"] == 0]
    locked_ok = any(qualifies(p) and p.get("locked") is True and utc_day(p["at"]) in rows for p in pulls)
    reboot_ok = any(e["inWindow"] and e["qualifying"] for e in reboots)
    first = utc_day(pulls[0]["at"]) if pulls else None
    failed_days = [d for d in missing if first is not None and first <= d < window[-1]]
    reasons = []
    if failed_days:
        reasons.append("no qualifying pull on " + ", ".join(failed_days))
    if first is None or first > window[0]:
        reasons.append(f"fewer than {days} days of pulls")
    elif missing and not failed_days:
        reasons.append("no qualifying pull yet today")
    if not locked_ok:
        reasons.append("no qualifying pull while locked")
    if not reboot_ok:
        reasons.append("no qualifying pull after a reboot")
    verdict = "PASS" if not reasons else "FAIL" if failed_days else "INCOMPLETE"
    return {"window": window, "rows": rows, "reboots": reboots, "verdict": verdict, "reasons": reasons}


def status(vault, days, now=None, out=sys.stdout):
    """Prints the spike for each phone pulled (by --device; Mac handoffs aren't the spike) and returns the best
    verdict."""
    now = time.time() if now is None else now
    pulls = [o for _, o, term in jsonl(read_bytes(vault.p("pulls.jsonl"))) if term and o]
    by_device = {}
    for p in pulls:
        if not str(p.get("device") or "").startswith("mac:"):
            by_device.setdefault(str(p.get("device") or "?"), []).append(p)
    cols = ["attempts", "ok", "xcodeClosed", "network", "locked", "qualifying"]
    results = {}
    for name in sorted(by_device) or ["(none)"]:
        s = results[name] = spike(by_device.get(name, []), days, now)
        print(f"Pulls from {name}, last {days} UTC days ({vault.root}):", file=out)
        print("  day         " + "  ".join(f"{c:>11}" for c in cols), file=out)
        for d in s["window"]:
            print(f"  {d}  " + "  ".join(f"{s['rows'][d][c]:>11}" for c in cols), file=out)
        print("  qualifying = collected (not a no-op) + unattended (launchd) + Xcode closed + network (not wired)",
              file=out)
        for e in s["reboots"]:
            print(f"  reboot covered at {utc_iso(e['at'])} via {e['via']} ({e['from']} -> {e['to']})"
                  f"{'' if e['qualifying'] else ' [not a qualifying pull]'}", file=out)
        if not s["reboots"]:
            print("  no reboot seen between successful pulls", file=out)
        print(f"Spike ({name}): {s['verdict']}" + (f" ({'; '.join(s['reasons'])})" if s["reasons"] else ""),
              file=out)
    order = {"PASS": 0, "INCOMPLETE": 1, "FAIL": 2}
    verdict = min((r["verdict"] for r in results.values()), key=order.get)
    print(f"Spike: {verdict}", file=out)
    devroot = vault.p("devices")
    local = vault.local_device_id()
    print("Devices:", file=out)
    for name in sorted(os.listdir(devroot)) if is_dir(devroot) else []:
        if is_uuid(name) and is_dir(os.path.join(devroot, name)):
            dj = read_json(os.path.join(devroot, name, "device.json")) or {}
            size = tree_size(os.path.join(devroot, name)) / 1e6
            receipt = read_json(os.path.join(devroot, name, "collected.json")) or {}
            when = ("this Mac" if name == local else "last collected " + (
                utc_iso(receipt["collectedAt"]) if is_num(receipt.get("collectedAt")) else "never"))
            print(f"  {name}  {str(dj.get('name') or '?'):<16} {size:9.1f} MB  {when}", file=out)
    return {"verdict": verdict, "devices": results}


def utc_iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")


# ---------------------------------------------------------------------------------------------- hub: Mac handoffs

class TimedReader:
    """A read-only file object over a byte stream that fails when no byte comes for `idle` seconds, past a total
    `deadline`, or past `max_bytes`. A stream with no file descriptor (tests) is read directly."""

    def __init__(self, stream, idle, deadline, max_bytes, clock=time.monotonic):
        try:
            self.fd = stream.fileno()
        except (AttributeError, OSError, ValueError):
            self.fd = None
        self.stream, self.idle, self.max_bytes, self.clock = stream, idle, max_bytes, clock
        self.end, self.total = clock() + deadline, 0

    def read(self, n=-1):
        out = bytearray()
        while n is None or n < 0 or len(out) < n:
            want = 1 << 20 if n is None or n < 0 else min(n - len(out), 1 << 20)
            if self.fd is None:
                chunk = self.stream.read(want)
            else:
                left = self.end - self.clock()
                if left <= 0:
                    raise PullError("the upload took too long")
                if not select.select([self.fd], [], [], min(self.idle, left))[0]:
                    raise PullError("the upload took too long" if left <= self.idle else "the upload stalled")
                chunk = os.read(self.fd, want)
            if not chunk:
                break
            self.total += len(chunk)
            if self.total > self.max_bytes:
                raise PullError("the upload is too large")
            out += chunk
        return bytes(out)


def archive_parts(name):
    """A tar member's path components without `.`; refuses anything that could land outside the folder."""
    if not isinstance(name, str) or not name or "\0" in name or "\\" in name or name.startswith("/"):
        raise PullError("unsafe archive entry")
    parts = [p for p in name.split("/") if p not in ("", ".")]
    if ".." in parts or len(parts) > 3:
        raise PullError("unsafe archive entry")
    return parts


def allowed_entry(parts):
    """'file' or 'dir' for the store layout's names (device.json, tombstones.jsonl, <day>/{records,audio/<id>.wav});
    None for anything else, which is skipped (collected.json, derived/, .lock, .DS_Store, ...)."""
    if not parts:
        return None
    if len(parts) == 1:
        return "file" if parts[0] in STORE_FILES else "dir" if DAY_RE.match(parts[0]) else None
    if not DAY_RE.match(parts[0]):
        return None
    if len(parts) == 2:
        return "file" if parts[1] in DAY_FILES else "dir" if parts[1] == "audio" else None
    return "file" if parts[1] == "audio" and parts[2].endswith(".wav") and is_uuid(parts[2][:-4]) else None


def receive_upload(stream, dest, limits=None):
    """Writes the store layout from an uncompressed tar stream (`bsdtar -c -f - -C <store> .`) into `dest`, an
    empty folder. Any unsafe member (absolute, `..`, NUL or backslash, deeper than 3, a link, device or fifo)
    refuses the whole upload. Never uses tarfile's extraction."""
    lim = dict(HANDOFF_LIMITS, **(limits or {}))
    reader = TimedReader(stream, lim["idle"], lim["deadline"], lim["max_bytes"])
    count = 0
    try:
        with tarfile.open(fileobj=reader, mode="r|") as tf:
            for m in tf:
                count += 1
                if count > lim["max_members"]:
                    raise PullError("the upload has too many entries")
                parts = archive_parts(m.name)
                if m.isdir():
                    kind = "dir"
                elif m.isreg() and not m.issparse():
                    kind = "file"
                else:
                    raise PullError("unsafe archive entry")
                if allowed_entry(parts) != kind:
                    continue
                if kind == "dir":
                    ensure_dir(dest, *parts)
                    continue
                if m.size > lim["max_file"]:
                    raise PullError("a file in the upload is too large")
                parent = ensure_dir(dest, *parts[:-1])
                try:
                    fd = os.open(os.path.join(parent, parts[-1]), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                                 0o600)
                except FileExistsError:
                    raise PullError("duplicate archive entry")
                with os.fdopen(fd, "wb") as out:
                    src, copied = tf.extractfile(m), 0
                    while True:
                        chunk = src.read(1 << 20)
                        if not chunk:
                            break
                        copied += len(chunk)
                        out.write(chunk)
                    if copied != m.size:
                        raise PullError("the upload was cut short")
                    out.flush()
                    os.fsync(out.fileno())
            # tarfile ends quietly at end of input, even mid-archive (a dropped connection between two entries, or
            # inside a header). A whole archive has its end marker (two zero blocks) after the last entry.
            end = tf.offset
            while reader.read(1 << 16):
                pass
            if reader.total < end + 2 * tarfile.BLOCKSIZE:
                raise PullError("the upload was cut short")
    except tarfile.TarError:
        raise PullError("the upload is not a readable archive")


class Upload:
    """The transport for a Mac's handoff: its store, already received over SSH, filed by the same `pull` as a phone."""

    def __init__(self, folder):
        self.folder, self.receipt = folder, None

    def copy_from(self, rel, dest):
        os.rename(self.folder, dest)  # .handoff and .staging are both in the vault: one file system
        return True

    def copy_to(self, src, rel):
        self.receipt = read_bytes(src)  # answered in the same SSH connection; the Mac saves it

    def probe(self):
        return {"transport": "ssh", "unattended": False, "xcodeRunning": None}


def handoff(vault, stream, device=None, now=None, clock=time.time, limits=None):
    """Receives a Mac's store from `stream` (outside the vault lock), then files it with `pull`. (exit code, reply)."""
    os.makedirs(vault.root, exist_ok=True)
    exclude_from_backup(vault.root)
    tmp = tempfile.mkdtemp(dir=ensure_dir(vault.root, HANDOFF_DIR))
    try:
        src = os.path.join(tmp, "Training")
        os.mkdir(src, 0o700)
        receive_upload(stream, src, limits)
        dj = read_json(os.path.join(src, "device.json"))
        if not (dj and dj.get("schema") == "afterword.training.device" and is_uuid(dj.get("deviceID"))):
            raise PullError("the upload's device.json is missing or invalid")
        dev_id = dj["deviceID"]
        # Exactly, not case-insensitively: the ledger keys records by this string, so another spelling of the same
        # id would get past the hub's record of what it already ingested or purged.
        if device is not None and dev_id != device:
            raise PullError("this key belongs to another Mac")
        local = vault.local_device_id()
        if local is not None and dev_id.lower() == local.lower():
            raise PullError("this is the hub's own capture; it is kept in place")
        upload = Upload(src)
        rec = pull(vault, upload, f"mac:{dev_id}", now=now, clock=clock)
        if not rec["ok"]:
            return 1, {"ok": False, "error": rec["error"]}
        receipt = None
        with contextlib.suppress(ValueError):
            receipt = json.loads((upload.receipt or b"").decode("utf-8"))
        if not isinstance(receipt, dict):
            raise PullError("no receipt was written")
        return 0, {"ok": True, "receipt": receipt, "ingested": rec["ingested"], "reasons": rec["reasons"]}
    except PullError as e:
        return 1, {"ok": False, "error": str(e)}
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def device_summary(vault, name, now, local):
    dev_dir = vault.p("devices", name)
    floor, dj = device_floor(vault, dev_dir, now)
    gen = dj.get("generation") if is_int(dj.get("generation")) else None
    counts = {"dictations": 0, "typing": 0, "keystrokes": 0, "audio": 0}
    for _, _, day in list_days(dev_dir):
        for kind, fname, key in (("dictation", "dictations.jsonl", "dictations"), ("typing", "typing.jsonl", "typing"),
                                 ("keystrokes", "keystrokes.jsonl", "keystrokes")):
            for _, o, term in jsonl(read_bytes(os.path.join(day, fname))):
                if (term and valid_record(kind, o, now) and o["capturedAt"] > floor
                        and (gen is None or o.get("generation") == gen)):
                    counts[key] += 1
                    if kind == "dictation" and is_file(os.path.join(day, "audio", f"{o['id']}.wav")):
                        counts["audio"] += 1
    is_local = local is not None and name.lower() == local.lower()
    receipt = None if is_local else read_json(os.path.join(dev_dir, "collected.json"))
    text = lambda v: v if isinstance(v, str) else None
    return {"deviceID": name, "name": text(dj.get("name")), "platform": text(dj.get("platform")),
            "generation": gen, "isLocal": is_local,
            "lastCollectedAt": receipt["collectedAt"] if receipt and is_num(receipt.get("collectedAt")) else None,
            **counts}


def report_payload(vault, kind, now):
    with contextlib.suppress(OSError):
        path = latest_report(vault, kind, now)
        m = read_json(path[:-3] + ".json") if path else None
        if m is not None:
            return {"report": m, "markdown": read_bytes(path).decode("utf-8", "replace")}
    return None


def hub_status(vault, now=None, hub=None):
    """What a Mac's Settings shows of the hub: read-only (no lock, no writes), no file paths and no audio."""
    now = time.time() if now is None else now
    ret, cap, pb = vault.settings()
    local = vault.local_device_id()
    devices, devroot = [], vault.p("devices")
    for name in sorted(os.listdir(devroot)) if is_dir(devroot) else []:
        if is_uuid(name) and is_dir(os.path.join(devroot, name)):
            with contextlib.suppress(OSError):  # a folder deleted or half-written under us is skipped
                devices.append(device_summary(vault, name, now, local))
    found = []
    with contextlib.suppress(OSError):
        for dev, o, outcome in kept_dictations(vault, now):
            expected = expected_text(o, outcome)
            if expected is not None:
                found.append({"id": o["id"], "deviceID": dev, "capturedAt": o["capturedAt"],
                              "source": str(o.get("source") or "?"), "outcome": (outcome or {}).get("outcome"),
                              "produced": produced(o), "expected": expected})
                if len(found) == 50:
                    break
    fixtures = []
    with contextlib.suppress(OSError):
        fixtures = load_fixtures(vault)
    fixtures.sort(key=lambda f: f.get("approvedAt") if is_num(f.get("approvedAt")) else -math.inf, reverse=True)
    shown = []
    for f in fixtures[:50]:
        item = {k: f.get(k) for k in ("id", "approvedAt", "source", "producedText", "expectedText")}
        if isinstance(f.get("note"), str):
            item["note"] = f["note"]
        shown.append(item)
    return {"ok": True,
            "hub": {"name": hub or hub_name(), "retentionDays": ret, "fixtureCap": cap, "purgeBefore": pb,
                    "fixtures": len(fixtures)},
            "devices": devices, "daily": report_payload(vault, "daily", now),
            "weekly": report_payload(vault, "weekly", now), "cases": found, "fixtures": shown}


def delete_store_in_place(dev_dir, now):
    """The hub's own capture, deleted like the Mac app's TrainingStore.deleteEverything: an `all` tombstone and a new
    generation first, then every day folder; device.json (on, off or paused) stays. False if it couldn't be done."""
    if not is_dir(dev_dir):
        return False
    with flocked(os.path.join(dev_dir, ".lock")):
        dj = read_json(os.path.join(dev_dir, "device.json"))
        if not (dj and is_int(dj.get("generation")) and dj["generation"] >= 0):
            return False
        try:
            append_lines(os.path.join(dev_dir, "tombstones.jsonl"), [dump_line(
                {"schema": "afterword.training.tombstone", "v": 1, "at": now, "all": True,
                 "generation": dj["generation"]})])
            dj["generation"] += 1
            dj["updatedAt"] = now
            atomic_write(os.path.join(dev_dir, "device.json"), json.dumps(dj, sort_keys=True).encode("utf-8"))
        except OSError:
            return False
        for _, _, day in list_days(dev_dir):
            remove_path(day)
    return True


def delete_hub(vault, now=None):
    """Delete Everything on the hub (the twin of the Mac app's TrainingVault.deleteEverything): refuse everything
    captured until now (written first: if it can't be, nothing is deleted), delete the hub's own capture in place, and
    every other device's folder, the test cases, the reports and any leftover copy. Returns purgeBefore."""
    now = time.time() if now is None else now
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")):
        with flocked(vault.p(FIXTURES_LOCK)):
            s = read_json(vault.p("settings.json"))
            if s is None:
                s = {"schema": "afterword.training.vault-settings", "v": 1, "retentionDays": 21, "fixtureCap": 500,
                     "purgeBefore": now, "updatedAt": now}
            else:
                s["purgeBefore"] = max(s["purgeBefore"] if is_num(s.get("purgeBefore")) else 0, now)
                s["updatedAt"] = now
            atomic_write(vault.p("settings.json"), json.dumps(s, sort_keys=True).encode("utf-8"))
        local = s.get("localDeviceID") if is_uuid(s.get("localDeviceID")) else None
        local_dir = vault.p("devices", local) if local else None
        if local_dir and not delete_store_in_place(local_dir, now) and is_dir(local_dir):
            # Couldn't do it in place (no tombstone could be written): everything but device.json goes, so the
            # owner's on, off or pause setting survives. Nothing uploads this store, and purgeBefore refuses it all.
            for name in os.listdir(local_dir):
                if name not in ("device.json", ".lock"):
                    remove_path(os.path.join(local_dir, name))
        devroot = vault.p("devices")
        for name in os.listdir(devroot) if is_dir(devroot) else []:
            if name != local:
                remove_path(os.path.join(devroot, name))
        with flocked(vault.p(FIXTURES_LOCK)):
            remove_path(vault.p("fixtures"))
        for folder in ("reports", STAGING_DIR, HANDOFF_DIR):
            remove_path(vault.p(folder))
    return s["purgeBefore"]


def content_free(e):
    if isinstance(e, PullError):
        return str(e)
    if isinstance(e, OSError) and e.strerror:
        return f"{type(e).__name__}: {e.strerror}"  # never the path
    return type(e).__name__


def serve(vault, request, stdin, out, device=None, now=None, hub=None, limits=None):
    """Answers one request from a Mac's restricted SSH key (`request` is the split SSH_ORIGINAL_COMMAND) with one
    JSON line on `out` (binary). Returns the exit code: 0 ok, 1 failed, 2 unknown request."""
    code, reply = 2, {"ok": False, "error": "unknown request"}
    verb, args = (request[0], list(request[1:])) if request else (None, [])
    try:
        if verb == "handoff" and not args:
            code, reply = handoff(vault, stdin, device=device, now=now, limits=limits)
        elif verb == "status" and not args:
            code, reply = 0, hub_status(vault, now=now, hub=hub)
        elif verb == "promote" and len(args) == 1:
            if not is_uuid(args[0]):
                code, reply = 1, {"ok": False, "error": "not a dictation id"}
            else:
                try:
                    code, reply = 0, {"ok": True, "fixture": promote(vault, args[0], now=now)}
                except PullError as e:
                    code, reply = 1, {"ok": False, "error": str(e)}
        elif verb == "delete-hub" and not args:
            code, reply = 0, {"ok": True, "purgeBefore": delete_hub(vault, now=now)}
    except Exception as e:  # one JSON line whatever happens, and never a record's text
        code, reply = 1, {"ok": False, "error": content_free(e)}
    out.write(dump_line(reply))
    out.flush()
    return code


def parse_training_key(text):
    """(base64, device id) from `ssh-ed25519 <base64> afterword-training:<device id>`."""
    lines = (text or "").strip().splitlines()
    parts = lines[0].split() if len(lines) == 1 else []
    bad = PullError("expected one line: ssh-ed25519 <key> afterword-training:<device id>")
    if len(parts) != 3 or parts[0] != "ssh-ed25519" or not PUBKEY_RE.match(parts[1]):
        raise bad
    if not (parts[2].startswith(TRAINING_KEY_COMMENT) and is_uuid(parts[2][len(TRAINING_KEY_COMMENT):])):
        raise bad
    try:
        blob = base64.b64decode(parts[1], validate=True)
    except ValueError:
        raise bad
    if not blob.startswith(struct.pack(">I", 11) + b"ssh-ed25519"):
        raise bad
    return parts[1], parts[2][len(TRAINING_KEY_COMMENT):]


def authorized_line(vault, dev_id, key):
    script = vault.p("bin", "training-pull.py")
    for path in (vault.root, script):
        if any(c in "'\"\\" or ord(c) < 32 or ord(c) == 127 for c in path):
            raise PullError("the vault's path can't be quoted safely in authorized_keys")
    return (f"command=\"/usr/bin/python3 -I '{script}' serve --vault '{vault.root}' --device {dev_id}\",restrict "
            f"ssh-ed25519 {key} {TRAINING_KEY_COMMENT}{dev_id}")


def merge_authorized_keys(data, line, dev_id, key):
    """authorized_keys with this Mac's line (any older line for its device id or its key removed), every other line
    kept byte for byte."""
    ours, out = f"{TRAINING_KEY_COMMENT}{dev_id}".lower(), []
    for raw in re.findall(rb"[^\n]*\n|[^\n]+\Z", data):
        try:
            m = AUTH_KEY_RE.match(raw.decode("utf-8").rstrip("\r\n"))
        except UnicodeDecodeError:
            m = None
        if m and ((m.group(3) or "").strip().lower() == ours or m.group(2) == key):
            continue
        out.append(raw)
    if out and not out[-1].endswith(b"\n"):
        out[-1] += b"\n"
    return b"".join(out) + line.encode("utf-8") + b"\n"


def authorize_mac(vault, text, authorized_keys=None, dry_run=False, out=sys.stdout, hub=None):
    """Lets a Mac's training key (one line on stdin) run only `serve` for its own device. Prints one JSON line;
    returns the exit code."""
    try:
        key, dev_id = parse_training_key(text)
        line = authorized_line(vault, dev_id, key)
        path = os.path.abspath(os.path.expanduser(authorized_keys or "~/.ssh/authorized_keys"))
        if dry_run:
            print(line, file=out)
        else:
            if _mode(path) is not None and not is_file(path):
                raise PullError("authorized_keys is not a regular file (a symlink?): add the line by hand")
            install_script(vault)
            parent = os.path.dirname(path)
            if not os.path.isdir(parent):
                os.makedirs(parent, 0o700)
                os.chmod(parent, 0o700)
            atomic_write(path, merge_authorized_keys(read_bytes(path), line, dev_id, key))
            os.chmod(path, 0o600)
        code, reply = 0, {"ok": True, "deviceID": dev_id, "hub": hub or hub_name()}
    except (PullError, OSError) as e:
        code, reply = 1, {"ok": False, "error": content_free(e)}
    print(json.dumps(reply, sort_keys=True), file=out, flush=True)
    return code


# ---------------------------------------------------------------------------------------------- agent & config

def resolve_app_group(arg, repo=None):
    if arg:
        return arg
    if os.environ.get("AFTERWORD_APP_GROUP"):
        return os.environ["AFTERWORD_APP_GROUP"]
    repo = repo or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    conf = {}
    for name in ("Signing.xcconfig", "Signing.local.xcconfig"):
        path = os.path.join(repo, "App", "Config", name)
        for line in read_bytes(path).decode("utf-8", "replace").splitlines():
            m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$", line.split("//", 1)[0])
            if m:
                conf[m.group(1)] = m.group(2)
    value = conf.get("AFTERWORD_APP_GROUP", "")
    for _ in range(10):
        value = re.sub(r"\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]", lambda m: conf.get(m.group(1), m.group(0)), value)
    if not value or "$" in value:
        raise SystemExit("Couldn't work out the App Group: pass --app-group or set AFTERWORD_APP_GROUP "
                         f"(no usable App/Config/Signing.xcconfig under {repo}).")
    return value


def agent_plan(vault, device, group, interval, home=None, nightly_at=None, app=None):
    """The hourly pull agent and, with `nightly_at` ("HH:MM", local time), the nightly analysis agent."""
    home = home or os.path.expanduser("~")
    script = vault.p("bin", "training-pull.py")
    log = vault.p("logs", "agent.log")
    plist = {"Label": LABEL, "ProgramArguments": ["/usr/bin/python3", "-I", script, "pull", "--device", device,
                                                  "--app-group", group, "--vault", vault.root],
             "StartInterval": int(interval), "RunAtLoad": True, "ProcessType": "Background",
             "StandardOutPath": log, "StandardErrorPath": log}
    plist_path = os.path.join(home, "Library", "LaunchAgents", f"{LABEL}.plist")
    domain = f"gui/{os.getuid()}"
    plan = {"script": script, "corpus": vault.p("bin", G2_CORPUS), "plist": plist, "plist_path": plist_path,
            "bootout": ["launchctl", "bootout", f"{domain}/{LABEL}"],
            "bootstrap": ["launchctl", "bootstrap", domain, plist_path], "nightly": None}
    if nightly_at is not None:
        hour, minute = parse_time(nightly_at)
        nlog = vault.p("logs", "nightly.log")
        npath = os.path.join(home, "Library", "LaunchAgents", f"{NIGHTLY_LABEL}.plist")
        plan["nightly"] = {
            "plist": {"Label": NIGHTLY_LABEL,
                      "ProgramArguments": ["/usr/bin/python3", "-I", script, "nightly", "--device", device,
                                           "--app-group", group, "--vault", vault.root, "--app", app_binary(app)],
                      "StartCalendarInterval": {"Hour": hour, "Minute": minute}, "ProcessType": "Background",
                      "StandardOutPath": nlog, "StandardErrorPath": nlog},
            "plist_path": npath,
            "bootout": ["launchctl", "bootout", f"{domain}/{NIGHTLY_LABEL}"],
            "bootstrap": ["launchctl", "bootstrap", domain, npath]}
    return plan


def parse_time(text):
    m = re.fullmatch(r"(\d{1,2}):(\d{2})", text or "")
    if not m or int(m.group(1)) > 23 or int(m.group(2)) > 59:
        raise SystemExit(f"--nightly-at needs a local time like 03:30, not {text!r}")
    return int(m.group(1)), int(m.group(2))


def install_script(vault):
    """Copies this tool (and the G2 corpus) to `<vault>/bin`, the stable path the agents and the SSH forced command
    run. Returns the script's path."""
    os.makedirs(vault.root, exist_ok=True)
    bindir = ensure_dir(vault.root, "bin")
    script, corpus = vault.p("bin", "training-pull.py"), g2_corpus()
    if os.path.realpath(os.path.abspath(__file__)) != os.path.realpath(script):
        copy_file(os.path.abspath(__file__), bindir, "training-pull.py")
        os.chmod(script, 0o755)
    if corpus and os.path.realpath(corpus) != os.path.realpath(vault.p("bin", G2_CORPUS)):
        copy_file(corpus, bindir, G2_CORPUS)
    return script


def install_agent(vault, device, group, interval, dry_run, out=sys.stdout, home=None, nightly_at=None, app=None):
    plan = agent_plan(vault, device, group, interval, home, nightly_at, app)
    agents = [plan] + ([plan["nightly"]] if plan["nightly"] else [])
    corpus = g2_corpus()
    if dry_run:
        print(f"# would copy {os.path.abspath(__file__)} -> {plan['script']}", file=out)
        if corpus:
            print(f"# would copy {corpus} -> {plan['corpus']}", file=out)
        if not plan["nightly"]:
            print(f"# would run: launchctl bootout gui/{os.getuid()}/{NIGHTLY_LABEL} and remove its plist, if installed",
                  file=out)
        for agent in agents:
            print(f"# would write {agent['plist_path']}:\n{plistlib.dumps(agent['plist']).decode()}", file=out)
            print("# would run: " + " ".join(agent["bootout"]) + " (failure ignored)", file=out)
            print("# would run: " + " ".join(agent["bootstrap"]), file=out)
        return plan
    install_script(vault)
    ensure_dir(vault.root, "logs")
    os.makedirs(os.path.dirname(plan["plist_path"]), exist_ok=True)
    stale_nightly = None if plan["nightly"] else os.path.join(os.path.dirname(plan["plist_path"]), f"{NIGHTLY_LABEL}.plist")
    if stale_nightly and os.path.lexists(stale_nightly):  # installed before, without --no-nightly
        subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{NIGHTLY_LABEL}"], capture_output=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(stale_nightly)
        print(f"Removed {NIGHTLY_LABEL} (--no-nightly).", file=out)
    for agent in agents:
        atomic_write(agent["plist_path"], plistlib.dumps(agent["plist"]))
        subprocess.run(agent["bootout"], capture_output=True)
        r = subprocess.run(agent["bootstrap"], capture_output=True, text=True)
        if r.returncode != 0:
            raise SystemExit(f"launchctl bootstrap {agent['plist']['Label']} failed: {(r.stderr or r.stdout).strip()}")
    print(f"Installed {LABEL}: pulls {device} every {interval}s; log {plan['plist']['StandardOutPath']}", file=out)
    if plan["nightly"]:
        n = plan["nightly"]["plist"]
        print(f"Installed {NIGHTLY_LABEL}: pull + analysis daily at {nightly_at} with "
              f"{n['ProgramArguments'][-1]}; log {n['StandardOutPath']}", file=out)
    return plan


def uninstall_agent(dry_run, out=sys.stdout, home=None):
    plan = agent_plan(Vault(DEFAULT_VAULT), "-", "-", 3600, home, nightly_at="03:30")
    for agent in (plan, plan["nightly"]):
        if dry_run:
            print("# would run: " + " ".join(agent["bootout"]) + f"\n# would remove {agent['plist_path']}", file=out)
            continue
        subprocess.run(agent["bootout"], capture_output=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(agent["plist_path"])
    if not dry_run:
        print(f"Removed {LABEL} and {NIGHTLY_LABEL} (the vault is untouched).", file=out)


# ---------------------------------------------------------------------------------------------- self-test

NOW = 1765560000.0  # 2025-12-12 17:20 UTC
DEV = "11111111-2222-3333-4444-555555555555"


def uid(n):
    return f"00000000-0000-4000-8000-{n:012d}"


def make_wav(n=64):
    data = bytes(n)
    return b"RIFF" + struct.pack("<I", 36 + n) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, 16000,
                                                                           32000, 2, 16) + b"data" + struct.pack("<I", n) + data


class FakeDevice:
    def __init__(self, phone, info=None):
        self.phone, self.info, self.fail = phone, info or {}, None

    def copy_from(self, rel, dest):
        if self.fail:
            raise PullError(self.fail)
        src = os.path.join(self.phone, rel)
        if not os.path.isdir(src):
            return False
        shutil.copytree(src, dest)
        return True

    def copy_to(self, src, rel):
        shutil.copyfile(src, os.path.join(self.phone, rel))

    def probe(self):
        return dict(self.info)


class TrainingPullTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.vault = Vault(os.path.join(self.tmp.name, "vault"))
        self.phone = os.path.join(self.tmp.name, "phone")
        self.train = os.path.join(self.phone, PHONE_DIR)
        os.makedirs(self.train)
        self.dev = FakeDevice(self.phone)
        self.device(generation=1)

    def tearDown(self):
        self.tmp.cleanup()

    # phone fixtures
    def device(self, generation=1, retention=21):
        with open(os.path.join(self.train, "device.json"), "w") as f:
            json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": DEV, "platform": "ios",
                       "generation": generation, "retentionDays": retention}, f)

    def put(self, fname, obj, at, newline=True, day=None):
        d = os.path.join(self.train, day or utc_day(at))
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, fname), "ab") as f:
            f.write(json.dumps(obj).encode() + (b"\n" if newline else b""))

    def dictation(self, n, at, gen=1, wav=b"ok", audio_file=None, newline=True):
        rid = uid(n)
        af = audio_file or (f"audio/{rid}.wav" if wav is not None else None)
        self.put("dictations.jsonl", {"schema": "afterword.training.dictation", "v": 1, "id": rid,
                                      "capturedAt": at, "generation": gen, "rawText": f"secret {n}",
                                      "audioFile": af}, at, newline)
        if wav is not None:
            os.makedirs(os.path.join(self.train, utc_day(at), "audio"), exist_ok=True)
            with open(os.path.join(self.train, utc_day(at), "audio", f"{rid}.wav"), "wb") as f:
                f.write(make_wav() if wav == b"ok" else wav)
        return rid

    def outcome(self, n, at):
        self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n),
                                    "capturedAt": at, "outcome": "unchanged"}, at)

    def typing(self, n, at, gen=1):
        self.put("typing.jsonl", {"schema": "afterword.training.typing", "v": 1, "id": uid(n),
                                  "capturedAt": at, "generation": gen, "kind": "decision"}, at)

    def keystrokes(self, n, at, gen=1):
        self.put("keystrokes.jsonl", {"schema": "afterword.training.keystrokes", "v": 1, "id": uid(n),
                                      "capturedAt": at, "endedAt": at + 5, "generation": gen, "session": uid(90),
                                      "segment": 0, "endedBy": "return",
                                      "events": [{"kind": "touch", "phase": "began", "x": 10.5, "y": 20.25, "dt": 0}]}, at)

    def tomb(self, at, gen=1, n=None):
        body = {"id": uid(n)} if n is not None else {"all": True}
        with open(os.path.join(self.train, "tombstones.jsonl"), "a") as f:
            f.write(json.dumps({"schema": "afterword.training.tombstone", "v": 1, "at": at,
                                "generation": gen, **body}) + "\n")

    def settings(self, **kw):
        os.makedirs(self.vault.root, exist_ok=True)
        with open(self.vault.p("settings.json"), "w") as f:
            json.dump({"schema": "afterword.training.vault-settings", "v": 1, **kw}, f)

    def pull(self, now=NOW):
        rec = pull(self.vault, self.dev, "fake", now=now)
        self.assertTrue(rec["ok"], rec["error"])
        return rec

    def ids(self, fname="dictations.jsonl"):
        out = []
        for _, _, day in list_days(self.vault.p("devices", DEV)):
            out += [o["id"] for _, o, _ in jsonl(read_bytes(os.path.join(day, fname)))]
        return sorted(out)

    def receipt(self):
        return read_json(os.path.join(self.train, "collected.json"))

    # tests
    def test_retention_cutoff_and_min_of_studio_and_device(self):
        a, b = self.dictation(1, NOW - DAY), self.dictation(2, NOW - 25 * DAY)
        self.pull()
        self.assertEqual(self.ids(), [a])
        self.device(retention=7)
        c = self.dictation(3, NOW - 10 * DAY)
        rec = self.pull()
        self.assertNotIn(c, self.ids())
        self.assertGreaterEqual(rec["reasons"]["expired"], 2)
        self.device(retention=21)
        self.settings(retentionDays=7)
        self.pull()
        self.assertEqual(self.ids(), [a])
        self.assertEqual(self.receipt()["studioRetentionDays"], 7)
        self.assertNotIn(b, self.ids())

    def test_purge_before(self):
        self.settings(purgeBefore=NOW - DAY)
        old, new = self.dictation(1, NOW - 2 * DAY), self.dictation(2, NOW - 0.5 * DAY)
        self.pull()
        self.assertEqual(self.ids(), [new])
        self.assertEqual(self.receipt()["purgeBefore"], NOW - DAY)
        self.assertNotIn(old, self.receipt()["audioIDs"])

    def test_tombstone_by_id_and_no_resurrection(self):
        a, b = self.dictation(1, NOW - DAY), self.dictation(2, NOW - DAY)
        self.outcome(1, NOW - DAY)
        self.pull()
        day = self.vault.p("devices", DEV, utc_day(NOW - DAY))
        self.assertTrue(is_file(os.path.join(day, "audio", f"{a}.wav")))
        self.tomb(NOW - 100, n=1)
        self.pull()
        self.assertEqual(self.ids(), [b])
        self.assertEqual(self.ids("outcomes.jsonl"), [])
        self.assertFalse(is_file(os.path.join(day, "audio", f"{a}.wav")))
        ledger = read_bytes(self.vault.p("ledger.jsonl"))
        self.assertIn(b"purgedAt", ledger)
        self.assertNotIn(b"secret", ledger)
        os.unlink(os.path.join(self.train, "tombstones.jsonl"))  # the phone's stale copy is still there
        self.pull()
        self.assertEqual(self.ids(), [b])

    def test_generation_bump_and_all_tombstone(self):
        a = self.dictation(1, NOW - 2 * DAY, gen=1)
        self.outcome(1, NOW - 2 * DAY)
        self.typing(2, NOW - 2 * DAY, gen=1)
        self.pull()
        self.assertEqual(self.ids(), [a])
        self.device(generation=2)
        self.tomb(NOW - DAY, gen=2)
        b = self.dictation(3, NOW - 1.5 * DAY, gen=2)  # same generation, before the tombstone: forgotten
        c = self.dictation(4, NOW - 0.5 * DAY, gen=2)
        self.pull()
        self.assertEqual(self.ids(), [c])
        self.assertEqual(self.ids("outcomes.jsonl"), [])
        self.assertEqual(self.ids("typing.jsonl"), [])
        self.assertNotIn(b, self.receipt()["audioIDs"])
        self.assertEqual(self.receipt()["generation"], 2)
        self.device(generation=1)
        self.assertIn("backwards", pull(self.vault, self.dev, "fake", now=NOW)["error"])
        self.assertEqual(self.ids(), [c])

    def test_ledger_dedupe_across_pulls(self):
        self.dictation(1, NOW - DAY)
        self.outcome(1, NOW - DAY)
        self.typing(2, NOW - DAY)
        self.keystrokes(3, NOW - DAY)
        first = self.pull()
        second = self.pull()
        self.assertEqual(first["ingested"], {"dictation": 1, "outcome": 1, "typing": 1, "keystrokes": 1, "audio": 1})
        self.assertEqual(second["ingested"]["dictation"] + second["ingested"]["typing"] + second["ingested"]["keystrokes"], 0)
        self.assertEqual(second["reasons"]["duplicate"], 4)
        self.assertEqual(len(self.ids()), 1)

    def test_keystrokes_are_collected_expire_and_follow_delete_everything(self):
        self.keystrokes(1, NOW - DAY)
        self.keystrokes(2, NOW - 40 * DAY)  # past the 21-day window
        r = self.pull()
        self.assertEqual(r["ingested"]["keystrokes"], 1)
        self.assertEqual(r["reasons"].get("expired"), 1)
        self.assertEqual(self.ids("keystrokes.jsonl"), [uid(1)])
        kept = [o for _, o, t in jsonl(read_bytes(os.path.join(self.vault.p("devices", DEV), utc_day(NOW - DAY),
                                                                "keystrokes.jsonl"))) if t]
        self.assertEqual(kept[0]["events"][0]["x"], 10.5)
        self.tomb(NOW - 10, gen=1)
        self.device(generation=2)
        self.pull()
        self.assertEqual(self.ids("keystrokes.jsonl"), [])

    def test_truncated_wav_and_unterminated_lines(self):
        fresh = self.dictation(1, NOW - 60, wav=make_wav()[:30])
        stale = self.dictation(2, NOW - 2 * DAY, wav=make_wav()[:30])
        self.typing(3, NOW - 60)
        self.put("typing.jsonl", {"schema": "afterword.training.typing", "v": 1, "id": uid(4),
                                  "capturedAt": NOW - 60, "generation": 1}, NOW - 60, newline=False)
        rec = self.pull()
        self.assertEqual(self.ids(), [stale])
        self.assertEqual(self.ids("typing.jsonl"), [uid(3)])
        self.assertEqual(rec["reasons"]["audioPending"], 1)
        self.assertEqual(rec["reasons"]["unterminated"], 1)
        self.assertEqual(self.receipt()["audioIDs"], [])
        with open(os.path.join(self.train, utc_day(NOW - 60), "audio", f"{fresh}.wav"), "wb") as f:
            f.write(make_wav())
        with open(os.path.join(self.train, utc_day(NOW - 60), "typing.jsonl"), "ab") as f:
            f.write(b"\n")
        self.pull()
        self.assertEqual(self.ids(), sorted([fresh, stale]))
        self.assertEqual(self.receipt()["audioIDs"], [fresh])
        self.assertEqual(len(self.ids("typing.jsonl")), 2)

    def test_path_traversal_and_bad_ids(self):
        rid = self.dictation(1, NOW - DAY, audio_file="../../../../evil.wav")
        self.put("dictations.jsonl", {"schema": "afterword.training.dictation", "v": 1, "id": "../x",
                                      "capturedAt": NOW - DAY, "generation": 1}, NOW - DAY)
        rec = self.pull()
        self.assertEqual(self.ids(), [rid])
        self.assertEqual(rec["reasons"]["audioRejected"], 1)
        self.assertEqual(rec["reasons"]["invalid"], 1)
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "evil.wav")))
        self.assertEqual(self.receipt()["audioIDs"], [])

    def test_receipt_contents(self):
        a = self.dictation(1, NOW - DAY)
        self.dictation(2, NOW - DAY, wav=None)
        self.pull()
        r = self.receipt()
        self.assertEqual({k: r[k] for k in ("schema", "v", "deviceID", "generation", "audioIDs",
                                            "studioRetentionDays", "purgeBefore", "collectedAt", "collectorName",
                                            "collectorID")},
                         {"schema": "afterword.training.receipt", "v": 1, "deviceID": DEV, "generation": 1,
                          "audioIDs": [a], "studioRetentionDays": 21, "purgeBefore": None, "collectedAt": NOW,
                          "collectorName": hub_name(), "collectorID": None})
        self.assertTrue(is_file(self.vault.p("devices", DEV, "device.json")))
        self.assertEqual(os.listdir(self.vault.p(".staging")), [])

    def test_missing_folder_and_failure_are_logged(self):
        shutil.rmtree(self.train)
        rec = self.pull()
        self.assertTrue(rec["noop"])
        self.dev.fail = "boom"
        rec = pull(self.vault, self.dev, "fake", now=NOW)
        self.assertFalse(rec["ok"])
        lines = [o for _, o, _ in jsonl(read_bytes(self.vault.p("pulls.jsonl")))]
        self.assertEqual([p["ok"] for p in lines], [True, False])
        self.assertEqual(lines[1]["error"], "boom")

    def test_sweep_days_straddling_ledger_reports_pulls(self):
        mac = uid(999)
        os.makedirs(self.vault.root)
        root = ensure_dir(self.vault.root, "devices", mac)
        old_day = ensure_dir(root, utc_day(NOW - 30 * DAY))
        with open(os.path.join(old_day, "dictations.jsonl"), "w") as f:
            f.write("{}\n")
        floor = NOW - 21 * DAY
        straddle = ensure_dir(root, utc_day(floor))
        expired, kept = floor - 1, floor + 1  # NOW is 17:20 UTC, so both fall on the floor's day
        lines = [{"id": uid(1), "capturedAt": expired, "generation": 0},
                 {"id": uid(2), "capturedAt": kept, "generation": 0}]
        with open(os.path.join(straddle, "dictations.jsonl"), "w") as f:
            f.write("".join(json.dumps(o) + "\n" for o in lines))
        with open(os.path.join(straddle, "outcomes.jsonl"), "w") as f:
            f.write(json.dumps({"id": uid(1), "capturedAt": expired}) + "\n")
        for sub, name in (("audio", f"{uid(1)}.wav"), ("audio", f"{uid(2)}.wav"), ("derived", f"{uid(1)}.json")):
            ensure_dir(straddle, sub)
            open(os.path.join(straddle, sub, name), "wb").close()
        with open(self.vault.p("ledger.jsonl"), "w") as f:
            for o in ({"deviceID": mac, "kind": "dictation", "id": uid(1), "sha256": "x", "capturedAt": expired},
                      {"deviceID": mac, "kind": "dictation", "id": uid(2), "sha256": "y", "capturedAt": kept},
                      {"deviceID": mac, "kind": "dictation", "id": uid(3), "purgedAt": NOW - 100 * DAY},
                      {"deviceID": mac, "kind": "dictation", "id": uid(4), "purgedAt": NOW - 10 * DAY}):
                f.write(json.dumps(o) + "\n")
        with open(self.vault.p("pulls.jsonl"), "w") as f:
            f.write(json.dumps({"at": NOW - 100 * DAY}) + "\n" + json.dumps({"at": NOW - DAY}) + "\n")
        report = os.path.join(ensure_dir(self.vault.root, "reports"), "week.md")
        open(report, "w").close()
        os.utime(report, (NOW - 30 * DAY, NOW - 30 * DAY))
        sweep(self.vault, now=NOW)
        self.assertFalse(os.path.exists(old_day))
        left = [o["id"] for _, o, _ in jsonl(read_bytes(os.path.join(straddle, "dictations.jsonl")))]
        self.assertEqual(left, [uid(2)])
        self.assertFalse(os.path.exists(os.path.join(straddle, "outcomes.jsonl")))
        self.assertEqual(sorted(os.listdir(os.path.join(straddle, "audio"))), [f"{uid(2)}.wav"])
        self.assertEqual(os.listdir(os.path.join(straddle, "derived")), [])
        ledger = [o["id"] for _, o, _ in jsonl(read_bytes(self.vault.p("ledger.jsonl")))]
        self.assertEqual(ledger, [uid(2), uid(4)])
        self.assertEqual(len(jsonl(read_bytes(self.vault.p("pulls.jsonl")))), 1)
        self.assertFalse(os.path.exists(report))

    def test_fixture_cap(self):
        os.makedirs(self.vault.root)
        path = os.path.join(ensure_dir(self.vault.root, "fixtures"), "fixtures.json")
        for cap, expect in ((None, 500), (0, 0)):
            fixtures = [{"id": uid(i), "approvedAt": NOW - i, "expectedText": "x"} for i in range(600)]
            with open(path, "w") as f:
                json.dump({"schema": "afterword.training.fixtures", "v": 1, "fixtures": fixtures}, f)
            if cap is not None:
                self.settings(fixtureCap=cap)
            sweep(self.vault, now=NOW)
            kept = read_json(path)["fixtures"]
            self.assertEqual(len(kept), expect)
            if kept:
                self.assertEqual(kept[0]["id"], uid(0))
                self.assertEqual(kept[-1]["id"], uid(499))

    def test_spike_verdict(self):
        base = {"ok": True, "unattended": True, "xcodeRunning": False, "transport": "localNetwork",
                "locked": False, "unlockedSinceBoot": True, "bootedAt": None, "device": "iPhone",
                "deviceID": DEV, "noop": False}
        good = [dict(base, at=NOW - i * DAY) for i in range(5)]
        self.assertEqual(spike(good, 5, NOW)["verdict"], "INCOMPLETE")  # no locked or reboot evidence
        good[1]["locked"] = True
        good.insert(3, dict(base, at=NOW - 2.5 * DAY, ok=False, unlockedSinceBoot=False))
        s = spike(good, 5, NOW)
        self.assertEqual(s["verdict"], "PASS", s["reasons"])
        self.assertEqual(s["reboots"][0]["via"], "unlockedSinceBoot")
        wired = [dict(p, transport="wired") if abs(p["at"] - (NOW - 3 * DAY)) < 1 else p for p in good]
        self.assertEqual(spike(wired, 5, NOW)["verdict"], "FAIL")
        self.assertEqual(spike(good[:2], 5, NOW)["verdict"], "INCOMPLETE")
        boots = [dict(base, at=NOW - 1000, bootedAt="a"), dict(base, at=NOW - 10, bootedAt="b")]
        self.assertEqual(spike(boots, 5, NOW)["reboots"][0]["via"], "bootedAt")
        buf = io.StringIO()
        os.makedirs(self.vault.root)
        with open(self.vault.p("pulls.jsonl"), "w") as f:
            f.write("".join(json.dumps(p) + "\n" for p in good))
        self.assertEqual(status(self.vault, 5, NOW, out=buf)["verdict"], "PASS")
        self.assertIn("Spike: PASS", buf.getvalue())

    def test_spike_needs_real_collections_from_one_phone(self):
        base = {"ok": True, "unattended": True, "xcodeRunning": False, "transport": "localNetwork",
                "locked": True, "unlockedSinceBoot": True, "bootedAt": None, "device": "A", "deviceID": DEV,
                "noop": False}
        noops = [dict(base, at=NOW - i * DAY, noop=True, deviceID=None) for i in range(5)]
        noops.insert(3, dict(base, at=NOW - 2.5 * DAY, ok=False, unlockedSinceBoot=False))
        self.assertEqual(spike(noops, 5, NOW)["verdict"], "FAIL")  # a missing folder collects nothing
        a = [dict(base, at=NOW - i * DAY) for i in range(5)]
        b = [dict(base, at=NOW - 2.5 * DAY, ok=False, unlockedSinceBoot=False, device="B", deviceID=None),
             dict(base, at=NOW - 2.4 * DAY, device="B", deviceID=uid(77))]
        os.makedirs(self.vault.root)
        with open(self.vault.p("pulls.jsonl"), "w") as f:
            f.write("".join(json.dumps(p) + "\n" for p in a + b))
        result = status(self.vault, 5, NOW, out=io.StringIO())
        self.assertEqual(result["devices"]["A"]["verdict"], "INCOMPLETE")  # B's reboot isn't A's
        self.assertNotEqual(result["verdict"], "PASS")

    def test_interrupted_ingest_leaves_no_audio_behind(self):
        a = self.dictation(1, NOW - DAY)
        day = self.vault.p("devices", DEV, utc_day(NOW - DAY))
        os.makedirs(os.path.join(day, "audio"))
        with open(os.path.join(day, "audio", f"{a}.wav"), "wb") as f:  # copied, then the pull died
            f.write(make_wav())
        self.tomb(NOW - 100, n=1)
        self.pull()
        self.assertFalse(is_file(os.path.join(day, "audio", f"{a}.wav")))
        orphan = os.path.join(day, "audio", f"{uid(5)}.wav")
        with open(orphan, "wb") as f:
            f.write(make_wav())
        sweep(self.vault, now=NOW)
        self.assertFalse(is_file(orphan))

    def test_fresh_dictation_waits_for_its_audio(self):
        a = self.dictation(1, NOW - 60)
        wav = os.path.join(self.train, utc_day(NOW - 60), "audio", f"{a}.wav")
        held = wav + ".held"
        os.rename(wav, held)  # copied while the keyboard was between the move and the line
        rec = self.pull()
        self.assertEqual(rec["reasons"].get("audioPending"), 1)
        self.assertEqual(self.ids(), [])
        os.rename(held, wav)
        self.pull()
        self.assertEqual(self.ids(), [a])
        self.assertIn(a, self.receipt()["audioIDs"])

    def test_agent_plist_dry_run_and_app_group(self):
        buf, home = io.StringIO(), os.path.join(self.tmp.name, "home")
        plan = install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf, home=home)
        self.assertEqual(plan["plist"]["ProgramArguments"],
                         ["/usr/bin/python3", "-I", self.vault.p("bin", "training-pull.py"), "pull", "--device",
                          "iPhone", "--app-group", "group.x", "--vault", self.vault.root])
        self.assertEqual(plan["plist"]["StandardOutPath"], self.vault.p("logs", "agent.log"))
        self.assertTrue(plan["plist"]["RunAtLoad"])
        self.assertIn("<key>StartInterval</key>", buf.getvalue())
        self.assertFalse(os.path.exists(home) or os.path.exists(self.vault.root))
        repo = os.path.join(self.tmp.name, "repo")
        os.makedirs(os.path.join(repo, "App", "Config"))
        with open(os.path.join(repo, "App", "Config", "Signing.xcconfig"), "w") as f:
            f.write("AFTERWORD_BUNDLE_ID = com.a.b\nAFTERWORD_APP_GROUP = group.$(AFTERWORD_BUNDLE_ID)\n")
        old = os.environ.pop("AFTERWORD_APP_GROUP", None)
        try:
            self.assertEqual(resolve_app_group(None, repo), "group.com.a.b")
            with open(os.path.join(repo, "App", "Config", "Signing.local.xcconfig"), "w") as f:
                f.write("AFTERWORD_BUNDLE_ID = com.me.c // mine\n")
            self.assertEqual(resolve_app_group(None, repo), "group.com.me.c")
            with self.assertRaises(SystemExit):
                resolve_app_group(None, os.path.join(self.tmp.name, "nowhere"))
        finally:
            if old is not None:
                os.environ["AFTERWORD_APP_GROUP"] = old


    # phase 2: nightly analysis, reports and test cases
    def vault_dictation(self, n, at, outcome=None, final=None, raw="after word rocks", gen=1, dev=DEV):
        """Writes a dictation (and its outcome) straight into the vault, as a pull would."""
        dev_dir = self.vault.p("devices", dev)
        day = os.path.join(dev_dir, utc_day(at))
        os.makedirs(os.path.join(day, "audio"), exist_ok=True)
        rid = uid(n)
        with open(os.path.join(day, "dictations.jsonl"), "a") as f:
            f.write(json.dumps({"schema": "afterword.training.dictation", "v": 1, "id": rid, "capturedAt": at,
                                "generation": gen, "source": "ios-keyboard", "rawText": raw, "insertedText": raw,
                                "audioFile": f"audio/{rid}.wav"}) + "\n")
        with open(os.path.join(day, "audio", f"{rid}.wav"), "wb") as f:
            f.write(make_wav())
        if outcome:
            with open(os.path.join(day, "outcomes.jsonl"), "a") as f:
                f.write(json.dumps({"schema": "afterword.training.outcome", "v": 1, "id": rid, "capturedAt": at,
                                    "observedAt": at + 5, "outcome": outcome, "finalText": final}) + "\n")
        if not os.path.exists(os.path.join(dev_dir, "device.json")):
            with open(os.path.join(dev_dir, "device.json"), "w") as f:
                json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": dev, "generation": gen,
                           "retentionDays": 21}, f)
        return rid

    def test_promote_keeps_text_only_under_the_cap(self):
        self.settings(fixtureCap=2)
        a = self.vault_dictation(1, NOW - 300, "edited", "Afterword rocks")
        b = self.vault_dictation(2, NOW - 200, "unchanged")
        c = self.vault_dictation(3, NOW - 100)
        old = self.vault_dictation(4, NOW - 30 * DAY, "edited", "Afterword")
        fx = promote(self.vault, a, now=NOW)
        self.assertEqual((fx["producedText"], fx["expectedText"], fx["rawText"]),
                         ("after word rocks", "Afterword rocks", "after word rocks"))
        self.assertFalse([k for k in fx if "audio" in k.lower()])
        promote(self.vault, b, now=NOW + 1)
        with self.assertRaises(PullError):  # no outcome and no --expected
            promote(self.vault, c, now=NOW + 2)
        promote(self.vault, c, expected="Typed by hand", note="mine", now=NOW + 3)
        self.assertEqual([f["id"] for f in load_fixtures(self.vault)], [c, b])  # the newest two (cap 2)
        with self.assertRaises(PullError):  # past the window: never promoted
            promote(self.vault, old, now=NOW)
        buf = io.StringIO()
        self.assertEqual(cases(self.vault, now=NOW, out=buf), 2)
        self.assertIn("should be: Afterword rocks", buf.getvalue())
        self.assertEqual(remove_fixture(self.vault, c), 1)
        self.settings(fixtureCap=0)
        with self.assertRaises(PullError):
            promote(self.vault, a, now=NOW)

    def test_reports_and_derived_files_follow_what_they_quote(self):
        a = self.vault_dictation(1, NOW - 300, "edited", "Afterword rocks")
        b = self.vault_dictation(2, NOW - 200)
        reports = self.vault.p("reports")
        os.makedirs(reports)

        def report(stem, sources, expires=NOW + DAY, generated=NOW - 60):
            with open(os.path.join(reports, stem + ".json"), "w") as f:
                json.dump({"schema": REPORT_SCHEMA, "generatedAt": generated, "expiresAt": expires,
                           "sources": [{"kind": "dictation", "deviceID": DEV, "id": s, "capturedAt": NOW - 300}
                                       for s in sources]}, f)
            with open(os.path.join(reports, stem + ".md"), "w") as f:
                f.write("a quote")
        report("daily-a", [a])
        report("daily-b", [b])
        report("daily-expired", [a], expires=NOW - 1)
        report("daily-old", [a], generated=NOW - 30 * DAY)
        report("daily-gone", [uid(8)])
        with open(os.path.join(reports, "stray.md"), "w") as f:
            f.write("a quote with no manifest")
        with open(os.path.join(reports, TRENDS), "w") as f:
            f.write('{"day":"2025-12-12"}\n')
        derived = os.path.join(self.vault.p("devices", DEV), utc_day(NOW - 300), "derived")
        os.makedirs(derived)
        for name in (f"{a}.asr.json", f"{a}.attr.json", f"{uid(9)}.asr.json"):
            with open(os.path.join(derived, name), "w") as f:
                f.write("{}")
        sweep(self.vault, now=NOW)
        self.assertEqual(sorted(os.listdir(reports)), ["daily-a.json", "daily-a.md", "daily-b.json", "daily-b.md", TRENDS])
        self.assertEqual(sorted(os.listdir(derived)), [f"{a}.asr.json", f"{a}.attr.json"])
        # Forgotten on the phone: the next pull drops it and the report quoting it.
        self.tomb(NOW, n=2)
        self.pull()
        self.assertEqual(sorted(os.listdir(reports)), ["daily-a.json", "daily-a.md", TRENDS])
        self.tomb(NOW, n=1)
        self.pull()
        self.assertEqual(os.listdir(reports), [TRENDS])
        self.assertEqual(os.listdir(derived), [])

    def test_nightly_pulls_runs_the_app_and_logs_counts_only(self):
        app = os.path.join(self.tmp.name, "Afterword-Mac")
        args_file = os.path.join(self.tmp.name, "args")
        with open(app, "w") as f:
            f.write(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{args_file}"\necho progress >&2\n'
                    'echo \'{"ok":true,"dictations":2,"transcribed":4,"reports":["/x/daily-2025-12-12.md"],"notes":[]}\'\n')
        os.chmod(app, 0o755)
        corpus = os.path.join(self.tmp.name, G2_CORPUS)
        with open(corpus, "w") as f:
            f.write("x")
        self.dictation(1, NOW - 100)
        rec = nightly(self.vault, ["phone"], "group.x", app=app, weekly=True, max_clips=5, now=NOW,
                      make_device=lambda d: self.dev, corpus=corpus)
        self.assertTrue(rec["ok"], rec["error"])
        self.assertTrue(rec["pulls"][0]["ok"])
        self.assertEqual((rec["dictations"], rec["transcribed"], rec["reports"]), (2, 4, ["daily-2025-12-12.md"]))
        with open(args_file) as f:
            args = f.read().split("\n")
        self.assertEqual(args[:4], ["--training-nightly", "--vault", self.vault.root, "--weekly"])
        self.assertEqual(args[args.index("--g2-corpus") + 1], corpus)
        self.assertEqual(args[args.index("--max-clips") + 1], "5")
        logged = [o for _, o, _ in jsonl(read_bytes(self.vault.p("nightly.jsonl")))]
        self.assertEqual(len(logged), 1)
        self.assertNotIn("secret", json.dumps(logged))
        with open(app, "w") as f:
            f.write("#!/bin/sh\necho boom >&2\nexit 3\n")
        rec = nightly(self.vault, [], None, app=app, weekly=False, now=NOW, corpus="")
        self.assertFalse(rec["ok"])
        self.assertIn("exit 3", rec["error"])
        self.assertIn("boom", rec["error"])
        rec = nightly(self.vault, [], None, app=os.path.join(self.tmp.name, "Missing.app"), now=NOW, corpus="")
        self.assertIn("no Afterword app", rec["error"])

    def test_nightly_agent_plan(self):
        buf, home = io.StringIO(), os.path.join(self.tmp.name, "home")
        plan = install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf, home=home,
                             nightly_at="03:30", app="/Applications/Afterword.app")
        n = plan["nightly"]["plist"]
        self.assertEqual(n["StartCalendarInterval"], {"Hour": 3, "Minute": 30})
        self.assertEqual(n["ProgramArguments"][3:7], ["nightly", "--device", "iPhone", "--app-group"])
        self.assertEqual(n["ProgramArguments"][-1], "/Applications/Afterword.app/Contents/MacOS/Afterword-Mac")
        self.assertIn(NIGHTLY_LABEL, buf.getvalue())
        self.assertFalse(os.path.exists(home))
        with self.assertRaises(SystemExit):
            agent_plan(self.vault, "x", "g", 3600, home, nightly_at="25:00")
        self.assertIsNone(agent_plan(self.vault, "x", "g", 3600, home)["nightly"])
        buf = io.StringIO()  # --no-nightly takes down a nightly agent installed earlier
        install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf, home=home)
        self.assertIn(f"bootout gui/{os.getuid()}/{NIGHTLY_LABEL}", buf.getvalue())

    def test_report_command_rechecks_sources_without_a_sweep(self):
        a = self.vault_dictation(1, NOW - 300, "edited", "Afterword rocks")
        b = self.vault_dictation(2, NOW - 200)
        reports = self.vault.p("reports")
        os.makedirs(reports)
        for stem, src in (("daily-2025-12-11", b), ("daily-2025-12-12", a)):
            with open(os.path.join(reports, stem + ".json"), "w") as f:
                json.dump({"schema": REPORT_SCHEMA, "generatedAt": NOW - 60, "expiresAt": NOW + DAY,
                           "sources": [{"kind": "dictation", "deviceID": DEV, "id": src, "capturedAt": NOW - 300}]}, f)
            with open(os.path.join(reports, stem + ".md"), "w") as f:
                f.write("a quote")
        self.assertTrue(latest_report(self.vault, now=NOW).endswith("daily-2025-12-12.md"))
        # Dropped from the vault (a tombstone) with no sweep since: its report can't be read.
        path = os.path.join(self.vault.p("devices", DEV), utc_day(NOW - 300), "dictations.jsonl")
        filter_jsonl(path, lambda o: o.get("id") != a)
        self.assertTrue(latest_report(self.vault, now=NOW).endswith("daily-2025-12-11.md"))
        self.assertIsNone(latest_report(self.vault, now=NOW + 22 * DAY))

    def test_window_the_studio_last_told_the_phone_applies_like_the_mac(self):
        old = self.vault_dictation(1, NOW - 8 * DAY, "edited", "Afterword rocks")
        fresh = self.vault_dictation(2, NOW - 100, "edited", "Afterword rocks")
        with open(os.path.join(self.vault.p("devices", DEV), "collected.json"), "w") as f:
            json.dump({"schema": "afterword.training.receipt", "v": 1, "deviceID": DEV, "generation": 1,
                       "studioRetentionDays": 7, "collectedAt": NOW - 9 * DAY}, f)
        self.assertEqual([o["id"] for _, o, _ in kept_dictations(self.vault, NOW)], [fresh])
        with self.assertRaises(PullError):
            promote(self.vault, old, now=NOW)

    # the hub: Mac handoffs over SSH
    def mac_tar(self, extra=(), root=None):
        """The Mac's store as the app sends it (a stream of its folder), plus extra (TarInfo, data) members."""
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w|", format=tarfile.PAX_FORMAT) as tf:
            tf.add(root or self.train, arcname=".")
            for info, data in extra:
                if data is not None:
                    info.size = len(data)
                tf.addfile(info, io.BytesIO(data) if data is not None else None)
        return buf.getvalue()

    def ask(self, request, data=b"", device=None, now=NOW, limits=None, stdin=None):
        out = io.BytesIO()
        code = serve(self.vault, request, stdin if stdin is not None else io.BytesIO(data), out, device=device,
                     now=now, hub="Test Hub", limits=limits)
        lines = out.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        return code, json.loads(lines[0])

    def test_handoff_files_a_mac_like_a_phone(self):
        a = self.dictation(1, NOW - DAY)
        self.typing(2, NOW - DAY)
        with open(os.path.join(self.train, "collected.json"), "w") as f:
            f.write("{}")  # the Mac's own copy of the last receipt: never read from an upload
        derived = os.path.join(self.train, utc_day(NOW - DAY), "derived")
        os.makedirs(derived)
        open(os.path.join(derived, f"{a}.asr.json"), "w").close()
        code, r = self.ask(["handoff"], self.mac_tar(), device=DEV.lower())
        self.assertEqual(code, 0, r)
        self.assertEqual(r["receipt"]["audioIDs"], [a])
        self.assertEqual((r["receipt"]["collectorName"], r["receipt"]["studioRetentionDays"]), (hub_name(), 21))
        self.assertEqual((r["ingested"]["dictation"], r["ingested"]["typing"], r["ingested"]["audio"]), (1, 1, 1))
        self.assertEqual(self.ids(), [a])
        self.assertTrue(is_file(self.vault.p("devices", DEV, utc_day(NOW - DAY), "audio", f"{a}.wav")))
        self.assertFalse(os.path.exists(self.vault.p("devices", DEV, utc_day(NOW - DAY), "derived")))
        self.assertEqual(read_json(self.vault.p("devices", DEV, "collected.json")), r["receipt"])
        self.assertFalse(os.path.exists(os.path.join(self.train, "collected.json.tmp")))
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        pulls = [o for _, o, _ in jsonl(read_bytes(self.vault.p("pulls.jsonl")))]
        self.assertEqual((pulls[-1]["device"], pulls[-1]["transport"]), (f"mac:{DEV}", "ssh"))
        self.assertNotIn("secret", json.dumps(r))
        buf = io.StringIO()  # a handoff isn't the phone spike
        status(self.vault, 5, NOW, out=buf)
        self.assertNotIn("mac:", buf.getvalue())
        self.assertIn(f"last collected {utc_iso(NOW)}", buf.getvalue())
        code, r = self.ask(["handoff"], self.mac_tar())  # again: nothing new
        self.assertEqual((code, r["reasons"].get("duplicate")), (0, 2))

    def test_handoff_of_real_bsdtar_output(self):
        if not os.access("/usr/bin/tar", os.X_OK):
            self.skipTest("no /usr/bin/tar")
        a = self.dictation(1, NOW - DAY)
        with open(os.path.join(self.train, ".DS_Store"), "wb") as f:
            f.write(b"junk")
        data = subprocess.run(["/usr/bin/tar", "-c", "-f", "-", "--no-mac-metadata", "-C", self.train, "."],
                              capture_output=True, check=True, env=dict(os.environ, COPYFILE_DISABLE="1")).stdout
        code, r = self.ask(["handoff"], data, device=DEV)
        self.assertEqual(code, 0, r)
        self.assertEqual((self.ids(), r["receipt"]["audioIDs"]), ([a], [a]))

    def test_unsafe_archives_are_refused_whole(self):
        self.dictation(1, NOW - DAY)
        day = utc_day(NOW - DAY)

        def member(name, kind=tarfile.REGTYPE, link=""):
            info = tarfile.TarInfo(name)
            info.type, info.linkname = kind, link
            return info
        bad = [(member(f"./{day}/audio/{uid(2)}.wav", tarfile.SYMTYPE, "/etc/passwd"), None),
               (member(f"./{day}/audio/{uid(3)}.wav", tarfile.LNKTYPE, "./device.json"), None),
               (member("./junk", tarfile.SYMTYPE, "/tmp"), None),
               (member("../evil"), b"x"), (member(f"./{day}/../../evil"), b"x"), (member("/abs"), b"x"),
               (member("./a\\b"), b"x"), (member("./fifo", tarfile.FIFOTYPE), None),
               (member("./dev", tarfile.CHRTYPE), None), (member("./blk", tarfile.BLKTYPE), None),
               (member(f"./{day}/derived/x/y"), b"x")]
        for extra in bad:
            code, r = self.ask(["handoff"], self.mac_tar([extra]), device=DEV)
            self.assertEqual((code, r["ok"]), (1, False), extra[0].name)
            self.assertIn("unsafe", r["error"])
            self.assertFalse(os.path.exists(self.vault.p("devices", DEV)), extra[0].name)
            self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "evil")))
        code, r = self.ask(["handoff"], b"not a tar archive at all" * 50)
        self.assertEqual((code, r["error"]), (1, "the upload is not a readable archive"))
        code, r = self.ask(["handoff"], self.mac_tar(), limits={"max_file": 10})
        self.assertIn("too large", r["error"])
        code, r = self.ask(["handoff"], self.mac_tar(), limits={"max_members": 3})
        self.assertIn("too many", r["error"])
        rfd, wfd = os.pipe()  # a Mac that stops sending
        try:
            os.write(wfd, self.mac_tar()[:700])
            with os.fdopen(os.dup(rfd), "rb", buffering=0) as stalled:
                code, r = self.ask(["handoff"], stdin=stalled, limits={"idle": 0.2})
            self.assertEqual((code, r["error"]), (1, "the upload stalled"))
        finally:
            os.close(rfd)
            os.close(wfd)
        self.assertFalse(os.path.exists(self.vault.p("devices", DEV)))
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])

    def test_handoff_key_is_bound_to_its_mac(self):
        self.dictation(1, NOW - DAY)
        code, r = self.ask(["handoff"], self.mac_tar(), device=uid(500))
        self.assertEqual((code, r["error"]), (1, "this key belongs to another Mac"))
        self.settings(localDeviceID=DEV)  # nor can it write over the hub's own capture
        code, r = self.ask(["handoff"], self.mac_tar())
        self.assertIn("hub's own", r["error"])
        self.assertFalse(os.path.exists(self.vault.p("devices", DEV)))
        self.settings()
        lettered = "aaaaaaaa-2222-4333-8444-bbbbbbbbbbbb"
        with open(os.path.join(self.train, "device.json"), "w") as f:
            json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": lettered, "platform": "macos",
                       "generation": 1}, f)
        code, r = self.ask(["handoff"], self.mac_tar(), device=lettered.upper())  # the ledger keys by the exact id
        self.assertEqual((code, r["error"]), (1, "this key belongs to another Mac"))
        self.assertEqual(self.ask(["handoff"], self.mac_tar(), device=lettered)[0], 0)

    def test_handoff_cut_short_is_refused(self):
        a = self.dictation(1, NOW - DAY)
        whole = self.mac_tar()
        with tarfile.open(fileobj=io.BytesIO(whole), mode="r:") as tf:
            members = tf.getmembers()
            wav = next(m for m in members if m.name.endswith(".wav"))
            last = max(members, key=lambda m: m.offset_data)
            end = last.offset_data + -(-last.size // tarfile.BLOCKSIZE) * tarfile.BLOCKSIZE
        for cut in (wav.offset, wav.offset + 100, end, end + tarfile.BLOCKSIZE):  # between, inside a header, no marker
            code, r = self.ask(["handoff"], whole[:cut])
            self.assertEqual((code, r.get("error")), (1, "the upload was cut short"), cut)
            self.assertEqual(self.ids(), [])
            self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        code, r = self.ask(["handoff"], whole)
        self.assertEqual(code, 0, r)
        self.assertEqual((self.ids(), r["receipt"]["audioIDs"]), ([a], [a]))

    def test_handoff_generation_going_backwards_is_refused(self):
        self.device(generation=2)
        a = self.dictation(1, NOW - DAY, gen=2)
        self.assertEqual(self.ask(["handoff"], self.mac_tar())[0], 0)
        self.device(generation=1)
        self.dictation(2, NOW - 0.5 * DAY, gen=1)
        code, r = self.ask(["handoff"], self.mac_tar())
        self.assertEqual(code, 1)
        self.assertIn("backwards", r["error"])
        self.assertEqual(self.ids(), [a])
        self.assertEqual(read_json(self.vault.p("devices", DEV, "device.json"))["generation"], 2)

    def test_handoff_deletion_arriving_first_never_ingests(self):
        a = self.dictation(1, NOW - DAY)
        b = self.dictation(2, NOW - DAY)
        self.tomb(NOW - 100, n=1)  # forgotten on the Mac, with a stale copy still in the same upload
        code, r = self.ask(["handoff"], self.mac_tar())
        self.assertEqual(code, 0, r)
        self.assertEqual(self.ids(), [b])
        self.assertEqual(r["receipt"]["audioIDs"], [b])
        os.unlink(os.path.join(self.train, "tombstones.jsonl"))
        code, r = self.ask(["handoff"], self.mac_tar())
        self.assertEqual(self.ids(), [b])
        self.assertEqual(r["reasons"].get("purged"), 1)
        self.assertNotIn(a, r["receipt"]["audioIDs"])

    def test_delete_hub(self):
        hub = uid(900)
        self.settings(localDeviceID=hub, retentionDays=21, extra={"kept": [1, 2]})
        own = ensure_dir(self.vault.root, "devices", hub)
        with open(os.path.join(own, "device.json"), "w") as f:
            json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": hub, "platform": "macos",
                       "generation": 4, "enrolled": True, "paused": True}, f)
        own_day = ensure_dir(own, utc_day(NOW - DAY))
        with open(os.path.join(own_day, "dictations.jsonl"), "w") as f:
            f.write("{}\n")
        self.dictation(1, NOW - DAY)
        self.assertEqual(self.ask(["handoff"], self.mac_tar())[0], 0)
        for folder in ("fixtures", "reports", STAGING_DIR, HANDOFF_DIR):
            open(os.path.join(ensure_dir(self.vault.root, folder), "x"), "w").close()
        code, r = self.ask(["delete-hub"], now=NOW)
        self.assertEqual((code, r), (0, {"ok": True, "purgeBefore": NOW}))
        s = read_json(self.vault.p("settings.json"))
        self.assertEqual((s["purgeBefore"], s["updatedAt"], s["localDeviceID"], s["extra"]), (NOW, NOW, hub, {"kept": [1, 2]}))
        self.assertEqual(os.listdir(self.vault.p("devices")), [hub])
        dj = read_json(os.path.join(own, "device.json"))
        self.assertEqual((dj["generation"], dj["updatedAt"], dj["paused"], dj["enrolled"]), (5, NOW, True, True))
        self.assertEqual(parse_tombstones(read_bytes(os.path.join(own, "tombstones.jsonl"))),
                         [{"all": True, "generation": 4, "at": NOW}])
        self.assertEqual(list_days(own), [])
        for folder in ("fixtures", "reports", STAGING_DIR, HANDOFF_DIR):
            self.assertFalse(os.path.exists(self.vault.p(folder)), folder)
        code, r = self.ask(["handoff"], self.mac_tar(), now=NOW + 10)  # the Mac's copy from before it
        self.assertEqual(code, 0, r)
        self.assertEqual(self.ids(), [])
        self.assertGreaterEqual(r["reasons"].get("expired", 0), 1)
        self.assertEqual((r["receipt"]["purgeBefore"], r["receipt"]["collectorID"]), (NOW, hub))
        # No tombstone can be written: everything but device.json goes, so its setting (paused) survives.
        remove_path(os.path.join(own, "tombstones.jsonl"))
        os.mkdir(os.path.join(own, "tombstones.jsonl"))
        ensure_dir(own, utc_day(NOW), "audio")
        self.assertEqual(self.ask(["delete-hub"], now=NOW + 15)[1]["purgeBefore"], NOW + 15)
        self.assertEqual(sorted(n for n in os.listdir(own) if n != ".lock"), ["device.json"])
        self.assertEqual(read_json(os.path.join(own, "device.json"))["paused"], True)
        os.unlink(os.path.join(own, "device.json"))  # never set: nothing to keep
        open(os.path.join(own, "tombstones.jsonl"), "w").close()
        self.assertEqual(self.ask(["delete-hub"], now=NOW + 20)[1]["purgeBefore"], NOW + 20)
        self.assertEqual(os.listdir(self.vault.p("devices")), [hub])
        self.assertEqual([n for n in os.listdir(own) if n != ".lock"], [])
        os.unlink(self.vault.p("settings.json"))
        self.ask(["delete-hub"], now=NOW + 30)
        self.assertEqual({k: v for k, v in read_json(self.vault.p("settings.json")).items()},
                         {"schema": "afterword.training.vault-settings", "v": 1, "retentionDays": 21,
                          "fixtureCap": 500, "purgeBefore": NOW + 30, "updatedAt": NOW + 30})

    def test_authorize_mac(self):
        mac = uid(321)
        key = base64.b64encode(struct.pack(">I", 11) + b"ssh-ed25519" + struct.pack(">I", 32) + bytes(range(32))).decode()
        old_key = base64.b64encode(struct.pack(">I", 11) + b"ssh-ed25519" + struct.pack(">I", 32) + bytes(32)).decode()
        home = os.path.join(self.tmp.name, "home")
        path = os.path.join(home, ".ssh", "authorized_keys")

        def run(text, vault=None, dry=False, keys=path):
            buf = io.StringIO()
            code = authorize_mac(vault or self.vault, text, keys, dry, out=buf, hub="Test Hub")
            return code, buf.getvalue().splitlines()
        code, lines = run(f"ssh-ed25519 {key} afterword-training:{mac}\n")
        self.assertEqual(code, 0, lines)
        self.assertEqual(json.loads(lines[-1]), {"ok": True, "deviceID": mac, "hub": "Test Hub"})
        expected = (f"command=\"/usr/bin/python3 -I '{self.vault.root}/bin/training-pull.py' serve --vault "
                    f"'{self.vault.root}' --device {mac}\",restrict ssh-ed25519 {key} afterword-training:{mac}\n")
        self.assertEqual(read_bytes(path).decode(), expected)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(self.vault.p("bin", "training-pull.py")).st_mode), 0o755)
        other = (b"ssh-rsa AAAAB3Nza me@laptop\n# a comment\n"
                 b'command="x",restrict ssh-ed25519 ' + old_key.encode() + b" afterword-training:" + mac.lower().encode() + b"\n"
                 b"from=\"10.0.0.1\" ssh-ed25519 " + key.encode() + b" reused@elsewhere\n"
                 b"ssh-ed25519 AAAAC3Nz other-mac-key afterword-training:" + uid(322).encode())
        with open(path, "wb") as f:
            f.write(other)
        self.assertEqual(run(f"ssh-ed25519 {key} afterword-training:{mac}")[0], 0)
        self.assertEqual(read_bytes(path), b"ssh-rsa AAAAB3Nza me@laptop\n# a comment\n" b"ssh-ed25519 AAAAC3Nz "
                         b"other-mac-key afterword-training:" + uid(322).encode() + b"\n" + expected.encode())
        before = read_bytes(path)
        for text in (f"ssh-rsa {key} afterword-training:{mac}", f"ssh-ed25519 {key} afterword-training:nope",
                     f"ssh-ed25519 {key} someone@else", f"ssh-ed25519 {key}", f"ssh-ed25519 not*base64 afterword-training:{mac}",
                     f"ssh-ed25519 {old_key[:-4]}AAAA afterword-training:{mac}x",
                     f"ssh-ed25519 {key} afterword-training:{mac}\nssh-ed25519 {key} afterword-training:{mac}", ""):
            code, lines = run(text)
            self.assertEqual((code, json.loads(lines[-1])["ok"]), (1, False), text)
        quoted = Vault(os.path.join(self.tmp.name, "it's a vault"))
        code, lines = run(f"ssh-ed25519 {key} afterword-training:{mac}", vault=quoted)
        self.assertEqual(code, 1)
        self.assertIn("quoted", json.loads(lines[-1])["error"])
        self.assertFalse(os.path.exists(quoted.root))
        code, lines = run(f"ssh-ed25519 {old_key} afterword-training:{uid(7)}", dry=True)
        self.assertEqual(code, 0)
        self.assertIn(f"--device {uid(7)}\",restrict ssh-ed25519 {old_key}", lines[0])
        self.assertEqual(read_bytes(path), before)
        link = os.path.join(home, "linked_keys")
        os.symlink(path, link)
        self.assertEqual(run(f"ssh-ed25519 {key} afterword-training:{mac}", keys=link)[0], 1)
        self.assertEqual(read_bytes(path), before)

    def test_serve_status_promote_and_unknown(self):
        hub = uid(900)
        self.settings(localDeviceID=hub)
        a = self.vault_dictation(1, NOW - 300, "edited", "Afterword rocks")
        self.vault_dictation(2, NOW - 200)
        with open(self.vault.p("devices", DEV, "collected.json"), "w") as f:
            json.dump({"schema": "afterword.training.receipt", "v": 1, "deviceID": DEV, "generation": 1,
                       "collectedAt": NOW - 50, "studioRetentionDays": 21}, f)
        self.vault_dictation(3, NOW - 100, "unchanged", dev=hub)
        with open(self.vault.p("devices", hub, "device.json"), "a") as f:
            f.write("{half")  # written under us: skipped, not fatal
        reports = ensure_dir(self.vault.root, "reports")
        with open(os.path.join(reports, "daily-2025-12-12.json"), "w") as f:
            json.dump({"schema": REPORT_SCHEMA, "generatedAt": NOW - 60, "expiresAt": NOW + DAY,
                       "sources": [{"kind": "dictation", "deviceID": DEV, "id": a, "capturedAt": NOW - 300}]}, f)
        with open(os.path.join(reports, "daily-2025-12-12.md"), "w") as f:
            f.write("a quote")
        code, r = self.ask(["promote", a], now=NOW)
        self.assertEqual((code, r["fixture"]["expectedText"]), (0, "Afterword rocks"))
        self.assertEqual(self.ask(["promote", "../x"])[0], 1)
        self.assertEqual(self.ask(["promote", uid(77)])[0], 1)
        before = sorted(os.walk(self.vault.root))
        code, r = self.ask(["status"], now=NOW)
        self.assertEqual(code, 0)
        self.assertEqual(sorted(os.walk(self.vault.root)), before)  # read-only
        self.assertEqual(r["hub"], {"name": "Test Hub", "retentionDays": 21, "fixtureCap": 500, "purgeBefore": None,
                                    "fixtures": 1})
        devs = {d["deviceID"]: d for d in r["devices"]}
        self.assertEqual({k: devs[DEV][k] for k in ("isLocal", "lastCollectedAt", "dictations", "typing", "audio",
                                                     "generation")},
                         {"isLocal": False, "lastCollectedAt": NOW - 50, "dictations": 2, "typing": 0, "audio": 2,
                          "generation": 1})
        self.assertEqual((devs[hub]["isLocal"], devs[hub]["lastCollectedAt"], devs[hub]["generation"]), (True, None, None))
        self.assertEqual([(c["id"], c["deviceID"], c["outcome"], c["expected"]) for c in r["cases"]],
                         [(uid(3), hub, "unchanged", "after word rocks"), (a, DEV, "edited", "Afterword rocks")])
        self.assertEqual(r["daily"]["markdown"], "a quote")
        self.assertIsNone(r["weekly"])
        self.assertEqual([f["id"] for f in r["fixtures"]], [a])
        dumped = json.dumps(r)
        self.assertNotIn(".wav", dumped)
        self.assertNotIn(self.tmp.name, dumped)
        self.assertNotIn("audioFile", dumped)
        for request in ([], ["rm", "-rf"], ["status", "x"], ["handoff", "x"], ["promote"], ["promote", a, "b"],
                        ["delete-hub", "now"]):
            self.assertEqual(self.ask(request), (2, {"ok": False, "error": "unknown request"}), request)
        self.assertTrue(is_dir(self.vault.p("devices", DEV)))

    def test_sweep_clears_leftover_copies(self):
        os.makedirs(self.vault.root)
        stage = ensure_dir(self.vault.root, STAGING_DIR, "tmpabc")
        open(os.path.join(stage, "x"), "w").close()
        handoff_dir = ensure_dir(self.vault.root, HANDOFF_DIR)
        for name, age in (("old", 2 * 3600), ("fresh", 60)):
            ensure_dir(handoff_dir, name)
            os.utime(os.path.join(handoff_dir, name), (NOW - age, NOW - age))
        sweep(self.vault, now=NOW)
        self.assertEqual(os.listdir(self.vault.p(STAGING_DIR)), [])
        self.assertEqual(os.listdir(handoff_dir), ["fresh"])


def self_test():
    global _HUB_NAME
    os.environ["AFTERWORD_TRAINING_SKIP_TMUTIL"] = "1"  # temporary folders need no Time Machine exclusion
    os.environ["AFTERWORD_TRAINING_HUB_NAME"] = "Test Hub"  # no scutil, and the same name on every Mac
    _HUB_NAME = None
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(TrainingPullTests)
    return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


# ---------------------------------------------------------------------------------------------- CLI

def main(argv=None):
    ap = argparse.ArgumentParser(prog="training-pull.py", description="Afterword Training Capture on the hub "
                                 "(M5 Hub): collect iPhones by devicectl and Macs by SSH handoff into the vault, "
                                 "analyse, report (docs/TRAINING_CAPTURE.md).")
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--vault", help=f"vault folder (default: $AFTERWORD_TRAINING_VAULT or {DEFAULT_VAULT})")
    sub = ap.add_subparsers(dest="cmd", metavar="COMMAND")
    sub.required = True
    p = sub.add_parser("pull", parents=[common], help="copy the phone's Training folder into the vault")
    p.add_argument("--device", required=True, help="devicectl identifier, UDID or name")
    p.add_argument("--app-group", help="App Group (default: $AFTERWORD_APP_GROUP, then the repo's xcconfigs)")
    p.add_argument("--transfer-timeout", type=int, default=600, help="devicectl copy timeout in seconds")
    sub.add_parser("sweep", parents=[common], help="delete everything past retention now (and leftover copies)")
    s = sub.add_parser("status", parents=[common], help="show phone pulls, spike verdict, devices and vault size")
    s.add_argument("--days", type=int, default=5, help="spike window in UTC days (default 5)")
    n = sub.add_parser("nightly", parents=[common], help="pull, then re-transcribe, attribute and write the reports")
    n.add_argument("--device", action="append", default=[], help="pull this phone first (repeatable)")
    n.add_argument("--app-group", help="App Group (default: $AFTERWORD_APP_GROUP, then the repo's xcconfigs)")
    n.add_argument("--app", help=f"Afterword personal build (.app or its binary; default $AFTERWORD_APP or {DEFAULT_APP})")
    w = n.add_mutually_exclusive_group()
    w.add_argument("--weekly", dest="weekly", action="store_true", default=None, help="also write the weekly report")
    w.add_argument("--no-weekly", dest="weekly", action="store_false", help="no weekly report (default: Sundays)")
    n.add_argument("--no-retranscribe", action="store_true", help="analyse with the transcripts already made")
    n.add_argument("--max-clips", type=int, help="most clips to re-transcribe this run (newest first)")
    r = sub.add_parser("report", parents=[common], help="print the newest daily (or weekly) report")
    r.add_argument("--weekly", action="store_true", help="the weekly report")
    c = sub.add_parser("cases", parents=[common], help="list dictations that can become test cases")
    c.add_argument("--days", type=float, help="only the last N days")
    c.add_argument("--all", action="store_true", help="include dictations with no outcome")
    pr = sub.add_parser("promote", parents=[common], help="approve a dictation as a text-only test case")
    pr.add_argument("--id", required=True, help="the dictation's id (from `cases` or a report)")
    pr.add_argument("--expected", help="what it should have been (default: your edit, or the text you kept)")
    pr.add_argument("--note", help="a note kept with the test case")
    f = sub.add_parser("fixtures", parents=[common], help="list the approved test cases, or remove one")
    f.add_argument("--remove", metavar="ID", help="remove this test case")
    i = sub.add_parser("install-agent", parents=[common], help="install the hourly pull and nightly analysis LaunchAgents")
    i.add_argument("--device", required=True, help="devicectl identifier, UDID or name")
    i.add_argument("--interval", type=int, default=3600, help="seconds between pulls (default 3600)")
    i.add_argument("--app-group", help="App Group (default: $AFTERWORD_APP_GROUP, then the repo's xcconfigs)")
    i.add_argument("--nightly-at", default="03:30", help="local time of the nightly pull + analysis (default 03:30)")
    i.add_argument("--no-nightly", action="store_true", help="install only the hourly pull")
    i.add_argument("--app", help=f"Afterword personal build for the nightly (default {DEFAULT_APP})")
    i.add_argument("--dry-run", action="store_true", help="print the plists and commands; change nothing")
    u = sub.add_parser("uninstall-agent", help="remove both LaunchAgents (keeps the vault)")
    u.add_argument("--dry-run", action="store_true", help="print the commands; change nothing")
    a = sub.add_parser("authorize-mac", parents=[common],
                       help="let a Mac hand off over SSH: install its training key (stdin) as a restricted key")
    a.add_argument("--authorized-keys", help="authorized_keys file (default ~/.ssh/authorized_keys)")
    a.add_argument("--dry-run", action="store_true", help="print the authorized_keys line; change nothing")
    sv = sub.add_parser("serve", parents=[common],
                        help="answer one request from a Mac's restricted key ($SSH_ORIGINAL_COMMAND; the forced command)")
    sv.add_argument("--device", help="the Mac this key belongs to (its handoffs must carry this device id)")
    sub.add_parser("self-test", help="run the offline unit tests")
    args = ap.parse_args(argv)

    if args.cmd == "self-test":
        return self_test()
    if args.cmd == "uninstall-agent":
        uninstall_agent(args.dry_run)
        return 0
    vault = Vault(args.vault or os.environ.get("AFTERWORD_TRAINING_VAULT") or DEFAULT_VAULT)
    if args.cmd == "serve":
        if args.device is not None and not is_uuid(args.device):
            sys.stdout.buffer.write(dump_line({"ok": False, "error": "--device is not a device id"}))
            return 1
        try:
            request = shlex.split(os.environ.get("SSH_ORIGINAL_COMMAND", ""))
        except ValueError:
            request = None
        return serve(vault, request, sys.stdin.buffer, sys.stdout.buffer, device=args.device)
    if args.cmd == "authorize-mac":
        return authorize_mac(vault, sys.stdin.read(65536), args.authorized_keys, args.dry_run)
    if args.cmd == "nightly":
        group = resolve_app_group(args.app_group) if args.device else None
        rec = nightly(vault, args.device, group, app=args.app, weekly=args.weekly,
                      retranscribe=not args.no_retranscribe, max_clips=args.max_clips)
        print(json.dumps(rec, sort_keys=True), flush=True)
        return 0 if rec["ok"] and all(p["ok"] for p in rec["pulls"]) else 1
    if args.cmd == "report":
        path = latest_report(vault, "weekly" if args.weekly else "daily")
        if not path:
            print("No report yet: run `training-pull.py nightly`.")
            return 1
        print(f"# {path}\n")
        print(read_bytes(path).decode("utf-8", "replace"))
        return 0
    if args.cmd == "cases":
        cases(vault, args.days, args.all)
        return 0
    if args.cmd == "promote":
        try:
            fixture = promote(vault, args.id, args.expected, args.note)
        except PullError as e:
            raise SystemExit(str(e))
        print(f"Approved {fixture['id']}: “{fixture['producedText']}” → “{fixture['expectedText']}” (text only)")
        return 0
    if args.cmd == "fixtures":
        if args.remove:
            removed = remove_fixture(vault, args.remove)
            print(f"Removed {removed} test case(s).")
            return 0 if removed else 1
        items = load_fixtures(vault)
        for fx in items:
            print(f"{fx['id']}  {fx.get('source', '?')}  “{fx.get('producedText') or fx.get('rawText', '')}” → "
                  f"“{fx.get('expectedText', '')}”" + (f"  ({fx['note']})" if fx.get("note") else ""))
        print(f"{len(items)} approved test case(s); cap {vault.settings()[1]}.")
        return 0
    if args.cmd == "pull":
        dev = Devicectl(args.device, resolve_app_group(args.app_group), args.transfer_timeout)
        rec = pull(vault, dev, args.device)
        print(json.dumps(rec, sort_keys=True), flush=True)
        return 0 if rec["ok"] else 1
    if args.cmd == "sweep":
        sweep(vault)
        return 0
    if args.cmd == "status":
        status(vault, max(1, args.days))
        return 0
    if args.interval < 60:
        raise SystemExit("--interval must be at least 60 seconds")
    install_agent(vault, args.device, resolve_app_group(args.app_group), args.interval, args.dry_run,
                  nightly_at=None if args.no_nightly else args.nightly_at, app=args.app)
    return 0


if __name__ == "__main__":
    sys.exit(main())
