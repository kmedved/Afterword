#!/usr/bin/env python3
"""Afterword Training Capture on the hub (M5 Hub, the collector): collect iPhones' Training folders by
`devicectl` and by their own uploads over the tailnet (`serve-http`, a loopback listener behind `tailscale serve`,
installed by `install-listener`; each phone's token is handed to it by a devicectl pull), and the Macs' push-to-talk
captures by SSH handoff (`serve`, a restricted key's forced command set up by `authorize-mac`) into the vault, run
the nightly analysis (through the Afterword Mac app), read the reports, and approve text-only test cases.

The format is specified in docs/TRAINING_CAPTURE.md. Stdlib only; runs under `/usr/bin/python3 -I`.
"""
import argparse
import base64
import calendar
import contextlib
import datetime
import fcntl
import hashlib
import hmac
import http
import http.client
import http.server
import io
import ipaddress
import json
import math
import os
import plistlib
import re
import secrets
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
import threading
import time
import unittest
import urllib.parse
import zlib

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
# The keyboard's real-tap replay bench (`typing-replay.py`) keeps its episodes (typed text) here only for a run of a
# few minutes, and `listen-auto` the copy of the clip it is sending; one a killed or `--keep` run left goes with the
# next sweep after an hour, and with Delete Everything.
REPLAY_DIR = ".replay"
REPLAY_STALE = 3600.0
STORE_FILES = ("device.json", "tombstones.jsonl")
DAY_FILES = tuple(fname for _, fname in KINDS)
TRAINING_KEY_COMMENT = "afterword-training:"
PUBKEY_RE = re.compile(r"\A[A-Za-z0-9+/]+={0,2}\Z")
# The last `<key type> <base64> [comment]` on an authorized_keys line (options, if any, come first).
AUTH_KEY_RE = re.compile(r"\A.*(?:\A|\s)((?:ssh|ecdsa|sk)-\S+)\s+([A-Za-z0-9+/]+={0,2})(?:[ \t]+(.*?))?\s*\Z")
# A handoff's label in pulls.jsonl (`<via>:<deviceID>`), its transport, and the refusal when the credential it came
# with belongs to another device. Neither is the devicectl spike.
HANDOFF_VIA = {"mac": ("ssh", "this key belongs to another Mac"),
               "tailnet": ("https", "this token belongs to another device")}
# iPhones over the tailnet (DEC-44): a loopback HTTP listener that `tailscale serve` fronts with HTTPS (never public).
LISTENER_LABEL = "com.kmedved.afterword.training-listener"
HUB_DIR = "hub"
TOKENS_FILE, TOKENS_SCHEMA = "tokens.json", "afterword.training.hub-tokens"
HTTP_FILE, HTTP_SCHEMA = "http.json", "afterword.training.hub-http"
ENDPOINT_SCHEMA = "afterword.training.hub-endpoint"  # the phone's `Training/hub.json`
DEFAULT_LISTEN_PORT, DEFAULT_HTTPS_PORT = 8765, 10000
LISTENER_RESTART_WAIT = 30.0  # for launchd to let the old listener go and the new one to answer (KeepAlive retries in 10 s)
RESERVED_HTTPS_PORTS = (443, 8443)  # served on the hub by other things
TAILSCALE_APP = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
SHA256_RE = re.compile(r"\A[0-9a-f]{64}\Z")
ROUTES = {"/v1/handoff": "POST", "/v1/diagnostics": "POST", "/v1/ping": "GET", "/v1/transcribe": "POST"}
TRANSCRIBE_MAX_BYTES = 10 << 20  # 10 MiB ≈ 327 s of 16 kHz mono Int16 PCM
TRANSCRIBE_SAMPLE_RATE = 16000
TRANSCRIBE_TIMEOUT = 5.0
TRANSCRIBE_LOCALE_RE = re.compile(r"\A[A-Za-z0-9_-]{1,32}\Z")
HUB_TRANSCRIBE_SOCKET = os.path.expanduser("~/Library/Application Support/Afterword/shared-speech/hub-transcribe.sock")
DRAIN_LIMIT = 16 << 20  # a refused body this small is read first, so the client gets the reply, not a reset
DIAGNOSTICS_DIR = "diagnostics"
DIAGNOSTICS_FILES = ("keyboard.log", "keyboard.prev.log", "afterword.log", "afterword.prev.log", "last-dictation.json")
DIAGNOSTICS_MAX_FILE = 8 << 20
DIAGNOSTICS_KEEP = 7 * DAY
# Clip-health alerts (DEC-51): raised after every pull and handoff from what each dictation's own record says (the
# chosen engine didn't take it; it was undone or re-dictated), posted as a Mac notification, logged in alerts.jsonl.
ALERTS, ALERTS_LOCK = "alerts.jsonl", ".alerts.lock"
ALERT_LOOKBACK = 2 * DAY  # a phone that was away hands its clips in late; they still count
ALERT_WINDOW = 3600.0
ALERT_COOLDOWN = 6 * 3600.0  # at most one alert per device and kind per 6 hours of captures
ALERT_MIN = {"fallback": 2, "rejected": 3, "gap": 1}  # dictations within ALERT_WINDOW that raise each kind
GAP_SECONDS = 0.1  # exact-zero samples inside a clip this long are lost audio (TrainingClipHealth.gapSeconds)
STARTUP_SECONDS = 0.25  # zeros starting this early are the microphone starting up (Mac push-to-talk, T3's mic), CBT-87
NOISY_FLOOR_DBFS = -50.0  # TrainingClipHealth.noisyFloorDBFS
NOISY_MAX_SNR_DB = 22.0  # TrainingClipHealth.noisyMaxSNRDB: speech this close to a loud floor is low SNR (CBT-103)
BLUETOOTH_CLIFF_DB = -15.0  # TrainingClipHealth.bluetoothCliffDB: a 10.7 kHz cliff below this is a headset's call link
LISTEN_SCHEMA, LISTEN_SUFFIX = "afterword.training.listen", "listen.json"
# Scheduled blind listening (CBT-69, DEC-56): `listen-auto`, hourly from its own LaunchAgent, sends each flagged clip
# nobody has heard yet to an audio-capable model. LISTENERS go in order, the next taking over while one is out of
# usage: (name kept in listen.json, Codex model). Only `gpt-6.3-astra` hears audio here (asked the same way,
# gpt-6.2-sol and gpt-6.1-terra answer that they can't, 2026-12-18); there is one Codex account and no Gemini CLI.
LISTEN_LABEL = "com.kmedved.afterword.training-listen"
LISTENERS = (("codex:gpt-6.3-astra", "gpt-6.3-astra"),)
LISTEN_STATE = "listen-state.json"  # which listener is out of usage until when, failed tries per clip id; no words
LISTEN_DAYS = 7.0  # clips captured this recently (a phone away from home hands its clips in late)
LISTEN_MAX = 20  # clips per run
LISTEN_MAX_SECONDS = 180.0  # longer clips aren't sent (the listener is handed the whole clip at once)
LISTEN_TIMEOUT = 300
LISTEN_TRIES = 3  # a clip that failed this often isn't sent again
LISTEN_BLOCK = 3600.0  # how long a listener out of usage rests when it doesn't say
USAGE_RE = re.compile(r"usage limit|rate.?limit|quota|too many requests|\b429\b|insufficient.?credits", re.I)
HEAR_PY = "import base64, sys\nprint(base64.b64encode(open(sys.argv[1], 'rb').read()).decode())\n"
LISTEN_PROMPT = (
    "Run `python3 hear.py clip.wav`: it prints clip.wav, a short dictation recorded on a phone or a Mac, as base64 so "
    "you can listen to it. Work from the audio alone: you are told nothing else about it, and don't open any other "
    "file. Answer with:\n"
    "- heard: true only if you actually listened to the audio.\n"
    "- transcript: exactly what was said, verbatim, with restarts, repeated words and hesitations (um, uh). Write "
    "[word] for a word you heard but aren't certain of, and [...] for speech you can't make out (any length). Empty "
    "if there is no speech.\n"
    "- defects: what is wrong with the audio itself, each with its time in the clip (\"cuts out 1.2-2.9 s\", "
    "\"wind throughout\", \"muffled\", \"starts mid-word\"); empty if nothing.\n"
    "- notes: anything else about the audio, briefly.\n"
    "If you can't actually hear it, answer heard: false with an empty transcript.")
LISTEN_OUTPUT_SCHEMA = {"type": "object", "additionalProperties": False,
                        "required": ["heard", "transcript", "defects", "notes"],
                        "properties": {"heard": {"type": "boolean"}, "transcript": {"type": "string"},
                                       "defects": {"type": "array", "items": {"type": "string"}},
                                       "notes": {"type": "string"}}}
NOTIFY_TITLE = "Afterword Training"
# Clip-health alerts in T3 Code too (CBT-72, DEC-61): the owner is never at the hub, so each alert is also sent as a
# message to a T3 Code thread with the `t3` CLI (`t3 thread send`; queued behind a busy turn, nothing interrupted).
# `hub/t3.json` names the thread; `alerts-to-t3` writes or removes it. An alert T3 hasn't taken is tried again at
# every check for a day after it was raised, then left (it stays in alerts.jsonl and was posted on the hub).
T3_FILE, T3_SCHEMA = "t3.json", "afterword.training.hub-t3"
T3_RESEND = DAY
T3_TIMEOUT = 60
ENGINE_NAMES = {"apple-speech": "Apple Speech", "cohere-nano": "Cohere Nano", "cohere2B": "Cohere 2.0 (2B)",
                "cohere-2b": "Cohere 2.0 (2B)", "cohere-2.0": "Cohere 2.0 (2B)", "cohere-2.0-nano": "Cohere 2.0 Nano",
                "hub-cohere-2.0": "Cohere 2.0 (2B) on the hub", "parakeet": "Parakeet", "none": "no engine"}


class PullError(Exception):
    pass


class TooLarge(PullError):
    pass


class TimedOut(PullError):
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
    provisions_endpoint = True  # a pull also hands the phone the tailnet listener's address and its token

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
    # Every ingest (and every hourly run, which also covers the hub's own captures) checks for trouble at once.
    try:
        check_alerts(vault, now=refresh())
    except Exception as e:  # an alert must never fail a pull
        print(f"[alerts] {type(e).__name__}: {e}", file=sys.stderr)
    # New Mic Calibration clips are scored at once, with the hub's Cohere 2B (CBT-75).
    try:
        calibration_after_ingest(vault, now=refresh())
    except Exception as e:  # scoring must never fail a pull
        print(f"[calibration] {type(e).__name__}: {e}", file=sys.stderr)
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
        if getattr(dev, "provisions_endpoint", False):
            endpoint = provision_endpoint(vault, dev, src, dev_id, now)
            if endpoint is not None:
                rec["endpoint"] = endpoint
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
    replay = vault.p(REPLAY_DIR)
    for name in os.listdir(replay) if is_dir(replay) else []:
        path = os.path.join(replay, name)
        with contextlib.suppress(OSError):
            if now - os.lstat(path).st_mtime > REPLAY_STALE:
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
    sweep_diagnostics(vault, now)
    filter_jsonl(vault.p("pulls.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    filter_jsonl(vault.p("nightly.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    with flocked(vault.p(ALERTS_LOCK)):  # never between an alert's read and its append
        sweep_alerts(vault.p(ALERTS), lambda o: floors.get(o.get("deviceID"), vault_floor))
    sweep_reports(vault, now, vault_floor)

    fixtures_path = vault.p("fixtures", "fixtures.json")
    with flocked(vault.p(FIXTURES_LOCK)):
        fx = read_json(fixtures_path)
        if fx is not None and isinstance(fx.get("fixtures"), list) and len(fx["fixtures"]) > cap:
            items = [f for f in fx["fixtures"] if isinstance(f, dict)]
            items.sort(key=lambda f: f.get("approvedAt") if is_num(f.get("approvedAt")) else -math.inf, reverse=True)
            fx["fixtures"] = items[:cap]
            atomic_write(fixtures_path, json.dumps(fx, sort_keys=True).encode("utf-8"))


def sweep_diagnostics(vault, now):
    """A phone's diagnostics files go 7 days after they arrived (mtime), and its folder once empty. Never follows a
    link: one is judged, and removed, itself."""
    root = vault.p(DIAGNOSTICS_DIR)
    for name in os.listdir(root) if is_dir(root) else []:
        folder = os.path.join(root, name)
        entries = [os.path.join(folder, n) for n in os.listdir(folder)] if is_dir(folder) else [folder]
        for path in entries:
            with contextlib.suppress(OSError):
                if now - os.lstat(path).st_mtime > DIAGNOSTICS_KEEP:
                    remove_path(path)
        if is_dir(folder):
            with contextlib.suppress(OSError):
                if not os.listdir(folder):
                    os.rmdir(folder)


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


ALERT_WATERMARK = ("deviceID", "kind", "upTo", "notified", "at")


def sweep_alerts(path, floor_of):
    """Each alert goes with the captures it covers (`floor_of(alert)`, its device's floor): all of it once its newest
    one has expired; once its first has, all but its watermark (device, kind, the newest capture covered, whether it
    was notified), which the alert check needs so it never counts the captures still kept again."""
    if not is_file(path):
        return
    lines = jsonl(read_bytes(path))
    kept = []
    for raw, o, term in lines:
        if not (term and o and is_num(o.get("upTo"))) or o["upTo"] <= floor_of(o):
            continue
        if not (is_num(o.get("firstCapturedAt")) and o["firstCapturedAt"] > floor_of(o)) and set(o) - set(ALERT_WATERMARK):
            raw = dump_line({k: o[k] for k in ALERT_WATERMARK if k in o})
        kept.append(raw)
    if kept != [raw for raw, _, _ in lines]:
        rewrite_lines(path, kept)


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
                summary = result.get("summary")
                if isinstance(summary, str) and summary:  # counts and the captures' own reasons, never words
                    rec["summary"] = summary
                    rec["notified"] = bool(NOTIFIER(f"{NOTIFY_TITLE}, last 24 hours", summary))
        except (OSError, subprocess.SubprocessError) as e:
            rec["error"] = f"{type(e).__name__}: {e}"
    rec["durationSec"] = round(clock() - started, 3) if now is None else 0.0
    if is_dir(vault.root):
        append_lines(vault.p("nightly.jsonl"), [dump_line(rec)])
    return rec


# ---------------------------------------------------------------------------------------------- Mic Calibration (CBT-75)

CALIBRATION_MODES = {"airpods": "AirPods mic", "iphone-mic": "iPhone mic", "whisper": "Whisper Mode"}
CALIBRATION_LATE_MS = 1500  # the phone's own rule (MicCalibration.lateStartMs)
CALIBRATION_MAX_2B = 120


def calibration_words(text):
    """Lowercase words, apostrophes kept, punctuation dropped (the phone's MicCalibrationScoring.words)."""
    t = (text or "").lower().replace("\u2019", "'")
    return re.sub(r"[^\w']+|_", " ", t).split()


def word_errors(reference, hypothesis):
    """(word edit distance, reference word count)."""
    ref, hyp = calibration_words(reference), calibration_words(hypothesis)
    row = list(range(len(hyp) + 1))
    for i in range(1, len(ref) + 1):
        prev, row[0] = row[0], i
        for j in range(1, len(hyp) + 1):
            cur = row[j]
            row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (ref[i - 1] != hyp[j - 1]))
            prev = cur
    return row[len(hyp)], len(ref)


def valid_calibration(tag):
    return (isinstance(tag, dict) and isinstance(tag.get("run"), str) and tag["run"] and is_int(tag.get("round"))
            and isinstance(tag.get("mode"), str) and is_int(tag.get("sentence")) and isinstance(tag.get("reference"), str))


def calibration_clips(vault, now):
    """Every kept Mic Calibration dictation (records carrying a `calibration` tag), as the reports may quote them."""
    clips = []
    devroot = vault.p("devices")
    for name in sorted(os.listdir(devroot)) if is_dir(devroot) else []:
        dev_dir = os.path.join(devroot, name)
        if not (is_uuid(name) and is_dir(dev_dir)):
            continue
        floor, device = device_floor(vault, dev_dir, now)
        gen = device.get("generation") if is_int(device.get("generation")) else None
        for _, _, day in list_days(dev_dir):
            for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))):
                if not (term and valid_record("dictation", o, now) and o["capturedAt"] > floor
                        and (gen is None or o.get("generation") == gen) and valid_calibration(o.get("calibration"))):
                    continue
                clips.append({"deviceID": name, "day": day, "record": o, "tag": o["calibration"]})
    return clips


def hub_2b(day, rid):
    """The nightly's Cohere 2B transcript for a clip (`derived/<id>.asr.json`), or None."""
    refs = read_json(os.path.join(day, "derived", f"{rid}.asr.json")) or {}
    for t in refs.get("transcripts") or []:
        if isinstance(t, dict) and t.get("engine") == "cohere-2b" and isinstance(t.get("text"), str):
            return t["text"]
    return None


def calibration_text(o):
    """What went into the field, as the phone scored it (its result is the dictation's final text)."""
    for key in ("insertedText", "cleanedText", "formattedText", "rawText"):
        if isinstance(o.get(key), str):
            return o[key]
    return ""


def calibration_broken(o, tag):
    """The phone's own rule (MicCalibrationScoring.brokenReason): nothing came back, a late start, or far too short."""
    if not calibration_words(calibration_text(o)):
        return "nothing came back"
    if is_int(tag.get("startDelayMs")) and tag["startDelayMs"] > CALIBRATION_LATE_MS:
        return "late start"
    secs = o.get("audioSeconds")
    if is_num(secs) and secs < max(0.9, 0.15 * len(calibration_words(tag["reference"]))):
        return "too short"
    return None


def median(values):
    v = sorted(values)
    if not v:
        return None
    return v[len(v) // 2] if len(v) % 2 else (v[len(v) // 2 - 1] + v[len(v) // 2]) / 2


def calibration_summary(clips):
    """Per run, per round: word error rates against the shown sentence (the phone's live text and the hub's 2B),
    the start delay, which mic the sound points to, and the clips the phone's rule calls broken."""
    runs = {}
    seen = set()
    for c in sorted(clips, key=lambda c: c["record"]["capturedAt"]):
        tag, o = c["tag"], c["record"]
        # One clip per sentence, the first, as on the phone (a second press for the same sentence isn't scored).
        key = (tag["run"], tag["round"], tag["sentence"])
        if key in seen:
            continue
        seen.add(key)
        run = runs.setdefault(tag["run"], {"run": tag["run"], "place": tag.get("place"), "deviceID": c["deviceID"],
                                           "startedAt": o["capturedAt"], "rounds": {}, "sources": []})
        # `capturedAt` too: the Mac's report sweep reads sources as TrainingSourceRef and drops a report without it.
        run["sources"].append({"kind": "dictation", "deviceID": c["deviceID"], "id": o["id"], "capturedAt": o["capturedAt"]})
        rnd = run["rounds"].setdefault(tag["round"], {"round": tag["round"], "mode": tag["mode"], "clips": []})
        two_b = hub_2b(c["day"], o["id"])
        live = word_errors(tag["reference"], calibration_text(o))
        rnd["clips"].append({
            "id": o["id"], "sentence": tag["sentence"], "words": live[1], "liveErrors": live[0],
            "hub2bErrors": word_errors(tag["reference"], two_b)[0] if two_b is not None else None,
            "broken": calibration_broken(o, tag), "startDelayMs": tag.get("startDelayMs"),
            "micBySound": tag.get("micBySound"), "lowBandDB": tag.get("lowBandDB"), "hqBluetooth": tag.get("hqBluetooth"),
            "p90DBFS": (o.get("levels") or {}).get("activeP90DBFS"), "sampleRate": o.get("sampleRate"),
            "engine": o.get("actualEngine")})
    out = []
    for run in runs.values():
        rounds = []
        for n in sorted(run["rounds"]):
            r = run["rounds"][n]
            ok = [c for c in r["clips"] if not c["broken"]]
            words = sum(c["words"] for c in ok)
            with_2b = [c for c in ok if c["hub2bErrors"] is not None]
            words_2b = sum(c["words"] for c in with_2b)
            mics = [c["micBySound"] for c in r["clips"] if c["micBySound"]]
            hq = [c["hqBluetooth"] for c in r["clips"] if isinstance(c["hqBluetooth"], bool)]
            rounds.append({
                "round": n, "mode": r["mode"], "clips": len(r["clips"]), "scored": len(ok), "broken": len(r["clips"]) - len(ok),
                "liveWER": round(sum(c["liveErrors"] for c in ok) / words, 4) if words else None,
                "hub2bWER": round(sum(c["hub2bErrors"] for c in with_2b) / words_2b, 4) if words_2b else None,
                "hub2bClips": len(with_2b),
                "medianStartDelayMs": median([c["startDelayMs"] for c in r["clips"] if is_int(c["startDelayMs"])]),
                "medianLowBandDB": median([c["lowBandDB"] for c in r["clips"] if is_num(c["lowBandDB"])]),
                "micBySound": max(set(mics), key=mics.count) if mics else None,
                "hqBluetooth": all(hq) if hq else None,
                "medianP90DBFS": median([c["p90DBFS"] for c in r["clips"] if is_num(c["p90DBFS"])]),
                "clipDetail": r["clips"]})
        out.append({"run": run["run"], "place": run["place"], "deviceID": run["deviceID"], "startedAt": run["startedAt"],
                    "rounds": rounds, "sources": run["sources"]})
    return out


def calibration_markdown(run, now):
    started = datetime.datetime.fromtimestamp(run["startedAt"]).strftime("%Y-%m-%d %H:%M")
    lines = [f"# Mic Calibration · {run.get('place') or '?'} · {started}", "",
             "| Round | Setup | Scored | Phone WER | Hub 2B WER | Start | Sounds like | Level |",
             "|---|---|---|---|---|---|---|---|"]
    pct = lambda x: "—" if x is None else f"{100 * x:.1f}%"
    for r in run["rounds"]:
        start = "—" if r["medianStartDelayMs"] is None else f"{r['medianStartDelayMs'] / 1000:.1f} s"
        mic = {"airpods": "AirPods", "iphone": "iPhone"}.get(r["micBySound"], "—")
        if r["medianLowBandDB"] is not None:
            mic += f" ({r['medianLowBandDB']:+.0f} dB low end)"
        if r["hqBluetooth"] is not None:
            mic += ", HQ link" if r["hqBluetooth"] else ", link not HQ"
        level = "—" if r["medianP90DBFS"] is None else f"{r['medianP90DBFS']:.0f} dBFS"
        scored = f"{r['scored']}/{r['clips']}" + (f" ({r['broken']} broken)" if r["broken"] else "")
        hub = pct(r["hub2bWER"]) + ("" if r["hub2bClips"] == r["scored"] else f" ({r['hub2bClips']}/{r['scored']} heard)")
        setup = CALIBRATION_MODES.get(r["mode"], r["mode"])
        lines.append(f"| {r['round']} | {setup} | {scored} | {pct(r['liveWER'])} | {hub} | {start} | {mic} | {level} |")
    lines += ["", "Broken clips (nothing back, audio over 1.5 s late, or far too short) aren't in the error rates: "
              "they measure the capture, not the mic. Hub 2B is Cohere 2B re-transcribing the same audio on the hub.", ""]
    return "\n".join(lines)


def write_calibration_report(vault, run, now):
    reports = ensure_dir(vault.root, "reports")
    stem = f"calibration-{run['run']}"
    manifest = {"schema": REPORT_SCHEMA, "kind": "calibration", "generatedAt": now, "run": run["run"],
                "place": run.get("place"), "rounds": [{k: v for k, v in r.items() if k != "clipDetail"} for r in run["rounds"]],
                "clips": [c for r in run["rounds"] for c in r["clipDetail"]], "sources": run["sources"]}
    atomic_write(os.path.join(reports, stem + ".json"), json.dumps(manifest, sort_keys=True, indent=1).encode())
    atomic_write(os.path.join(reports, stem + ".md"), calibration_markdown(run, now).encode())
    return os.path.join(reports, stem + ".md")


def calibration(vault, app=None, retranscribe=True, now=None, run=subprocess.run, out=sys.stdout):
    """Scores every Mic Calibration run against its sentences, first asking the Mac app (the nightly's re-transcription,
    Cohere 2B only, no daily report) for any clip the hub hasn't heard yet. Writes reports/calibration-<run>.{json,md}."""
    now = time.time() if now is None else now
    clips = calibration_clips(vault, now)
    if not clips:
        print("No Mic Calibration clips in the vault yet.", file=out)
        return []
    missing = [c for c in clips if c["record"].get("audioFile") and hub_2b(c["day"], c["record"]["id"]) is None]
    binary = app_binary(app)
    if missing and retranscribe:
        if os.access(binary, os.X_OK):
            cmd = [binary, "--training-nightly", "--vault", vault.root, "--engines", "cohere-2b", "--no-daily",
                   "--max-clips", str(CALIBRATION_MAX_2B)]
            try:
                p = run(cmd, capture_output=True, text=True, timeout=NIGHTLY_TIMEOUT)
                if p.returncode != 0:
                    print(f"[calibration] the app's re-transcription failed (exit {p.returncode})", file=out)
            except (OSError, subprocess.SubprocessError) as e:
                print(f"[calibration] {type(e).__name__}: {e}", file=out)
            clips = calibration_clips(vault, now)
        else:
            print(f"[calibration] no Afterword app at {binary}: scoring without Cohere 2B", file=out)
    runs = calibration_summary(clips)
    for r in runs:
        path = write_calibration_report(vault, r, now)
        print(f"# {path}\n", file=out)
        print(calibration_markdown(r, now), file=out)
    return runs


def calibration_after_ingest(vault, now=None):
    """After a pull: score Mic Calibration runs that have clips without a hub 2B transcript or without a report.
    Quick and silent when there are none."""
    now = time.time() if now is None else now
    clips = calibration_clips(vault, now)
    stale = set()
    for c in clips:
        run = c["tag"]["run"]
        report = vault.p("reports", f"calibration-{run}.json")
        m = read_json(report)
        if (not m or c["record"]["id"] not in {s.get("id") for s in m.get("sources") or []}
                or (c["record"].get("audioFile") and hub_2b(c["day"], c["record"]["id"]) is None)):
            stale.add(run)
    if stale:
        calibration(vault, now=now, out=io.StringIO())


# ---------------------------------------------------------------------------------------------- clip-health alerts

def osascript_notify(title, message):
    """A Mac notification from the logged-in session (the agents and the listener run there). True if posted."""
    try:
        p = subprocess.run(["/usr/bin/osascript", "-e", "on run argv", "-e",
                            "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run",
                            title, message], capture_output=True, timeout=15)
        return p.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


NOTIFIER = osascript_notify


def fallback_reason(o):
    r = o.get("fallbackReason")
    return r.strip() if isinstance(r, str) and r.strip() else None


def internal_silence(path):
    """Seconds of the longest run of exact-zero samples inside a 16-bit PCM WAV (not at its start or end), when at
    least GAP_SECONDS: audio lost mid-capture whatever the chunk count says. None otherwise."""
    try:
        with open(path, "rb") as f:
            data = f.read(64 << 20)
    except OSError:
        return None
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None
    off, rate, channels, bits = 12, 0, 0, 0
    while off + 8 <= len(data):
        cid, size = data[off:off + 4], struct.unpack("<I", data[off + 4:off + 8])[0]
        body = off + 8
        if cid == b"fmt " and body + 16 <= len(data):
            fmt, channels, rate = struct.unpack("<HHI", data[body:body + 8])
            bits = struct.unpack("<H", data[body + 14:body + 16])[0]
            if fmt != 1:
                return None
        elif cid == b"data":
            if not (rate and channels and bits == 16):
                return None
            pcm, frame = data[body:min(body + size, len(data))], 2 * channels
            pcm = pcm[:len(pcm) - len(pcm) % frame]
            need = max(1, int(GAP_SECONDS * rate))
            startup = max(1, int(STARTUP_SECONDS * rate))
            longest = 0
            for m in re.finditer(rb"\x00+", pcm):
                start, end = m.start(), m.end()
                start += (-start) % frame  # the whole frames inside the run of zero bytes
                end -= end % frame
                # A run starting in the first STARTUP_SECONDS is the microphone starting (a few samples,
                # then zeros until the device delivers), not audio lost mid-capture (CBT-87).
                if end - start >= need * frame and start >= startup * frame and end < len(pcm):
                    longest = max(longest, (end - start) // frame)
            return longest / rate if longest >= need else None
        off = body + size + (size & 1)
    return None


def audio_path(vault, dev, o):
    path = vault.p("devices", dev, utc_day(o["capturedAt"]), "audio", f"{o['id']}.wav")
    return path if o.get("audioFile") == f"audio/{o['id']}.wav" and is_file(path) else None


def engine_name(e):
    return ENGINE_NAMES.get(e, e) if isinstance(e, str) and e else "?"


def bursts(times, need, window=ALERT_WINDOW):
    """In sorted capture times: (first index, last index) of the oldest and of the newest `need` within `window`
    seconds of each other, the oldest widened back over every earlier one less than `window` before the next (the
    whole run of trouble). None if there is none. A phone catching up can bring several at once; one alert covers
    them all."""
    found = [j for j in range(need - 1, len(times)) if times[j] - times[j - need + 1] <= window]
    if not found:
        return None
    i = found[0] - need + 1
    while i > 0 and times[i] - times[i - 1] <= window:
        i -= 1
    return i, found[-1]


def local_time(ts, now):
    t = datetime.datetime.fromtimestamp(ts)
    clock_part = t.strftime("%-I:%M %p")
    return clock_part if t.date() == datetime.datetime.fromtimestamp(now).date() else t.strftime("%b %-d, ") + clock_part


def lost_audio(vault, dev, o):
    """(seconds of exact zeros inside the clip, seconds never recorded mid-clip, seconds never recorded at the end)
    when any is at least GAP_SECONDS, else None. The zeros are the longer of the hub's own scan of the audio and what
    the capture measured (`zeroSeconds`); the time never recorded only the capture can know (`missingSeconds`), and
    `missingAtStopSeconds` says how much of it was still open at Stop (absent from older builds: then all of it reads
    as mid-clip)."""
    path = audio_path(vault, dev, o)
    silent = max((internal_silence(path) if path else None) or 0.0,
                 o["zeroSeconds"] if is_num(o.get("zeroSeconds")) else 0.0)
    missing = max(0.0, o["missingSeconds"]) if is_num(o.get("missingSeconds")) else 0.0
    at_end = min(missing, max(0.0, o["missingAtStopSeconds"])) if is_num(o.get("missingAtStopSeconds")) else 0.0
    mid = missing - at_end
    silent = silent if silent >= GAP_SECONDS else 0.0
    mid = mid if mid >= GAP_SECONDS else 0.0
    at_end = at_end if at_end >= GAP_SECONDS else 0.0
    return (silent, mid, at_end) if silent or mid or at_end else None


def count_by(values):
    out = {}
    for v in values:
        out[v] = out.get(v, 0) + 1
    return out


def find_alerts(vault, now, notified_up_to):
    """The alerts the vault's last ALERT_LOOKBACK of dictations raise now. `notified_up_to[(deviceID, kind)]` is the
    newest capture the last notified alert of that kind covered: anything up to it is never counted again, and a new
    alert needs a burst at least ALERT_COOLDOWN of captures later."""
    by_dev = {}
    for dev, o, outcome in kept_dictations(vault, now):
        # Mic Calibration rounds test setups on purpose (a broken round is the point): never an alert.
        if now - ALERT_LOOKBACK < o["capturedAt"] <= now and not o.get("calibration"):
            by_dev.setdefault(dev, []).append((o, outcome))
    alerts = []
    for dev, items in sorted(by_dev.items()):
        items.sort(key=lambda t: t[0]["capturedAt"])
        name = (read_json(vault.p("devices", dev, "device.json")) or {}).get("name") or "A device"
        for kind, need in ALERT_MIN.items():
            gaps = {}
            if kind == "fallback":
                hits = [o for o, _ in items if fallback_reason(o)]
            elif kind == "gap":
                for o, _ in items:
                    lost = lost_audio(vault, dev, o)
                    if lost:
                        gaps[o["id"]] = lost
                hits = [o for o, _ in items if o["id"] in gaps]
            else:
                hits = [o for o, oc in items if (oc or {}).get("outcome") in ("undone", "redictated")]
            up_to = notified_up_to.get((dev, kind))
            hits = [o for o in hits if up_to is None or o["capturedAt"] > up_to]
            burst = bursts([o["capturedAt"] for o in hits], need)
            if burst is None or (up_to is not None and hits[burst[1]]["capturedAt"] - up_to < ALERT_COOLDOWN):
                continue
            # Every hit since the burst began (any after it too, so none is counted again by a later alert), out of
            # every dictation since then: one lost clip reads against the ones that came through.
            covered = hits[burst[0]:]
            first, last = covered[0]["capturedAt"], covered[-1]["capturedAt"]
            count = len(covered)
            total = sum(1 for o, _ in items if o["capturedAt"] >= first)
            engines = count_by(engine_name(o.get("actualEngine")) for o in covered)
            selected = count_by(o.get("selectedEngine") for o in covered if isinstance(o.get("selectedEngine"), str))
            used = ", ".join(e for e, _ in sorted(engines.items(), key=lambda kv: (-kv[1], kv[0])))
            since = local_time(first, now)
            if kind == "fallback":
                reasons = count_by(fallback_reason(o) for o in covered)
                chosen = max(selected, key=selected.get) if selected else "the chosen engine"
                top = max(reasons, key=reasons.get)
                message = (f"{name}: {count} of {total} dictations since {since} ran on {used}, not {chosen} "
                           f"({top}).")
            elif kind == "gap":
                reasons = {}
                silent = max(gaps[o["id"]][0] for o in covered)
                missing = max(gaps[o["id"]][1] for o in covered)
                at_end = max(gaps[o["id"]][2] for o in covered)
                dropped = sum(1 for o in covered if is_int(o.get("droppedChunks")) and o["droppedChunks"] > 0)
                lost = [f"up to {silent:.1f} s of digital silence inside"] if silent else []
                lost += [f"up to {missing:.1f} s never recorded"] if missing else []
                lost += [f"up to {at_end:.1f} s never recorded at the end, before Stop"] if at_end else []
                # Audio that stopped coming only before Stop (often after the speaker had finished) isn't mid-clip.
                where = "mid-clip" if silent or missing else "at the end"
                message = (f"{name}: {count} of {total} dictations since {since} lost audio {where} "
                           f"({'; '.join(lost)}; {dropped} reported dropped chunks; {used}).")
            else:
                reasons = {}
                message = f"{name}: {count} of {total} dictations since {since} were undone or re-dictated ({used})."
            alerts.append({"deviceID": dev, "device": name, "kind": kind, "count": count, "of": total,
                           "firstCapturedAt": first, "upTo": last, "engines": engines,
                           "selected": selected, "reasons": reasons, "message": message})
    return alerts


def check_alerts(vault, now=None, dry_run=False):
    """Raises clip-health alerts now: a Mac notification and a line in alerts.jsonl each (counts and the captures' own
    reasons, never what was said). Runs after every pull and handoff; `dry_run` only returns them."""
    now = time.time() if now is None else now
    if not is_dir(vault.p("devices")):
        return []

    def run():
        notified = {}
        for _, o, term in jsonl(read_bytes(vault.p(ALERTS))):
            if term and o and o.get("notified") and is_num(o.get("upTo")):
                key = (o.get("deviceID"), o.get("kind"))
                notified[key] = max(notified.get(key, -math.inf), o["upTo"])
        alerts = find_alerts(vault, now, notified)
        if dry_run:
            return alerts
        for alert in alerts:
            alert["notified"] = bool(NOTIFIER(NOTIFY_TITLE, alert["message"]))
            append_lines(vault.p(ALERTS), [dump_line(dict(alert, at=now))])
        send_alerts_to_t3(vault, now)
        return alerts

    if dry_run:
        return run()
    with flocked(vault.p(ALERTS_LOCK)):
        return run()


def load_t3_target(vault):
    """`hub/t3.json` ({"thread", "t3"}), or None: alerts then stay on the hub."""
    c = read_json(vault.p(HUB_DIR, T3_FILE))
    ok = isinstance(c, dict) and isinstance(c.get("thread"), str) and c["thread"] and isinstance(c.get("t3"), str)
    return c if ok else None


def t3_send(target, text):
    """Messages the T3 Code thread; True once the server took it."""
    try:
        r = subprocess.run([target["t3"], "thread", "send", target["thread"], "-"], input=text, capture_output=True,
                           text=True, timeout=T3_TIMEOUT)
        return r.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


T3_SENDER = t3_send


def send_alerts_to_t3(vault, now):
    """Sends every alert of the last day T3 Code hasn't taken yet, oldest first, and marks each one it took (`t3`),
    so none goes twice. Stops at the first refusal (T3 down: the rest wait for the next check). Holds the alerts
    lock (the caller's). Returns how many went."""
    target = load_t3_target(vault)
    path = vault.p(ALERTS)
    if not target or not is_file(path):
        return 0
    lines, out, sent = jsonl(read_bytes(path)), [], 0
    for i, (raw, o, term) in enumerate(lines):
        if (term and o and isinstance(o.get("message"), str) and o.get("t3") is not True
                and is_num(o.get("at")) and o["at"] > now - T3_RESEND):
            text = (f"{NOTIFY_TITLE} clip-health alert from the hub ({hub_name()}), "
                    f"{local_time(o['at'], now)}:\n\n{o['message']}")
            if not T3_SENDER(target, text):
                out += [r for r, _, _ in lines[i:]]
                break
            raw = dump_line(dict(o, t3=True))
            sent += 1
        out.append(raw)
    if sent:
        rewrite_lines(path, out)
    return sent


def alerts_to_t3(vault, thread=None, t3=None, off=False, out=sys.stdout):
    """Turns T3 Code delivery on (naming the thread) and sends the last day's alerts it hasn't had, or off."""
    path = vault.p(HUB_DIR, T3_FILE)
    if off:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)
        print("Clip-health alerts go to the hub's notifications only.", file=out)
        return 0
    if not thread:
        raise PullError("--thread needs the T3 Code thread id (or pass --off)")
    t3 = os.path.abspath(os.path.expanduser(t3 or shutil.which("t3") or "~/.local/bin/t3"))
    if not os.access(t3, os.X_OK):
        raise PullError(f"no t3 CLI at {t3} (pass --t3)")
    hub_dir(vault)
    atomic_write(path, json.dumps({"schema": T3_SCHEMA, "v": 1, "thread": thread, "t3": t3, "at": time.time()},
                                  sort_keys=True).encode("utf-8"))
    with flocked(vault.p(ALERTS_LOCK)):
        sent = send_alerts_to_t3(vault, time.time())
    print(f"Clip-health alerts now also go to T3 Code thread {thread} ({t3} thread send); sent {sent} from the last "
          f"day. Off: training-pull.py alerts-to-t3 --off", file=out)
    return sent


def listen_queue(vault, days=2.0, now=None):
    """Flagged clips no listener has heard yet, newest first, for an audio-capable agent to hear blind: where the
    audio is and why it was flagged, never what any engine wrote, what was edited or what the owner remembers."""
    now = time.time() if now is None else now
    out = []
    for dev, o, outcome in kept_dictations(vault, now):
        # Mic Calibration clips are scored against the sentence shown (`calibration`), not heard blind.
        if o["capturedAt"] <= now - days * DAY or o.get("calibration"):
            continue
        path = audio_path(vault, dev, o)
        if not path:
            continue
        derived = vault.p("devices", dev, utc_day(o["capturedAt"]), "derived")
        heard = read_json(os.path.join(derived, f"{o['id']}.{LISTEN_SUFFIX}"))
        if heard and heard.get("generation") == o.get("generation"):
            continue
        flags = []
        if fallback_reason(o):
            flags.append("fallback")
        if (outcome or {}).get("outcome") in ("undone", "redictated"):
            flags.append((outcome or {}).get("outcome"))
        gap = internal_silence(path)
        if gap:
            flags.append(f"gap {gap:.1f} s")
        levels = o.get("levels") or {}
        floor_db = levels.get("noiseFloorDBFS")
        if is_num(floor_db) and floor_db > NOISY_FLOOR_DBFS:
            flags.append("noisy")
        if o.get("captureComplete") is False or (is_int(o.get("droppedChunks")) and o["droppedChunks"] > 0):
            flags.append("captured short")
        # Passive HFP telemetry (CBT-103): a headset call link (the keyboard's 10.7 kHz cliff) with no audio lost
        # mid-clip, captured in noise at low SNR, is garbled rather than dropped out. Queue metadata only: the
        # listener still hears the clip blind, and nothing here alerts or routes.
        cliff, active = o.get("callBandDropDB"), levels.get("activeP90DBFS")
        missing = max(0.0, o["missingSeconds"]) if is_num(o.get("missingSeconds")) else 0.0
        at_end = min(missing, max(0.0, o["missingAtStopSeconds"])) if is_num(o.get("missingAtStopSeconds")) else 0.0
        measured = max(0.0, o["zeroSeconds"]) if is_num(o.get("zeroSeconds")) else 0.0
        lost = gap or measured + missing - at_end >= GAP_SECONDS  # TrainingClipHealth.measuredLoss
        if is_num(cliff) and cliff < BLUETOOTH_CLIFF_DB and not lost:
            if (is_num(floor_db) and is_num(active) and floor_db > NOISY_FLOOR_DBFS
                    and active - floor_db <= NOISY_MAX_SNR_DB):
                flags.append("hfp garble" if (outcome or {}).get("outcome") in ("undone", "redictated") else "hfp low snr")
            # PR #39 only sets voiceProcessingRequested after a noisy HFP clip; queue the processed follow-up even
            # if WebKit DSP pushed the clip's own floor below -50 dBFS or SNR above 22 dB, so blind listening scores
            # processed vs unprocessed clips on the same walk.
            if o.get("voiceProcessingRequested") is True:
                flags.append("voice processing")
        attr = read_json(os.path.join(derived, f"{o['id']}.attr.json"))
        if attr and attr.get("inferred") is True:
            flags.append("engines disagree")
        if not flags:
            continue
        dj = read_json(vault.p("devices", dev, "device.json")) or {}
        out.append({"id": o["id"], "deviceID": dev, "device": dj.get("name") or "A device",
                    "capturedAt": o["capturedAt"], "local": local_time(o["capturedAt"], now), "audio": path,
                    "seconds": o.get("audioSeconds"), "sampleRate": o.get("sampleRate"), "flags": flags})
    return out


def listen_record(vault, rid, listener, body, now=None):
    """Keeps what a listener heard in clip `rid` (JSON: transcript, defects, notes) as `derived/<id>.listen.json`
    beside the dictation, so it expires and is forgotten with it. Returns the path."""
    now = time.time() if now is None else now
    if not is_uuid(rid):
        raise PullError("--record needs a dictation id")
    if not (isinstance(listener, str) and 0 < len(listener) <= 100):
        raise PullError("--listener needs a name")
    try:
        heard = json.loads(body)
    except ValueError:
        raise PullError("the listener's JSON doesn't parse")
    transcript, defects, notes = heard.get("transcript"), heard.get("defects", []), heard.get("notes")
    if not (isinstance(transcript, str) and len(transcript) <= 20000):
        raise PullError("transcript must be text")
    if not (isinstance(defects, list) and len(defects) <= 50 and all(isinstance(d, str) and len(d) <= 500 for d in defects)):
        raise PullError("defects must be a list of short texts")
    if notes is not None and not (isinstance(notes, str) and len(notes) <= 2000):
        raise PullError("notes must be text")
    with flocked(vault.p(".lock")):
        for dev, o, _ in kept_dictations(vault, now):
            if o["id"] != rid:
                continue
            dev_dir = vault.p("devices", dev)
            with flocked(os.path.join(dev_dir, ".lock")):
                # The hub's own Forget takes only this lock: check again, now, that it is still kept.
                now = max(now, time.time())
                if not any(d == dev and k["id"] == rid and k.get("generation") == o.get("generation")
                           for d, k, _ in kept_dictations(vault, now)):
                    break
                derived = ensure_dir(dev_dir, utc_day(o["capturedAt"]), "derived")
                path = os.path.join(derived, f"{rid}.{LISTEN_SUFFIX}")
                record = {"schema": LISTEN_SCHEMA, "v": 1, "id": rid, "capturedAt": o["capturedAt"],
                          "generation": o["generation"], "at": now, "listener": listener, "transcript": transcript,
                          "defects": defects}
                if notes:
                    record["notes"] = notes
                atomic_write(path, json.dumps(record, sort_keys=True).encode("utf-8"))
                return path
    raise PullError("no kept dictation has that id (expired or forgotten?)")


def usage_retry_after(text):
    """Seconds until a listener out of usage may be tried again, from its own message ("try again in 2 hours 5
    minutes"), else LISTEN_BLOCK."""
    m = re.search(r"try again in ([^.\n]*)", text, re.I)
    units = {"d": DAY, "h": 3600.0, "m": 60.0, "s": 1.0}
    secs = sum(float(n) * units[u[0].lower()] for n, u in re.findall(r"(\d+(?:\.\d+)?)\s*(day|hour|hr|h\b|minute|min|"
                                                                      r"m\b|second|sec|s\b)", m.group(1), re.I)) if m else 0
    return secs if secs > 0 else LISTEN_BLOCK


def hear_clip(vault, clip, model, codex, run=subprocess.run, timeout=LISTEN_TIMEOUT):
    """One flagged clip to a Codex model, blind: a 24 kHz copy under a neutral name in a scratch folder under
    `.replay` (removed here, else by the next sweep or Delete Everything). Returns (the JSON to keep or None, why it
    failed or None, seconds the listener is out of usage or None)."""
    d = tempfile.mkdtemp(prefix="listen-", dir=ensure_dir(vault.root, REPLAY_DIR))
    try:
        wav, out = os.path.join(d, "clip.wav"), os.path.join(d, "heard.json")
        r = run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", clip["audio"], wav],
                capture_output=True, timeout=120)
        if r.returncode != 0:
            return None, "the audio didn't convert", None
        with open(os.path.join(d, "hear.py"), "w") as f:
            f.write(HEAR_PY)
        with open(os.path.join(d, "schema.json"), "w") as f:
            json.dump(LISTEN_OUTPUT_SCHEMA, f)
        cmd = [codex, "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "-s", "read-only",
               "-C", d, "-m", model, "--output-schema", os.path.join(d, "schema.json"), "-o", out, LISTEN_PROMPT]
        try:
            p = run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return None, f"no answer in {timeout} s", None
        except OSError as e:
            return None, f"couldn't start {codex}: {e.strerror}", None
        if p.returncode != 0:
            said = (p.stderr or "") + "\n" + (p.stdout or "")
            if USAGE_RE.search(said):
                return None, "out of usage", usage_retry_after(said)
            errors = [line.strip()[:200] for line in said.splitlines() if re.match(r"\s*(ERROR|error)\b", line)]
            return None, f"codex exit {p.returncode}" + (f": {errors[-1]}" if errors else ""), None
        heard = read_json(out)
        if not isinstance(heard, dict):
            return None, "no answer", None
        if heard.get("heard") is not True:
            return None, "couldn't hear the audio", None
        return json.dumps({k: heard.get(k) for k in ("transcript", "defects", "notes")}), None, None
    finally:
        shutil.rmtree(d, ignore_errors=True)


def listen_auto(vault, codex=None, days=LISTEN_DAYS, max_clips=LISTEN_MAX, dry_run=False, now=None,
                run=subprocess.run, clock=time.time, out=sys.stdout):
    """Scheduled blind listening (CBT-69, DEC-56): every flagged clip nobody has heard yet goes to the first
    listener in LISTENERS that isn't out of usage, and what it heard is kept beside the dictation (`listen_record`),
    so it expires with it. A listener out of usage rests until the time it gave (else an hour) and the next one takes
    over; with none left the clips wait for the next run. Prints one line per run: counts, the listeners used and
    any out of usage, never the words."""
    started = clock()
    now = started if now is None else now
    rec = {"at": now, "listeners": [], "queued": 0, "heard": 0, "failed": 0, "skipped": 0, "outOfUsage": {}}
    codex = codex or shutil.which("codex") or os.path.expanduser("~/.local/bin/codex")
    os.makedirs(vault.root, exist_ok=True)
    fd = os.open(vault.p(".listen.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            rec["note"] = "another run is listening"
            print(json.dumps(rec, sort_keys=True), file=out, flush=True)
            return rec
        state = read_json(vault.p(LISTEN_STATE)) or {}
        blocked = {k: v for k, v in (state.get("outOfUsage") or {}).items()
                   if isinstance(v, dict) and is_num(v.get("until")) and v["until"] > now}
        tries = {k: v for k, v in (state.get("tries") or {}).items() if is_int(v)}
        queue = listen_queue(vault, days, now)
        rec["queued"] = len(queue)
        todo = []
        for clip in queue:
            if tries.get(clip["id"], 0) >= LISTEN_TRIES or (is_num(clip["seconds"]) and clip["seconds"] > LISTEN_MAX_SECONDS):
                rec["skipped"] += 1
            else:
                todo.append(clip)
        todo = todo[:max_clips]
        for clip in todo:
            while True:
                listener = next(((name, model) for name, model in LISTENERS if name not in blocked), None)
                if listener is None:
                    rec["note"] = "every listener is out of usage; the clips wait for a later run"
                    break
                if dry_run:
                    print(f"# would send {clip['id']} ({clip['device']}, {clip['local']}, "
                          f"{', '.join(clip['flags'])}) to {listener[0]}", file=out)
                    break
                body, why, rest = hear_clip(vault, clip, listener[1], codex, run)
                if rest is not None:
                    blocked[listener[0]] = {"until": now + (clock() - started) + rest, "reason": why}
                    continue  # the same clip, to the next listener
                if listener[0] not in rec["listeners"]:
                    rec["listeners"].append(listener[0])
                if body is not None:
                    try:
                        listen_record(vault, clip["id"], listener[0], body, now=now + (clock() - started))
                        rec["heard"] += 1
                        tries.pop(clip["id"], None)
                        break
                    except PullError as e:
                        why = str(e)
                rec["failed"] += 1
                tries[clip["id"]] = tries.get(clip["id"], 0) + 1
                rec.setdefault("errors", []).append(why)
                break
            if "note" in rec:
                break
        rec["outOfUsage"] = {k: round(v["until"]) for k, v in blocked.items()}
        if not dry_run:
            live = {clip["id"] for clip in queue}
            atomic_write(vault.p(LISTEN_STATE), json.dumps(
                {"schema": "afterword.training.listen-state", "v": 1, "outOfUsage": blocked,
                 "tries": {k: v for k, v in tries.items() if k in live}}, sort_keys=True).encode("utf-8"))
    finally:
        os.close(fd)
    print(json.dumps(rec, sort_keys=True), file=out, flush=True)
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
    """Prints the spike for each phone pulled (by --device; handoffs, a Mac's over SSH or a phone's over the tailnet,
    aren't the spike) and returns the best verdict."""
    now = time.time() if now is None else now
    pulls = [o for _, o, term in jsonl(read_bytes(vault.p("pulls.jsonl"))) if term and o]
    by_device = {}
    for p in pulls:
        if not str(p.get("device") or "").startswith(tuple(f"{via}:" for via in HANDOFF_VIA)):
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
                    raise TimedOut("the upload took too long")
                if not select.select([self.fd], [], [], min(self.idle, left))[0]:
                    raise TimedOut("the upload took too long" if left <= self.idle else "the upload stalled")
                chunk = os.read(self.fd, want)
            if not chunk:
                break
            self.total += len(chunk)
            if self.total > self.max_bytes:
                raise TooLarge("the upload is too large")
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
    """Writes the store layout from an uncompressed tar stream of a store (a Mac's `bsdtar -c -f - -C <store> .`, or
    the iPhone's own ustar writer) into `dest`, an empty folder; other names are skipped."""
    receive_tar(stream, dest, lambda parts, kind: allowed_entry(parts) == kind, limits)


def receive_tar(stream, dest, accept, limits=None):
    """Writes the members `accept(parts, kind)` keeps (True; False skips one; a PullError refuses the upload) from an
    uncompressed tar stream into `dest`, an empty folder, and returns their paths. Any unsafe member (absolute, `..`,
    NUL or backslash, deeper than 3, a link, device or fifo), or a stream without its end marker, refuses the whole
    upload. Never uses tarfile's extraction."""
    lim = dict(HANDOFF_LIMITS, **(limits or {}))
    reader = TimedReader(stream, lim["idle"], lim["deadline"], lim["max_bytes"])
    count, written = 0, []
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
                if not accept(parts, kind):
                    continue
                if kind == "dir":
                    ensure_dir(dest, *parts)
                    continue
                if m.size > lim["max_file"]:
                    raise TooLarge("a file in the upload is too large")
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
                written.append("/".join(parts))
            # tarfile ends quietly at end of input, even mid-archive (a dropped connection between two entries, or
            # inside a header). A whole archive has its end marker (two zero blocks) after the last entry.
            end = tf.offset
            while reader.read(1 << 16):
                pass
            if reader.total < end + 2 * tarfile.BLOCKSIZE:  # exactly the two blocks is whole: no record padding
                raise PullError("the upload was cut short")
    except tarfile.TarError:
        raise PullError("the upload is not a readable archive")
    return written


class Upload:
    """The transport for a handoff (a Mac's over SSH, an iPhone's over the tailnet): its store, already received,
    filed by the same `pull` as a phone."""
    provisions_endpoint = False

    def __init__(self, folder, transport="ssh"):
        self.folder, self.transport, self.receipt = folder, transport, None

    def copy_from(self, rel, dest):
        os.rename(self.folder, dest)  # .handoff and .staging are both in the vault: one file system
        return True

    def copy_to(self, src, rel):
        self.receipt = read_bytes(src)  # answered on the same connection; the device saves it

    def probe(self):
        return {"transport": self.transport, "unattended": False, "xcodeRunning": None}


def handoff(vault, stream, device=None, now=None, clock=time.time, limits=None, via="mac"):
    """Receives a device's store from `stream` (outside the vault lock), then files it with `pull` as
    `<via>:<deviceID>`: a Mac's over SSH ("mac") or an iPhone's over the tailnet ("tailnet"). Only adds what it carries,
    so a partial store (some days) is fine. (exit code, reply)."""
    transport, not_yours = HANDOFF_VIA[via]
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
            raise PullError(not_yours)
        local = vault.local_device_id()
        if local is not None and dev_id.lower() == local.lower():
            raise PullError("this is the hub's own capture; it is kept in place")
        upload = Upload(src, transport)
        rec = pull(vault, upload, f"{via}:{dev_id}", now=now, clock=clock)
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
    every other device's folder, the test cases, the reports, the phones' diagnostics and any leftover copy. Returns
    purgeBefore. The tailnet pairings (`hub/`) stay: they aren't training data."""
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
        for folder in ("reports", DIAGNOSTICS_DIR, STAGING_DIR, HANDOFF_DIR, REPLAY_DIR):
            remove_path(vault.p(folder))
        with flocked(vault.p(ALERTS_LOCK)):
            remove_path(vault.p(ALERTS))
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
        elif verb == "http-endpoint" and not args:
            code, reply = provision_mac_endpoint(vault, device, now=now)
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


# ---------------------------------------------------------------------------------------------- hub: iPhones over the tailnet

def hub_dir(vault):
    """`<vault>/hub` (0700): the tailnet pairings and the listener's address."""
    os.makedirs(vault.root, exist_ok=True)
    path = ensure_dir(vault.root, HUB_DIR)
    os.chmod(path, 0o700)
    return path


def token_hash(token):
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def load_tokens(vault):
    """{deviceID: {"sha256", "createdAt"}} from `hub/tokens.json`: one token per phone, kept only as its hash."""
    obj = read_json(vault.p(HUB_DIR, TOKENS_FILE)) or {}
    devices = obj.get("devices") if obj.get("schema") == TOKENS_SCHEMA else None
    return {dev_id: entry for dev_id, entry in (devices.items() if isinstance(devices, dict) else [])
            if is_uuid(dev_id) and isinstance(entry, dict) and isinstance(entry.get("sha256"), str)
            and SHA256_RE.match(entry["sha256"])}


def save_token(vault, dev_id, token, now):
    """Pairs `token` (its hash) with this phone, replacing its previous one. Callers hold the vault lock."""
    folder = hub_dir(vault)
    devices = load_tokens(vault)
    devices[dev_id] = {"sha256": token_hash(token), "createdAt": now}
    atomic_write(os.path.join(folder, TOKENS_FILE), json.dumps(
        {"schema": TOKENS_SCHEMA, "v": 1, "devices": devices}, sort_keys=True).encode("utf-8"))


def mint_token(vault, dev_id, now=None):
    token = secrets.token_urlsafe(32)
    save_token(vault, dev_id, token, time.time() if now is None else now)
    return token


def token_device(vault, authorization):
    """The phone an `Authorization: Bearer <token>` header belongs to, or None."""
    if not isinstance(authorization, str):
        return None
    scheme, _, token = authorization.strip().partition(" ")
    token = token.strip()
    if scheme.lower() != "bearer" or not token or len(token) > 512:
        return None
    digest, found = token_hash(token), None
    for dev_id, entry in load_tokens(vault).items():
        if hmac.compare_digest(entry["sha256"], digest):
            found = dev_id
    return found


def http_config(url, port, https_port, now):
    return {"schema": HTTP_SCHEMA, "v": 1, "url": url, "port": port, "httpsPort": https_port, "updatedAt": now}


def load_http_config(vault):
    """`hub/http.json` (written by install-listener), or None: without it no phone is given an address."""
    obj = read_json(vault.p(HUB_DIR, HTTP_FILE))
    if obj and obj.get("schema") == HTTP_SCHEMA and isinstance(obj.get("url"), str) and obj["url"].startswith("https://"):
        return obj
    return None


def endpoint_valid(phone, dev_id, url, tokens):
    """Whether a phone's `hub.json` still gets it in: this phone's, the current address, a token the hub knows."""
    entry, token = tokens.get(dev_id), (phone or {}).get("token")
    return bool(phone and phone.get("schema") == ENDPOINT_SCHEMA and phone.get("deviceID") == dev_id
                and phone.get("url") == url and isinstance(token, str) and entry is not None
                and hmac.compare_digest(entry["sha256"], token_hash(token)))


def provision_endpoint(vault, dev, src, dev_id, now):
    """After a devicectl pull: hands the phone the listener's address and its own token (`Training/hub.json`) unless
    the copy it has (`src/hub.json`) still works. None with no listener installed, else "ok", "provisioned" or
    "error: ..."; never raises (the pull goes on). The token goes only to the phone, and its hash to tokens.json."""
    try:
        conf = load_http_config(vault)
        if conf is None:
            return None
        if endpoint_valid(read_json(os.path.join(src, "hub.json")), dev_id, conf["url"], load_tokens(vault)):
            return "ok"
        token = secrets.token_urlsafe(32)
        body = {"schema": ENDPOINT_SCHEMA, "v": 1, "url": conf["url"], "token": token, "deviceID": dev_id,
                "hubName": hub_name(), "updatedAt": now}
        tmp = tempfile.mkdtemp(dir=os.path.dirname(src))
        try:
            path = os.path.join(tmp, "hub.json")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(json.dumps(body, sort_keys=True).encode("utf-8"))
            dev.copy_to(path, PHONE_DIR + "/hub.json")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        save_token(vault, dev_id, token, now)  # once the phone has it: a failed copy leaves its old token working
        return "provisioned"
    except Exception as e:
        return "error: " + content_free(e)


def provision_mac_endpoint(vault, dev_id, now=None):
    """Over a Mac's restricted SSH key (`serve http-endpoint`): mints a per-Mac bearer token for the tailnet HTTPS
    listener and returns its `Training/hub.json` payload (never stored plaintext on the hub)."""
    if not is_uuid(dev_id):
        return 1, {"ok": False, "error": "device id required"}
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")):
        conf = load_http_config(vault)
        if conf is None:
            return 1, {"ok": False, "error": "hub http listener not installed"}
        ts = time.time() if now is None else now
        token = secrets.token_urlsafe(32)
        save_token(vault, dev_id, token, ts)
    body = {"schema": ENDPOINT_SCHEMA, "v": 1, "url": conf["url"], "token": token, "deviceID": dev_id,
            "hubName": hub_name(), "updatedAt": ts}
    return 0, {"ok": True, "endpoint": body}


def inflate_bytes(raw, max_bytes, step=1 << 18):
    """Raw DEFLATE (RFC 1951) in memory, capped at `max_bytes` (for `/v1/transcribe`, never touches disk)."""
    d, out = zlib.decompressobj(-15), bytearray()
    try:
        data = raw
        while True:
            piece = d.decompress(data, step)
            if len(out) + len(piece) > max_bytes:
                raise TooLarge("the upload is too large")
            out.extend(piece)
            if d.eof or not d.unconsumed_tail:
                break
            data = d.unconsumed_tail
        tail = d.flush(step)
        if len(out) + len(tail) > max_bytes:
            raise TooLarge("the upload is too large")
        out.extend(tail)
    except zlib.error:
        raise PullError("the upload is not deflate data")
    if not d.eof or d.unused_data:
        raise PullError("the upload was cut short")
    return bytes(out)


def hub_socket_request(sock_path, header, payload=b"", timeout=TRANSCRIBE_TIMEOUT):
    """Sends one JSON header line + optional binary PCM payload to Afterword-Mac's local `hub-transcribe.sock` and
    reads back one JSON reply line."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(sock_path)
        s.sendall(dump_line(header))
        if payload:
            s.sendall(payload)
        buf = bytearray()
        while len(buf) < (1 << 20):
            chunk = s.recv(65536)
            if not chunk:
                break
            buf.extend(chunk)
            nl = buf.find(b"\n")
            if nl != -1:
                return json.loads(buf[:nl].decode("utf-8"))
        if buf:
            return json.loads(buf.decode("utf-8"))
        raise PullError("empty reply from hub engine")


def warm_hub_socket(sock_path):
    """Best-effort async warm nudge on `GET /v1/ping` so Cohere 2B + Metal 4 GPU wake while the user speaks."""
    if not sock_path or not os.path.exists(sock_path):
        return
    with contextlib.suppress(Exception):
        hub_socket_request(sock_path, {"v": 1, "op": "warm"}, timeout=1.0)


def inflate(src, out, max_bytes, step=1 << 20):
    """Raw DEFLATE (RFC 1951: no zlib or gzip header) from the file `src` into `out`, at most `max_bytes`: the whole
    stream and nothing after it."""
    d, total = zlib.decompressobj(-15), 0
    try:
        with open(src, "rb") as inp:
            while True:
                chunk = inp.read(1 << 16)
                if not chunk:
                    break
                if d.eof:
                    raise PullError("the upload was cut short")  # bytes after the end of the stream
                data = chunk
                while True:  # `step` at a time: a small body can inflate to a lot
                    piece = d.decompress(data, step)
                    total += len(piece)
                    if total > max_bytes:
                        raise TooLarge("the upload is too large")
                    out.write(piece)
                    if d.eof or (not d.unconsumed_tail and len(piece) < step):
                        break
                    data = d.unconsumed_tail
    except zlib.error:
        raise PullError("the upload is not deflate data")
    if not d.eof or d.unused_data:
        raise PullError("the upload was cut short")


def diagnostics_entry(parts, kind):
    """receive_tar's rule for a diagnostics upload: flat files with known names (`.` itself is fine)."""
    if kind == "dir" and not parts:
        return False
    if kind == "file" and len(parts) == 1 and parts[0] in DIAGNOSTICS_FILES:
        return True
    raise PullError("not a diagnostics file")


def store_diagnostics(vault, stream, dev_id, limits=None):
    """Receives a phone's diagnostics files (a tar stream) outside the vault lock, then puts each in
    `diagnostics/<deviceID>/`, replacing its older copy in one rename, under the lock. Returns their names."""
    os.makedirs(vault.root, exist_ok=True)
    exclude_from_backup(vault.root)
    tmp = tempfile.mkdtemp(dir=ensure_dir(vault.root, HANDOFF_DIR))
    try:
        names = receive_tar(stream, tmp, diagnostics_entry, dict(limits or {}, max_file=DIAGNOSTICS_MAX_FILE))
        with flocked(vault.p(".lock")):
            folder = ensure_dir(vault.root, DIAGNOSTICS_DIR, dev_id)
            for path in (vault.p(DIAGNOSTICS_DIR), folder):
                os.chmod(path, 0o700)
            for name in names:
                os.replace(os.path.join(tmp, name), os.path.join(folder, name))
            fsync_dir(folder)
        return sorted(names)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def http_status(e):
    return 413 if isinstance(e, TooLarge) else 408 if isinstance(e, TimedOut) else 400


def content_length(headers):
    """The request's Content-Length: None when there is none."""
    raw = headers.get("Content-Length")
    if raw is None:
        return None
    if not re.fullmatch(r"[0-9]{1,15}", raw.strip()):
        raise PullError("bad Content-Length")
    return int(raw.strip())


class HubServer(http.server.ThreadingHTTPServer):
    """The tailnet listener: plain HTTP on the loopback, which `tailscale serve` fronts with HTTPS. `now` fixes the
    clock for tests; `log` gets one content-free line per request."""
    daemon_threads = True

    def __init__(self, vault, address=("127.0.0.1", DEFAULT_LISTEN_PORT), limits=None, now=None, log=None,
                 hub_socket=HUB_TRANSCRIBE_SOCKET):
        self.vault, self.now = vault, now
        self.hub_socket = hub_socket
        self.limits = dict(HANDOFF_LIMITS, **(limits or {}))
        self.log, self.log_lock = log if log is not None else sys.stderr, threading.Lock()
        if ":" in address[0]:
            self.address_family = socket.AF_INET6
        super().__init__(address, HubRequestHandler)


class HubRequestHandler(http.server.BaseHTTPRequestHandler):
    """`GET /v1/ping`, `POST /v1/handoff` (a phone's store, as a tar) and `POST /v1/diagnostics` (its logs), each with
    `Authorization: Bearer <token>`; the body may be raw DEFLATE (`X-Afterword-Encoding: deflate`). Every reply is one
    JSON object. One request per connection (HTTP/1.0)."""
    server_version = "AfterwordHub/1"
    sys_version = ""

    def setup(self):
        self.timeout = self.server.limits["idle"]  # every read and write on the connection
        super().setup()
        self.started, self.route, self.device_id, self.received, self.body_pending = time.monotonic(), "-", None, 0, False

    def log_message(self, format, *args):
        pass  # the stock line carries the client's request line: `reply` logs a content-free one

    def send_error(self, code, message=None, explain=None):
        """What the stock parser refuses (a malformed request, an unknown method), as JSON like everything else."""
        self.close_connection = True
        try:
            phrase = http.HTTPStatus(code).phrase.lower()
        except ValueError:
            phrase = "error"
        self.reply(code, {"ok": False, "error": phrase})

    def do_GET(self):
        self.started = time.monotonic()
        self.body_pending = "Content-Length" in self.headers
        path = urllib.parse.urlsplit(self.path).path
        self.route = path if path in ROUTES else "-"
        try:
            code, obj = self.answer(path)
        except Exception as e:  # never a record's text, a path or a token
            code, obj = 500, {"ok": False, "error": content_free(e)}
        self.reply(code, obj)

    do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_GET

    def answer(self, path):
        want = ROUTES.get(path)
        if want is None:
            return 404, {"ok": False, "error": "not found"}
        if self.command != want:
            return 405, {"ok": False, "error": "method not allowed"}
        dev = token_device(self.server.vault, self.headers.get("Authorization"))
        if dev is None:
            return 401, {"ok": False, "error": "not authorized"}
        self.device_id = dev
        if path == "/v1/ping":
            if self.server.hub_socket:
                threading.Thread(target=warm_hub_socket, args=(self.server.hub_socket,), daemon=True).start()
            return 200, {"ok": True, "hub": hub_name(), "deviceID": dev}
        if path == "/v1/transcribe":
            return self.transcribe()
        return self.upload(path, dev)

    def transcribe(self):
        try:
            length = None if "Transfer-Encoding" in self.headers else content_length(self.headers)
        except PullError as e:
            self.body_pending = False
            return 400, {"ok": False, "code": "invalid", "error": str(e)}
        if length is None:
            self.body_pending = False
            return 411, {"ok": False, "code": "invalid", "error": "Content-Length is required"}
        if length <= 0:
            return 400, {"ok": False, "code": "invalid", "error": "empty audio"}
        if length > TRANSCRIBE_MAX_BYTES:
            return 413, {"ok": False, "code": "too-long", "error": "the audio is too large"}
        encoding = (self.headers.get("X-Afterword-Encoding") or "identity").strip().lower()
        if encoding not in ("identity", "deflate"):
            return 400, {"ok": False, "code": "invalid", "error": "unknown X-Afterword-Encoding"}
        raw_rate = (self.headers.get("X-Afterword-Sample-Rate") or str(TRANSCRIBE_SAMPLE_RATE)).strip()
        if raw_rate != str(TRANSCRIBE_SAMPLE_RATE):
            return 400, {"ok": False, "code": "invalid", "error": "sample rate must be 16000"}
        locale = (self.headers.get("X-Afterword-Locale") or "").strip() or None
        if locale is not None and not TRANSCRIBE_LOCALE_RE.match(locale):
            return 400, {"ok": False, "code": "invalid", "error": "invalid locale"}
        buf = io.BytesIO()
        try:
            self.receive(length, buf, TRANSCRIBE_TIMEOUT)
            pcm = buf.getvalue()
            if encoding == "deflate":
                pcm = inflate_bytes(pcm, TRANSCRIBE_MAX_BYTES)
        except PullError as e:
            return http_status(e), {"ok": False, "code": "invalid", "error": str(e)}
        if not pcm or len(pcm) % 2 != 0 or len(pcm) > TRANSCRIBE_MAX_BYTES:
            return 400, {"ok": False, "code": "invalid", "error": "invalid PCM byte length"}
        sock_path = self.server.hub_socket
        if not sock_path:
            return 503, {"ok": False, "code": "unavailable", "error": "hub engine unavailable"}
        try:
            header = {"v": 1, "sampleRate": TRANSCRIBE_SAMPLE_RATE, "bytes": len(pcm)}
            if locale is not None:
                header["locale"] = locale
            reply = hub_socket_request(sock_path, header, pcm, timeout=TRANSCRIBE_TIMEOUT)
        except socket.timeout:
            return 504, {"ok": False, "code": "timeout", "error": "hub engine timed out"}
        except OSError:
            return 503, {"ok": False, "code": "unavailable", "error": "hub engine unavailable"}
        except (ValueError, PullError):
            return 502, {"ok": False, "code": "failed", "error": "invalid hub engine reply"}
        if not isinstance(reply, dict):
            return 502, {"ok": False, "code": "failed", "error": "invalid hub engine reply"}
        if reply.get("ok") is True:
            return 200, reply
        code = reply.get("code")
        if code in ("busy", "unavailable"):
            return 503, reply
        if code == "invalid":
            return 400, reply
        return 502, reply

    def upload(self, path, dev):
        lim, vault = self.server.limits, self.server.vault
        try:
            length = None if "Transfer-Encoding" in self.headers else content_length(self.headers)
        except PullError as e:
            self.body_pending = False
            return 400, {"ok": False, "error": str(e)}
        if length is None:
            self.body_pending = False
            return 411, {"ok": False, "error": "Content-Length is required"}
        if length > lim["max_bytes"]:
            return 413, {"ok": False, "error": "the upload is too large"}
        encoding = (self.headers.get("X-Afterword-Encoding") or "identity").strip().lower()
        if encoding not in ("identity", "deflate"):
            return 400, {"ok": False, "error": "unknown X-Afterword-Encoding"}
        os.makedirs(vault.root, exist_ok=True)
        folder, temps = ensure_dir(vault.root, HANDOFF_DIR), []
        try:
            fd, body = tempfile.mkstemp(dir=folder, prefix="body-")  # 0600
            temps.append(body)
            with os.fdopen(fd, "wb") as out:
                self.receive(length, out, lim["deadline"])
            plain = body
            if encoding == "deflate":
                fd, plain = tempfile.mkstemp(dir=folder, prefix="plain-")
                temps.append(plain)
                with os.fdopen(fd, "wb") as out:
                    inflate(body, out, lim["max_bytes"])
            with open(plain, "rb") as f:
                if path == "/v1/handoff":
                    code, reply = handoff(vault, f, device=dev, now=self.server.now, limits=lim, via="tailnet")
                    return (200 if code == 0 else 422), reply
                return 200, {"ok": True, "files": store_diagnostics(vault, f, dev, lim)}
        except PullError as e:
            return http_status(e), {"ok": False, "error": str(e)}
        finally:
            for temp in temps:
                with contextlib.suppress(OSError):
                    os.unlink(temp)

    def receive(self, length, out, deadline):
        """The body into `out`: each read waits at most the idle limit (the socket's timeout), all of it `deadline`."""
        self.body_pending = False
        end = time.monotonic() + deadline
        while self.received < length:
            if time.monotonic() > end:
                raise TimedOut("the upload took too long")
            try:
                chunk = self.rfile.read1(min(length - self.received, 1 << 16))
            except socket.timeout:
                raise TimedOut("the upload stalled")
            except OSError:
                chunk = b""
            if not chunk:
                raise PullError("the upload was cut short")
            out.write(chunk)
            self.received += len(chunk)

    def drain(self):
        """Reads (and drops) a small body that was refused unread, so the client gets the reply, not a reset."""
        self.body_pending = False
        with contextlib.suppress(OSError, PullError):
            left = content_length(self.headers) or 0
            if left > DRAIN_LIMIT:
                return
            while left > 0:
                chunk = self.rfile.read1(min(left, 1 << 16))
                if not chunk:
                    break
                left -= len(chunk)
                self.received += len(chunk)

    def reply(self, code, obj):
        if self.body_pending:
            self.drain()
        body = dump_line(obj)
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
        except OSError:
            self.close_connection = True  # the client went away
        method = self.command if self.command in ("GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS") else "-"
        line = (f"{utc_iso(time.time())} {method} {self.route} {code} {self.received}B "
                f"{(self.device_id or '-')[:8]} {int((time.monotonic() - self.started) * 1000)}ms\n")
        with self.server.log_lock, contextlib.suppress(Exception):
            self.server.log.write(line)
            self.server.log.flush()


def serve_http(vault, port=None, bind="127.0.0.1", log=None):
    """Runs the tailnet listener (the LaunchAgent's command) until it is stopped. Loopback only: `tailscale serve` is
    the only way in."""
    log = log if log is not None else sys.stderr
    try:
        loopback = ipaddress.ip_address(bind).is_loopback
    except ValueError:
        loopback = False
    if not loopback:
        raise PullError("--bind must be a loopback address: `tailscale serve` is the only way in")
    if port is None:
        conf = load_http_config(vault) or {}
        port = conf["port"] if is_int(conf.get("port")) else DEFAULT_LISTEN_PORT
    os.makedirs(vault.root, exist_ok=True)
    exclude_from_backup(vault.root)
    srv = HubServer(vault, (bind, port), log=log)
    print(f"{utc_iso(time.time())} listening on {bind}:{srv.server_address[1]} for {vault.root}", file=log, flush=True)
    try:
        srv.serve_forever()
    finally:
        srv.server_close()
    return 0


def find_tailscale():
    return shutil.which("tailscale") or (TAILSCALE_APP if os.access(TAILSCALE_APP, os.X_OK) else None)


def tailscale_json(tailscale, args, run):
    """A read-only `tailscale <args>` query's JSON object."""
    what = "tailscale " + " ".join(args)
    try:
        r = run([tailscale, *args], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as e:
        raise PullError(f"{what}: {content_free(e)}")
    if r.returncode != 0:
        raise PullError(f"{what} failed: {(r.stderr or r.stdout or '').strip()[-300:]}")
    try:
        obj = json.loads((r.stdout or "").strip() or "{}")
    except ValueError:
        obj = None
    if not isinstance(obj, dict):
        raise PullError(f"{what} printed something unexpected")
    return obj


def tailnet_name(status_obj):
    name = str((status_obj.get("Self") or {}).get("DNSName") or "").rstrip(".")
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", name):
        raise PullError("`tailscale status` gives this Mac no DNS name (is Tailscale up, with MagicDNS on?)")
    return name


def serve_conflict(config, https_port, port):
    """Why `tailscale serve` can't put the listener on this HTTPS port (something else has it, or it is open to the
    Internet), or None. Already ours is fine."""
    ours = (f"http://127.0.0.1:{port}", f"http://127.0.0.1:{port}/")
    tcp = config.get("TCP") if isinstance(config.get("TCP"), dict) else {}
    entry = tcp.get(str(https_port))
    if entry is not None and not (isinstance(entry, dict) and entry.get("HTTPS")):
        return f"port {https_port} is already served by something else"
    web = config.get("Web") if isinstance(config.get("Web"), dict) else {}
    for host, site in web.items():
        if str(host).endswith(f":{https_port}"):
            handlers = (site or {}).get("Handlers") if isinstance(site, dict) else None
            if not isinstance(handlers, dict) or any(
                    path != "/" or not isinstance(h, dict) or h.get("Proxy") not in ours for path, h in handlers.items()):
                return f"port {https_port} is already served by something else"
    public = config.get("AllowFunnel") if isinstance(config.get("AllowFunnel"), dict) else {}
    if any(str(host).endswith(f":{https_port}") and on for host, on in public.items()):
        return f"port {https_port} is open to the public Internet; turn that off first"
    return None


def check_https_port(https_port):
    if not 0 < https_port < 65536:
        raise PullError(f"--https-port {https_port} is not a port")
    if https_port in RESERVED_HTTPS_PORTS:
        raise PullError(f"--https-port {https_port} is used on the hub by other services; pick another "
                        f"(default {DEFAULT_HTTPS_PORT})")


def listener_plan(vault, port, https_port, tailscale, url=None, home=None, now=None):
    """The listener's LaunchAgent, `hub/http.json` and every command, for install-listener and uninstall-listener."""
    home = home or os.path.expanduser("~")
    script, log = vault.p("bin", "training-pull.py"), vault.p("logs", "listener.log")
    plist_path = os.path.join(home, "Library", "LaunchAgents", f"{LISTENER_LABEL}.plist")
    domain = f"gui/{os.getuid()}"
    return {"script": script, "plist_path": plist_path,
            "plist": {"Label": LISTENER_LABEL,
                      "ProgramArguments": ["/usr/bin/python3", "-I", script, "serve-http", "--vault", vault.root,
                                           "--port", str(port)],
                      "RunAtLoad": True, "KeepAlive": True, "StandardOutPath": log, "StandardErrorPath": log},
            "http_path": vault.p(HUB_DIR, HTTP_FILE),
            "http": http_config(url, port, https_port, now) if url else None,
            "bootout": ["launchctl", "bootout", f"{domain}/{LISTENER_LABEL}"],
            "print": ["launchctl", "print", f"{domain}/{LISTENER_LABEL}"],
            "bootstrap": ["launchctl", "bootstrap", domain, plist_path],
            "serve": [tailscale, "serve", "--bg", f"--https={https_port}", f"http://127.0.0.1:{port}"],
            "serve_off": [tailscale, "serve", f"--https={https_port}", "off"]}


def listener_answers(port):
    """Whether anything answers HTTP on 127.0.0.1:<port> (any status: the listener refuses a request with no token)."""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        conn.request("GET", "/v1/ping")
        conn.getresponse().read()
        return True
    except (OSError, http.client.HTTPException):
        return False
    finally:
        conn.close()


def restart_listener(plan, port, run, probe=listener_answers, sleep=time.sleep, wait=LISTENER_RESTART_WAIT):
    """Replaces the running listener with the plist's. `launchctl bootout` can return before launchd has let the old
    job go, and a bootstrap then fails (error 5, Input/output error): this waits until launchd no longer knows the
    label, retries a failed bootstrap, then waits until the new listener answers on loopback, all within `wait`
    seconds. Raises PullError otherwise, so a listener that isn't up is never reported installed."""
    deadline = time.monotonic() + wait
    run(plan["bootout"], capture_output=True)
    while run(plan["print"], capture_output=True).returncode == 0 and time.monotonic() < deadline:
        sleep(0.2)
    while True:
        r = run(plan["bootstrap"], capture_output=True, text=True, timeout=60)
        if r.returncode == 0:
            break
        if time.monotonic() >= deadline:
            raise PullError(f"{shlex.join(plan['bootstrap'])} failed: {(r.stderr or r.stdout or '').strip()[-300:]}")
        sleep(0.5)
    while not probe(port):
        if time.monotonic() >= deadline:
            raise PullError(f"{LISTENER_LABEL} is loaded but nothing answers on 127.0.0.1:{port} after {wait:.0f} s "
                            f"(see {plan['plist']['StandardOutPath']})")
        sleep(0.2)


def install_listener(vault, port=DEFAULT_LISTEN_PORT, https_port=DEFAULT_HTTPS_PORT, dry_run=False, out=sys.stdout,
                     home=None, run=subprocess.run, tailscale=None, now=None, probe=listener_answers, sleep=time.sleep,
                     wait=LISTENER_RESTART_WAIT):
    """Puts the listener on the tailnet: a KeepAlive LaunchAgent running `serve-http` on 127.0.0.1:<port>, `tailscale
    serve` (tailnet only) on https://<this Mac's tailnet name>:<https_port>, and `hub/http.json`, written last, which
    makes the next devicectl pull hand each phone the address and its token. `--dry-run` only reads."""
    if not 0 < port < 65536:
        raise PullError(f"--port {port} is not a port")
    check_https_port(https_port)
    tailscale = tailscale or find_tailscale()
    if not tailscale:
        raise PullError(f"no tailscale CLI on PATH or at {TAILSCALE_APP}")
    name = tailnet_name(tailscale_json(tailscale, ["status", "--json"], run))
    conflict = serve_conflict(tailscale_json(tailscale, ["serve", "status", "--json"], run), https_port, port)
    if conflict:
        raise PullError(f"tailscale serve: {conflict}")
    now = time.time() if now is None else now
    plan = listener_plan(vault, port, https_port, tailscale, f"https://{name}:{https_port}", home, now)
    if dry_run:
        print(f"# would copy {os.path.abspath(__file__)} -> {plan['script']}", file=out)
        print(f"# would write {plan['plist_path']}:\n{plistlib.dumps(plan['plist']).decode()}", file=out)
        print("# would run: " + shlex.join(plan["bootout"]) + " (failure ignored), then wait until launchd lets it go",
              file=out)
        print("# would run: " + shlex.join(plan["bootstrap"]) + f" (retried until it takes), then wait until "
              f"127.0.0.1:{port} answers (at most {wait:.0f} s in all, else fail)", file=out)
        print("# would run: " + shlex.join(plan["serve"]), file=out)
        print(f"# would write {plan['http_path']}:\n{json.dumps(plan['http'], indent=2, sort_keys=True)}", file=out)
        return plan
    install_script(vault)
    ensure_dir(vault.root, "logs")
    os.makedirs(os.path.dirname(plan["plist_path"]), exist_ok=True)
    atomic_write(plan["plist_path"], plistlib.dumps(plan["plist"]))
    restart_listener(plan, port, run, probe, sleep, wait)
    r = run(plan["serve"], capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise PullError(f"{shlex.join(plan['serve'])} failed: {(r.stderr or r.stdout or '').strip()[-300:]}")
    hub_dir(vault)
    atomic_write(plan["http_path"], json.dumps(plan["http"], sort_keys=True).encode("utf-8"))
    print(f"Installed {LISTENER_LABEL} on 127.0.0.1:{port}, served on the tailnet at {plan['http']['url']}; "
          f"log {plan['plist']['StandardOutPath']}. Each iPhone gets the address and its token at its next pull.",
          file=out)
    return plan


def uninstall_listener(vault, https_port=None, dry_run=False, out=sys.stdout, home=None, run=subprocess.run,
                       tailscale=None):
    """Turns `tailscale serve` off on the listener's port, removes the LaunchAgent and `hub/http.json` (so pulls stop
    handing out the address). The vault and the pairings (tokens.json) stay."""
    conf = load_http_config(vault) or {}
    if https_port is None:
        https_port = conf["httpsPort"] if is_int(conf.get("httpsPort")) else DEFAULT_HTTPS_PORT
    check_https_port(https_port)
    port = conf["port"] if is_int(conf.get("port")) else DEFAULT_LISTEN_PORT
    plan = listener_plan(vault, port, https_port, tailscale or find_tailscale() or "tailscale", home=home)
    if dry_run:
        for cmd in (plan["serve_off"], plan["bootout"]):
            print("# would run: " + shlex.join(cmd), file=out)
        print(f"# would remove {plan['plist_path']} and {plan['http_path']}", file=out)
        return plan
    try:
        r = run(plan["serve_off"], capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            print(f"tailscale serve off failed (turn it off by hand): {(r.stderr or r.stdout or '').strip()[-300:]}",
                  file=out)
    except (OSError, subprocess.SubprocessError) as e:
        print(f"tailscale serve off failed (turn it off by hand): {content_free(e)}", file=out)
    run(plan["bootout"], capture_output=True)
    for path in (plan["plist_path"], plan["http_path"]):
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)
    print(f"Removed {LISTENER_LABEL} and its tailnet address (the vault and pairings are untouched).", file=out)
    return plan


def listen_agent_plan(vault, interval, codex, home=None):
    """The scheduled blind-listening LaunchAgent (`listen-auto` every `interval` seconds and at load)."""
    home = home or os.path.expanduser("~")
    script, log = vault.p("bin", "training-pull.py"), vault.p("logs", "listen.log")
    plist_path = os.path.join(home, "Library", "LaunchAgents", f"{LISTEN_LABEL}.plist")
    domain = f"gui/{os.getuid()}"
    return {"script": script, "plist_path": plist_path,
            "plist": {"Label": LISTEN_LABEL,
                      "ProgramArguments": ["/usr/bin/python3", "-I", script, "listen-auto", "--vault", vault.root,
                                           "--codex", codex],
                      "EnvironmentVariables": {"PATH": f"{os.path.dirname(codex)}:/usr/bin:/bin:/usr/sbin:/sbin"},
                      "StartInterval": int(interval), "RunAtLoad": True, "ProcessType": "Background",
                      "StandardOutPath": log, "StandardErrorPath": log},
            "bootout": ["launchctl", "bootout", f"{domain}/{LISTEN_LABEL}"],
            "print": ["launchctl", "print", f"{domain}/{LISTEN_LABEL}"],
            "bootstrap": ["launchctl", "bootstrap", domain, plist_path]}


def install_listen_agent(vault, interval=3600, codex=None, dry_run=False, out=sys.stdout, home=None,
                         run=subprocess.run, sleep=time.sleep, wait=LISTENER_RESTART_WAIT):
    codex = os.path.abspath(os.path.expanduser(codex or shutil.which("codex") or "~/.local/bin/codex"))
    if not os.access(codex, os.X_OK):
        raise PullError(f"no Codex CLI at {codex} (pass --codex)")
    plan = listen_agent_plan(vault, interval, codex, home)
    if dry_run:
        print(f"# would copy {os.path.abspath(__file__)} -> {plan['script']}", file=out)
        print(f"# would write {plan['plist_path']}:\n{plistlib.dumps(plan['plist']).decode()}", file=out)
        print("# would run: " + shlex.join(plan["bootout"]) + " (failure ignored), then " + shlex.join(plan["bootstrap"]),
              file=out)
        return plan
    install_script(vault)
    ensure_dir(vault.root, "logs")
    os.makedirs(os.path.dirname(plan["plist_path"]), exist_ok=True)
    atomic_write(plan["plist_path"], plistlib.dumps(plan["plist"]))
    restart_listener(plan, None, run, probe=lambda _: True, sleep=sleep, wait=wait)
    print(f"Installed {LISTEN_LABEL}: flagged clips go to {', then '.join(n for n, _ in LISTENERS)} every "
          f"{interval}s; log {plan['plist']['StandardOutPath']}. Turn it off with: "
          f"python3 {shlex.quote(plan['script'])} uninstall-listen-agent", file=out)
    return plan


def uninstall_listen_agent(dry_run=False, out=sys.stdout, home=None, run=subprocess.run):
    plan = listen_agent_plan(Vault(DEFAULT_VAULT), 3600, "codex", home)
    if dry_run:
        print("# would run: " + shlex.join(plan["bootout"]) + f"\n# would remove {plan['plist_path']}", file=out)
        return plan
    run(plan["bootout"], capture_output=True)
    with contextlib.suppress(FileNotFoundError):
        os.unlink(plan["plist_path"])
    print(f"Removed {LISTEN_LABEL}: no clip is sent to a listener any more (what was heard stays, and expires with "
          f"its clip).", file=out)
    return plan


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
        self.notified = []
        globals()["NOTIFIER"] = lambda title, message: self.notified.append(message) or True

    def tearDown(self):
        globals()["NOTIFIER"] = osascript_notify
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

    def dictation(self, n, at, gen=1, wav=b"ok", audio_file=None, newline=True, extra=None):
        rid = uid(n)
        af = audio_file or (f"audio/{rid}.wav" if wav is not None else None)
        self.put("dictations.jsonl", {"schema": "afterword.training.dictation", "v": 1, "id": rid,
                                      "capturedAt": at, "generation": gen, "rawText": f"secret {n}",
                                      "audioFile": af, **(extra or {})}, at, newline)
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

    def test_alerts_at_ingest_once_per_burst_and_never_the_words(self):
        fell = {"selectedEngine": "Cohere Nano", "actualEngine": "apple-speech",
                "fallbackReason": "set aside after the keyboard closed while loading"}
        self.dictation(1, NOW - 7200, extra=fell)  # one alone (a model still loading) is no alert
        self.pull()
        self.assertEqual(self.notified, [])
        self.dictation(2, NOW - 600, extra=fell)
        self.dictation(3, NOW - 300, extra=fell)
        self.pull()
        self.assertEqual(len(self.notified), 1)
        self.assertIn("2 of 2 dictations since", self.notified[0])
        self.assertIn("ran on Apple Speech, not Cohere Nano (set aside after the keyboard closed while loading)",
                      self.notified[0])
        self.dictation(4, NOW - 60, extra=fell)  # the same trouble within 6 hours of captures: no second alert
        self.pull()
        self.assertEqual(len(self.notified), 1)
        for n in (5, 6, 7):
            at = NOW - 200 + n
            self.dictation(n, at)
            self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n),
                                        "capturedAt": at, "observedAt": at + 5, "outcome": "undone"}, at)
        self.pull()
        self.assertEqual(len(self.notified), 2)
        self.assertIn("3 of 4 dictations since", self.notified[1])  # dictation 4 came after the burst began
        self.assertIn("were undone or re-dictated", self.notified[1])
        # Audio the capture measured as lost (an interruption) alerts even with nothing dropped.
        self.dictation(8, NOW - 30, extra={"zeroSeconds": 1.7, "missingSeconds": 2.1, "droppedChunks": 0})
        self.pull()
        self.assertEqual(len(self.notified), 3)
        self.assertIn("1 of 1 dictations since", self.notified[2])
        self.assertIn("up to 1.7 s of digital silence inside; up to 2.1 s never recorded; 0 reported dropped",
                      self.notified[2])
        log = read_bytes(self.vault.p(ALERTS))
        self.assertEqual([o["kind"] for _, o, _ in jsonl(log)], ["fallback", "rejected", "gap"])
        self.assertNotIn(b"secret", log)
        self.assertEqual(check_alerts(self.vault, now=NOW, dry_run=True), [])
        # Swept with what they cover: once the first capture expired only the watermark stays, and it still keeps
        # the captures after it from alerting again; once the newest expired, nothing.
        sweep_alerts(self.vault.p(ALERTS), lambda o: NOW - 400)
        swept = [o for _, o, _ in jsonl(read_bytes(self.vault.p(ALERTS)))]
        self.assertEqual([sorted(o) for o in swept][0], sorted(ALERT_WATERMARK))
        self.assertEqual(len(swept), 3)
        self.assertEqual(check_alerts(self.vault, now=NOW, dry_run=True), [])
        sweep_alerts(self.vault.p(ALERTS), lambda o: NOW - 250)
        self.assertEqual([o["kind"] for _, o, _ in jsonl(read_bytes(self.vault.p(ALERTS)))], ["rejected", "gap"])

    def test_listen_auto_hears_flagged_clips_blind_and_rests_a_listener_out_of_usage(self):
        now = round(time.time())  # listen_record checks the window against the clock
        for n in (1, 2, 3):
            at = now - 300 + n
            self.dictation(n, at)
            self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n),
                                        "capturedAt": at, "observedAt": at + 5, "outcome": "undone"}, at)
        self.pull(now=now)
        answers = [{"heard": True, "transcript": "send it [now] [...]", "defects": ["cuts out 0.5-1.0 s"],
                    "notes": ""},
                   "usage",
                   {"heard": False, "transcript": "", "defects": [], "notes": "I can't hear audio."},
                   {"heard": True, "transcript": "fine", "defects": [], "notes": "quiet"}]
        sent = []

        def fake(cmd, **kw):
            if cmd[0] == "/usr/bin/afconvert":
                shutil.copyfile(cmd[-2], cmd[-1])
                return subprocess.CompletedProcess(cmd, 0)
            self.assertEqual(kw.get("stdin"), subprocess.DEVNULL)  # else codex waits for more input
            folder = cmd[cmd.index("-C") + 1]
            self.assertEqual(sorted(os.listdir(folder)), ["clip.wav", "hear.py", "schema.json"])  # blind
            sent.append(cmd[cmd.index("-m") + 1])
            a = answers.pop(0)
            if a == "usage":
                return subprocess.CompletedProcess(cmd, 1, "", "ERROR: You've hit your usage limit. Try again in "
                                                   "2 hours 30 minutes.")
            with open(cmd[cmd.index("-o") + 1], "w") as f:
                json.dump(a, f)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        out = io.StringIO()
        rec = listen_auto(self.vault, codex="codex", now=now, run=fake, out=out)
        self.assertEqual((rec["queued"], rec["heard"], rec["failed"]), (3, 1, 0))  # newest first; then out of usage
        self.assertEqual(rec["outOfUsage"], {"codex:gpt-6.3-astra": round(now + 9000)})
        self.assertIn("every listener is out of usage", rec["note"])
        path = os.path.join(self.vault.p("devices", DEV, utc_day(now - 297), "derived"), f"{uid(3)}.{LISTEN_SUFFIX}")
        heard = read_json(path)
        self.assertEqual((heard["listener"], heard["transcript"], heard["defects"]),
                         ("codex:gpt-6.3-astra", "send it [now] [...]", ["cuts out 0.5-1.0 s"]))
        self.assertNotIn("heard", heard)
        self.assertNotIn("secret", out.getvalue())  # the log line: counts only
        # Still out of usage an hour later: nothing is sent.
        rec = listen_auto(self.vault, codex="codex", now=now + 3600, run=fake, out=io.StringIO())
        self.assertEqual((rec["heard"], rec["failed"], len(sent)), (0, 0, 2))
        # Back: a listener that can't hear fails the clip (tried again later), the next clip is heard.
        rec = listen_auto(self.vault, codex="codex", now=now + 9001, run=fake, out=io.StringIO())
        self.assertEqual((rec["queued"], rec["heard"], rec["failed"], rec["outOfUsage"]), (2, 1, 1, {}))
        self.assertEqual(rec["errors"], ["couldn't hear the audio"])
        self.assertEqual(read_json(self.vault.p(LISTEN_STATE))["tries"], {uid(2): 1})
        self.assertEqual(os.listdir(self.vault.p(REPLAY_DIR)), [])  # every copy of the audio went
        # What was heard expires with its clip.
        sweep(self.vault, now=now + 22 * DAY)
        self.assertFalse(os.path.exists(path))

    def test_listen_queue_tags_low_snr_hfp_clips_and_voice_processing(self):
        now = NOW
        def levels(floor, active):
            return {"peakDBFS": -3, "rmsDBFS": -25, "noiseFloorDBFS": floor, "activeP90DBFS": active}
        clips = {
            1: {"callBandDropDB": -32.4, "levels": levels(-40, -19), "voiceProcessingRequested": True},  # undone below
            2: {"callBandDropDB": -32.4, "levels": levels(-40, -18), "voiceProcessingRequested": False},  # 22 dB: low
            3: {"callBandDropDB": -32.4, "levels": levels(-40, -17.5)},  # 22.5 dB: not low SNR
            4: {"callBandDropDB": -3.0, "levels": levels(-40, -25)},  # built-in mic
            5: {"callBandDropDB": -32.4, "levels": levels(-40, -25), "zeroSeconds": 0.3},  # audio lost: a dropout
            6: {"callBandDropDB": -32.4, "levels": levels(-60, -45), "voiceProcessingRequested": True},  # DSP-quieted trial
            7: {"callBandDropDB": -32.4, "levels": levels(-60, -45), "voiceProcessingRequested": False},  # quiet indoor HFP
        }
        for n, extra in clips.items():
            self.dictation(n, now - 300 + n, extra=extra)
        self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(1),
                                    "capturedAt": now - 299, "observedAt": now - 290, "outcome": "undone"}, now - 299)
        self.pull(now=now)
        flags = {c["id"]: c["flags"] for c in listen_queue(self.vault, 2.0, now)}
        self.assertEqual(flags[uid(1)], ["undone", "noisy", "hfp garble", "voice processing"])
        self.assertEqual(flags[uid(2)], ["noisy", "hfp low snr"])
        self.assertEqual(flags[uid(3)], ["noisy"])
        self.assertEqual(flags[uid(4)], ["noisy"])
        self.assertEqual(flags[uid(5)], ["noisy"])
        self.assertEqual(flags[uid(6)], ["voice processing"])
        self.assertNotIn(uid(7), flags)

    def test_alerts_go_to_t3_once_and_wait_while_it_is_down(self):
        sent, up = [], [True]
        globals()["T3_SENDER"] = lambda target, text: up[0] and not sent.append((target["thread"], text))
        self.addCleanup(lambda: globals().__setitem__("T3_SENDER", t3_send))
        fell = {"selectedEngine": "Cohere Nano", "actualEngine": "apple-speech", "fallbackReason": "still loading"}
        self.dictation(1, NOW - 600, extra=fell)
        self.dictation(2, NOW - 300, extra=fell)
        self.pull()  # no T3 thread named: the hub's notification only
        self.assertEqual((len(self.notified), sent), (1, []))
        hub_dir(self.vault)
        atomic_write(self.vault.p(HUB_DIR, T3_FILE), json.dumps({"thread": "pm", "t3": "t3"}).encode())
        with flocked(self.vault.p(ALERTS_LOCK)):  # turned on: the day's alerts T3 hasn't had go now, once
            self.assertEqual(send_alerts_to_t3(self.vault, NOW), 1)
            self.assertEqual(send_alerts_to_t3(self.vault, NOW), 0)
        self.assertEqual(sent[0][0], "pm")
        self.assertIn(self.notified[0], sent[0][1])
        self.assertNotIn("secret", sent[0][1])
        up[0] = False  # T3 down when the next alert is raised: it waits for the next check
        for n in (5, 6, 7):
            at = NOW - 200 + n
            self.dictation(n, at)
            self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n),
                                        "capturedAt": at, "observedAt": at + 5, "outcome": "undone"}, at)
        self.pull()
        self.assertEqual((len(self.notified), len(sent)), (2, 1))
        up[0] = True
        self.pull(now=NOW + 60)
        self.assertEqual(len(sent), 2)
        self.assertIn("were undone or re-dictated", sent[1][1])
        self.assertEqual([o.get("t3") for _, o, _ in jsonl(read_bytes(self.vault.p(ALERTS)))], [True, True])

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
        open(os.path.join(ensure_dir(self.vault.root, DIAGNOSTICS_DIR, uid(5)), "keyboard.log"), "w").close()
        phone_token = mint_token(self.vault, uid(5), NOW)
        self.write_http_json("https://m5-hub.tail1234.ts.net:10000")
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
        for folder in ("fixtures", "reports", DIAGNOSTICS_DIR, STAGING_DIR, HANDOFF_DIR):
            self.assertFalse(os.path.exists(self.vault.p(folder)), folder)
        self.assertEqual(token_device(self.vault, f"Bearer {phone_token}"), uid(5))  # pairings aren't training data
        self.assertIsNotNone(load_http_config(self.vault))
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

    # the hub: iPhones over the tailnet
    def phone_tar(self, days=None, root=None):
        """The store as the iPhone's uploader sends it: ustar, no `./`, dirs with a trailing slash, only `days` (all
        when None), and exactly the two zero blocks at the end (no record padding)."""
        root, out = root or self.train, bytearray()

        def add(name, data=None):
            info = tarfile.TarInfo(name)
            info.mtime, info.mode = int(NOW), 0o700 if data is None else 0o600
            if data is None:
                info.type = tarfile.DIRTYPE
            else:
                info.size = len(data)
            out.extend(info.tobuf(format=tarfile.USTAR_FORMAT))
            if data:
                out.extend(data + bytes(-len(data) % tarfile.BLOCKSIZE))
        for name in STORE_FILES:
            if is_file(os.path.join(root, name)):
                add(name, read_bytes(os.path.join(root, name)))
        for day, _, path in list_days(root):
            if days is not None and day not in days:
                continue
            add(day + "/")
            for fname in DAY_FILES:
                if is_file(os.path.join(path, fname)):
                    add(f"{day}/{fname}", read_bytes(os.path.join(path, fname)))
            if is_dir(os.path.join(path, "audio")):
                add(f"{day}/audio/")
                for name in sorted(os.listdir(os.path.join(path, "audio"))):
                    add(f"{day}/audio/{name}", read_bytes(os.path.join(path, "audio", name)))
        return bytes(out + bytes(2 * tarfile.BLOCKSIZE))

    @staticmethod
    def deflate(data):
        c = zlib.compressobj(9, zlib.DEFLATED, -15)
        return c.compress(data) + c.flush()

    def hub_server(self, limits=None, hub_socket=None):
        self.http_log = io.StringIO()
        srv = HubServer(self.vault, ("127.0.0.1", 0), limits=dict({"idle": 5.0}, **(limits or {})), now=NOW,
                        log=self.http_log, hub_socket=hub_socket)
        thread = threading.Thread(target=srv.serve_forever, daemon=True)
        thread.start()

        def stop():
            srv.shutdown()
            srv.server_close()
            thread.join(5)
        self.addCleanup(stop)
        return srv.server_address[1]

    def call(self, port, method, path, body=None, token=None, headers=None, deflated=False):
        h = dict(headers or {})
        if token is not None:
            h["Authorization"] = f"Bearer {token}"
        if deflated:
            h["X-Afterword-Encoding"] = "deflate"
        if body is not None:
            h.setdefault("Content-Type", "application/octet-stream")
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
        try:
            conn.request(method, path, body=body, headers=h)
            r = conn.getresponse()
            data = r.read()
            self.assertEqual(r.getheader("Content-Type"), "application/json")
            return r.status, json.loads(data)
        finally:
            conn.close()

    def raw_call(self, port, head, body=b""):
        """Sends a request as written, then closes our side: a body shorter than its Content-Length ends early."""
        with socket.create_connection(("127.0.0.1", port), timeout=20) as s:
            s.sendall(head.encode() + body)
            s.shutdown(socket.SHUT_WR)
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
        head_part, _, payload = data.partition(b"\r\n\r\n")
        return int(head_part.split(b" ", 2)[1]), json.loads(payload)

    def write_http_json(self, url):
        hub_dir(self.vault)
        atomic_write(self.vault.p(HUB_DIR, HTTP_FILE), json.dumps(http_config(url, 8765, 10000, NOW)).encode())

    def test_tokens_mint_verify_rotate(self):
        a, b = mint_token(self.vault, DEV, NOW), mint_token(self.vault, uid(5), NOW + 1)
        self.assertGreaterEqual(len(a), 43)
        self.assertEqual(token_device(self.vault, f"Bearer {a}"), DEV)
        self.assertEqual(token_device(self.vault, f" bearer  {b} "), uid(5))
        for bad in (None, "", a, f"Basic {a}", "Bearer ", f"Bearer {a}x", f"Bearer {a[:-1]}", "Bearer " + "x" * 600):
            self.assertIsNone(token_device(self.vault, bad), bad)
        c = mint_token(self.vault, DEV, NOW + 2)  # a new token replaces the old one
        self.assertIsNone(token_device(self.vault, f"Bearer {a}"))
        self.assertEqual((token_device(self.vault, f"Bearer {c}"), token_device(self.vault, f"Bearer {b}")), (DEV, uid(5)))
        path = self.vault.p(HUB_DIR, TOKENS_FILE)
        raw = read_bytes(path)
        for t in (a, b, c):
            self.assertNotIn(t.encode(), raw)  # only hashes
        self.assertEqual(json.loads(raw), {"schema": TOKENS_SCHEMA, "v": 1, "devices": {
            DEV: {"sha256": token_hash(c), "createdAt": NOW + 2}, uid(5): {"sha256": token_hash(b), "createdAt": NOW + 1}}})
        self.assertEqual(stat.S_IMODE(os.lstat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.lstat(self.vault.p(HUB_DIR)).st_mode), 0o700)
        atomic_write(path, json.dumps({"schema": TOKENS_SCHEMA, "v": 1, "devices": {
            "not-a-device": {"sha256": token_hash(a)}, uid(6): {"sha256": "short"}}}).encode())
        self.assertEqual(load_tokens(self.vault), {})
        self.assertIsNone(token_device(self.vault, f"Bearer {a}"))

    def test_pull_provisions_the_tailnet_endpoint(self):
        self.assertTrue(Devicectl.provisions_endpoint)
        self.assertFalse(Upload.provisions_endpoint)
        self.dev.provisions_endpoint = True
        phone_json = os.path.join(self.train, "hub.json")
        self.dictation(1, NOW - DAY)
        rec = self.pull()  # no listener installed: nothing to hand out
        self.assertNotIn("endpoint", rec)
        self.assertFalse(os.path.exists(phone_json))
        url = "https://m5-hub.tail1234.ts.net:10000"
        self.write_http_json(url)
        copies, copy_to = [], self.dev.copy_to

        def watched(src, rel):
            copies.append((rel, stat.S_IMODE(os.lstat(src).st_mode)))
            copy_to(src, rel)
        self.dev.copy_to = watched
        rec = self.pull()
        self.assertEqual(rec["endpoint"], "provisioned")
        self.assertIn((PHONE_DIR + "/hub.json", 0o600), copies)
        phone = read_json(phone_json)
        token = phone.pop("token")
        self.assertEqual(phone, {"schema": ENDPOINT_SCHEMA, "v": 1, "url": url, "deviceID": DEV, "hubName": "Test Hub",
                                 "updatedAt": NOW})
        self.assertEqual(token_device(self.vault, f"Bearer {token}"), DEV)
        self.assertNotIn(token, read_bytes(self.vault.p("pulls.jsonl")).decode())
        self.assertNotIn(token.encode(), read_bytes(self.vault.p(HUB_DIR, TOKENS_FILE)))
        self.assertEqual([n for n in os.listdir(self.vault.p(STAGING_DIR))], [])
        before = read_bytes(phone_json)
        self.assertEqual(self.pull()["endpoint"], "ok")  # the phone's copy still works: left alone
        self.assertEqual(read_bytes(phone_json), before)
        self.write_http_json(url.replace("10000", "10001"))  # the address changed
        self.assertEqual(self.pull()["endpoint"], "provisioned")
        renewed = read_json(phone_json)
        self.assertEqual(renewed["url"], url.replace("10000", "10001"))
        self.assertIsNone(token_device(self.vault, f"Bearer {token}"))
        self.assertEqual(token_device(self.vault, f"Bearer {renewed['token']}"), DEV)
        for change in ({"token": "stale"}, {"deviceID": uid(5)}, {"schema": "x"}):
            with open(phone_json, "w") as f:
                json.dump(dict(renewed, **change), f)
            self.assertEqual(self.pull()["endpoint"], "provisioned", change)
            renewed = read_json(phone_json)
            self.assertEqual(token_device(self.vault, f"Bearer {renewed['token']}"), DEV)
        working = renewed["token"]
        os.unlink(phone_json)

        def failing(src, rel):
            if rel.endswith("/hub.json"):
                raise PullError("devicectl copy to failed: no route")
            copy_to(src, rel)
        self.dev.copy_to = failing
        rec = self.pull()  # the pull still succeeds, and the phone's old token keeps working
        self.assertEqual((rec["ok"], rec["endpoint"]), (True, "error: devicectl copy to failed: no route"))
        self.assertEqual(token_device(self.vault, f"Bearer {working}"), DEV)
        self.assertTrue(is_file(os.path.join(self.train, "collected.json")))
        self.assertEqual(self.ask(["handoff"], self.mac_tar())[0], 0)  # an upload is never provisioned
        pulls = [o for _, o, _ in jsonl(read_bytes(self.vault.p("pulls.jsonl")))]
        self.assertEqual(pulls[-1]["device"], f"mac:{DEV}")
        self.assertNotIn("endpoint", pulls[-1])

    def test_tailnet_handoff_over_http(self):
        a = self.dictation(1, NOW - 2 * DAY)
        self.typing(2, NOW - 2 * DAY)
        token = mint_token(self.vault, DEV, NOW)
        port = self.hub_server()
        self.assertEqual(self.call(port, "GET", "/v1/ping", token=token),
                         (200, {"ok": True, "hub": "Test Hub", "deviceID": DEV}))
        code, r = self.call(port, "POST", "/v1/handoff", self.deflate(self.phone_tar()), token, deflated=True)
        self.assertEqual(code, 200, r)
        self.assertEqual(r["receipt"]["audioIDs"], [a])
        self.assertEqual((r["receipt"]["deviceID"], r["receipt"]["collectorName"]), (DEV, "Test Hub"))
        self.assertEqual((r["ingested"]["dictation"], r["ingested"]["typing"], r["ingested"]["audio"]), (1, 1, 1))
        b = self.dictation(3, NOW - DAY)  # the next upload carries only the new day
        code, r = self.call(port, "POST", "/v1/handoff", self.deflate(self.phone_tar(days={utc_day(NOW - DAY)})),
                            token, deflated=True)
        self.assertEqual(code, 200, r)
        self.assertEqual((r["receipt"]["audioIDs"], r["ingested"]["dictation"]), ([b], 1))
        self.assertEqual(self.ids(), sorted([a, b]))
        self.assertEqual(self.ids("typing.jsonl"), [uid(2)])
        self.assertTrue(is_file(self.vault.p("devices", DEV, utc_day(NOW - 2 * DAY), "audio", f"{a}.wav")))
        c = self.dictation(4, NOW - 0.5 * DAY)  # not compressed
        code, r = self.call(port, "POST", "/v1/handoff", self.phone_tar(days={utc_day(NOW - 0.5 * DAY)}), token)
        self.assertEqual((code, r["receipt"]["audioIDs"]), (200, [c]), r)
        self.assertEqual(self.ids(), sorted([a, b, c]))
        self.assertEqual(read_json(self.vault.p("devices", DEV, "collected.json")), r["receipt"])
        pulls = [o for _, o, _ in jsonl(read_bytes(self.vault.p("pulls.jsonl")))]
        self.assertEqual({(p["device"], p["transport"]) for p in pulls}, {(f"tailnet:{DEV}", "https")})
        buf = io.StringIO()
        self.assertEqual(status(self.vault, 5, NOW, out=buf)["devices"], {"(none)": spike([], 5, NOW)})
        self.assertNotIn("tailnet:", buf.getvalue())
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        log = self.http_log.getvalue()
        self.assertEqual(len(log.splitlines()), 4)
        self.assertIn(f"POST /v1/handoff 200 ", log)
        self.assertIn(f" {DEV[:8]} ", log)
        for secret in (token, "secret", DEV):
            self.assertNotIn(secret, log)

    def test_tailnet_refusals(self):
        self.dictation(1, NOW - DAY)
        token = mint_token(self.vault, DEV, NOW)
        port = self.hub_server(limits={"idle": 2.0})
        tar = self.phone_tar()
        for headers in ({}, {"Authorization": "Bearer nope"}, {"Authorization": token}, {"Authorization": f"Basic {token}"}):
            self.assertEqual(self.call(port, "POST", "/v1/handoff", tar, headers=headers),
                             (401, {"ok": False, "error": "not authorized"}), headers)
        self.assertEqual(self.call(port, "GET", "/v1/ping")[0], 401)
        self.assertEqual(self.call(port, "GET", "/v1/other", token=token), (404, {"ok": False, "error": "not found"}))
        self.assertEqual(self.call(port, "GET", "/v1/handoff", token=token)[0], 405)
        self.assertEqual(self.call(port, "PUT", "/v1/handoff", b"x", token=token)[0], 405)
        head = f"POST /v1/handoff HTTP/1.1\r\nHost: hub\r\nAuthorization: Bearer {token}\r\n"
        self.assertEqual(self.raw_call(port, head + "\r\n"), (411, {"ok": False, "error": "Content-Length is required"}))
        self.assertEqual(self.raw_call(port, head + f"Content-Length: {len(tar)}\r\n\r\n", tar[:-100]),
                         (400, {"ok": False, "error": "the upload was cut short"}))
        self.assertEqual(self.raw_call(port, head + "Content-Length: -1\r\n\r\n")[0], 400)
        self.assertEqual(self.raw_call(port, "BREW /v1/handoff HTTP/1.1\r\n\r\n")[0], 501)
        z = self.deflate(tar)
        for body in (z[:len(z) // 2], z + b"more"):
            self.assertEqual(self.call(port, "POST", "/v1/handoff", body, token, deflated=True),
                             (400, {"ok": False, "error": "the upload was cut short"}))
        self.assertEqual(self.call(port, "POST", "/v1/handoff", b"\xff" * 64, token, deflated=True)[0], 400)
        self.assertEqual(self.call(port, "POST", "/v1/handoff", tar, token, {"X-Afterword-Encoding": "gzip"})[0], 400)
        code, r = self.call(port, "POST", "/v1/handoff", tar[:len(tar) - 1024], token)  # whole body, no end marker
        self.assertEqual((code, r["error"]), (422, "the upload was cut short"))
        self.assertEqual(self.ids(), [])
        small = self.hub_server(limits={"max_bytes": 4096})
        self.assertEqual(self.call(small, "POST", "/v1/handoff", tar, token)[0], 413)
        self.assertEqual(self.call(small, "POST", "/v1/handoff", self.deflate(bytes(8192)), token, deflated=True)[0], 413)
        with open(os.path.join(self.train, "device.json"), "w") as f:  # another phone's store with this phone's token
            json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": uid(600), "generation": 1}, f)
        code, r = self.call(port, "POST", "/v1/handoff", self.phone_tar(), token)
        self.assertEqual((code, r), (422, {"ok": False, "error": "this token belongs to another device"}))
        self.assertFalse(os.path.exists(self.vault.p("devices")))
        self.assertFalse(os.path.exists(self.vault.p("pulls.jsonl")))
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        self.assertNotIn(token, self.http_log.getvalue())

    def diag_tar(self, members, end=True):
        out = bytearray()
        for name, data, kind in members:
            info = tarfile.TarInfo(name)
            info.type = kind
            if kind == tarfile.SYMTYPE:
                info.linkname = "/etc/passwd"
            info.size = len(data or b"")
            out.extend(info.tobuf(format=tarfile.USTAR_FORMAT))
            if data:
                out.extend(data + bytes(-len(data) % tarfile.BLOCKSIZE))
        return bytes(out + (bytes(2 * tarfile.BLOCKSIZE) if end else b""))

    def test_tailnet_diagnostics(self):
        token = mint_token(self.vault, DEV, NOW)
        port = self.hub_server()
        f, d = tarfile.REGTYPE, tarfile.DIRTYPE
        tar = self.diag_tar([("./", None, d), ("./keyboard.log", b"typed words here", f),
                             ("last-dictation.json", b'{"text": "said words"}', f)])
        self.assertEqual(self.call(port, "POST", "/v1/diagnostics", self.deflate(tar), token, deflated=True),
                         (200, {"ok": True, "files": ["keyboard.log", "last-dictation.json"]}))
        folder = self.vault.p(DIAGNOSTICS_DIR, DEV)
        self.assertEqual(read_bytes(os.path.join(folder, "keyboard.log")), b"typed words here")
        for path, mode in ((self.vault.p(DIAGNOSTICS_DIR), 0o700), (folder, 0o700),
                           (os.path.join(folder, "keyboard.log"), 0o600),
                           (os.path.join(folder, "last-dictation.json"), 0o600)):
            self.assertEqual(stat.S_IMODE(os.lstat(path).st_mode), mode, path)
        self.assertEqual(self.call(port, "POST", "/v1/diagnostics", self.diag_tar([("keyboard.log", b"newer", f)]),
                                   token), (200, {"ok": True, "files": ["keyboard.log"]}))
        self.assertEqual(read_bytes(os.path.join(folder, "keyboard.log")), b"newer")
        self.assertTrue(is_file(os.path.join(folder, "last-dictation.json")))  # not in this upload: kept
        refused = [[("../x", b"x", f)], [("keyboard.log", b"x", f), ("notes.txt", b"x", f)], [("logs/", None, d)],
                   [("logs/keyboard.log", b"x", f)], [("/keyboard.log", b"x", f)], [("keyboard.log", None, tarfile.SYMTYPE)],
                   [("keyboard.log", b"a", f), ("keyboard.log", b"b", f)], [("..", None, d)]]
        for members in refused:
            code, r = self.call(port, "POST", "/v1/diagnostics", self.diag_tar(members), token)
            self.assertEqual((code, r["ok"]), (400, False), members)
            self.assertEqual(read_bytes(os.path.join(folder, "keyboard.log")), b"newer", members)
        self.assertEqual(self.call(port, "POST", "/v1/diagnostics", self.diag_tar([("afterword.log", b"x", f)], end=False),
                                   token), (400, {"ok": False, "error": "the upload was cut short"}))
        big = self.diag_tar([("afterword.log", bytes(DIAGNOSTICS_MAX_FILE + 1), f)])
        self.assertEqual(self.call(port, "POST", "/v1/diagnostics", self.deflate(big), token, deflated=True)[0], 413)
        self.assertEqual(sorted(os.listdir(folder)), ["keyboard.log", "last-dictation.json"])
        self.assertEqual(self.call(port, "POST", "/v1/diagnostics", tar)[0], 401)
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        log = self.http_log.getvalue()
        self.assertNotIn("words", log)
        self.assertNotIn(token, log)

    def test_tailnet_transcribe_over_http(self):
        token = mint_token(self.vault, DEV, NOW)
        pcm = b"\x00\x01" * 1600  # 0.1 s at 16 kHz mono Int16

        # Without a running hub socket, /v1/transcribe fails fast with 503 unavailable.
        port_down = self.hub_server(hub_socket=os.path.join(self.tmp.name, "missing.sock"))
        self.assertEqual(self.call(port_down, "POST", "/v1/transcribe", pcm, token=token),
                         (503, {"ok": False, "code": "unavailable", "error": "hub engine unavailable"}))
        self.assertEqual(self.call(port_down, "POST", "/v1/transcribe", pcm)[0], 401)
        self.assertEqual(self.call(port_down, "POST", "/v1/transcribe", b"\x00", token=token)[0], 400)
        self.assertEqual(self.call(port_down, "POST", "/v1/transcribe", pcm, token=token,
                                   headers={"X-Afterword-Sample-Rate": "48000"})[0], 400)

        # Fake local hub-transcribe.sock verifying header, PCM bytes, warm nudge, 200 hit and 503 busy.
        sock_path = os.path.join(self.tmp.name, "hub.sock")
        seen = []
        mode = {"reply": {"ok": True, "text": "hello from 2b", "engine": "cohere-2.0", "asrMs": 31, "audioMs": 100}}
        srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv_sock.bind(sock_path)
        srv_sock.listen(4)
        srv_sock.settimeout(0.2)
        stop_ev = threading.Event()

        def serve_sock():
            while not stop_ev.is_set():
                try:
                    c, _ = srv_sock.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                with c:
                    buf = bytearray()
                    while b"\n" not in buf:
                        chunk = c.recv(4096)
                        if not chunk:
                            break
                        buf.extend(chunk)
                    nl = buf.find(b"\n")
                    hdr = json.loads(buf[:nl].decode("utf-8"))
                    rest = bytearray(buf[nl + 1:])
                    want = hdr.get("bytes", 0)
                    while len(rest) < want:
                        chunk = c.recv(want - len(rest))
                        if not chunk:
                            break
                        rest.extend(chunk)
                    seen.append((hdr, bytes(rest)))
                    if hdr.get("op") == "warm":
                        c.sendall(b'{"ok":true}\n')
                    else:
                        c.sendall(dump_line(mode["reply"]))

        t = threading.Thread(target=serve_sock, daemon=True)
        t.start()
        self.addCleanup(lambda: (stop_ev.set(), srv_sock.close(), t.join(2)))

        port = self.hub_server(hub_socket=sock_path)
        self.assertEqual(self.call(port, "POST", "/v1/transcribe", pcm, token=token,
                                   headers={"X-Afterword-Locale": "en-US"}),
                         (200, {"ok": True, "text": "hello from 2b", "engine": "cohere-2.0", "asrMs": 31, "audioMs": 100}))
        self.assertEqual(seen[-1][0], {"v": 1, "sampleRate": 16000, "bytes": len(pcm), "locale": "en-US"})
        self.assertEqual(seen[-1][1], pcm)
        self.assertNotIn("hello from 2b", self.http_log.getvalue())

        mode["reply"] = {"ok": False, "code": "busy", "error": "hub engine busy"}
        self.assertEqual(self.call(port, "POST", "/v1/transcribe", pcm, token=token),
                         (503, {"ok": False, "code": "busy", "error": "hub engine busy"}))

        # Mac SSH `serve http-endpoint` provisions a valid per-Mac bearer token when http.json exists.
        self.assertEqual(self.ask(["http-endpoint"], device=DEV)[0], 1)  # no http.json yet
        self.write_http_json("https://hub.tail.ts.net:10000")
        rc, ep = self.ask(["http-endpoint"], device=DEV)
        self.assertEqual(rc, 0, ep)
        self.assertEqual(ep["endpoint"]["deviceID"], DEV)
        self.assertEqual(token_device(self.vault, f"Bearer {ep['endpoint']['token']}"), DEV)

    def test_sweep_expires_diagnostics(self):
        os.makedirs(self.vault.root)
        mine, other = ensure_dir(self.vault.root, DIAGNOSTICS_DIR, DEV), ensure_dir(self.vault.root, DIAGNOSTICS_DIR, uid(5))
        outside = os.path.join(self.tmp.name, "outside.log")
        open(outside, "w").close()
        for path, age in ((os.path.join(mine, "keyboard.log"), DAY), (os.path.join(mine, "afterword.log"), 8 * DAY),
                          (os.path.join(other, "keyboard.log"), 8 * DAY)):
            open(path, "w").close()
            os.utime(path, (NOW - age, NOW - age))
        link = os.path.join(mine, "last-dictation.json")
        os.symlink(outside, link)
        os.utime(link, (NOW - 8 * DAY, NOW - 8 * DAY), follow_symlinks=False)
        sweep(self.vault, now=NOW)
        self.assertEqual(os.listdir(self.vault.p(DIAGNOSTICS_DIR)), [DEV])
        self.assertEqual(os.listdir(mine), ["keyboard.log"])
        self.assertTrue(is_file(outside))

    def test_install_listener(self):
        home, ts, calls = os.path.join(self.tmp.name, "home"), "/fake/tailscale", []
        served = {"config": {}}
        # launchd still knows the old listener once after bootout; the first bootstrap hits that race (error 5).
        launchd = {"print": [0], "bootstrap": [5], "answers": [False]}

        def fake_run(cmd, **kw):
            calls.append(list(cmd))
            out = ""
            if cmd[:2] in (["launchctl", "print"], ["launchctl", "bootstrap"]):
                pending = launchd[cmd[1]]
                code = pending.pop(0) if pending else (113 if cmd[1] == "print" else 0)
                return subprocess.CompletedProcess(cmd, code, stdout="", stderr="Bootstrap failed: 5: Input/output error"
                                                   if code == 5 else "")
            if cmd[1:] == ["status", "--json"]:
                out = json.dumps({"Self": {"DNSName": "m5-hub.tail1234.ts.net.", "HostName": "M5 Hub"}})
            elif cmd[1:] == ["serve", "status", "--json"]:
                out = json.dumps(served["config"])
            return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")

        def answers(port):
            return launchd["answers"].pop(0) if launchd["answers"] else True

        def install(https_port=10000, dry=True, out=None, wait=LISTENER_RESTART_WAIT):
            return install_listener(self.vault, 8765, https_port, dry_run=dry, out=out or io.StringIO(), home=home,
                                    run=fake_run, tailscale=ts, now=NOW, probe=answers, sleep=lambda s: None, wait=wait)
        buf = io.StringIO()
        plan = install(out=buf)
        text = buf.getvalue()
        self.assertIn("<key>KeepAlive</key>\n\t<true/>", text)
        self.assertIn("--https=10000", text)
        self.assertIn("https://m5-hub.tail1234.ts.net:10000", text)
        self.assertNotIn("funnel", text.lower())
        self.assertEqual(plan["plist"]["ProgramArguments"], ["/usr/bin/python3", "-I", self.vault.p("bin", "training-pull.py"),
                                                             "serve-http", "--vault", self.vault.root, "--port", "8765"])
        self.assertEqual((plan["plist"]["RunAtLoad"], plan["plist"]["StandardOutPath"]),
                         (True, self.vault.p("logs", "listener.log")))
        self.assertEqual(plan["serve"], [ts, "serve", "--bg", "--https=10000", "http://127.0.0.1:8765"])
        self.assertEqual(calls, [[ts, "status", "--json"], [ts, "serve", "status", "--json"]])  # only read
        self.assertFalse(os.path.exists(home) or os.path.exists(self.vault.root))
        for port in RESERVED_HTTPS_PORTS:
            with self.assertRaises(PullError):
                install(https_port=port)
        site = "m5-hub.tail1234.ts.net:10000"
        for config in ({"TCP": {"10000": {"HTTPS": True}}, "Web": {site: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}},
                       {"TCP": {"10000": {"TCPForward": "127.0.0.1:22"}}},
                       {"TCP": {"10000": {"HTTPS": True}}, "Web": {site: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8765"},
                                                                                       "/x": {"Path": "/tmp"}}}}},
                       {"TCP": {"10000": {"HTTPS": True}}, "Web": {site: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8765"}}}},
                        "AllowFunnel": {site: True}}):
            served["config"] = config
            with self.assertRaises(PullError, msg=config):
                install()
        self.assertFalse(os.path.exists(home) or os.path.exists(self.vault.root))
        served["config"] = {"TCP": {"10000": {"HTTPS": True}, "443": {"HTTPS": True}},
                            "Web": {site: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8765"}}},
                                    "m5-hub.tail1234.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}}
        calls.clear()  # already ours (installed before): installs again; every command is faked
        install(dry=False)
        self.assertEqual(calls[2:], [plan["bootout"], plan["print"], plan["print"], plan["bootstrap"], plan["bootstrap"],
                                     plan["serve"]])
        self.assertEqual(read_json(self.vault.p(HUB_DIR, HTTP_FILE)),
                         {"schema": HTTP_SCHEMA, "v": 1, "url": "https://m5-hub.tail1234.ts.net:10000", "port": 8765,
                          "httpsPort": 10000, "updatedAt": NOW})
        self.assertEqual(stat.S_IMODE(os.lstat(self.vault.p(HUB_DIR, HTTP_FILE)).st_mode), 0o600)
        self.assertEqual(plistlib.loads(read_bytes(plan["plist_path"])), plan["plist"])
        self.assertTrue(is_file(self.vault.p("bin", "training-pull.py")))
        # A listener that never comes up fails loudly: no tailscale serve, no hub/http.json written.
        os.unlink(self.vault.p(HUB_DIR, HTTP_FILE))
        for stuck in ({"bootstrap": [5] * 3}, {"answers": [False] * 3}):
            launchd.update(stuck)
            calls.clear()
            with self.assertRaises(PullError):
                install(dry=False, wait=0)
            self.assertNotIn(plan["serve"], calls)
            launchd.update({"bootstrap": [], "answers": []})
        self.assertFalse(os.path.lexists(self.vault.p(HUB_DIR, HTTP_FILE)))
        calls.clear()
        buf = io.StringIO()
        uninstall_listener(self.vault, dry_run=True, out=buf, home=home, run=fake_run, tailscale=ts)
        self.assertEqual(calls, [])
        self.assertIn(f"{ts} serve --https=10000 off", buf.getvalue())
        uninstall_listener(self.vault, out=io.StringIO(), home=home, run=fake_run, tailscale=ts)
        self.assertEqual(calls, [plan["serve_off"], plan["bootout"]])
        self.assertFalse(os.path.lexists(plan["plist_path"]) or os.path.lexists(self.vault.p(HUB_DIR, HTTP_FILE)))
        with self.assertRaises(PullError):
            uninstall_listener(self.vault, https_port=443, dry_run=True, out=io.StringIO(), home=home, run=fake_run,
                               tailscale=ts)
        with self.assertRaises(PullError):
            serve_http(self.vault, 0, "0.0.0.0", log=io.StringIO())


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
                                 "(M5 Hub): collect iPhones by devicectl and over the tailnet, and Macs by SSH "
                                 "handoff, into the vault, analyse, report (docs/TRAINING_CAPTURE.md).")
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
    ck = sub.add_parser("check", parents=[common],
                        help="raise clip-health alerts now (also runs after every pull and handoff)")
    ck.add_argument("--now", type=float, help="as if at this Unix time (replay a past day)")
    ck.add_argument("--dry-run", action="store_true", help="print the alerts; notify and record nothing")
    at3 = sub.add_parser("alerts-to-t3", parents=[common],
                         help="also send clip-health alerts to a T3 Code thread (and the last day's now), or stop")
    at3.add_argument("--thread", help="T3 Code thread id to message")
    at3.add_argument("--t3", help="t3 CLI (default: on PATH, else ~/.local/bin/t3)")
    at3.add_argument("--off", action="store_true", help="stop sending alerts to T3 Code")
    ls = sub.add_parser("listen", parents=[common],
                        help="list flagged clips for a blind listener (paths and flags only), or keep what it heard")
    ls.add_argument("--days", type=float, default=2.0, help="clips captured in the last N days (default 2)")
    ls.add_argument("--record", metavar="ID", help="keep what a listener heard in this clip (JSON on stdin)")
    ls.add_argument("--listener", help="who listened (a model name), with --record")
    la = sub.add_parser("listen-auto", parents=[common],
                        help="send flagged clips nobody has heard yet to an audio-capable model and keep what it "
                             "heard (the listen agent's command)")
    la.add_argument("--days", type=float, default=LISTEN_DAYS, help=f"clips captured in the last N days (default "
                    f"{LISTEN_DAYS:g})")
    la.add_argument("--max", type=int, default=LISTEN_MAX, help=f"most clips this run (default {LISTEN_MAX})")
    la.add_argument("--codex", help="Codex CLI (default: on PATH, else ~/.local/bin/codex)")
    la.add_argument("--dry-run", action="store_true", help="print what would be sent; send and keep nothing")
    ila = sub.add_parser("install-listen-agent", parents=[common],
                         help="listen to flagged clips by themselves: run listen-auto hourly (LaunchAgent)")
    ila.add_argument("--interval", type=int, default=3600, help="seconds between runs (default 3600)")
    ila.add_argument("--codex", help="Codex CLI (default: on PATH, else ~/.local/bin/codex)")
    ila.add_argument("--dry-run", action="store_true", help="print the plist and commands; change nothing")
    ula = sub.add_parser("uninstall-listen-agent", help="stop listening by itself (keeps what was heard)")
    ula.add_argument("--dry-run", action="store_true", help="print the commands; change nothing")
    cal = sub.add_parser("calibration", parents=[common],
                         help="score Mic Calibration runs against their sentences (hub Cohere 2B re-score included)")
    cal.add_argument("--app", help=f"the Afterword Mac app for the 2B re-score (default: $AFTERWORD_APP or {DEFAULT_APP})")
    cal.add_argument("--no-retranscribe", action="store_true", help="score with the transcripts already on the hub")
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
    il = sub.add_parser("install-listener", parents=[common],
                        help="let iPhones hand off over the tailnet: a loopback listener (LaunchAgent) behind "
                             "`tailscale serve`")
    il.add_argument("--port", type=int, default=DEFAULT_LISTEN_PORT,
                    help=f"loopback port of the listener (default {DEFAULT_LISTEN_PORT})")
    il.add_argument("--https-port", type=int, default=DEFAULT_HTTPS_PORT,
                    help=f"tailnet HTTPS port (default {DEFAULT_HTTPS_PORT}; not 443 or 8443)")
    il.add_argument("--dry-run", action="store_true", help="print the plist, http.json and commands; change nothing")
    ul = sub.add_parser("uninstall-listener", parents=[common],
                        help="stop the tailnet listener and its `tailscale serve` (keeps the vault and pairings)")
    ul.add_argument("--https-port", type=int, help=f"(default: the installed one, else {DEFAULT_HTTPS_PORT})")
    ul.add_argument("--dry-run", action="store_true", help="print the commands; change nothing")
    sh = sub.add_parser("serve-http", parents=[common], help="run the tailnet listener (the LaunchAgent's command)")
    sh.add_argument("--port", type=int, help=f"(default: hub/http.json's, else {DEFAULT_LISTEN_PORT})")
    sh.add_argument("--bind", default="127.0.0.1", help="loopback address to listen on (default 127.0.0.1)")
    sub.add_parser("self-test", help="run the offline unit tests")
    args = ap.parse_args(argv)

    if args.cmd == "self-test":
        return self_test()
    if args.cmd == "uninstall-agent":
        uninstall_agent(args.dry_run)
        return 0
    if args.cmd == "uninstall-listen-agent":
        uninstall_listen_agent(args.dry_run)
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
    try:
        if args.cmd == "serve-http":
            return serve_http(vault, args.port, args.bind)
        if args.cmd == "install-listener":
            install_listener(vault, args.port, args.https_port, args.dry_run)
            return 0
        if args.cmd == "uninstall-listener":
            uninstall_listener(vault, args.https_port, args.dry_run)
            return 0
        if args.cmd == "install-listen-agent":
            if args.interval < 60:
                raise SystemExit("--interval must be at least 60 seconds")
            install_listen_agent(vault, args.interval, args.codex, args.dry_run)
            return 0
    except PullError as e:
        raise SystemExit(str(e))
    if args.cmd == "nightly":
        group = resolve_app_group(args.app_group) if args.device else None
        rec = nightly(vault, args.device, group, app=args.app, weekly=args.weekly,
                      retranscribe=not args.no_retranscribe, max_clips=args.max_clips)
        print(json.dumps(rec, sort_keys=True), flush=True)
        return 0 if rec["ok"] and all(p["ok"] for p in rec["pulls"]) else 1
    if args.cmd == "check":
        for alert in check_alerts(vault, now=args.now, dry_run=args.dry_run):
            print(json.dumps(alert, sort_keys=True), flush=True)
        return 0
    if args.cmd == "listen":
        if args.record:
            try:
                print(listen_record(vault, args.record, args.listener, sys.stdin.read(1 << 20)))
            except PullError as e:
                raise SystemExit(str(e))
            return 0
        for clip in listen_queue(vault, args.days):
            print(json.dumps(clip, sort_keys=True), flush=True)
        return 0
    if args.cmd == "alerts-to-t3":
        try:
            alerts_to_t3(vault, args.thread, args.t3, args.off)
        except PullError as e:
            raise SystemExit(str(e))
        return 0
    if args.cmd == "listen-auto":
        rec = listen_auto(vault, args.codex, max(0.0, args.days), max(0, args.max), args.dry_run)
        return 1 if rec["failed"] and not rec["heard"] else 0
    if args.cmd == "calibration":
        calibration(vault, app=args.app, retranscribe=not args.no_retranscribe)
        return 0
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
