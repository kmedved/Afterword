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
import functools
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
import sqlite3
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
LINE_RE = re.compile(rb"[^\n]*\n|[^\n]+\Z")
ID_IN_LINE = re.compile(rb'"id": ?"([0-9A-Fa-f-]{36})"')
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
# with belongs to another device.
HANDOFF_VIA = {"mac": ("ssh", "this key belongs to another Mac"),
               "tailnet": ("https", "this token belongs to another device")}
# iPhones over the tailnet (DEC-44): a loopback HTTP listener that `tailscale serve` fronts with HTTPS (never public).
LISTENER_LABEL = "com.kmedved.afterword.training-listener"
HUB_DIR = "hub"
TOKENS_FILE, TOKENS_SCHEMA = "tokens.json", "afterword.training.hub-tokens"
HTTP_FILE, HTTP_SCHEMA = "http.json", "afterword.training.hub-http"
ENDPOINT_SCHEMA = "afterword.training.hub-endpoint"  # the phone's `Training/hub.json`
DEFAULT_LISTEN_PORT, DEFAULT_HTTPS_PORT = 8765, 10000
AGENT_RESTART_WAIT = 30.0  # for launchd to let the old agent go and a listener to answer (KeepAlive retries in 10 s)
RESERVED_HTTPS_PORTS = (443, 8443)  # served on the hub by other things
TAILSCALE_APP = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
SHA256_RE = re.compile(r"\A[0-9a-f]{64}\Z")
ROUTES = {"/v1/handoff": ("POST",), "/v1/diagnostics": ("POST",), "/v1/ping": ("GET",), "/v1/transcribe": ("POST",),
          "/v1/transcribe/chunk": ("POST",), "/v1/transcribe/finish": ("POST",), "/v1/transcribe/abort": ("POST",),
          "/v1/context": ("GET", "POST")}
# Afterword's iPhone app over the air on the same listener (DEC-89 Option 1b): iOS's installer (`appstored`) fetches
# the manifest and the .ipa out of process, with no cookie or Authorization header, so these few URLs carry their own
# capability, an unguessable token that expires (`publish-ota`). Tailnet-only like the rest (never Funnel).
OTA_DIR, OTA_META, OTA_SCHEMA = "ota", "meta.json", "afterword.hub.ota"
OTA_DEFAULT_TTL_MINUTES, OTA_MAX_TTL_MINUTES = 60, 24 * 60
OTA_TOKEN_BYTES = 32
OTA_PATH_RE = re.compile(r"/ota/([A-Za-z0-9_-]{40,64})/(index\.html|manifest\.plist|Afterword-[0-9a-f]{12}\.ipa)?")
OTA_CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".plist": "text/xml; charset=utf-8",
                     ".ipa": "application/octet-stream"}
OTA_STAGING_KEEP = 3600.0  # an interrupted publish's staging folder goes after an hour
OWNER_BUILD_MARKER = b"afterword.training."  # Training Capture's schemas: compiled out of Distribution builds
TRANSCRIBE_MAX_BYTES = 10 << 20  # 10 MiB ≈ 327 s of 16 kHz mono Int16 PCM
TRANSCRIBE_SAMPLE_RATE = 16000
TRANSCRIBE_TIMEOUT = 5.0
TRANSCRIBE_LOCALE_RE = re.compile(r"\A[A-Za-z0-9_-]{1,32}\Z")
# A dictation streamed while the owner speaks (CBT-119, `HubStreamStore`): chunks, then one finish with the last of the
# audio and what cleanup needs.
STREAM_ID_RE = re.compile(r"\A[A-Za-z0-9_-]{8,64}\Z")
STREAM_SEQ_RE = re.compile(r"\A[0-9]{1,9}\Z")
STREAM_MAX_COUNT, STREAM_MAX_TOTAL_BYTES = 8, 24 << 20
STREAM_IDLE, STREAM_LIFETIME, STREAM_REAP_EVERY = 30.0, 330.0, 15.0
STREAM_META_MAX = 64 << 10
STREAM_FINISH_TIMEOUT = 8.0  # Cohere 2B, then cleanup (at most 2 s)
SOCKET_HEADER_MAX = 64 << 10  # `HubTranscribeSocketServer.maxHeaderBytes`
HUB_TRANSCRIBE_SOCKET = os.path.expanduser("~/Library/Application Support/Afterword/shared-speech/hub-transcribe.sock")
# What the owner is doing now, for cleanup's prompt on every device (DEC-101, `HubContext`): active T3 Code threads, the
# last few minutes' dictations (memory only) and recurring phrases from the vault.
T3_DATABASE = "~/.t3/userdata/statev2.sqlite"
T3_SETTINGS = "~/.t3/userdata/settings.json"
GIT_CONFIG = "~/.gitconfig"
LEARNED_WORDS_FILE = "learned-words.json"
SHARED_VOCABULARY = "~/Library/Application Support/Afterword/shared-speech/vocabulary.json"  # the Mac app's mirror
ENGLISH_WORDS = "/usr/share/dict/web2"
CONTEXT_THREADS, CONTEXT_THREADS_TTL = 5, 10.0
CONTEXT_T3_MESSAGES, CONTEXT_T3_SNIPPET_CHARS = 3, 800
CONTEXT_T3_SCAN_MESSAGES, CONTEXT_T3_TERM_MIN = 500, 3
CONTEXT_RECENT, CONTEXT_RECENT_TTL, CONTEXT_TEXT_CHARS = 5, 300.0, 240  # RecentDictationContextStore's limits
CONTEXT_BODY_MAX = 64 << 10
CONTEXT_PHRASES, CONTEXT_PHRASES_TTL = 40, 900.0
CONTEXT_PHRASE_DAYS = 21.0
CONTEXT_PHRASE_MIN = 3  # in this many dictations: said once or twice, it may be one mishearing
CONTEXT_PHRASE_ORDINARY = 4  # and in this many when no name is in it ("totally understand")
CONTEXT_AUTO_TERMS, CONTEXT_AUTO_DAYS, CONTEXT_AUTO_MIN = 80, 30.0, 2
# What an old dictionary doesn't know, and numbers and dates, are no vocabulary either.
CONTEXT_AUTO_NOISE = frozenset("""
paid said laid made went came got done gone seen been kept felt left held told sold sent spent built meant lent
gonna wanna kinda sorta gotta alright hmm mhm uhh umm yep nope yada testing test
dot com gmail email
offline online verified screenshot screenshots callback callbacks
zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen
eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand million billion
first second third fourth fifth sixth seventh eighth ninth tenth th st nd rd seconds
january february march april may june july august september october november december
monday tuesday wednesday thursday friday saturday sunday
""".split())
# Words that end or begin no phrase worth telling a model about.
CONTEXT_STOPWORDS = frozenset("""
a about actually after again ago ahead all almost already also always am an and another any anything are around as ask
at away back bad be because been before being best better between big bit both but by call came can cannot come could
day days did different do does doing done down each else end enough even ever every everything few find fine first fix
for from full get gets getting give go goes going gone good got great guess had happen hard has have having he hello
help her here hey him his hour hours how i if in instead into is isn it its itself just keep kind know last later least
leave left less let like little ll long look looking looks lot made make makes making many may maybe me mean might
minute minutes more morning most much must my myself near need needs never new next nice night no not nothing now of off
ok okay old on once one ones only open or other our out over own part people please point pretty probably put question
quick quite rather re ready real really right run said same say says see seems send she should show side since so some
something soon sort start started still stop such sure take talk tell than thank thanks that the their them then there
these they thing things think this those though thought three through time times to today together told tomorrow tonight
too took top try trying two um uh under until up us use used using ve very wait want wanted wants was way we week weeks
well went were what when where which while who whole why will with without won work working works would write yeah year
years yes yesterday yet you your
""".split())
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
ALERT_MIN = {"fallback": 2, "rejected": 3, "gap": 1, "truncation": 1}  # dictations within ALERT_WINDOW that raise each kind
# Live-vs-hub truncation (DEC-141): live ASR kept under half of what hub 2B or blind listening heard, and missed at
# least this many words. Compares `rawText` (pre-cleanup ASR) so spoken self-corrections cleaned down never alert.
TRUNCATION_MAX_RATIO = 0.50
TRUNCATION_MIN_MISSING = 20
# Dead pull channel (DEC-141): this many consecutive failed pulls spanning at least PULL_ALERT_SPAN on one channel
# since its last successful pull raise one alert; a pull that works again ends the outage and re-arms the alert.
PULL_ALERT_MIN = 12
PULL_ALERT_SPAN = DAY
# Cloud cleanup refused (credits out, a revoked or wrong key): the text still goes in, without cleanup, so it's silent
# on the phone. Kind "cleanup": this many refusals since the last cleanup that worked raise one alert; one that works
# again ends the run, and the next run alerts again.
CLEANUP_AUTH_CODES = (401, 402, 403)
CLEANUP_ALERT_MIN = 3
CLEANUP_MATCH_SECONDS = 30.0  # a keyboard log line and a kept record this close are the same dictation
CLEANUP_HTTP_RE = re.compile(r"http[_ ]?([1-5][0-9]{2})(?![0-9])", re.I)
KEYBOARD_DICTATION_LINE_RE = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z \[\w+\] dictation: (.*)")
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
LISTEN_RUNS = 48  # nor one Codex failed on in this many runs, answered for another or not (hourly: two days)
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
# Held-out captures (CBT-167, DEC-121): everything from one source that goes together (a UTC day of dictations, a
# recording with its other device's copy) lands whole in one split, by a hash of its name, before anything is labeled
# or learned from. This is the one definition: `asr-bench/bench_vault.py` imports it, and what the hub learns by itself
# (`learnable`) leaves "eval" out, so an engine or a cleanup prompt is never graded on what it was fed.
DEFAULT_SPLIT_SEED = 167
SPLIT_PERCENT = (("train", 70), ("dev", 15), ("eval", 15))
# Dictations kept past the window (CBT-166, DEC-122), in the permanent corpus `bench_vault.py` works in:
# `<corpus>/dictation-archive/<deviceID>/<UTC day>/<id>.wav` and `.json`. Off unless `archive-policy --permanent`.
# The Mac app rewrites settings.json with only the keys it knows, so the choice is kept in ARCHIVE_POLICY too.
ARCHIVE_POLICY, ARCHIVE_POLICY_SCHEMA = "archive-policy.json", "afterword.training.archive-policy"
ARCHIVE_DIR, ARCHIVE_SCHEMA, ARCHIVE_STATE = "dictation-archive", "afterword.training.archived-dictation", "state.json"
CORPUS_DIR, CORPUS_FORGOTTEN, CORPUS_PILOT = "BenchVault", "forgotten.jsonl", "pilot"
# What a dictation's archived record says of the capture. Never what speech recognition or cleanup wrote.
ARCHIVE_FIELDS = ("source", "selectedEngine", "actualEngine", "fallbackReason", "audioSeconds", "sampleRate", "chunks",
                  "droppedChunks", "captureComplete", "zeroSeconds", "missingSeconds", "missingAtStopSeconds", "levels",
                  "delivery", "fieldTraits", "appBundleID", "appName", "windowTitle", "callBandDropDB", "micReason",
                  "voiceProcessingRequested", "voiceProcessingApplied", "appBuild", "calibration")
ARCHIVE_OUTCOME_FIELDS = ("outcome", "observedAt", "method", "trigger", "keyboardEdits", "redictatedBy")
ARCHIVE_LISTEN_FIELDS = ("listener", "at", "transcript", "defects", "notes", "selection")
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
    status = 400  # the HTTP status the listener answers it with


class TooLarge(PullError):
    status = 413


class TimedOut(PullError):
    status = 408


class NoLength(PullError):
    status = 411


class OutOfOrder(PullError):
    status = 409


class Busy(PullError):
    status = 503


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


def eval_cluster_split(cluster_id, seed=DEFAULT_SPLIT_SEED):
    """"train", "dev" or "eval" for everything captured in `cluster_id`, the same for good."""
    point = int(hashlib.sha256(f"{seed}:{cluster_id}".encode("utf-8")).hexdigest(), 16) % 100
    for name, percent in SPLIT_PERCENT:
        if point < percent:
            return name
        point -= percent


def dictation_cluster(captured_at):
    """A day's dictations go together: they are about the same things."""
    return f"dictation-day:{utc_day(captured_at)}"


def is_eval_dictation_day(captured_at, seed=DEFAULT_SPLIT_SEED):
    return eval_cluster_split(dictation_cluster(captured_at), seed) == "eval"


def _mode(path):
    try:
        return os.lstat(path).st_mode
    except OSError:
        return None


def file_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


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


def write_json(path, obj, **options):
    atomic_write(path, json.dumps(obj, sort_keys=True, **options).encode("utf-8"))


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


@contextlib.contextmanager
def flocked_if_free(path):
    """`flocked` without waiting: yields whether it got the lock."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            free = True
        except BlockingIOError:
            free = False
        yield free
    finally:
        os.close(fd)


def ensure_dir(root, *parts):
    """Creates root/parts..., refusing any component that is a symlink or not a directory."""
    path = root
    for part in parts:
        path = os.path.join(path, part)
        if is_dir(path):
            continue
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            if not is_dir(path):
                raise PullError(f"refusing to write through non-directory or symlink {path}")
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


def rewrite_records(days, decide):
    """Rewrites a store's day files. decide(kind, obj, dropped dictation ids) -> None (keep), 'purge' or
    'drop'. Junk and unterminated lines are dropped too. Removes dropped dictations' audio and derived files.
    Returns [(kind, id, why)] for records with an id."""
    out = []
    for _, _, day in days:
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
    kept = {i.decode() for i in ID_IN_LINE.findall(read_bytes(os.path.join(day, "dictations.jsonl")))}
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


def store_generations(days):
    gens = {}
    for _, _, day in days:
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

    def devices(self):
        """[(device id, folder)] of every device kept here."""
        root = self.p("devices")
        dirs = [(name, os.path.join(root, name)) for name in sorted(os.listdir(root) if is_dir(root) else []) if is_uuid(name)]
        return [(name, path) for name, path in dirs if is_dir(path)]

    def purged(self):
        """(device, id) of everything forgotten: a stale copy of it is refused."""
        return {(o.get("deviceID"), o.get("id")) for _, o, term in jsonl(read_bytes(self.p("ledger.jsonl")))
                if term and o and "purgedAt" in o}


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

    def copy_file_from(self, rel, dest):
        """Best-effort single-file copy from the phone's App Group container. Returns True iff copied."""
        r = self._run(["device", "copy", "from", *self._domain(), "--source", rel, "--destination", dest,
                       "--timeout", "30", "--quiet"], 60)
        return r.returncode == 0 and is_file(dest)

    def copy_to(self, src, rel):
        r = self._run(["device", "copy", "to", *self._domain(), "--source", src, "--destination", rel,
                       "--timeout", "120", "--quiet"], 180)
        if r.returncode != 0:
            raise PullError(f"devicectl copy to failed: {(r.stderr or r.stdout).strip()[-600:]}")

    def transport(self):
        """How the phone is reached now (`wired`, `localNetwork`), or None."""
        want = self.device.lower()
        for d in (self._json(["list", "devices"]) or {}).get("devices", []):
            conn = d.get("connectionProperties") or {}
            names = [d.get("identifier"), (d.get("hardwareProperties") or {}).get("udid"),
                     (d.get("deviceProperties") or {}).get("name"), *conn.get("potentialHostnames", [])]
            if want in [str(n).lower() for n in names if n]:
                return conn.get("transportType")
        return None


# ---------------------------------------------------------------------------------------------- pull

def new_record(device_arg, now):
    return {"at": now, "ok": False, "error": None, "durationSec": None, "device": device_arg, "deviceID": None,
            "noop": False, "ingested": {"dictation": 0, "outcome": 0, "typing": 0, "keystrokes": 0, "audio": 0},
            "skipped": {"dictation": 0, "outcome": 0, "typing": 0, "keystrokes": 0}, "reasons": {}, "bytesCopied": 0,
            "transport": None}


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
                rec["transport"] = dev.transport()
            pull_locked(vault, dev, now, rec, refresh)
            rec["ok"] = True
        except Exception as e:  # recorded, then reported by the exit code
            rec["error"] = str(e) if isinstance(e, PullError) else f"{type(e).__name__}: {e}"
        finally:
            sweep_locked(vault, refresh())
            rec["durationSec"] = round(clock() - started, 3)
            append_lines(vault.p("pulls.jsonl"), [dump_line(rec)])
    # Every ingest (and every hourly run, which also covers the hub's own captures) checks for trouble at once, and
    # scores new Mic Calibration clips with the hub's Cohere 2B (CBT-75).
    for check in (check_alerts, calibration_after_ingest):
        try:
            check(vault, now=refresh())
        except Exception as e:  # neither may fail a pull
            print(f"[{check.__name__}] {type(e).__name__}: {e}", file=sys.stderr)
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
            raw_tombs, kept_tombs = read_bytes(os.path.join(src, "tombstones.jsonl")), os.path.join(dev_dir, "tombstones.jsonl")
            if known != gen_now or raw_tombs != read_bytes(kept_tombs):
                purge_device(vault, dev_dir, dev_id, gen_now, tombs, now)
                atomic_write(kept_tombs, raw_tombs)
            audio_ids = ingest(vault, src, dev_dir, dev_id, gen_now, tombs, floor, now, rec)
            atomic_write(os.path.join(dev_dir, "device.json"), raw_device)
            ret, _, pb = vault.settings()
            receipt = {"schema": "afterword.training.receipt", "v": 1, "collectedAt": now, "deviceID": dev_id,
                       "generation": gen_now, "audioIDs": audio_ids, "studioRetentionDays": ret,
                       "purgeBefore": pb, "collectorName": hub_name(), "collectorID": vault.local_device_id()}
            receipt_path = os.path.join(dev_dir, "collected.json")
            write_json(receipt_path, receipt)
        dev.copy_to(receipt_path, PHONE_DIR + "/collected.json")
        if hasattr(dev, "copy_file_from") and getattr(dev, "group", None):
            with contextlib.suppress(Exception):
                pull_learned_words(dev, dev_dir)
        if getattr(dev, "provisions_endpoint", False):
            endpoint = provision_endpoint(vault, dev, src, dev_id, now)
            if endpoint is not None:
                rec["endpoint"] = endpoint
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def purge_device(vault, dev_dir, dev_id, gen_now, tombs, now):
    tomb_ids = {t["id"] for t in tombs if "id" in t}
    alls = [t for t in tombs if t.get("all")]
    gens = store_generations(list_days(dev_dir))

    def decide(kind, o, dropped):
        rid = o.get("id")
        if rid in tomb_ids or (kind == "outcome" and rid in dropped):
            return "purge"
        gen = gens.get(rid) if kind == "outcome" else o.get("generation")
        if not is_int(gen):
            return "drop"
        return "purge" if generation_dropped(gen, o.get("capturedAt"), gen_now, alls) else None

    purged = vault.purged()
    lines, kinds = [], {}
    for kind, rid, why in rewrite_records(list_days(dev_dir), decide):
        if why == "purge":
            kinds.setdefault(rid, kind)
    for _, _, day in list_days(dev_dir):  # audio copied by a pull cut short before its record
        remove_files_for(day, tomb_ids)
    if alls or any(g < gen_now for g in gens.values()):
        remove_path(os.path.join(dev_dir, LEARNED_WORDS_FILE))
    for rid in tomb_ids:
        kinds.setdefault(rid, "dictation")  # a later stale copy must be refused even if it never got here
    for rid, kind in sorted(kinds.items()):
        if (dev_id, rid) not in purged:
            lines.append(dump_line({"deviceID": dev_id, "kind": kind, "id": rid, "purgedAt": now}))
    if lines:
        append_lines(vault.p("ledger.jsonl"), lines)


def ingest(vault, src, dev_dir, dev_id, gen_now, tombs, floor, now, rec):
    purged = vault.purged()
    tomb_ids = {t["id"] for t in tombs if "id" in t}
    alls = [t for t in tombs if t.get("all")]
    gens, safe, kept = {}, set(), {}

    def note(reason):
        rec["reasons"][reason] = rec["reasons"].get(reason, 0) + 1

    def day_file(day, fname):
        """(raw lines, ids) already filed in a vault day: a phone sends its changed days whole, so most lines are."""
        path = os.path.join(dev_dir, day, fname)
        if path not in kept:
            data = read_bytes(path)
            data = data[:data.rfind(b"\n") + 1]  # a line cut short by a crash isn't filed
            kept[path] = (set(LINE_RE.findall(data)), set(ID_IN_LINE.findall(data)))
        return path, *kept[path]

    for kind, fname in KINDS:
        for name, _, day in list_days(src):
            appends = {}
            path, lines, _ = day_file(name, fname)
            for raw in LINE_RE.findall(read_bytes(os.path.join(day, fname))):
                if raw in lines and raw.endswith(b"\n") and kind != "dictation":
                    note("duplicate"); rec["skipped"][kind] += 1
                    continue
                _, o, term = jsonl(raw)[0]
                reason = "unterminated" if not term else None if valid_record(kind, o, now) else "invalid"
                audio = staged_wav = None
                if reason is None:
                    rid, at = o["id"], float(o["capturedAt"])
                    path, lines, ids = day_file(utc_day(at), fname)
                    gen = gens.get(rid) if kind == "outcome" else o["generation"]
                    wav = os.path.join(day, "audio", f"{rid}.wav")
                    staged_wav = wav if kind == "dictation" and is_file(wav) else None
                    if at <= floor:
                        reason = "expired"
                    elif rid in tomb_ids or (dev_id, rid) in purged:
                        reason = "purged"
                    elif gen is None:
                        reason = "orphan"  # its dictation isn't in the vault (yet)
                    elif generation_dropped(gen, at, gen_now, alls):
                        reason = "generation"
                    elif raw in lines or (kind != "outcome" and rid.encode() in ids):  # outcomes can gain a newer line
                        reason = "duplicate"
                    elif kind == "dictation" and o.get("audioFile") is not None:
                        state = ("rejected" if o["audioFile"] != f"audio/{rid}.wav" else
                                 "missing" if staged_wav is None else wav_state(staged_wav))
                        if state == "ok":
                            audio = staged_wav
                        elif state in ("missing", "partial") and now - at < AUDIO_PENDING_GRACE:
                            reason = "audioPending"  # copied mid-write; retried next pull
                        else:
                            note({"rejected": "audioRejected", "missing": "audioMissing"}.get(state, "audioBad"))
                if reason:
                    note(reason)
                    rec["skipped"][kind] += 1
                else:
                    ensure_dir(dev_dir, utc_day(at))
                    if audio:  # first: a line never names audio that isn't filed
                        copy_file(audio, ensure_dir(dev_dir, utc_day(at), "audio"), f"{rid}.wav")
                        rec["ingested"]["audio"] += 1
                    appends.setdefault(path, []).append(raw)
                    lines.add(raw)
                    ids.add(rid.encode())
                    rec["ingested"][kind] += 1
                if kind == "dictation" and reason in (None, "duplicate"):
                    gens[rid] = gen
                    filed = os.path.join(dev_dir, utc_day(at), "audio", f"{rid}.wav")
                    if staged_wav and gen == gen_now and is_file(filed) and os.lstat(filed).st_size == os.lstat(staged_wav).st_size:
                        safe.add(rid)
            for path, new in appends.items():
                append_lines(path, new)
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
    remove_older(vault.p(STAGING_DIR), math.inf)
    remove_older(vault.p(HANDOFF_DIR), now - HANDOFF_STALE)
    remove_older(vault.p(REPLAY_DIR), now - REPLAY_STALE)
    vault_floor, _ = vault.floor(now)
    floors = {}
    held = sweep_corpus(vault, now)  # before anything expires
    for name, dev_dir in vault.devices():
        floor, _ = device_floor(vault, dev_dir, now)
        floors[name] = floor
        with flocked(os.path.join(dev_dir, ".lock")):
            for _, start, path in list_days(dev_dir):
                if start + DAY <= floor and path not in held:
                    shutil.rmtree(path)
            rewrite_records([d for d in list_days(dev_dir) if d[1] <= floor and d[2] not in held], lambda kind, o, dropped, floor=floor: "drop" if (
                not is_num(o.get("capturedAt")) or o["capturedAt"] <= floor
                or (kind == "outcome" and o.get("id") in dropped)) else None)
            for _, _, day in list_days(dev_dir):
                remove_orphan_audio(day)

    filter_jsonl(vault.p("ledger.jsonl"), lambda o: is_num(o.get("purgedAt")) and o["purgedAt"] > now - KEEP_PURGED)
    # A phone's diagnostics files go 7 days after they arrived, and its folder once empty.
    diagnostics = vault.p(DIAGNOSTICS_DIR)
    for name in os.listdir(diagnostics) if is_dir(diagnostics) else []:
        remove_older(os.path.join(diagnostics, name), now - DIAGNOSTICS_KEEP)
        with contextlib.suppress(OSError):
            os.rmdir(os.path.join(diagnostics, name))
    filter_jsonl(vault.p("pulls.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    filter_jsonl(vault.p("nightly.jsonl"), lambda o: is_num(o.get("at")) and o["at"] > now - KEEP_PULLS)
    with flocked(vault.p(ALERTS_LOCK)):  # never between an alert's read and its append
        sweep_alerts(vault.p(ALERTS),
                     lambda o: (now - KEEP_PULLS) if o.get("kind") == "pull" else floors.get(o.get("deviceID"), vault_floor))
    sweep_reports(vault, now, vault_floor)

    fixtures_path = vault.p("fixtures", "fixtures.json")
    with flocked(vault.p(FIXTURES_LOCK)):
        fx = read_json(fixtures_path)
        if fx is not None and isinstance(fx.get("fixtures"), list) and len(fx["fixtures"]) > cap:
            items = [f for f in fx["fixtures"] if isinstance(f, dict)]
            items.sort(key=lambda f: f.get("approvedAt") if is_num(f.get("approvedAt")) else -math.inf, reverse=True)
            fx["fixtures"] = items[:cap]
            write_json(fixtures_path, fx)


def remove_older(folder, before):
    """Removes what is in `folder` and last changed before then. Never follows a link: one is judged, and removed, itself."""
    for name in os.listdir(folder) if is_dir(folder) else []:
        path = os.path.join(folder, name)
        with contextlib.suppress(OSError):
            if os.lstat(path).st_mtime < before:
                remove_path(path)


class LiveSources:
    """Whether what a report quotes is still kept (current generation, inside its window), reading only the days its
    sources were captured in, once each."""

    def __init__(self, vault, now):
        self.vault, self.now, self.days, self.floors = vault, now, {}, {}

    def __contains__(self, r):
        if not (isinstance(r, dict) and is_num(r.get("capturedAt")) and is_uuid(r.get("deviceID"))):
            return False
        dev, kind = r["deviceID"], r.get("kind", "dictation")
        dev_dir = self.vault.p("devices", dev)
        if dev not in self.floors:
            self.floors[dev] = device_floor(self.vault, dev_dir, self.now)
        floor, device = self.floors[dev]
        path = os.path.join(dev_dir, utc_day(r["capturedAt"]), {"typing": "typing.jsonl"}.get(kind, "dictations.jsonl"))
        if path not in self.days:
            self.days[path] = {o.get("id"): o for _, o, term in jsonl(read_bytes(path)) if term and o}
        o = self.days[path].get(r.get("id"))
        gen = device.get("generation")
        return bool(o and is_num(o.get("capturedAt")) and o["capturedAt"] > floor
                    and (not is_int(gen) or o.get("generation") == gen))


def sweep_reports(vault, now, floor):
    """A report (`<stem>.json` manifest + `<stem>.md`) quotes dictations, so it goes when it expires, when
    anything it quotes is no longer kept, when it is older than the window, or when its manifest is missing.
    `trends.jsonl` holds counts only and stays; anything else goes once older than the window."""
    reports = vault.p("reports")
    live = LiveSources(vault, now)
    for name in sorted(os.listdir(reports)) if is_dir(reports) else []:
        path = os.path.join(reports, name)
        if name == TRENDS and is_file(path):
            continue
        stem, ext = os.path.splitext(name)
        if ext not in (".json", ".md") or not is_file(path):
            with contextlib.suppress(OSError):
                if os.lstat(path).st_mtime <= floor:
                    remove_path(path)
        elif not report_live(read_json(os.path.join(reports, stem + ".json")), now, floor, live):
            remove_path(path)


def report_live(m, now, floor, live):
    """Whether a report manifest may still be read: not expired, inside the window, quoting only what is kept."""
    if not (m and m.get("schema") == REPORT_SCHEMA and is_num(m.get("generatedAt")) and isinstance(m.get("sources"), list)):
        return False
    expires = m.get("expiresAt")
    return ((expires is None or (is_num(expires) and expires > now)) and m["generatedAt"] > floor
            and all(r in live for r in m["sources"]))


ALERT_WATERMARK = ("deviceID", "kind", "upTo", "notified", "t3", "at")


def sweep_alerts(path, floor_of):
    """Each alert goes with the captures it covers (`floor_of(alert)`, its device's floor): all of it once its newest
    one has expired; once its first has, all but its watermark (device, kind, the newest capture covered, whether it
    was notified or T3 Code took it), which the alert check needs so it never counts the captures still kept again."""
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


# ---------------------------------------------------------------------------------------------- the permanent corpus

def archive_settings(vault):
    """(whether dictations are kept past the window, the permanent corpus's folder)."""
    s = read_json(vault.p("settings.json")) or {}
    policy = read_json(vault.p(ARCHIVE_POLICY)) or {}
    if not isinstance(s.get("archiveDictationsPermanently"), bool):  # never chosen, or the Mac app rewrote the file
        s = policy
    folder = s.get("archiveVault") or policy.get("archiveVault")
    return s.get("archiveDictationsPermanently") is True, (
        os.path.abspath(os.path.expanduser(folder)) if isinstance(folder, str) and folder
        else os.path.join(os.path.dirname(vault.root), CORPUS_DIR))


def known_archive_vaults(vault, extra=None):
    """Every permanent corpus folder that has ever been registered for `vault`, including the active one."""
    policy = read_json(vault.p(ARCHIVE_POLICY)) or {}
    seen, out = set(), []
    for raw in [archive_settings(vault)[1], policy.get("archiveVault"), *(policy.get("knownArchiveVaults") or ()), extra]:
        if isinstance(raw, str) and raw:
            norm = os.path.abspath(os.path.expanduser(raw))
            if norm not in seen:
                seen.add(norm)
                out.append(norm)
    return out


def register_archive_vault(vault, folder, now=None):
    """Remembers `folder` in `archive-policy.json` so deletions and Forget cascade there even after moving `--vault`."""
    folder = os.path.abspath(os.path.expanduser(folder))
    if folder == vault.root or folder.startswith(vault.root + os.sep):
        return
    if not is_dir(vault.root):
        return
    now = time.time() if now is None else now
    with flocked(vault.p(FIXTURES_LOCK)):
        policy = read_json(vault.p(ARCHIVE_POLICY)) or {"schema": ARCHIVE_POLICY_SCHEMA, "v": 1,
                                                        "archiveDictationsPermanently": archive_settings(vault)[0],
                                                        "archiveVault": archive_settings(vault)[1]}
        known = [os.path.abspath(os.path.expanduser(p)) for p in policy.get("knownArchiveVaults") or () if isinstance(p, str) and p]
        for cand in (policy.get("archiveVault"), folder):
            if isinstance(cand, str) and cand:
                norm = os.path.abspath(os.path.expanduser(cand))
                if norm not in known:
                    known.append(norm)
        if known != policy.get("knownArchiveVaults"):
            policy["knownArchiveVaults"] = known
            policy["updatedAt"] = now
            write_json(vault.p(ARCHIVE_POLICY), policy)


def set_archive_policy(vault, permanent, folder=None, now=None):
    """Turns the permanent archive on, or back to the rolling window. What is archived already stays either way."""
    if folder is not None:
        folder = os.path.abspath(os.path.expanduser(folder))
        if folder == vault.root or folder.startswith(vault.root + os.sep):
            raise PullError("the archive can't be inside the training vault, which expires what is in it")
    now = time.time() if now is None else now
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")), flocked(vault.p(FIXTURES_LOCK)):  # the second is what the Mac app writes under
        s = read_json(vault.p("settings.json")) or {"schema": "afterword.training.vault-settings", "v": 1,
                                                    "retentionDays": 21, "fixtureCap": 500, "updatedAt": now}
        prev_policy = read_json(vault.p(ARCHIVE_POLICY)) or {}
        choice = {"archiveDictationsPermanently": permanent}
        prev_folder = s.get("archiveVault") or prev_policy.get("archiveVault")
        folder = folder or prev_folder
        if folder:
            choice["archiveVault"] = folder
        known = [os.path.abspath(os.path.expanduser(p)) for p in prev_policy.get("knownArchiveVaults") or () if isinstance(p, str) and p]
        for cand in (prev_folder, folder, os.path.join(os.path.dirname(vault.root), CORPUS_DIR)):
            if isinstance(cand, str) and cand:
                norm = os.path.abspath(os.path.expanduser(cand))
                if norm not in known and (norm == folder or is_dir(norm)):
                    known.append(norm)
        # `updatedAt` stays: with `purgeBefore` it tells Delete Everything from a shorter window (`follow_deletions`).
        write_json(vault.p("settings.json"), dict(s, **choice))
        write_json(vault.p(ARCHIVE_POLICY), dict(choice, schema=ARCHIVE_POLICY_SCHEMA, v=1, updatedAt=now,
                                                 knownArchiveVaults=known))


def archive_status(vault, out=sys.stdout):
    permanent, corpus = archive_settings(vault)
    kept = archived_dictations(corpus)
    size = tree_size(os.path.join(corpus, ARCHIVE_DIR)) / 1e6
    ret, _, _ = vault.settings()
    print(f"Dictations are kept {'permanently' if permanent else f'for {ret} days (rolling)'}.\n"
          f"Archive: {os.path.join(corpus, ARCHIVE_DIR)} ({len(kept)} dictations, {size:.1f} MB)", file=out)
    if kept and not permanent:
        print("What was archived before stays until it is forgotten; new dictations expire with the window.", file=out)


def archived_dictations(corpus):
    """{(device, dictation id): its path without the extension}, by file name alone: quick however long the archive."""
    root, out = os.path.join(corpus, ARCHIVE_DIR), {}
    for dev in sorted(os.listdir(root)) if is_dir(root) else []:
        for _, _, day in list_days(os.path.join(root, dev)):
            for name in sorted(os.listdir(day)):
                stem, ext = os.path.splitext(name)
                if ext in (".json", ".wav") and is_uuid(stem):
                    out[(dev, stem)] = os.path.join(day, stem)
    return out


def archive_dictations(vault, corpus, now):
    """Copies every dictation still here, with its audio, into the permanent corpus: the WAV, what describes the capture
    (ARCHIVE_FIELDS), its outcome with the owner's edit, and what a blind listener heard. A later outcome or listen
    updates the copy. One past the window that no sweep has deleted yet is copied too. Returns (new copies, the day
    folders with one that couldn't be copied)."""
    added, held, purged, purge = 0, set(), vault.purged(), vault.settings()[2]
    for dev, dev_dir in vault.devices():
        device = read_json(os.path.join(dev_dir, "device.json")) or {}
        tombs = parse_tombstones(read_bytes(os.path.join(dev_dir, "tombstones.jsonl")))
        gone, alls = {t["id"] for t in tombs if "id" in t}, [t for t in tombs if t.get("all")]
        for _, _, day in list_days(dev_dir):
            outcomes = latest_outcomes(day)
            for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))):
                if not (term and valid_record("dictation", o, now)):
                    continue
                current = device["generation"] if is_int(device.get("generation")) else o["generation"]
                if (o["id"] in gone or (dev, o["id"]) in purged or (purge is not None and o["capturedAt"] <= purge)
                        or generation_dropped(o["generation"], o["capturedAt"], current, alls)):
                    continue
                wav = audio_path(vault, dev, o)
                try:
                    if wav and wav_state(wav) == "ok":
                        added += archive_dictation(corpus, dev, device, day, o, outcomes.get(o["id"]), wav, now)
                except (OSError, PullError) as e:
                    held.add(day)
                    print(f"[archive] {o['id']} stays here: {content_free(e)}", file=sys.stderr)
    return added, held


def archive_dictation(corpus, dev, device, day, o, outcome, wav, now):
    """One dictation into the corpus, or what changed since. Returns whether it is new there."""
    os.makedirs(corpus, mode=0o700, exist_ok=True)
    folder = ensure_dir(corpus, ARCHIVE_DIR, dev, utc_day(o["capturedAt"]))
    path, audio = (os.path.join(folder, o["id"] + ext) for ext in (".json", ".wav"))
    before = read_json(path) or {}
    sha = before.get("audioSHA256")
    if not (sha and is_file(audio) and os.lstat(audio).st_size == os.lstat(wav).st_size):
        copy_file(wav, folder, o["id"] + ".wav")  # first: a record never names audio that isn't there
        sha = file_sha256(audio)
    record = {"schema": ARCHIVE_SCHEMA, "v": 1, "id": o["id"], "deviceID": dev, "generation": o["generation"],
              "capturedAt": o["capturedAt"], "archivedAt": before.get("archivedAt", now), "audioSHA256": sha,
              "device": {k: device[k] for k in ("name", "platform") if isinstance(device.get(k), str)},
              "capture": {k: o[k] for k in ARCHIVE_FIELDS if o.get(k) is not None}}
    if outcome:
        record["outcome"] = {k: outcome[k] for k in ARCHIVE_OUTCOME_FIELDS if outcome.get(k) is not None}
        if outcome.get("outcome") == "edited" and isinstance(outcome.get("finalText"), str):
            record["outcome"]["finalText"] = outcome["finalText"]
    listen = read_json(os.path.join(day, "derived", f"{o['id']}.{LISTEN_SUFFIX}"))
    if listen and listen.get("generation") == o["generation"] and isinstance(listen.get("transcript"), str):
        record["listen"] = {k: listen[k] for k in ARCHIVE_LISTEN_FIELDS if listen.get(k) is not None}
    if record != before:
        write_json(path, record)
    return not before


def pending_deletions(vault, corpus, now=None):
    """Read-only calculation of (gone {(dev, rid)}, archived dict, new archive-state dict, old archive-state dict) for
    `corpus`. Shared by `follow_deletions` and `prune_deleted --dry-run` so previews match actual deletions exactly."""
    now = time.time() if now is None else now
    archived = archived_dictations(corpus)
    # The pilot's clips can be of dictations that aren't archived; its manifest says when each was captured.
    pilot = read_json(os.path.join(corpus, CORPUS_PILOT, "manifest.json")) or {}
    kept = {(c.get("device_id"), c.get("source_id")): c for c in pilot.get("clips") or []
            if isinstance(c, dict) and c.get("source_kind") == "dictation" and is_uuid(c.get("device_id"))}
    kept.update(dict.fromkeys(archived))
    state_path = os.path.join(corpus, ARCHIVE_DIR, ARCHIVE_STATE)
    state = read_json(state_path) or {}
    settings = read_json(vault.p("settings.json")) or {}
    ret = settings.get("retentionDays")
    seen = {"purgeBefore": state.get("purgeBefore"),
            "retentionDays": state.get("retentionDays"),
            "deletedEverythingAt": state.get("deletedEverythingAt"),
            "devices": dict(state.get("devices") or {})}
    if not kept:
        if is_int(ret) and seen["retentionDays"] is None:
            seen["retentionDays"] = ret
        return set(), archived, seen, state
    gone = set(kept) & vault.purged()
    purge, updated = settings.get("purgeBefore"), settings.get("updatedAt")
    everything = seen["deletedEverythingAt"] if is_num(seen["deletedEverythingAt"]) else -math.inf
    if is_num(purge) and purge != seen["purgeBefore"]:
        prev_ret = seen["retentionDays"]
        seen["purgeBefore"] = purge
        # MacTrainingCapture.setRetentionDays only advances `purgeBefore` when `retentionDays` strictly shrinks, setting
        # `purgeBefore = now - retentionDays * DAY` (so `updatedAt - purgeBefore >= retentionDays * DAY`, and on first
        # observation `now - purgeBefore >= retentionDays * DAY`). Delete Everything sets `purgeBefore = now` without
        # shrinking `retentionDays`, so even if another setting updates `updatedAt` days later before pulls resume,
        # `retentionDays` did not shrink and/or `updatedAt - purgeBefore < retentionDays * DAY`.
        shrank = is_int(ret) and ret >= 1 and (
            (is_int(prev_ret) and ret < prev_ret)
            or (prev_ret is None and (not is_num(updated) or updated - purge >= ret * DAY - 300)
                and (now - purge >= ret * DAY - 300)))
        if not (shrank and is_num(updated) and updated - purge >= ret * DAY - 300):
            everything = max(everything, purge)
            seen["deletedEverythingAt"] = everything
    if is_int(ret):
        seen["retentionDays"] = ret
    for dev in sorted({d for d, _ in kept}):
        raw = read_bytes(vault.p("devices", dev, "tombstones.jsonl"))
        tombs = parse_tombstones(raw)
        generation = (read_json(vault.p("devices", dev, "device.json")) or {}).get("generation")
        gone |= {(dev, t["id"]) for t in tombs if "id" in t} & set(kept)
        mark = [generation, hashlib.sha256(raw).hexdigest()]
        changed = seen["devices"].get(dev) != mark and is_int(generation)
        if not changed and everything == -math.inf:
            continue
        if changed:
            seen["devices"][dev] = mark
        alls = [t for t in tombs if t.get("all")]
        for key in [k for k in kept if k[0] == dev and k not in gone]:
            if key in archived:
                o = read_json(archived[key] + ".json") or {}
                at, made = o.get("capturedAt"), o.get("generation")
                at = at if is_num(at) else day_start(os.path.basename(os.path.dirname(archived[key])))
            else:
                at, made = kept[key].get("captured_at"), kept[key].get("generation")
            if at <= everything or changed and is_int(made) and generation_dropped(made, at, generation, alls):
                gone.add(key)
    return gone, archived, seen, state


def follow_deletions(vault, corpus, now, held=False):
    """Deletes from the permanent corpus every dictation forgotten since it was archived: by id, by a device's Delete
    Everything (a new generation), or by Delete Everything on the hub, whether this tool or the Mac app did it. `held`:
    the caller has the corpus's lock. Returns how many."""
    gone, archived, seen, state = pending_deletions(vault, corpus, now)
    if gone:
        # Written first, so a bench_vault.py running now drops them too instead of writing them back.
        append_lines(os.path.join(corpus, CORPUS_FORGOTTEN),
                     [dump_line({"deviceID": dev, "id": rid, "purgedAt": now}) for dev, rid in sorted(gone)])
        for key in gone & set(archived):
            remove_path(archived[key] + ".json")
            remove_path(archived[key] + ".wav")
    settle_corpus(corpus, held)
    state_path = os.path.join(corpus, ARCHIVE_DIR, ARCHIVE_STATE)
    old = {"purgeBefore": state.get("purgeBefore"), "retentionDays": state.get("retentionDays"),
           "deletedEverythingAt": state.get("deletedEverythingAt"), "devices": state.get("devices") or {}}
    if seen != old and (archived or is_file(state_path) or is_dir(os.path.join(corpus, ARCHIVE_DIR))):
        ensure_dir(corpus, ARCHIVE_DIR)
        write_json(state_path, seen)
    return len(gone)


def corpus_forgotten(corpus):
    """Ids of the dictations the corpus must not hold any more."""
    return {o.get("id") for _, o, term in jsonl(read_bytes(os.path.join(corpus, CORPUS_FORGOTTEN))) if term and o}


def settle_corpus(corpus, held=False):
    """Deletes every clip and label made from a forgotten dictation. Cheap when nothing was forgotten since the corpus
    last changed."""
    listed = os.path.join(corpus, CORPUS_FORGOTTEN)
    manifests = [os.path.join(corpus, *root, "manifest.json") for root in ((), (CORPUS_PILOT,))]
    if not is_file(listed) or not any(is_file(m) and os.lstat(m).st_mtime_ns <= os.lstat(listed).st_mtime_ns for m in manifests):
        return
    forgotten = corpus_forgotten(corpus)
    drop_clips(corpus, lambda clip: clip.get("source_kind") == "dictation" and clip.get("source_id") in forgotten, held)


def drop_clips(corpus, gone, held=False):
    """Deletes every clip of the corpus and its pilot for which `gone(clip)`: the audio, every label, and the suite and
    reports that quote it. Its manifest entry goes too, unless another bench_vault.py is running: that one drops it as it
    ends (`forgotten.jsonl`). Returns the ids of the clips dropped."""
    dropped = set()
    with contextlib.nullcontext(True) if held else flocked_if_free(os.path.join(corpus, ".lock")) as free:
        for root in (corpus, os.path.join(corpus, CORPUS_PILOT)):
            path = os.path.join(root, "manifest.json")
            manifest = read_json(path)
            clips = [c for c in (manifest or {}).get("clips") or [] if isinstance(c, dict)]
            ids = {c["id"] for c in clips if gone(c)}
            if not ids:
                continue
            dropped |= ids
            quoting = ids | {c["source_id"] for c in clips if c["id"] in ids}  # a recording's Step 2 context is by its id
            for folder, _, names in [*os.walk(os.path.join(root, "audio")), *os.walk(os.path.join(root, "labels"))]:
                for name in names:
                    if name.split(".", 1)[0] in quoting:
                        os.unlink(os.path.join(folder, name))
            for name in ("suite.json", "corpus.jsonl", "report.json", "report.md", "pilot-report.json", "pilot-report.md"):
                remove_path(os.path.join(root, name))
            if free:
                sources = {f"{c['source_kind']}:{c['source_id']}" for c in clips if c["id"] in ids}
                manifest["clips"] = [c for c in clips if c["id"] not in ids]
                manifest["sources"] = {k: v for k, v in (manifest.get("sources") or {}).items() if k not in sources}
                write_json(path, manifest, indent=2, ensure_ascii=False)
    return dropped


def sweep_corpus(vault, now):
    """Before the window's expiry: carries every deletion into every registered permanent corpus and, while the archive
    is on, copies what is here into the active one. Returns the day folders that must wait for a later sweep, holding a
    dictation that couldn't be copied. Nothing here stops a sweep."""
    permanent, corpus = archive_settings(vault)
    chosen = (read_json(vault.p("settings.json")) or {}).get("archiveDictationsPermanently")
    held = set()
    try:
        prev_policy = read_json(vault.p(ARCHIVE_POLICY)) or {}
        if isinstance(chosen, bool) and prev_policy.get("archiveDictationsPermanently") is not chosen:
            write_json(vault.p(ARCHIVE_POLICY), {
                "schema": ARCHIVE_POLICY_SCHEMA, "v": 1, "updatedAt": now,
                "archiveDictationsPermanently": chosen, "archiveVault": corpus,
                "knownArchiveVaults": known_archive_vaults(vault, corpus)})
        for target in known_archive_vaults(vault, corpus):
            if is_dir(target):
                follow_deletions(vault, target, now)
                filter_jsonl(os.path.join(target, CORPUS_FORGOTTEN),
                             lambda o: is_num(o.get("purgedAt")) and o["purgedAt"] > now - KEEP_PURGED)
    except OSError as e:
        print(f"[archive] {content_free(e)}", file=sys.stderr)
    if permanent:
        held = archive_dictations(vault, corpus, now)[1]
    return held


def forget_dictation(vault, rid, now=None):
    """Forgets one dictation on the hub for good: in the window's vault, every registered permanent archive and pilot,
    and every clip and label made from it. A stale copy a device still has is refused. Returns whether anything was here."""
    if not is_uuid(rid):
        raise PullError(f"not a dictation id: {rid}")
    now = time.time() if now is None else now
    targets = known_archive_vaults(vault)
    os.makedirs(vault.root, exist_ok=True)
    with flocked(vault.p(".lock")):
        found = set()
        for target in targets:
            found |= {key for key in archived_dictations(target) if key[1].upper() == rid.upper()}
            for root in (target, os.path.join(target, CORPUS_PILOT)):
                m = read_json(os.path.join(root, "manifest.json")) or {}
                for c in m.get("clips") or []:
                    if (isinstance(c, dict) and c.get("source_kind") == "dictation"
                            and isinstance(c.get("source_id"), str) and c["source_id"].upper() == rid.upper()
                            and is_uuid(c.get("device_id"))):
                        found.add((c["device_id"], c["source_id"]))
        for dev, dev_dir in vault.devices():
            for _, _, day in list_days(dev_dir):
                ids = {i.decode() for i in ID_IN_LINE.findall(read_bytes(os.path.join(day, "dictations.jsonl")))}
                found |= {(dev, i) for i in ids if i.upper() == rid.upper()}
        if not found:
            return False
        append_lines(vault.p("ledger.jsonl"), [dump_line({"deviceID": dev, "kind": "dictation", "id": i, "purgedAt": now})
                                               for dev, i in sorted(found)])
        for dev, kept in sorted(found):
            dev_dir = vault.p("devices", dev)
            if is_dir(dev_dir):
                with flocked(os.path.join(dev_dir, ".lock")):
                    rewrite_records(list_days(dev_dir), lambda kind, o, dropped, kept=kept: "purge" if (
                        kind in ("dictation", "outcome") and o.get("id") == kept) else None)
        for target in targets:
            if is_dir(target):
                follow_deletions(vault, target, now)
    return True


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
            clock=time.time, run=subprocess.run, make_device=None, corpus=None, propose=False, out=sys.stdout):
    """Pulls each phone, then runs the app's analysis (re-transcribe, attribute, report; proposals are off by
    default per DEC-139). One line per run in nightly.jsonl: counts only."""
    started = clock() if now is None else now
    rec = {"at": started, "ok": False, "error": None, "pulls": []}
    make_device = make_device or (lambda d: Devicectl(d, group))
    for device in devices:
        r = pull(vault, make_device(device), device, now=now, clock=clock)
        rec["pulls"].append({"device": device, "ok": r["ok"], "noop": r.get("noop"), "error": r.get("error"),
                             "ingested": r.get("ingested")})
    if weekly is None:  # the weekly report on Sundays (local time)
        weekly = datetime.datetime.fromtimestamp(started).weekday() == 6
    binary = app_binary(app)
    # Keep passing --g2-corpus so an older installed Mac app still scores proposals against G2 until
    # it upgrades; newer builds ignore --g2-corpus unless --propose is set (DEC-139).
    corpus = corpus if corpus is not None else g2_corpus()
    cmd = [binary, "--training-nightly", "--vault", vault.root]
    cmd += ["--weekly"] if weekly else []
    cmd += ["--propose"] if propose else []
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
    if rec["ok"]:
        try:
            check_alerts(vault, now=clock() if now is None else now)
        except Exception as e:  # never fails nightly
            print(f"[check_alerts] {type(e).__name__}: {e}", file=sys.stderr)
    return rec


# ---------------------------------------------------------------------------------------------- Mic Calibration (CBT-75)

CALIBRATION_MODES = {"airpods": "AirPods mic", "iphone-mic": "iPhone mic", "whisper": "Whisper Mode"}
CALIBRATION_LATE_MS = 1500  # the phone's own rule (MicCalibration.lateStartMs)
CALIBRATION_MAX_2B = 120
CALIBRATION_ASKS = 3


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
    """The kept Mic Calibration dictations (records carrying a `calibration` tag), as the reports may quote them,
    oldest first, each with the nightly's Cohere 2B transcript of it (`derived/<id>.asr.json`) or None. One clip per
    sentence, the first, as on the phone (a second press for the same sentence isn't scored)."""
    clips = {}
    tagged = [r for r in kept_records(vault, now) if valid_calibration(r[2].get("calibration"))]
    for dev, day, o in sorted(tagged, key=lambda r: r[2]["capturedAt"]):
        tag = o["calibration"]
        if (tag["run"], tag["round"], tag["sentence"]) not in clips:
            refs = read_json(os.path.join(day, "derived", f"{o['id']}.asr.json")) or {}
            heard = next((t["text"] for t in refs.get("transcripts") or [] if isinstance(t, dict)
                          and t.get("engine") == "cohere-2b" and isinstance(t.get("text"), str)), None)
            clips[tag["run"], tag["round"], tag["sentence"]] = {"deviceID": dev, "record": o, "tag": tag, "2b": heard}
    return list(clips.values())


def calibration_unheard(vault, clips):
    """The clips with audio the hub's Cohere 2B hasn't transcribed."""
    return [c for c in clips if c["2b"] is None and audio_path(vault, c["deviceID"], c["record"])]


def calibration_broken(o, tag):
    """The phone's own rule (MicCalibrationScoring.brokenReason): nothing came back, a late start, or far too short."""
    if not calibration_words(produced(o)):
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
    for c in clips:
        tag, o = c["tag"], c["record"]
        run = runs.setdefault(tag["run"], {"run": tag["run"], "place": tag.get("place"), "deviceID": c["deviceID"],
                                           "startedAt": o["capturedAt"], "rounds": {}, "sources": []})
        # `capturedAt` too: the Mac's report sweep reads sources as TrainingSourceRef and drops a report without it.
        run["sources"].append({"kind": "dictation", "deviceID": c["deviceID"], "id": o["id"], "capturedAt": o["capturedAt"]})
        rnd = run["rounds"].setdefault(tag["round"], {"round": tag["round"], "mode": tag["mode"], "clips": []})
        live = word_errors(tag["reference"], produced(o))
        rnd["clips"].append({
            "id": o["id"], "sentence": tag["sentence"], "words": live[1], "liveErrors": live[0],
            "hub2bErrors": word_errors(tag["reference"], c["2b"])[0] if c["2b"] is not None else None,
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


def calibration_manifest(vault, run):
    return read_json(vault.p("reports", f"calibration-{run}.json")) or {}


def write_calibration_report(vault, run, now, asked):
    """`asked`: the clips the app was just asked for, counted in the manifest's `asked` ({clip id: times})."""
    reports = ensure_dir(vault.root, "reports")
    stem = f"calibration-{run['run']}"
    before, ids = calibration_manifest(vault, run["run"]).get("asked") or {}, [s["id"] for s in run["sources"]]
    counts = {i: before.get(i, 0) + (i in asked) for i in ids if i in before or i in asked}
    manifest = {"schema": REPORT_SCHEMA, "kind": "calibration", "generatedAt": now, "run": run["run"], "asked": counts,
                "place": run.get("place"), "rounds": [{k: v for k, v in r.items() if k != "clipDetail"} for r in run["rounds"]],
                "clips": [c for r in run["rounds"] for c in r["clipDetail"]], "sources": run["sources"]}
    write_json(os.path.join(reports, stem + ".json"), manifest, indent=1)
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
    asked = {c["record"]["id"] for c in calibration_unheard(vault, clips)} if retranscribe else set()
    binary = app_binary(app)
    if asked:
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
        path = write_calibration_report(vault, r, now, asked)
        print(f"# {path}\n", file=out)
        print(calibration_markdown(r, now), file=out)
    return runs


def calibration_after_ingest(vault, now=None, **options):
    """After a pull: score Mic Calibration runs with clips no report has yet, or that the hub's 2B hasn't heard or has
    since. A clip it can't transcribe is asked for CALIBRATION_ASKS times, then left to the nightly. Quick and silent
    when there are none."""
    now = time.time() if now is None else now
    clips = calibration_clips(vault, now)
    reports = {c["tag"]["run"]: calibration_manifest(vault, c["tag"]["run"]) for c in clips}
    ask = any((reports[c["tag"]["run"]].get("asked") or {}).get(c["record"]["id"], 0) < CALIBRATION_ASKS
              for c in calibration_unheard(vault, clips))
    scored = {(run, s.get("id")) for run, m in reports.items() for s in m.get("sources") or []}
    unheard = {c.get("id") for m in reports.values() for c in m.get("clips") or [] if c.get("hub2bErrors") is None}
    if ask or any((c["tag"]["run"], c["record"]["id"]) not in scored
                  or (c["2b"] is not None and c["record"]["id"] in unheard) for c in clips):
        calibration(vault, retranscribe=ask, now=now, out=io.StringIO(), **options)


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
            if bytes(need * frame) not in pcm:
                return None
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


def truncation_info(vault, dev, o):
    """When live ASR kept under TRUNCATION_MAX_RATIO of hub 2B or blind listening words and missed at least
    TRUNCATION_MIN_MISSING words: `(live_words, ref_words, missing, source)` for the worst reference, else None."""
    live_text = o.get("rawText") if isinstance(o.get("rawText"), str) else produced(o)
    live_words = len(calibration_words(live_text))
    derived = vault.p("devices", dev, utc_day(o["capturedAt"]), "derived")
    refs = []
    asr = read_json(os.path.join(derived, f"{o['id']}.asr.json")) or {}
    for tr in asr.get("transcripts") or []:
        if isinstance(tr, dict) and tr.get("engine") == "cohere-2b" and isinstance(tr.get("text"), str):
            refs.append(("hub 2B", tr["text"]))
            break
    heard = read_json(os.path.join(derived, f"{o['id']}.{LISTEN_SUFFIX}")) or {}
    if isinstance(heard.get("transcript"), str):
        refs.append(("blind listening", heard["transcript"]))
    worst = None
    for source, text in refs:
        ref_words = len(calibration_words(text))
        missing = ref_words - live_words
        if ref_words > 0 and live_words < TRUNCATION_MAX_RATIO * ref_words and missing >= TRUNCATION_MIN_MISSING:
            cand = (live_words, ref_words, missing, source)
            if worst is None or cand[2] > worst[2]:
                worst = cand
    return worst


def find_alerts(vault, now, notified_up_to):
    """The alerts the vault's last ALERT_LOOKBACK of dictations raise now. `notified_up_to[(deviceID, kind)]` is the
    newest capture the last delivered alert of that kind covered: anything up to it is never counted again, and a new
    alert needs a burst at least ALERT_COOLDOWN of captures later."""
    by_dev = {}
    for dev, o, outcome in kept_dictations(vault, now, now - ALERT_LOOKBACK):
        # Mic Calibration rounds test setups on purpose (a broken round is the point): never an alert.
        if now - ALERT_LOOKBACK < o["capturedAt"] <= now and not o.get("calibration"):
            by_dev.setdefault(dev, []).append((o, outcome))
    alerts = []
    for dev, items in sorted(by_dev.items()):
        items.sort(key=lambda t: t[0]["capturedAt"])
        name = (read_json(vault.p("devices", dev, "device.json")) or {}).get("name") or "A device"
        for kind, need in ALERT_MIN.items():
            gaps, truncs = {}, {}
            if kind == "fallback":
                hits = [o for o, _ in items if fallback_reason(o)]
            elif kind == "gap":
                for o, _ in items:
                    lost = lost_audio(vault, dev, o)
                    if lost:
                        gaps[o["id"]] = lost
                hits = [o for o, _ in items if o["id"] in gaps]
            elif kind == "truncation":
                for o, _ in items:
                    info = truncation_info(vault, dev, o)
                    if info:
                        truncs[o["id"]] = info
                hits = [o for o, _ in items if o["id"] in truncs]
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
            elif kind == "truncation":
                reasons = count_by(truncs[o["id"]][3] for o in covered)
                worst = max((truncs[o["id"]] for o in covered), key=lambda t: t[2])
                message = (f"{name}: {count} of {total} dictations since {since} kept under half the spoken words "
                           f"(worst: {worst[0]} of {worst[1]} words vs {worst[3]}, {worst[2]} missing; {used}).")
            else:
                reasons = {}
                message = f"{name}: {count} of {total} dictations since {since} were undone or re-dictated ({used})."
            alerts.append({"deviceID": dev, "device": name, "kind": kind, "count": count, "of": total,
                           "firstCapturedAt": first, "upTo": last, "engines": engines,
                           "selected": selected, "reasons": reasons, "message": message})
    return alerts


def cleanup_http_status(o):
    """The HTTP status a cloud cleanup failed with: `cleanupHTTPStatus`, else one named in `cleanupError` or
    `cleanupReason` ("http_402"); None when there is none."""
    code = o.get("cleanupHTTPStatus")
    if is_int(code):
        return code
    for key in ("cleanupError", "cleanupReason"):
        m = CLEANUP_HTTP_RE.search(o[key]) if isinstance(o.get(key), str) else None
        if m:
            return int(m.group(1))
    return None


def cleanup_outcome(status, code):
    """"ok" (the cleanup applied), "auth" (refused: 401, 402 or 403), "other" (another failure) or None (no cleanup
    tried, or skipped)."""
    if status == "applied":
        return "ok"
    if code in CLEANUP_AUTH_CODES:
        return "auth"
    return "other" if status in ("failed", "timedOut") else None


def cleanup_provider(engine):
    e = (engine or "").lower()
    for needle, name in (("claude", "Anthropic"), ("anthropic", "Anthropic"), ("gemini", "Google Gemini"),
                         ("google", "Google Gemini"), ("gpt", "OpenAI"), ("openai", "OpenAI")):
        if needle in e:
            return name
    return "the cloud provider"


def cleanup_events(vault, dev, records, since, now):
    """[(time, outcome, status, engine)] of a device's cleanups, oldest first: its kept records, and the dictation lines
    of its keyboard log (`diagnostics/<id>/keyboard.log`, every dictation, kept or not) that no record already
    counts."""
    kept = []
    for o in records:
        code = cleanup_http_status(o)
        out = cleanup_outcome(o.get("cleanupStatus"), code)
        if out:
            kept.append((o["capturedAt"], out, code, o.get("cleanupEngine") or o.get("cleanupTier")))
    logged = []
    for name in ("keyboard.prev.log", "keyboard.log"):
        for line in read_bytes(vault.p(DIAGNOSTICS_DIR, dev, name)).decode("utf-8", "replace").splitlines():
            m = KEYBOARD_DICTATION_LINE_RE.match(line)
            if not m:
                continue
            try:
                at = calendar.timegm(time.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S"))
            except ValueError:
                continue  # a damaged line never holds up the other alerts
            if not since < at <= now:
                continue
            fields = dict(re.findall(r'(\w+)=("[^"]*"|\S+)', m.group(2)))
            given = fields.get("cleanupHTTPStatus", "")
            code = cleanup_http_status({"cleanupHTTPStatus": int(given) if given.isdigit() else None,
                                        "cleanupError": fields.get("cleanupError"),
                                        "cleanupReason": fields.get("cleanupReason")})
            out = cleanup_outcome(fields.get("cleanup"), code)
            if out:
                logged.append((at, out, code, fields.get("cleanupEngine")))
    events = kept + [e for e in logged
                     if not any(abs(e[0] - k[0]) <= CLEANUP_MATCH_SECONDS and e[1] == k[1] for k in kept)]
    return sorted(events, key=lambda e: e[0])


def find_cleanup_alerts(vault, now, notified_up_to):
    """Kind "cleanup": a device whose cloud cleanup was refused (HTTP 401, 402 or 403) on CLEANUP_ALERT_MIN or more
    dictations since its last cleanup that worked, unless that run was already announced (`notified_up_to`: nothing
    has worked since). Counts, the status and the provider only, never the words."""
    since = now - ALERT_LOOKBACK
    records = {}
    for dev, o, _ in kept_dictations(vault, now, since):
        if since < o["capturedAt"] <= now and not o.get("calibration"):
            records.setdefault(dev, []).append(o)
    logs = vault.p(DIAGNOSTICS_DIR)
    devices = set(records) | {d for d in (os.listdir(logs) if is_dir(logs) else []) if is_uuid(d)}
    alerts = []
    for dev in sorted(devices):
        events = cleanup_events(vault, dev, records.get(dev, []), since, now)
        worked = max((e[0] for e in events if e[1] == "ok"), default=-math.inf)
        refused = [e for e in events if e[0] > worked and e[1] == "auth"]
        if len(refused) < CLEANUP_ALERT_MIN:
            continue
        up_to = notified_up_to.get((dev, "cleanup"))
        if up_to is not None and worked <= up_to:
            continue
        first, last = refused[0][0], refused[-1][0]
        tried = sum(1 for e in events if e[0] >= first and e[1] in ("auth", "other"))
        providers = count_by(cleanup_provider(e[3]) for e in refused)
        provider = max(providers, key=lambda k: (providers[k], k))
        codes = sorted({e[2] for e in refused})
        device = read_json(vault.p("devices", dev, "device.json")) or {}
        name = device.get("name") or "A device"
        where = ("Settings › Dictation › Cleanup on that Mac" if device.get("platform") == "macos"
                 else "Afterword › Settings › Keyboard › Cleanup on the iPhone")
        if codes == [402]:
            fix = f"add credits to the {provider} account, or switch the cleanup provider in {where}."
        else:
            fix = f"update the {provider} API key, or switch the cleanup provider, in {where}."
        message = (f"{name}: cloud cleanup ({provider}) was refused with HTTP {'/'.join(map(str, codes))} on "
                   f"{len(refused)} of {tried} dictations since {local_time(first, now)}, so they went in without "
                   f"cleanup (rules only). Fix: {fix}")
        alerts.append({"deviceID": dev, "device": name, "kind": "cleanup", "count": len(refused), "of": tried,
                       "firstCapturedAt": first, "upTo": last, "engines": providers, "selected": {},
                       "reasons": count_by(f"http_{c}" for c in (e[2] for e in refused)), "message": message})
    return alerts


def find_pull_alerts(vault, now, notified_up_to):
    """Kind "pull": a pull channel (`pulls.jsonl` `device` field) with PULL_ALERT_MIN or more consecutive failures
    spanning at least PULL_ALERT_SPAN since its last successful pull, still failing within ALERT_LOOKBACK, unless that
    outage was already announced (`notified_up_to`: no pull on that channel has succeeded since)."""
    path = vault.p("pulls.jsonl")
    if not is_file(path):
        return []
    by_channel, channel_to_dev, last_ok_by_ch = {}, {}, {}
    for _, o, term in jsonl(read_bytes(path)):
        if not (term and o and is_num(o.get("at")) and o["at"] <= now and isinstance(o.get("device"), str) and o["device"]):
            continue
        ch = o["device"]
        by_channel.setdefault(ch, []).append(o)
        dev_id = o.get("deviceID")
        if o.get("ok") is True and is_uuid(dev_id):
            channel_to_dev[ch] = dev_id
            last_ok_by_ch[ch] = max(last_ok_by_ch.get(ch, -math.inf), o["at"])
    alerts = []
    for ch, rows in sorted(by_channel.items()):
        rows.sort(key=lambda r: r["at"])
        worked = max((r["at"] for r in rows if r.get("ok") is True), default=-math.inf)
        failed = [r for r in rows if r["at"] > worked and r.get("ok") is not True]
        if len(failed) < PULL_ALERT_MIN:
            continue
        first, last = failed[0]["at"], failed[-1]["at"]
        if last - first < PULL_ALERT_SPAN or now - last > ALERT_LOOKBACK:
            continue
        up_to = notified_up_to.get((ch, "pull"))
        if up_to is not None and worked <= up_to:
            continue
        dev_id = channel_to_dev.get(ch)
        if not dev_id and ":" in ch:
            tail = ch.split(":", 1)[1]
            if is_uuid(tail):
                dev_id = tail
        dev_name = (read_json(vault.p("devices", dev_id, "device.json")) or {}).get("name") if dev_id else None
        label = f"{dev_name} ({ch})" if dev_name else ch
        other_ok = bool(dev_id and any(
            ch2 != ch and channel_to_dev.get(ch2) == dev_id and t_ok > max(first, last - PULL_ALERT_SPAN)
            for ch2, t_ok in last_ok_by_ch.items()
        ))
        sync_note = ("another channel for this device is still syncing" if other_ok
                     else "no other channel has synced in the last 24 h")
        errs = [r["error"].splitlines()[0].strip()[:120] for r in failed
                if isinstance(r.get("error"), str) and r["error"].strip()]
        reasons = count_by(errs) if errs else {"pull_failed": len(failed)}
        last_err = errs[-1] if errs else "pull failed"
        hours = round((last - first) / 3600.0)
        message = (f"{label}: {len(failed)} consecutive pulls failed over {hours} h since {local_time(first, now)} "
                   f"({sync_note}; last error: {last_err}).")
        alerts.append({"deviceID": ch, "device": dev_name or ch, "kind": "pull", "count": len(failed),
                       "of": len(failed), "firstCapturedAt": first, "upTo": last, "engines": {},
                       "selected": {}, "reasons": reasons, "message": message})
    return alerts


def check_alerts(vault, now=None, dry_run=False):
    """Raises clip-health alerts now: a Mac notification and a line in alerts.jsonl each (counts and the captures' own
    reasons, never what was said). Runs after every pull, handoff, nightly, and blind listening; `dry_run` only returns
    them."""
    now = time.time() if now is None else now
    if not is_dir(vault.p("devices")) and not is_file(vault.p("pulls.jsonl")):
        return []

    def run():
        notified = {}  # posted on the hub, or taken by T3 Code
        for _, o, term in jsonl(read_bytes(vault.p(ALERTS))):
            if term and o and (o.get("notified") or o.get("t3") is True) and is_num(o.get("upTo")):
                key = (o.get("deviceID"), o.get("kind"))
                notified[key] = max(notified.get(key, -math.inf), o["upTo"])
        alerts = (find_alerts(vault, now, notified) + find_cleanup_alerts(vault, now, notified)
                  + find_pull_alerts(vault, now, notified))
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
    write_json(path, {"schema": T3_SCHEMA, "v": 1, "thread": thread, "t3": t3, "at": time.time()})
    with flocked(vault.p(ALERTS_LOCK)):
        sent = send_alerts_to_t3(vault, time.time())
    print(f"Clip-health alerts now also go to T3 Code thread {thread} ({t3} thread send); sent {sent} from the last "
          f"day. Off: training-pull.py alerts-to-t3 --off", file=out)
    return sent


def listen_queue(vault, days=2.0, now=None, include_unflagged=False):
    """Clips no listener has heard yet, newest first, for an audio-capable agent to hear blind: where the audio is
    and why it was flagged (empty when `include_unflagged` includes unflagged clips), never what any engine wrote,
    what was edited or what the owner remembers."""
    now = time.time() if now is None else now
    out = []
    for dev, o, outcome in kept_dictations(vault, now, now - days * DAY):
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
        if not flags and not include_unflagged:
            continue
        dj = read_json(vault.p("devices", dev, "device.json")) or {}
        out.append({"id": o["id"], "deviceID": dev, "device": dj.get("name") or "A device",
                    "capturedAt": o["capturedAt"], "local": local_time(o["capturedAt"], now), "audio": path,
                    "seconds": o.get("audioSeconds"), "sampleRate": o.get("sampleRate"), "flags": flags,
                    "selection": "flagged" if flags else "unflagged"})
    return out


def listen_record(vault, rid, listener, body, now=None, selection=None):
    """Keeps what a listener heard in clip `rid` (JSON: transcript, defects, notes) as `derived/<id>.listen.json`
    beside the dictation, so it expires and is forgotten with it. Returns the path."""
    now = time.time() if now is None else now
    if not is_uuid(rid):
        raise PullError("--record needs a dictation id")
    if not (isinstance(listener, str) and 0 < len(listener) <= 100):
        raise PullError("--listener needs a name")
    if selection is not None and selection not in ("flagged", "unflagged"):
        raise PullError("--selection must be flagged or unflagged")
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
                if selection is not None:
                    record["selection"] = selection
                if notes:
                    record["notes"] = notes
                write_json(path, record)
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


class CodexFailed(PullError):
    """Codex itself gave no answer: signed out, offline, or this clip is one it always refuses."""


class OutOfUsage(PullError):
    pass


def hear_clip(vault, clip, model, codex, run=subprocess.run, timeout=LISTEN_TIMEOUT, prompt=LISTEN_PROMPT):
    """One flagged clip to a Codex model, blind: a 24 kHz copy under a neutral name in a scratch folder under
    `.replay` (removed here, else by the next sweep or Delete Everything). Returns the answer's JSON (None when it
    can't be read). `asr-bench/bench_vault.py` hears its excerpts through this with its own `prompt`."""
    d = tempfile.mkdtemp(prefix="listen-", dir=ensure_dir(vault.root, REPLAY_DIR))
    try:
        wav, out = os.path.join(d, "clip.wav"), os.path.join(d, "heard.json")
        r = run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@24000", "-c", "1", clip["audio"], wav],
                capture_output=True, timeout=120)
        if r.returncode != 0:
            raise PullError("the audio didn't convert")
        with open(os.path.join(d, "hear.py"), "w") as f:
            f.write(HEAR_PY)
        with open(os.path.join(d, "schema.json"), "w") as f:
            json.dump(LISTEN_OUTPUT_SCHEMA, f)
        cmd = [codex, "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "-s", "read-only",
               "-C", d, "-m", model, "--output-schema", os.path.join(d, "schema.json"), "-o", out, prompt]
        try:
            p = run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise CodexFailed(f"no answer in {timeout} s")
        except OSError as e:
            raise CodexFailed(f"couldn't start {codex}: {e.strerror}")
        if p.returncode != 0:
            said = (p.stderr or "") + "\n" + (p.stdout or "")
            if USAGE_RE.search(said):
                raise OutOfUsage(said)
            errors = [line.strip()[:200] for line in said.splitlines() if re.match(r"\s*(ERROR|error)\b", line)]
            raise CodexFailed(f"codex exit {p.returncode}" + (f": {errors[-1]}" if errors else ""))
        return read_json(out)
    finally:
        shutil.rmtree(d, ignore_errors=True)


def claim_listening(vault):
    """The lock one run of blind listening holds at a time (`listen-auto` here, `bench_vault.py`), as a file descriptor
    to close when done; None while another run has it."""
    fd = os.open(vault.p(".listen.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def listen_auto(vault, codex=None, days=LISTEN_DAYS, max_clips=LISTEN_MAX, dry_run=False, now=None,
                run=subprocess.run, clock=time.time, out=sys.stdout, include_unflagged=False, workers=1):
    """Scheduled blind listening (CBT-69, DEC-56): every eligible clip nobody has heard yet goes to the first
    listener in LISTENERS that isn't out of usage, and what it heard is kept beside the dictation (`listen_record`),
    so it expires with it. With `include_unflagged=True` (`--all`), unflagged clips are heard too and tagged
    `selection: "unflagged"` so reports keep flagged and unflagged error rates separate. A listener out of usage
    rests until the time it gave (else an hour) and the next one takes over; with none left the clips wait for the
    next run. A clip Codex fails on costs it a try only in a run where Codex answered for another (else Codex is
    down), and two in a row end the run. Prints one line per run: counts, the listeners used and any out of usage,
    never the words."""
    started = clock()
    now = started if now is None else now
    workers = max(1, min(8, int(workers)))
    rec = {"at": now, "listeners": [], "queued": 0, "heard": 0, "failed": 0, "skipped": 0, "outOfUsage": {}}
    codex = codex or shutil.which("codex") or os.path.expanduser("~/.local/bin/codex")
    os.makedirs(vault.root, exist_ok=True)
    fd = claim_listening(vault)
    if fd is None:
        rec["note"] = "another run is listening"
        print(json.dumps(rec, sort_keys=True), file=out, flush=True)
        return rec
    try:
        state = read_json(vault.p(LISTEN_STATE)) or {}
        blocked = {k: v for k, v in (state.get("outOfUsage") or {}).items()
                   if isinstance(v, dict) and is_num(v.get("until")) and v["until"] > now}
        tries = {k: v for k, v in (state.get("tries") or {}).items() if is_int(v)}
        # In how many runs Codex has failed on each clip. The most-failed go last.
        failed_runs = {k: v for k, v in (state.get("refused") or {}).items() if is_int(v)}
        queue = listen_queue(vault, days, now, include_unflagged=include_unflagged)
        rec["queued"] = len(queue)
        todo = []
        for clip in queue:
            if (tries.get(clip["id"], 0) >= LISTEN_TRIES or failed_runs.get(clip["id"], 0) >= LISTEN_RUNS
                    or (is_num(clip["seconds"]) and clip["seconds"] > LISTEN_MAX_SECONDS)):
                rec["skipped"] += 1
            else:
                todo.append(clip)
        todo = sorted(todo, key=lambda clip: failed_runs.get(clip["id"], 0))[:max_clips]
        refused, in_a_row, answered = [], 0, False

        def handle_outcome(clip, name, heard=None, err=None):
            nonlocal in_a_row, answered
            if err is None:
                answered, in_a_row = True, 0
                if not heard or heard.get("heard") is not True:
                    err = PullError("couldn't hear the audio" if heard else "no answer")
                else:
                    body = json.dumps({k: heard.get(k) for k in ("transcript", "defects", "notes")})
                    sel = clip.get("selection") or ("flagged" if clip.get("flags") else "unflagged")
                    listen_record(vault, clip["id"], name, body, now=now + (clock() - started), selection=sel)
                    rec["heard"] += 1
                    tries.pop(clip["id"], None)
                    failed_runs.pop(clip["id"], None)
            if err is not None:
                if isinstance(err, OutOfUsage):
                    until = now + (clock() - started) + usage_retry_after(str(err))
                    blocked[name] = {"until": until, "reason": "out of usage"}
                    todo.insert(0, clip)
                    return False
                rec["failed"] += 1
                rec.setdefault("errors", []).append(str(err))
                if isinstance(err, CodexFailed):
                    refused.append(clip["id"])
                    in_a_row += 1
                else:
                    tries[clip["id"]] = tries.get(clip["id"], 0) + 1
            if name not in rec["listeners"]:
                rec["listeners"].append(name)
            return True

        if workers == 1 or dry_run:
            while todo and in_a_row < 2:
                name, model = next((x for x in LISTENERS if x[0] not in blocked), (None, None))
                if name is None:
                    rec["note"] = "every listener is out of usage; the clips wait for a later run"
                    break
                clip = todo.pop(0)
                if dry_run:
                    label = ", ".join(clip["flags"]) if clip["flags"] else "unflagged"
                    print(f"# would send {clip['id']} ({clip['device']}, {clip['local']}, {label}) to {name}",
                          file=out)
                    continue
                try:
                    heard = hear_clip(vault, clip, model, codex, run)
                    handle_outcome(clip, name, heard=heard)
                except PullError as e:
                    handle_outcome(clip, name, err=e)
        else:
            import concurrent.futures
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                in_flight = {}
                while todo or in_flight:
                    while todo and len(in_flight) < workers and in_a_row < 2:
                        name, model = next((x for x in LISTENERS if x[0] not in blocked), (None, None))
                        if name is None:
                            rec["note"] = "every listener is out of usage; the clips wait for a later run"
                            todo.clear()
                            break
                        clip = todo.pop(0)
                        fut = pool.submit(hear_clip, vault, clip, model, codex, run)
                        in_flight[fut] = (clip, name)
                    if in_a_row >= 2:
                        todo.clear()
                    if not in_flight:
                        break
                    done, _ = concurrent.futures.wait(in_flight, return_when=concurrent.futures.FIRST_COMPLETED)
                    for fut in done:
                        clip, name = in_flight.pop(fut)
                        try:
                            heard = fut.result()
                            handle_outcome(clip, name, heard=heard)
                        except PullError as e:
                            handle_outcome(clip, name, err=e)
        if in_a_row >= 2:
            rec["note"] = "Codex isn't answering; the clips wait for a later run"
        for rid in refused:
            failed_runs[rid] = failed_runs.get(rid, 0) + 1
            if answered:
                tries[rid] = tries.get(rid, 0) + 1
        rec["outOfUsage"] = {k: round(v["until"]) for k, v in blocked.items()}
        if not dry_run:
            live = {clip["id"] for clip in queue}
            write_json(vault.p(LISTEN_STATE), {
                "schema": "afterword.training.listen-state", "v": 1, "outOfUsage": blocked,
                "refused": {k: v for k, v in failed_runs.items() if k in live},
                "tries": {k: v for k, v in tries.items() if k in live}})
    finally:
        os.close(fd)
    if not dry_run and rec["heard"] > 0:
        try:
            check_alerts(vault, now=now + (clock() - started))
        except Exception as e:  # never fails listening
            print(f"[check_alerts] {type(e).__name__}: {e}", file=sys.stderr)
    print(json.dumps(rec, sort_keys=True), file=out, flush=True)
    return rec


def latest_report(vault, kind="daily", now=None):
    """The newest report of `kind` that may still be read (checked against what is kept now, whether or not a
    sweep has run since), or None."""
    now = time.time() if now is None else now
    reports = vault.p("reports")
    names = sorted(n for n in os.listdir(reports) if n.startswith(kind + "-") and n.endswith(".md")) if is_dir(reports) else []
    floor, live = vault.floor(now)[0], LiveSources(vault, now)
    for name in reversed(names):
        if report_live(read_json(os.path.join(reports, name[:-3] + ".json")), now, floor, live):
            return os.path.join(reports, name)
    return None


def kept_records(vault, now, since=-math.inf):
    """(deviceID, day folder, record) of every dictation still kept and inside its window, in the days that can hold
    one captured after `since`."""
    for name, dev_dir in vault.devices():
        floor, device = device_floor(vault, dev_dir, now)
        gen = device.get("generation") if is_int(device.get("generation")) else None
        for _, start, day in list_days(dev_dir):
            if start + DAY <= since:
                continue
            for _, o, term in jsonl(read_bytes(os.path.join(day, "dictations.jsonl"))):
                if (term and valid_record("dictation", o, now) and o["capturedAt"] > floor
                        and (gen is None or o["generation"] == gen)):
                    yield name, day, o


def latest_outcomes(day):
    """{dictation id: its newest outcome} of a day folder."""
    latest = {}
    for _, o, term in jsonl(read_bytes(os.path.join(day, "outcomes.jsonl"))):
        if term and o and is_uuid(o.get("id")) and is_num(o.get("observedAt")):
            if o["id"] not in latest or o["observedAt"] >= latest[o["id"]]["observedAt"]:
                latest[o["id"]] = o
    return latest


def kept_dictations(vault, now, since=-math.inf):
    """[(deviceID, record, latest outcome or None)] still kept and inside their window, newest first."""
    out, outcomes = [], {}
    for dev, day, record in kept_records(vault, now, since):
        if day not in outcomes:
            outcomes[day] = latest_outcomes(day)
        out.append((dev, record, outcomes[day].get(record["id"])))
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
    write_json(path, {"schema": "afterword.training.fixtures", "v": 1, "fixtures": items})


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

def status(vault, out=sys.stdout):
    """Lists the devices kept here: their size, and when each was last collected."""
    local = vault.local_device_id()
    print(f"Devices ({vault.root}):", file=out)
    for name, dev_dir in vault.devices():
        dj = read_json(os.path.join(dev_dir, "device.json")) or {}
        receipt = read_json(os.path.join(dev_dir, "collected.json")) or {}
        when = ("this Mac" if name == local else "last collected " + (
            utc_iso(receipt["collectedAt"]) if is_num(receipt.get("collectedAt")) else "never"))
        print(f"  {name}  {str(dj.get('name') or '?'):<16} {tree_size(dev_dir) / 1e6:9.1f} MB  {when}", file=out)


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

    def __init__(self, folder, via="ssh"):
        self.folder, self.via, self.receipt = folder, via, None

    def copy_from(self, rel, dest):
        os.rename(self.folder, dest)  # .handoff and .staging are both in the vault: one file system
        return True

    def copy_file_from(self, rel, dest):
        """Best-effort single-file copy from the phone's App Group container. Returns True iff copied."""
        r = self._run(["device", "copy", "from", *self._domain(), "--source", rel, "--destination", dest,
                       "--timeout", "30", "--quiet"], 60)
        return r.returncode == 0 and is_file(dest)

    def copy_to(self, src, rel):
        self.receipt = read_bytes(src)  # answered on the same connection; the device saves it

    def transport(self):
        return self.via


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
    local = (vault.local_device_id() or "").lower()
    text = lambda v: v if isinstance(v, str) else None
    kept, fixtures = [], []
    with contextlib.suppress(OSError):  # a folder deleted under us
        kept = kept_dictations(vault, now)
        fixtures = load_fixtures(vault)
    devices = []
    for name, dev_dir in vault.devices():
        dj, own = read_json(os.path.join(dev_dir, "device.json")) or {}, [o for dev, o, _ in kept if dev == name]
        receipt = read_json(os.path.join(dev_dir, "collected.json")) if name.lower() != local else None
        at = (receipt or {}).get("collectedAt")
        devices.append({"deviceID": name, "name": text(dj.get("name")), "platform": text(dj.get("platform")),
                        "isLocal": name.lower() == local, "lastCollectedAt": at if is_num(at) else None,
                        "dictations": len(own), "audio": sum(audio_path(vault, name, o) is not None for o in own)})
    found = []
    for dev, o, outcome in kept:
        expected = expected_text(o, outcome)
        if expected is not None and len(found) < 50:
            found.append({"id": o["id"], "deviceID": dev, "capturedAt": o["capturedAt"],
                          "source": str(o.get("source") or "?"), "outcome": (outcome or {}).get("outcome"),
                          "produced": produced(o), "expected": expected})
    return {"ok": True,
            "hub": {"name": hub or hub_name(), "retentionDays": ret, "fixtureCap": cap, "purgeBefore": pb,
                    "fixtures": len(fixtures)},
            "devices": devices, "daily": report_payload(vault, "daily", now),
            "weekly": report_payload(vault, "weekly", now), "cases": found}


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
            write_json(os.path.join(dev_dir, "device.json"), dj)
        except OSError:
            return False
        for _, _, day in list_days(dev_dir):
            remove_path(day)
    return True


def delete_hub(vault, now=None):
    """Delete Everything on the hub (the twin of the Mac app's TrainingVault.deleteEverything): refuse everything
    captured until now (written first: if it can't be, nothing is deleted), delete the hub's own capture in place, and
    every other device's folder, the test cases, the reports, the phones' diagnostics, any leftover copy, and every
    archived dictation with what was made from it (DEC-122). Returns purgeBefore. The tailnet pairings (`hub/`) stay: they aren't training data."""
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
            write_json(vault.p("settings.json"), s)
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
        for target in known_archive_vaults(vault):
            if is_dir(target):
                follow_deletions(vault, target, now)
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
            conf = load_http_config(vault)
            if code == 0 and conf:  # a Mac whose saved address differs asks for `http-endpoint` again
                reply["hubURL"] = conf["url"]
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


# ---------------------------------------------------------------------------------------------- hub: what the owner is doing now

LISTEN_NOTE_RE = re.compile(r"\[[^\]]{1,40}\]")  # "[cough]", "[inaudible]"
EMAIL_RE = re.compile(r"(?<![\w.+-])[A-Za-z0-9][A-Za-z0-9._%+-]{0,63}@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![\w@-])(?!\.\w)")
NOREPLY_EMAIL_RE = re.compile(r"(?:^no-?reply@|@users\.noreply\.github\.com$)", re.I)
TERM_WORD_RE = re.compile(r"[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)*(?:'[a-z]+)?")
AUTO_SUFFIXES = (("", ""), ("s", ""), ("es", ""), ("ies", "y"), ("ied", "y"), ("ier", "y"), ("iest", "y"),
                 ("ed", ""), ("ed", "e"), ("ing", ""), ("ing", "e"),
                 ("ly", ""), ("er", ""), ("er", "e"), ("est", ""), ("est", "e"), ("ness", ""), ("ment", ""), ("able", ""))
T3_BOILERPLATE_RE = re.compile(
    r"\[T3 Tabs browser:[^\]]*\]\s*(?:Mac:[^\n]*\n?)?|"
    r"\[Product PM role[^\]]*\].*?\Z|"
    r"\[Tab group:[^\]]*\]|"
    r"\bAnswered on the Hub:\s*",
    re.S,
)
T3_ID_RE = re.compile(r"^(?:cbt|dec|ws|pr)-?\d+", re.I)
T3_INTERNAL_NOISE = frozenset({"status", "dec", "cbt", "prs", "diff", "info", "url", "urls", "leads", "lead", "pm", "pms",
                               "etc", "png", "jpg", "jpeg", "pdf", "csv", "txt", "zip", "log", "tmp", "app", "apps"})
# The threads the owner sees in the sidebar, not the ones agents start for each other.
T3_TOP_LEVEL = """COALESCE(json_extract(t.payload_json, '$.lineage.relationshipToParent'), '') != 'subagent'
        AND COALESCE(json_extract(t.payload_json, '$.lineage.sideChat'), 0) = 0
        AND COALESCE(json_extract(t.payload_json, '$.lineage.workflowStep'), 0) = 0
        AND json_type(t.payload_json, '$.delegatedFrom') IS NOT 'object'"""
# What a T3 message holds besides its words, in the order it is taken out.
T3_NOISE = [(re.compile(pattern, flags), kept) for pattern, flags, kept in (
    (r"\s*\[Product workstreams:.*\Z", re.S, ""),  # T3 Code adds this to what the owner typed
    (r"```.*?```", re.S, " "),
    (r"\[([^\]]{1,120})\]\((?:https?|file|t3-thread)://[^)]+\)", 0, r"\1"),
    (r"(?:https?|file|t3-thread)://\S+", 0, " "),
    (r"\b(?:(?:node|message|run|mcp):[\w:%.-]{8,}|command%3A\S+|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\b", 0, " "),
    (r"^\s*\|?[\s:|-]{3,}\|?\s*$", re.M, " "),
    (r"^\s*(?:#{1,6}\s+|>\s*|[-*•]\s+|\d+\.\s+)", re.M, ""),
    (r"\(\s*\)|`|\*\*|~~|\s*\|\s*", 0, " "),
)]


def one_line(text, limit):
    """`text` on one line, at most `limit` characters; "" for anything else."""
    return " ".join(text.split())[:limit].strip() if isinstance(text, str) else ""


def trim_words(text, limit):
    """`text` in at most `limit` characters, cut between words."""
    if len(text) <= limit:
        return text
    cut = text[:max(0, limit - 1)]
    if cut.rfind(" ") >= limit // 2:
        cut = cut[:cut.rfind(" ")]
    return cut.rstrip(" ,;:-") + "…"


def open_t3(path):
    """T3 Code's database, only ever read (`mode=ro`, at most 250 ms on a lock); None when it isn't there."""
    path = os.path.abspath(os.path.expanduser(path)) if path else None
    if not path or not is_file(path):
        return None
    try:
        return sqlite3.connect(f"file:{urllib.parse.quote(path)}?mode=ro", uri=True, timeout=0.25)
    except sqlite3.Error:
        return None


def t3_threads(path, limit=CONTEXT_THREADS):
    """T3 Code's most recently active top-level threads, newest first: [{"project", "title", "updatedAt"}]. Its database
    is only ever read (`mode=ro`, at most 250 ms on a lock); [] when it isn't there, is locked or has other tables."""
    db = open_t3(path)
    if db is None:
        return []
    # T3 Code's current projection, then the one it kept threads in before (left empty since).
    queries = [("orchestration_v2_projection_threads", "t.updated_at", f"AND json_valid(t.payload_json) AND {T3_TOP_LEVEL}"),
               ("projection_threads", "COALESCE(t.latest_user_message_at, t.updated_at)", "")]
    with contextlib.closing(db):
        scan_limit = max(limit * 8, 25)
        for table, active_at, only in queries:
            try:
                rows = db.execute(f"""SELECT p.title, t.title, {active_at} FROM {table} t
                    JOIN projection_projects p ON p.project_id = t.project_id
                    WHERE t.deleted_at IS NULL AND t.archived_at IS NULL {only}
                    ORDER BY {active_at} DESC LIMIT ?""", (scan_limit,)).fetchall()
            except sqlite3.Error:
                continue
            cleaned = [{"project": one_line(project, 60), "title": one_line(title, 100), "updatedAt": at}
                       for project, title, at in rows]
            cleaned = [t for t in cleaned if t["project"] and t["title"]]
            if cleaned:
                # Pick the newest thread per distinct project first so one busy multi-agent project
                # doesn't crowd out other active projects (e.g. nba_darko beside Afterword).
                seen_projects, diverse, overflow = set(), [], []
                for t in cleaned:
                    key = t["project"].lower()
                    if key not in seen_projects:
                        seen_projects.add(key)
                        diverse.append(t)
                    else:
                        overflow.append(t)
                return (diverse + overflow)[:limit]
    return []


def clean_t3_message(text):
    """A T3 message's own words on one line: no code blocks, links' addresses, ids or Markdown."""
    for pattern, kept in T3_NOISE:
        text = pattern.sub(kept, text)
    return " ".join(text.split())


def t3_snippet(path, limit=CONTEXT_T3_SNIPPET_CHARS):
    """What is being said in the T3 Code thread the owner last wrote in: "project — title | User: … | Assistant: …",
    at most `limit` characters; "" when there is none. Agents write to each other's threads with the role `user` too,
    and keep most threads busy, so only `createdBy` says which messages, and so which thread, are the owner's."""
    db = open_t3(path)
    if db is None:
        return ""
    owner = "role = 'user' AND json_extract(payload_json, '$.createdBy') = 'user'"
    with contextlib.closing(db):
        try:
            newest, active = "", None
            for thread_id, project, title, updated_at in db.execute(f"""SELECT t.thread_id, p.title, t.title, t.updated_at
                    FROM orchestration_v2_projection_threads t JOIN projection_projects p ON p.project_id = t.project_id
                    WHERE t.deleted_at IS NULL AND t.archived_at IS NULL AND json_valid(t.payload_json) AND {T3_TOP_LEVEL}
                    ORDER BY t.updated_at DESC"""):
                if updated_at <= newest:
                    break  # a thread is never older than its messages
                written = db.execute(f"""SELECT MAX(created_at) FROM orchestration_v2_projection_messages
                    WHERE thread_id = ? AND updated_at > ? AND {owner}""", (thread_id, newest)).fetchone()[0]
                if written and written > newest:
                    newest, active = written, (thread_id, project, title)
            if active is None:
                return ""

            def latest(whose, label):
                rows = db.execute(f"""SELECT created_at, json_extract(payload_json, '$.text')
                    FROM orchestration_v2_projection_messages WHERE thread_id = ? AND {whose}
                    ORDER BY created_at DESC LIMIT ?""", (active[0], 2 * CONTEXT_T3_MESSAGES)).fetchall()
                cleaned = [(at, label, clean_t3_message(text)) for at, text in rows if isinstance(text, str)]
                return [m for m in cleaned if m[2]]

            said, answers = latest(owner, "User"), latest("role = 'assistant'", "Assistant")
        except sqlite3.Error:
            return ""
    # An agent at work posts many short updates: the owner's newest message always stays.
    messages = sorted(said[:1] + sorted(said[1:] + answers)[1 - CONTEXT_T3_MESSAGES:])
    if not messages:
        return ""
    parts = [f"{label}: " for _, label, _ in messages]
    head = trim_words(" — ".join(filter(None, (one_line(active[1], 60), one_line(active[2], 100)))), 120)
    left = limit - len(head) - sum(3 + len(p) for p in parts)
    # Shortest first, so what a short message leaves over goes to the long ones.
    for n, i in enumerate(sorted(range(len(messages)), key=lambda i: len(messages[i][2]))):
        text = trim_words(messages[i][2], left // (len(messages) - n))
        parts[i] += text
        left -= len(text)
    return " | ".join([head] + parts)


def extract_emails(text):
    """Distinct lowercased email addresses in `text` (preserving order), skipping URIs/credentials and noreply."""
    if not isinstance(text, str) or "@" not in text:
        return []
    # Strip URI spans (e.g., postgres://user:pass@db.example.com, https://x/#a@b.com) so credentials never leak.
    scrubbed = re.sub(r"\w+://\S+", " ", text)
    seen, out = set(), []
    for match in EMAIL_RE.finditer(scrubbed):
        start, end = match.start(), match.end()
        if start > 0 and scrubbed[start - 1] in ":/\\`#?":
            continue
        if end < len(scrubbed) and scrubbed[end] in "/\\`":
            continue
        email = match.group(0).lower()
        if NOREPLY_EMAIL_RE.search(email) or email in seen:
            continue
        seen.add(email)
        out.append(email)
    return out


def extract_learned_words(raw_plist):
    """Extracts the `keyboard.learnedWords` string list from a binary/XML App Group plist, ignoring every other key."""
    if not raw_plist:
        return []
    try:
        plist = plistlib.loads(raw_plist)
    except Exception:
        return []
    value = plist.get("keyboard.learnedWords") if isinstance(plist, dict) else None
    if isinstance(value, (bytes, bytearray)):
        try:
            value = json.loads(value.decode("utf-8"))
        except Exception:
            return []
    elif isinstance(value, str):
        try:
            value = json.loads(value)
        except Exception:
            return []
    if not isinstance(value, list):
        return []
    seen, out = set(), []
    for item in value:
        if not isinstance(item, str):
            continue
        word = item.strip()
        if not word or word.lower() in seen:
            continue
        seen.add(word.lower())
        out.append(word)
    return out


def pull_learned_words(dev, dev_dir):
    """Copies only `keyboard.learnedWords` out of a phone's App Group plist into `devices/<id>/learned-words.json`,
    using an ephemeral OS temp dir outside the vault so the full plist never touches vault staging. Clears the
    vault file if the plist was read and no longer holds any learned words."""
    target = os.path.join(dev_dir, LEARNED_WORDS_FILE)
    with tempfile.TemporaryDirectory(prefix="afterword-learned-") as tmp:
        plist_tmp = os.path.join(tmp, "group-prefs.plist")
        if not dev.copy_file_from(f"Library/Preferences/{dev.group}.plist", plist_tmp):
            return []
        words = extract_learned_words(read_bytes(plist_tmp))
    if words:
        write_json(target, {"schema": "afterword.training.learnedWords", "v": 1, "words": words})
    else:
        remove_path(target)
    return words


def vault_learned_words(vault):
    """Deduplicated `keyboard.learnedWords` across devices in `vault` (`devices/*/learned-words.json`)."""
    seen, out = set(), []
    for _, dev_dir in vault.devices():
        obj = read_json(os.path.join(dev_dir, LEARNED_WORDS_FILE))
        words = obj.get("words") if isinstance(obj, dict) else None
        if not isinstance(words, list):
            continue
        for w in words:
            if isinstance(w, str) and w.strip() and w.strip().lower() not in seen:
                seen.add(w.strip().lower())
                out.append(w.strip())
    return out


def t3_settings_emails(path=T3_SETTINGS):
    """Owner email addresses from `~/.t3/userdata/settings.json` `providerInstances.*.displayName` only (never secrets)."""
    if not path:
        return []
    obj = read_json(os.path.abspath(os.path.expanduser(path)))
    instances = obj.get("providerInstances") if isinstance(obj, dict) else None
    if not isinstance(instances, dict):
        return []
    seen, out = set(), []
    for _, entry in sorted(instances.items()):
        if not isinstance(entry, dict):
            continue
        name = entry.get("displayName")
        for email in extract_emails(name):
            if email not in seen:
                seen.add(email)
                out.append(email)
    return out


def gitconfig_emails(path=GIT_CONFIG):
    """Owner `user.email` from `~/.gitconfig` (read-only)."""
    if not path:
        return []
    raw = read_bytes(os.path.abspath(os.path.expanduser(path)))
    if not raw:
        return []
    in_user, seen, out = False, set(), []
    for line in raw.decode("utf-8", "ignore").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith(("#", ";")):
            continue
        if stripped.startswith("["):
            in_user = stripped.lower().startswith("[user]")
            continue
        if in_user and stripped.lower().startswith("email"):
            _, sep, val = stripped.partition("=")
            if sep:
                for email in extract_emails(val):
                    if email not in seen:
                        seen.add(email)
                        out.append(email)
    return out


def t3_owner_messages(path, limit=CONTEXT_T3_SCAN_MESSAGES, exclude_eval=True):
    """Recent owner-authored T3 messages (`createdBy='user'`), cleaned of boilerplate/code, read-only with 250 ms timeout.
    Many are dictated, so those sent on a held-out day are left out like its dictations (`learnable`)."""
    db = open_t3(path)
    if db is None:
        return []
    with contextlib.closing(db):
        try:
            rows = db.execute(f"""SELECT m.created_at, json_extract(m.payload_json, '$.text')
                FROM orchestration_v2_projection_messages m
                JOIN orchestration_v2_projection_threads t ON t.thread_id = m.thread_id
                WHERE m.role = 'user'
                  AND json_extract(m.payload_json, '$.createdBy') = 'user'
                  AND t.deleted_at IS NULL
                  AND json_valid(t.payload_json)
                  AND {T3_TOP_LEVEL}
                ORDER BY m.created_at DESC
                LIMIT ?""", (limit,)).fetchall()
        except sqlite3.Error:
            return []
    out = []
    for sent, text in rows:
        if not isinstance(text, str) or exclude_eval and eval_cluster_split(f"dictation-day:{str(sent)[:10]}") == "eval":
            continue
        scrubbed = T3_BOILERPLATE_RE.sub(" ", text)
        # Preserve line boundaries so Markdown headings stay clause-initial (never fake mid-sentence proper nouns).
        lines = [clean_t3_message(line) for line in scrubbed.splitlines()]
        cleaned = "\n".join(line for line in lines if line)
        if cleaned:
            out.append(cleaned)
    return out


def english_words(path=ENGLISH_WORDS):
    return {w.decode("ascii", "ignore").lower() for w in (read_bytes(path) or b"").split()}


SPOKEN_EMAIL_RE = re.compile(
    r"(?i)(?<![\w'’-])[A-Za-z][A-Za-z0-9._-]{1,63}(?:\s+[A-Za-z][A-Za-z0-9._-]{1,31})?"
    r"\s+at\s+(?:[A-Za-z0-9-]+\s+dot\s+|[A-Za-z0-9-]+\.)+(?:com|org|net|edu|gov|io|co|ai|me|uk|ca|au|de|fr)\b"
)


def term_clauses(text):
    """The words of each clause of `text`, without web or email addresses (including spoken '<name> at <host> dot <tld>',
    harvested intact separately) and words the speaker broke off, which a blind listen writes with a hyphen
    ("the forec- we", "G-Gemini")."""
    stripped = SPOKEN_EMAIL_RE.sub(" ", EMAIL_RE.sub(" ", re.sub(r"\w+://\S+", " ", text)))
    stripped = re.sub(r"[\w'-]*\w-(?![\w-])", "\n", stripped)
    stripped = re.sub(r"\b(\w+)-(?=\1)", "", stripped, flags=re.I)  # a stutter: "G-Gemini"
    return [TERM_WORD_RE.findall(c) for c in re.split(r"[^\w'\s-]+|\n", stripped)]


def capital_counts(parsed):
    """How often each word came with a capital and without one, past the first word of a clause: any word can start a
    sentence with a capital."""
    capitalized, lowercase = {}, {}
    for clauses in parsed:
        for word in (w for words in clauses for w in words[1:]):
            seen = capitalized if word[0].isupper() else lowercase
            seen[word.lower()] = seen.get(word.lower(), 0) + 1
    return capitalized, lowercase


def dictionary_word(low, english):
    if "-" in low:
        return all(dictionary_word(part, english) for part in low.split("-") if part)
    if low in CONTEXT_STOPWORDS or low in CONTEXT_AUTO_NOISE:
        return True
    if any(low[:len(low) - len(end)] + rest in english for end, rest in AUTO_SUFFIXES if low.endswith(end)):
        return True
    # Doubled final consonant before -ed/-ing/-er/-est ("dropped" -> "drop", "running" -> "run").
    for end in ("ed", "ing", "er", "est"):
        if low.endswith(end) and len(low) >= len(end) + 3:
            stem = low[:-len(end)]
            if len(stem) >= 3 and stem[-1] == stem[-2] and stem[:-1] in english:
                return True
    return False


def base_form(low, english):
    """The dictionary word `low` is a form of ("verified" is "verify"), or `low`."""
    return next((low[:len(low) - len(end)] + rest for end, rest in AUTO_SUFFIXES
                 if end and low.endswith(end) and low[:len(low) - len(end)] + rest in english), low)


@functools.lru_cache(1 << 16)
def sound_skeleton(word):
    """`word`'s consonants as they sound, roughly: "briar" and "Brier" are one, and so are "callshe" and "Kalshi"."""
    word = re.sub(r"[^a-z]", "", word.lower())
    for written, sound in (("ph", "f"), ("ck", "k"), ("c", "k"), ("q", "k"), ("x", "ks"), ("z", "s")):
        word = word.replace(written, sound)
    return re.sub(r"(.)\1+", r"\1", word[:1] + re.sub(r"[aeiouyhw]", "", word[1:]))


def sounds_like(term, word):
    """Whether `word` sounds like `term`, give or take a consonant inside it ("lemons" for "lemmas"). A term of fewer than
    five letters sounds like too much."""
    skeleton, other = sound_skeleton(term), sound_skeleton(word)
    if len(term) < 5 or len(skeleton) < 2 or "-" in term:
        return False
    if other == skeleton:
        return True
    longer, shorter = sorted((other, skeleton), key=len, reverse=True)
    if len(shorter) < 3 or (longer[0], longer[-1]) != (shorter[0], shorter[-1]) or len(longer) - len(shorter) > 1:
        return False
    if len(longer) == len(shorter):
        return sum(a != b for a, b in zip(longer, shorter)) == 1
    return any(longer[:i] + longer[i + 1:] == shorter for i in range(len(longer)))


def heard_as(term, heard, heard_pairs=()):
    """Whether speech recognition wrote something that sounds like `term` in its place: one of the words `heard`, or two
    adjacent words in order from the transcript whose concatenation sounds just like it ("call she" for "Kalshi",
    "spot track" for "Spotrac" — never unrelated separated words in reverse order)."""
    if any(sounds_like(term, w) for w in heard):
        return True
    skeleton = sound_skeleton(term)
    return (len(term) >= 5 and len(skeleton) >= 2 and "-" not in term
            and any(sound_skeleton(a + b) == skeleton for a, b in heard_pairs))


def same_term(phrase):
    """`phrase` however it is spaced, hyphenated or capitalized, one or several: "PBP Stats" is "pbpstats"."""
    flat = re.sub(r"[\s-]", "", phrase.lower())
    return flat[:-1] if len(flat) > 2 and flat.endswith("s") else flat


def domain_phrases(texts, known=(), english=frozenset(), limit=CONTEXT_PHRASES):
    """What the owner keeps talking about, in at least CONTEXT_PHRASE_MIN of `texts`: phrases of two or three words (in
    CONTEXT_PHRASE_ORDINARY when no name is in them), then names, each the most frequent first. Names are what no
    dictionary has or what mostly has a capital inside a sentence ("Opus"); they get at most half the room. Nothing in
    `known`, whether alone, inside one of its phrases, or spelled apart or as a plural: the prompt has those already."""
    known = [one_line(t, 60).lower() for t in known]
    listed = {same_term(t) for t in known if t}
    parsed = [term_clauses(text) for text in texts]
    capitalized, lowercase = capital_counts(parsed)
    ordinary = CONTEXT_STOPWORDS | CONTEXT_AUTO_NOISE

    def is_name(word):
        low = word.lower()
        return (re.search(r"[a-z][A-Z]", word) is not None or word.isupper() and 2 <= len(word) <= 8
                or bool(english) and len(low) >= 5 and not dictionary_word(low, english)
                or word[0].isupper() and len(low) >= 3
                and capitalized.get(low, 0) >= max(CONTEXT_AUTO_MIN, lowercase.get(low, 0)))

    counts, spelled, named = {}, {}, set()
    for clauses in parsed:
        seen = {}
        for words in clauses:
            useful = [len(w) > 1 and "'" not in w and w.lower() not in ordinary for w in words]
            for i in range(len(words)):
                for n in (1, 2, 3):
                    part = words[i:i + n]
                    if len(part) == n and all(useful[i:i + n]) and (n > 1 or is_name(part[0])):
                        seen.setdefault(" ".join(part).lower(), part)
        for key, part in seen.items():
            counts[key] = counts.get(key, 0) + 1
            if any(map(is_name, part)):
                named.add(key)
            forms = spelled.setdefault(key, {})
            forms[" ".join(part)] = forms.get(" ".join(part), 0) + 1
    ranked = sorted((k for k, n in counts.items() if n >= (CONTEXT_PHRASE_MIN if k in named else CONTEXT_PHRASE_ORDINARY)),
                    key=lambda k: (-counts[k], -len(k), k))
    # A phrase that only ever comes up inside a longer one says nothing more.
    kept = [k for k in ranked if not any(k != o and counts[o] == counts[k] and f" {k} " in f" {o} " for o in ranked)]
    kept = [k for k in kept if " " in k] + [k for k in kept if " " not in k]
    out, names = [], 0
    for key in kept:
        if same_term(key) in listed or any(f" {key} " in f" {t} " for t in known):
            continue
        names += " " not in key
        if len(out) < limit and (" " in key or names <= limit // 2):
            listed.add(same_term(key))
            out.append(max(spelled[key], key=lambda p: (spelled[key][p], p)))
    return out


def what_was_said(vault, dev, o, outcome):
    """The owner's edit, else the blind listen, else what they explicitly kept unchanged (`outcome == 'unchanged'`),
    else what was heard by speech recognition when outcome is unknown. Unconfirmed cleanup words (outcome None) don't
    count so prompts can't self-reinforce without feedback; None for one they undid that nobody listened to."""
    outcome = outcome or {}
    if outcome.get("outcome") == "edited" and isinstance(outcome.get("finalText"), str) and outcome["finalText"].strip():
        return outcome["finalText"]
    listen = read_json(vault.p("devices", dev, utc_day(o["capturedAt"]), "derived", f"{o['id']}.{LISTEN_SUFFIX}")) or {}
    if listen.get("generation") in (None, o.get("generation")) and isinstance(listen.get("transcript"), str):
        return LISTEN_NOTE_RE.sub(" ", listen["transcript"])
    if outcome.get("outcome") in ("undone", "redictated"):
        return None
    if outcome.get("outcome") == "unchanged":
        return produced(o)
    if not isinstance(o.get("rawText"), str):
        return produced(o)
    raw = o["rawText"]
    heard = {w.lower() for w in TERM_WORD_RE.findall(raw)}
    heard_alnum = {t.lower() for t in re.findall(r"[A-Za-z0-9]+", raw)}
    text = produced(o)
    if "@" in text:
        # For unconfirmed outcomes, never let cleanup invent email tags/digits absent from raw recognition.
        def keep_email(m):
            tokens = re.findall(r"[A-Za-z0-9]+", m.group(0))
            return m.group(0) if tokens and all(t.lower() in heard_alnum for t in tokens) else "\n"
        text = EMAIL_RE.sub(keep_email, text)
    return TERM_WORD_RE.sub(lambda m: m.group() if m.group().lower() in heard else "\n", text)


def learnable(dictations, exclude_eval=True):
    """The dictations the hub may learn words from: none from a held-out day (DEC-121), whose words in cleanup's prompt
    would have the bench grade what it had been told. Only tests with made-up times pass `exclude_eval=False`."""
    return [d for d in dictations if not (exclude_eval and is_eval_dictation_day(d[1]["capturedAt"]))]


def vault_auto_records(vault, now, dictations, exclude_eval=True):
    """[(what speech recognition heard, what was said)] for the recent `learnable` dictations and the approved fixtures."""
    return [(o.get("rawText"), what_was_said(vault, dev, o, outcome)) for dev, o, outcome in learnable(dictations, exclude_eval)
            if o["capturedAt"] > now - CONTEXT_AUTO_DAYS * DAY and not o.get("calibration")
            ] + [(f.get("observed"), f.get("expected")) for f in load_fixtures(vault)]


def auto_domain_terms(records, manual=(), english=frozenset(), limit=CONTEXT_AUTO_TERMS,
                      seed_emails=(), extra_texts=(), learned_words=()):
    """The owner's own vocabulary, from `records` of (heard, said), authoritative personal email seeds (`seed_emails`),
    recent owner workspace messages (`extra_texts`), and pulled keyboard learned words (`learned_words`).
    Complete email addresses are preserved intact and pinned first; misheard dictation terms come next, followed by
    recurring workspace/learned terms. Never repeats a `manual` term, however it is spelled."""
    ordinary, known = CONTEXT_STOPWORDS | CONTEXT_AUTO_NOISE, {same_term(one_line(t, 60)) for t in manual}

    # 1. Complete email addresses: pinned seeds first, plus any email repeated >= CONTEXT_AUTO_MIN across records/extra_texts.
    email_counts, pinned_emails = {}, []
    for email in seed_emails:
        for e in extract_emails(email):
            if same_term(e) not in known and e not in pinned_emails:
                pinned_emails.append(e)
    for _, said in records:
        if isinstance(said, str):
            for e in extract_emails(said):
                email_counts[e] = email_counts.get(e, 0) + 1
    for text in extra_texts:
        if isinstance(text, str):
            for e in extract_emails(text):
                email_counts[e] = email_counts.get(e, 0) + 1
    repeated_emails = sorted((e for e, n in email_counts.items()
                              if n >= CONTEXT_AUTO_MIN and same_term(e) not in known and e not in pinned_emails),
                             key=lambda e: (-email_counts[e], e))
    all_emails = pinned_emails + repeated_emails
    for e in all_emails:
        known.add(same_term(e))

    # 2. Recurring terms from owner workspace messages (e.g., T3 messages: "xhigh", "Fable", "T3 Tabs").
    extra_parsed = [term_clauses(t) for t in extra_texts if isinstance(t, str)]
    extra_cap, extra_low = capital_counts(extra_parsed)
    extra_word_counts = {}
    extra_spelled = {}
    for clauses in extra_parsed:
        seen_msg = {}
        for words in clauses:
            for w in words:
                low = w.lower()
                if (not 3 <= len(low) <= 40 or "'" in w or low in ordinary or low in T3_INTERNAL_NOISE
                        or same_term(low) in known or re.fullmatch(r"[0-9a-f]{8,}", low) or T3_ID_RE.match(low)):
                    continue
                if bool(english) and dictionary_word(low, english):
                    # Preserve genuinely mid-sentence capitalized proper nouns (e.g. "Fable", "Opus", "Neon"),
                    # while heading-initial English words stay excluded because `t3_owner_messages` keeps line breaks.
                    if not (w[0].isupper() and extra_cap.get(low, 0) >= max(CONTEXT_T3_TERM_MIN, 3 * extra_low.get(low, 0))):
                        continue
                seen_msg.setdefault(low, w)
        for low, w in seen_msg.items():
            extra_word_counts[low] = extra_word_counts.get(low, 0) + 1
            forms = extra_spelled.setdefault(low, {})
            forms[w] = forms.get(w, 0) + 1
    t3_terms = [max(extra_spelled[k], key=lambda p: (extra_spelled[k][p], p))
                for k in sorted((k for k, n in extra_word_counts.items() if n >= CONTEXT_T3_TERM_MIN),
                                key=lambda k: (bool(english) and dictionary_word(k, english), -extra_word_counts[k], -len(k), k))]

    # 3. Dictation & fixture terms. A capital counts wherever the owner's words have it: said, a name mostly opens its
    # clause ("Sol thought this"), where any word has one; typed in a message, it doesn't.
    parsed = [(term_clauses(said),
               [[w.lower() for w in c] for c in term_clauses(heard)] if isinstance(heard, str) else [])
              for heard, said in records if isinstance(said, str)]
    capitalized, lowercase = capital_counts([*(clauses for clauses, _ in parsed), *extra_parsed])

    @functools.lru_cache(None)
    def is_term(word):
        low = word.lower()
        if low in ordinary or same_term(low) in known or not 3 <= len(low) <= 40 or re.fullmatch(r"[0-9a-f]{8,}", low):
            return False
        return (re.search(r"[a-z][A-Z]", word) is not None or word.isupper()
                or bool(english) and len(low) >= 4 and not dictionary_word(low, english)
                or word[0].isupper() and capitalized.get(low, 0) >= max(CONTEXT_AUTO_MIN, lowercase.get(low, 0)))

    counts, misheard, named, spelled, sounded, ordinary_uses = {}, {}, set(), {}, set(), {}
    manual_words = {w.lower() for t in manual if isinstance(t, str) for w in TERM_WORD_RE.findall(t)}
    for clauses, heard_clauses in parsed:
        heard = {w for c in heard_clauses for w in c}
        said_words = {w.lower() for words in clauses for w in words}
        found = {}
        instead = heard - said_words
        heard_pairs = [(a, b) for c in heard_clauses for a, b in zip(c, c[1:])
                       if (a in instead or b in instead)]

        def sounds_misheard(low):
            # One that sounds like a dictionary term is more likely the listener's own mishearing ("Afterworld").
            low_base = base_form(low, english)
            filtered_instead = {w for w in instead if base_form(w, english) != low_base}
            filtered_pairs = [(a, b) for a, b in heard_pairs
                              if base_form(a, english) != low_base and base_form(b, english) != low_base]
            return (low not in heard and not any(sounds_like(low, w) for w in manual_words)
                    and heard_as(low, filtered_instead, filtered_pairs))

        for words in clauses:
            useful = [len(w) > 1 and "'" not in w and w.lower() not in ordinary for w in words]
            for i in range(len(words)):
                for n in (1, 2, 3):
                    part = words[i:i + n]
                    if len(part) == n and all(useful[i:i + n]) and (n > 1 or is_term(part[0])):
                        found.setdefault(" ".join(part).lower(), part)
        for key, part in found.items():
            counts[key] = counts.get(key, 0) + 1
            missed = bool(heard and any(w.lower() not in heard for w in part))
            misheard[key] = misheard.get(key, 0) + missed
            if missed and len(part) == 1 and sounds_misheard(key):
                sounded.add(key)
            if any(map(is_term, part)) or all(w[0].isupper() and w.lower() in capitalized for w in part):
                named.add(key)
            forms = spelled.setdefault(key, {})
            forms[" ".join(part)] = forms.get(" ".join(part), 0) + 1
        for word in {w.lower(): w for words in clauses for w in words if len(w) >= 5}.values():
            low = word.lower()
            if low not in found and "'" not in low and low not in ordinary and same_term(low) not in known:
                ordinary_uses.setdefault(low, []).append(word if heard and sounds_misheard(low) else None)

    # An ordinary word ("lemmas", "Brier") is worth a hint when every recorded use was heard as another word and they
    # never otherwise use it.
    typed = {w.lower() for clauses in extra_parsed for words in clauses for w in words}
    for low, uses in ordinary_uses.items():
        if uses and all(uses) and low not in typed and low not in counts:
            forms = {}
            for u in uses:
                forms[u] = forms.get(u, 0) + 1
            counts[low], misheard[low], spelled[low] = len(uses), len(uses), forms
            named.add(low)
            sounded.add(low)

    # An ordinary word that is a name in one use only ("Lean verify", "Lean verified", but "lean on it"): the pair is the
    # term, while every one of its uses has the capital. Speech recognition misses it when it leaves the capital out.
    pairs = {}
    for heard, said in records:
        as_heard = set(TERM_WORD_RE.findall(heard)) if isinstance(heard, str) else None
        uses = {}
        for words in term_clauses(said) if isinstance(said, str) else ():
            for first, second in zip(words[1:], words[2:]):
                if second.islower() and second not in CONTEXT_STOPWORDS and len(first) >= 3 and first.lower() not in ordinary:
                    uses.setdefault((first.lower(), base_form(second, english)), (first, second))
        for pair, (first, second) in uses.items():
            pairs.setdefault(pair, []).append((first, second, as_heard is not None and first not in as_heard))
    for uses in pairs.values():
        if len(uses) >= CONTEXT_AUTO_MIN and all(first[0].isupper() for first, _, _ in uses) and not is_term(uses[0][0]):
            term = min((f"{first} {second}" for first, second, _ in uses), key=len)
            key = term.lower()
            counts[key], misheard[key], spelled[key] = len(uses), sum(missed for _, _, missed in uses), {term: 1}
            named.add(key)

    def qualifies(key):
        if counts[key] >= CONTEXT_AUTO_MIN:
            return key in named or misheard[key] >= CONTEXT_AUTO_MIN
        # Said once and misheard: enough when the owner also typed it, or when what was heard instead sounds like it.
        return bool(misheard[key]) and key in named and (key in sounded or key in extra_word_counts)

    ranked = sorted((k for k in counts if qualifies(k)),
                    key=lambda k: (-misheard[k], -counts[k], -len(k), k))
    kept = [k for k in ranked if not any(k != o and counts[o] == counts[k] and f" {k} " in f" {o} " for o in ranked)]
    vault_misheard = [max(spelled[k], key=lambda p: (spelled[k][p], p)) for k in kept if misheard[k] > 0 and same_term(k) not in known]
    vault_other = [max(spelled[k], key=lambda p: (spelled[k][p], p)) for k in kept if misheard[k] == 0 and same_term(k) not in known]

    # 4. Pulled phone keyboard.learnedWords: filter out ordinary English words and uncorroborated long typos.
    vault_words_lower = {w.lower() for clauses, _ in parsed for words in clauses for w in words}
    corroborated_learned, other_learned = [], []
    for raw in learned_words:
        if not isinstance(raw, str):
            continue
        w = raw.strip()
        low = w.lower()
        if (not 3 <= len(low) <= 24 or not re.fullmatch(r"[A-Za-z][A-Za-z0-9-]*", w)
                or low in ordinary or same_term(low) in known):
            continue
        if english and dictionary_word(low, english):
            continue
        is_corroborated = low in extra_word_counts or low in vault_words_lower
        if is_corroborated:
            corroborated_learned.append(w)
        elif len(low) <= 8:
            other_learned.append(w)

    # Combine with priority: pinned/repeated emails -> misheard vault terms -> corroborated learned -> top T3 terms ->
    # spoken vault terms -> remaining T3 terms -> short uncorroborated learned words.
    out, emitted = [], set(known)
    for term in all_emails:
        if len(out) < limit:
            out.append(term)
    for bucket in (vault_misheard, corroborated_learned, t3_terms[:15], vault_other, t3_terms[15:], other_learned):
        for term in bucket:
            if len(out) >= limit:
                break
            key = same_term(term)
            if key not in emitted:
                emitted.add(key)
                out.append(term)
    return out[:limit]


_UNSET = object()


class HubContext:
    """What `GET /v1/context` answers. The recent dictations are in memory only; the phrases and auto-learned terms
    are worked out in the background and served as they last were, so a request never waits for the vault."""

    def __init__(self, vault, now=None, t3_database=T3_DATABASE, vocabulary=SHARED_VOCABULARY, words=ENGLISH_WORDS,
                 t3_settings=_UNSET, git_config=_UNSET, learned_words=_UNSET, exclude_eval=True):
        self.vault, self.fixed_now, self.exclude_eval = vault, now, exclude_eval
        self.t3_database, self.vocabulary, self.words = t3_database, vocabulary, words
        use_local_seeds = t3_database == T3_DATABASE
        self.t3_settings = (T3_SETTINGS if use_local_seeds else None) if t3_settings is _UNSET else t3_settings
        self.git_config = (GIT_CONFIG if use_local_seeds else None) if git_config is _UNSET else git_config
        self.learned_words = None if learned_words is _UNSET else learned_words
        self.lock = threading.Lock()
        self.recent = []  # [{"text", "at", "source", "device", "id"}], oldest first
        self.threads, self.thread_snippet, self.threads_at = [], "", -math.inf
        self.phrases, self.auto_terms, self.phrases_at, self.refreshing = [], [], -math.inf, False

    def now(self):
        return time.time() if self.fixed_now is None else self.fixed_now

    def record(self, device, text, source, dictation=None):
        """Keeps a dictation five minutes. A device's finished text replaces what this hub heard of the same `dictation`
        (its stream's id), or of the device's latest one when an older build doesn't say which."""
        text, now = one_line(text, CONTEXT_TEXT_CHARS), self.now()
        if not text:
            return
        with self.lock:
            kept = [r for r in self.recent if now - r["at"] < CONTEXT_RECENT_TTL and r["text"] != text]
            heard = next((r for r in reversed(kept) if (r["device"], r["source"]) == (device, "transcribe")
                          and dictation in (None, r["id"])), None)
            if source == "dictation" and heard:
                kept.remove(heard)
            self.recent = (kept + [{"text": text, "at": now, "source": source, "device": device,
                                    "id": dictation}])[-CONTEXT_RECENT:]

    def refresh_phrases(self):
        try:
            now = self.now()
            dictations = learnable(kept_dictations(self.vault, now, now - max(CONTEXT_PHRASE_DAYS, CONTEXT_AUTO_DAYS) * DAY),
                                   self.exclude_eval)
            texts = [what_was_said(self.vault, dev, o, outcome) or "" for dev, o, outcome in dictations
                     if o["capturedAt"] > now - CONTEXT_PHRASE_DAYS * DAY and not o.get("calibration")
                     and (outcome or {}).get("outcome") not in ("undone", "redictated")]
            terms = (read_json(os.path.expanduser(self.vocabulary)) or {}).get("terms") if self.vocabulary else None
            terms, english = terms if isinstance(terms, list) else (), english_words(self.words)
            seed_emails = [*t3_settings_emails(self.t3_settings), *gitconfig_emails(self.git_config)]
            extra_texts = t3_owner_messages(self.t3_database, exclude_eval=self.exclude_eval) if self.t3_database else []
            learned = vault_learned_words(self.vault) if self.learned_words is None else list(self.learned_words)
            auto_terms = auto_domain_terms(
                vault_auto_records(self.vault, now, dictations, self.exclude_eval), terms, english,
                seed_emails=seed_emails, extra_texts=extra_texts, learned_words=learned,
            )
            phrases = domain_phrases(texts, [*terms, *auto_terms], english)
            with self.lock:
                self.phrases, self.auto_terms = phrases, auto_terms
        finally:
            with self.lock:
                self.phrases_at, self.refreshing = self.now(), False

    def refresh_phrases_if_due(self):
        with self.lock:
            if self.refreshing or self.now() - self.phrases_at < CONTEXT_PHRASES_TTL:
                return
            self.refreshing = True
        threading.Thread(target=self.refresh_phrases, daemon=True).start()

    def answer(self):
        self.refresh_phrases_if_due()
        now = self.now()
        if not 0 <= now - self.threads_at < CONTEXT_THREADS_TTL:
            threads, snippet = t3_threads(self.t3_database), t3_snippet(self.t3_database)
            with self.lock:
                self.threads, self.thread_snippet, self.threads_at = threads, snippet, now
        with self.lock:
            recent = [{"text": r["text"], "at": r["at"], "source": r["source"]} for r in self.recent
                      if now - r["at"] < CONTEXT_RECENT_TTL]
            return {"ok": True, "activeT3": self.threads, "activeT3Snippet": self.thread_snippet,
                    "recentDictations": recent, "domainPhrases": self.phrases, "autoDomainTerms": self.auto_terms}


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
    write_json(os.path.join(folder, TOKENS_FILE), {"schema": TOKENS_SCHEMA, "v": 1, "devices": devices})


def mint_token(vault, dev_id, now):
    token = secrets.token_urlsafe(32)
    save_token(vault, dev_id, token, now)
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


def endpoint_body(url, token, dev_id, now):
    """What a device keeps as `Training/hub.json`."""
    return {"schema": ENDPOINT_SCHEMA, "v": 1, "url": url, "token": token, "deviceID": dev_id, "hubName": hub_name(),
            "updatedAt": now}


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
        with tempfile.TemporaryDirectory(dir=os.path.dirname(src)) as tmp:
            path = os.path.join(tmp, "hub.json")
            write_json(path, endpoint_body(conf["url"], token, dev_id, now))
            dev.copy_to(path, PHONE_DIR + "/hub.json")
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
        now = time.time() if now is None else now
        return 0, {"ok": True, "endpoint": endpoint_body(conf["url"], mint_token(vault, dev_id, now), dev_id, now)}


def hub_socket_request(sock_path, header, payload=b"", timeout=TRANSCRIBE_TIMEOUT, downstream=None):
    """Sends one JSON header line + optional binary PCM payload to Afterword-Mac's local `hub-transcribe.sock` and
    reads back one JSON reply line."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(sock_path)
        s.sendall(dump_line(header))
        if payload:
            s.sendall(payload)
        buf = bytearray()
        deadline = time.monotonic() + timeout
        while len(buf) < (1 << 20):
            if downstream is not None:
                # This is one HTTP request per connection and the body has already been read.
                ready, _, _ = select.select([s, downstream], [], [], max(0, deadline - time.monotonic()))
                if downstream in ready:
                    raise ConnectionAbortedError("dictation client disconnected")
                if not ready:
                    raise socket.timeout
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


def stream_socket_header(header, cleanup, hub_context):
    """`header` with the caller's `cleanup` and this hub's `hubContext` in it, as far as the app's header limit allows:
    the hub's context goes first, then cleanup (the device cleans up the raw text itself). Without `cleanup`, still
    passes the hub's learned terms for recognition biasing."""
    if cleanup:
        for candidate in ({"cleanup": dict(cleanup, hubContext=hub_context)}, {"cleanup": cleanup}):
            full = dict(header, **candidate)
            if len(dump_line(full)) <= SOCKET_HEADER_MAX:
                return full
        return header
    terms = (hub_context or {}).get("autoDomainTerms")
    if isinstance(terms, list) and terms:
        full = dict(header, learnedTerms=terms)
        if len(dump_line(full)) <= SOCKET_HEADER_MAX:
            return full
    return header


def split_finish(body):
    """(metadata, last PCM) of a finish body: `[uint32 big-endian length][that much UTF-8 JSON][16 kHz Int16 PCM]`."""
    if len(body) < 4:
        raise PullError("the finish body was cut short")
    size = struct.unpack(">I", body[:4])[0]
    if size > STREAM_META_MAX:
        raise TooLarge("the metadata is too large")
    if len(body) < 4 + size:
        raise PullError("the finish body was cut short")
    try:
        meta = json.loads(body[4:4 + size].decode("utf-8"))
    except ValueError:
        meta = None
    if not isinstance(meta, dict) or not isinstance(meta.get("cleanup", {}), dict):
        raise PullError("the metadata must be a JSON object")
    locale = meta.get("locale")
    if locale is not None and not (isinstance(locale, str) and TRANSCRIBE_LOCALE_RE.match(locale)):
        raise PullError("invalid locale")
    if (len(body) - 4 - size) % 2:
        raise PullError("invalid PCM byte length")
    return meta, body[4 + size:]


class HubStreamStore:
    """The audio devices send while their owner is still speaking (memory only), one growing buffer for each
    (device, stream) until its finish takes it. A stream is dropped when a chunk is missing, when it is aborted, 30 s
    after its last chunk, or 330 s after its first."""

    def __init__(self, clock=time.monotonic):
        self.clock, self.lock, self.streams = clock, threading.Lock(), {}

    def reap(self):
        with self.lock:
            self._reap()

    def _reap(self):
        now = self.clock()
        for key, s in list(self.streams.items()):
            if now - s["updated_at"] > STREAM_IDLE or now - s["created_at"] > STREAM_LIFETIME:
                del self.streams[key]

    def _expect(self, key, seq):
        """The stream `seq` continues (None for a new one); one that doesn't is dropped."""
        stream = self.streams.get(key)
        if seq != (stream["next_seq"] if stream else 0):
            self.streams.pop(key, None)
            raise OutOfOrder("a chunk is missing or came twice")
        return stream

    def append(self, device, stream_id, seq, pcm):
        """Adds chunk `seq`; returns the next one's number."""
        key = (device, stream_id)
        with self.lock:
            self._reap()
            stream, now = self._expect(key, seq), self.clock()
            if len(stream["pcm"] if stream else b"") + len(pcm) > TRANSCRIBE_MAX_BYTES:
                self.streams.pop(key, None)
                raise TooLarge("the stream is too long")
            total = sum(len(s["pcm"]) for s in self.streams.values())
            if (stream is None and len(self.streams) >= STREAM_MAX_COUNT) or total + len(pcm) > STREAM_MAX_TOTAL_BYTES:
                self.streams.pop(key, None)
                raise Busy("too many streams")
            if stream is None:
                stream = self.streams[key] = {"pcm": bytearray(), "next_seq": 0, "created_at": now}
            stream["pcm"].extend(pcm)
            stream["next_seq"], stream["updated_at"] = seq + 1, now
            return stream["next_seq"]

    def take(self, device, stream_id, seq):
        """Removes the stream and returns its audio: empty for one that never sent a chunk (`seq` 0)."""
        key = (device, stream_id)
        with self.lock:
            self._reap()
            stream = self._expect(key, seq)
            self.streams.pop(key, None)
            return stream["pcm"] if stream else bytearray()

    def abort(self, device, stream_id):
        with self.lock:
            self._reap()
            self.streams.pop((device, stream_id), None)


def inflate(src, out, max_bytes, step=1 << 20):
    """Raw DEFLATE (RFC 1951: no zlib or gzip header) from the open file `src` into `out`, at most `max_bytes`: the
    whole stream and nothing after it."""
    d, total = zlib.decompressobj(-15), 0
    try:
        for data in iter(lambda: src.read(1 << 16), b""):
            if d.eof:
                raise PullError("the upload was cut short")  # bytes after the end of the stream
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


def content_length(headers):
    raw = headers.get("Content-Length")
    if raw is None or "Transfer-Encoding" in headers:
        raise NoLength("Content-Length is required")
    if not re.fullmatch(r"[0-9]{1,15}", raw.strip()):
        raise PullError("bad Content-Length")
    return int(raw.strip())


def ota_token_digest(token):
    return hashlib.sha256(token.encode("ascii")).hexdigest()


def ota_entry(vault, token, now=None):
    """(folder, meta) of the live over-the-air install `token` opens, else None. The folder is named by the token's
    SHA-256 (the token itself is never stored), the match is constant-time, and an expired entry is deleted here."""
    folder = vault.p(OTA_DIR, ota_token_digest(token))
    meta = read_json(os.path.join(folder, OTA_META)) if is_dir(folder) else None
    if not (isinstance(meta, dict) and meta.get("schema") == OTA_SCHEMA and isinstance(meta.get("tokenSHA256"), str)
            and is_num(meta.get("expiresAt")) and isinstance(meta.get("ipa"), str)):
        return None
    if not hmac.compare_digest(meta["tokenSHA256"], ota_token_digest(token)):
        return None
    if (time.time() if now is None else now) >= meta["expiresAt"]:
        prune_ota(vault, now)
        return None
    return folder, meta


def prune_ota(vault, now=None, keep=None):
    """Deletes every over-the-air entry that expired (or any but `keep`'s folder name, on a new publish) and staging
    left by an interrupted publish. Returns how many it deleted."""
    root = vault.p(OTA_DIR)
    now = time.time() if now is None else now
    removed = 0
    for name in (sorted(os.listdir(root)) if is_dir(root) else []):
        path = os.path.join(root, name)
        if name.startswith(".staging-"):
            mtime = _mode(path) is not None and os.lstat(path).st_mtime
            if mtime is False or now - mtime < OTA_STAGING_KEEP:
                continue
        elif keep is not None:
            if name == keep:
                continue
        else:
            meta = read_json(os.path.join(path, OTA_META)) if is_dir(path) else None
            if isinstance(meta, dict) and is_num(meta.get("expiresAt")) and now < meta["expiresAt"]:
                continue
        if is_dir(path):
            shutil.rmtree(path, ignore_errors=True)
        else:
            with contextlib.suppress(OSError):
                os.unlink(path)
        removed += 1
    return removed


def ota_index_html(title, version, build, manifest_url, expires_text):
    link = "itms-services://?action=download-manifest&url=" + urllib.parse.quote(manifest_url, safe="")
    esc = lambda t: (str(t).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;"))
    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex"><title>Install {esc(title)}</title>
<style>body{{font:17px -apple-system,system-ui,sans-serif;margin:0;padding:32px 20px;color:#111;background:#fff}}
@media (prefers-color-scheme:dark){{body{{color:#eee;background:#111}}a.b{{background:#0a84ff}}}}
h1{{font-size:24px;margin:0 0 6px}}p{{line-height:1.45;margin:10px 0}}
a.b{{display:block;text-align:center;padding:15px;border-radius:12px;background:#007aff;color:#fff;
text-decoration:none;font-weight:600;margin:22px 0}}.m{{color:#888;font-size:14px}}</style></head>
<body><h1>{esc(title)}</h1><p class="m">Version {esc(version)} ({esc(build)}) · link expires {esc(expires_text)}</p>
<a class="b" href="{esc(link)}">Install {esc(title)}</a>
<p>Install over the Afterword already on this iPhone. <b>Don't delete it first</b>: deleting it removes the
keyboard's settings, its downloaded models and the Training Capture clips still on the phone.</p></body></html>
"""


def ota_manifest(ipa_url, bundle_id, version, title="Afterword"):
    return plistlib.dumps({"items": [{
        "assets": [{"kind": "software-package", "url": ipa_url}],
        "metadata": {"bundle-identifier": bundle_id, "bundle-version": version, "kind": "software", "title": title},
    }]})


def check_ota_app(app, run=subprocess.run):
    """Info.plist of a signed personal-build Afterword iPhone app fit to install over the air, else PullError: it must
    pass `codesign --verify --deep --strict`, carry the Development CloudKit environment (a Production build would
    meet a different CloudKit environment on the phone) and contain Training Capture (a personal build)."""
    app = os.path.abspath(app)
    info_path = os.path.join(app, "Info.plist")
    if not (app.endswith(".app") and is_dir(app) and is_file(info_path)):
        raise PullError(f"{app} is not an .app bundle")
    with open(info_path, "rb") as f:
        info = plistlib.load(f)
    for key in ("CFBundleIdentifier", "CFBundleExecutable", "CFBundleShortVersionString", "CFBundleVersion"):
        if not isinstance(info.get(key), str) or not info[key]:
            raise PullError(f"Info.plist has no {key}")
    if "iPhoneOS" not in (info.get("CFBundleSupportedPlatforms") or ["iPhoneOS"]):
        raise PullError("not an iPhone build")
    r = run(["codesign", "--verify", "--deep", "--strict", app], capture_output=True, text=True)
    if r.returncode != 0:
        raise PullError("codesign --verify --deep --strict failed: " + (r.stderr or r.stdout or "").strip()[-300:])
    r = run(["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True)
    try:
        ents = plistlib.loads(r.stdout) if r.returncode == 0 and r.stdout else None
    except Exception:
        ents = None
    if not isinstance(ents, dict):
        raise PullError("couldn't read the app's entitlements")
    env = ents.get("com.apple.developer.icloud-container-environment")
    if env != "Development":
        raise PullError(f"refusing to publish: its CloudKit environment is {env or 'unset'}, not Development "
                        "(a Production build over the air would meet a different CloudKit environment on the phone)")
    executable = os.path.join(app, info["CFBundleExecutable"])
    if not is_file(executable):
        raise PullError("the app's executable is missing")
    with open(executable, "rb") as f:
        if OWNER_BUILD_MARKER not in f.read():
            raise PullError("refusing to publish: not a personal build (Training Capture is compiled out)")
    return info


def package_ipa(app, out_ipa, run=subprocess.run):
    """Payload/<app> zipped as an .ipa with `ditto` (symlinks and modes kept, no resource forks), checked by `unzip -t`."""
    work = tempfile.mkdtemp(dir=os.path.dirname(out_ipa))
    try:
        payload = os.path.join(work, "Payload")
        os.mkdir(payload)
        for cmd in (["ditto", app, os.path.join(payload, os.path.basename(app))],
                    ["ditto", "-c", "-k", "--norsrc", "--noextattr", "--keepParent", payload, out_ipa],
                    ["unzip", "-tq", out_ipa]):
            r = run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                raise PullError(f"{cmd[0]} failed: " + (r.stderr or r.stdout or "").strip()[-300:])
    finally:
        shutil.rmtree(work, ignore_errors=True)


def publish_ota(vault, app, ttl_minutes=OTA_DEFAULT_TTL_MINUTES, base_url=None, verify=True, out=sys.stdout,
                run=subprocess.run, now=None, fetch=None):
    """Puts a signed personal-build `Afterword-iPhone.app` on the tailnet listener for one over-the-air install: an
    .ipa, its manifest and a page under `/ota/<token>/`, live for `ttl_minutes`; any earlier one goes. With `verify`,
    fetches the page and the manifest and asks for the .ipa's headers over HTTPS. Returns the page's URL."""
    if not (isinstance(ttl_minutes, int) and 1 <= ttl_minutes <= OTA_MAX_TTL_MINUTES):
        raise PullError(f"--ttl-minutes must be 1 to {OTA_MAX_TTL_MINUTES}")
    if base_url is None:
        conf = load_http_config(vault)
        if not conf:
            raise PullError("no hub/http.json: run install-listener first, or pass --base-url")
        base_url = conf["url"]
    parts = urllib.parse.urlsplit(base_url)
    if parts.scheme != "https" or not parts.hostname or parts.path not in ("", "/") or parts.query or parts.fragment:
        if not (parts.scheme == "http" and parts.hostname in ("127.0.0.1", "localhost", "::1")):
            raise PullError("--base-url must be the listener's https:// address (http only to this Mac, for a check)")
    base_url = base_url.rstrip("/")
    info = check_ota_app(app, run)
    now = time.time() if now is None else now
    os.makedirs(vault.root, exist_ok=True)
    root = ensure_dir(vault.root, OTA_DIR)
    staging = tempfile.mkdtemp(prefix=".staging-", dir=root)
    try:
        os.chmod(staging, 0o700)
        ipa_tmp = os.path.join(staging, "Afterword.ipa")
        package_ipa(os.path.abspath(app), ipa_tmp, run)
        digest = hashlib.sha256()
        with open(ipa_tmp, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                digest.update(chunk)
        ipa_name = f"Afterword-{digest.hexdigest()[:12]}.ipa"
        os.rename(ipa_tmp, os.path.join(staging, ipa_name))
        token = secrets.token_urlsafe(OTA_TOKEN_BYTES)
        page_url = f"{base_url}/ota/{token}/"
        manifest_url, ipa_url = page_url + "manifest.plist", page_url + ipa_name
        expires = now + ttl_minutes * 60
        expires_text = datetime.datetime.fromtimestamp(expires).strftime("%-I:%M %p")
        files = {"manifest.plist": ota_manifest(ipa_url, info["CFBundleIdentifier"], info["CFBundleShortVersionString"]),
                 "index.html": ota_index_html("Afterword", info["CFBundleShortVersionString"], info["CFBundleVersion"],
                                              manifest_url, expires_text).encode("utf-8")}
        for name, data in files.items():
            atomic_write(os.path.join(staging, name), data)
        r = run(["plutil", "-lint", os.path.join(staging, "manifest.plist")], capture_output=True, text=True)
        if r.returncode != 0:
            raise PullError("plutil -lint failed on the manifest")
        for name in os.listdir(staging):
            os.chmod(os.path.join(staging, name), 0o600)
        size = os.path.getsize(os.path.join(staging, ipa_name))
        write_json(os.path.join(staging, OTA_META), {
            "schema": OTA_SCHEMA, "v": 1, "tokenSHA256": ota_token_digest(token), "createdAt": now,
            "expiresAt": expires, "ipa": ipa_name, "bytes": size, "sha256": digest.hexdigest(),
            "bundleID": info["CFBundleIdentifier"], "version": info["CFBundleShortVersionString"],
            "build": info["CFBundleVersion"]})
        final = ota_token_digest(token)
        os.rename(staging, os.path.join(root, final))
        staging = None
    finally:
        if staging:
            shutil.rmtree(staging, ignore_errors=True)
    prune_ota(vault, now, keep=final)
    if verify:
        verify_ota(page_url, manifest_url, ipa_url, size, fetch)
    print(f"Afterword {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}) is ready to install over the "
          f"air until {expires_text} ({ttl_minutes} min). Open this on the iPhone in Safari (tailnet only):\n{page_url}",
          file=out)
    return page_url


def ota_fetch(url, method="GET"):
    """(status, headers, body) of one request, any status."""
    import urllib.error
    import urllib.request
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method=method), timeout=30) as r:
            return r.status, dict(r.headers), r.read() if method != "HEAD" else b""
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), b""


def verify_ota(page_url, manifest_url, ipa_url, size, fetch=None):
    """The page and the manifest answer 200 (the manifest naming the .ipa), and HEAD on the .ipa answers 200 with its
    length, as Safari and the installer will ask; PullError otherwise."""
    fetch = fetch or ota_fetch
    status, _, body = fetch(page_url)
    if status != 200 or b"itms-services://" not in body:
        raise PullError(f"the install page answered {status}")
    status, _, body = fetch(manifest_url)
    try:
        listed = plistlib.loads(body)["items"][0]["assets"][0]["url"] if status == 200 else None
    except Exception:
        listed = None
    if listed != ipa_url:
        raise PullError(f"the manifest answered {status} without the .ipa's URL")
    status, headers, _ = fetch(ipa_url, "HEAD")
    length = {k.lower(): v for k, v in headers.items()}.get("content-length")
    if status != 200 or length != str(size):
        raise PullError(f"HEAD on the .ipa answered {status} (length {length}, expected {size})")


class HubServer(http.server.ThreadingHTTPServer):
    """The tailnet listener: plain HTTP on the loopback, which `tailscale serve` fronts with HTTPS. `now` fixes the
    clock for tests; `log` gets one content-free line per request."""
    daemon_threads = True

    def __init__(self, vault, address=("127.0.0.1", DEFAULT_LISTEN_PORT), limits=None, now=None, log=None,
                 hub_socket=HUB_TRANSCRIBE_SOCKET, context=None):
        self.vault, self.now = vault, now
        self.context = context if context is not None else HubContext(vault, now)
        self.hub_socket = hub_socket
        self.streams, self.closing = HubStreamStore(), threading.Event()
        self.limits = dict(HANDOFF_LIMITS, **(limits or {}))
        self.log, self.log_lock = log if log is not None else sys.stderr, threading.Lock()
        if ":" in address[0]:
            self.address_family = socket.AF_INET6
        super().__init__(address, HubRequestHandler)
        self.reaper = threading.Thread(target=self.reap_streams, daemon=True)
        self.reaper.start()

    def reap_streams(self):
        while not self.closing.wait(STREAM_REAP_EVERY):
            self.streams.reap()

    def server_close(self):
        self.closing.set()
        super().server_close()


class HubRequestHandler(http.server.BaseHTTPRequestHandler):
    """`GET /v1/ping`, `POST /v1/handoff` (a phone's store, as a tar), `POST /v1/diagnostics` (its logs), `POST
    /v1/transcribe` (and `/chunk`, `/finish` and `/abort` under it) and `GET`/`POST /v1/context` (what the owner is
    doing now; a finished dictation), each with `Authorization: Bearer <token>`; the body may be raw DEFLATE
    (`X-Afterword-Encoding: deflate`). Every reply is one JSON object. One request per connection (HTTP/1.0)."""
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
        if path.startswith("/ota/"):
            return self.ota(path)
        self.route = path if path in ROUTES else "-"
        try:
            code, obj = self.answer(path)
        except Exception as e:  # never a record's text, a path or a token
            code, obj = 500, {"ok": False, "error": content_free(e)}
        self.reply(code, obj)

    do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_GET

    def do_HEAD(self):
        """HEAD only for the over-the-air files (the installer asks for the .ipa's headers); every other path refuses it
        as before."""
        self.started = time.monotonic()
        try:
            path = urllib.parse.urlsplit(self.path).path
        except ValueError:
            path = ""
        if path.startswith("/ota/"):
            return self.ota(path)
        self.send_error(http.HTTPStatus.NOT_IMPLEMENTED, f"Unsupported method ({self.command!r})")

    def ota(self, path):
        """`GET`/`HEAD /ota/<token>/` (the page), `.../manifest.plist` and `.../Afterword-<sha>.ipa`: no bearer token,
        the URL's own expiring token instead (`ota_entry`). Anything else under /ota is a plain 404; the token is never
        logged."""
        self.route = "/ota"
        if self.body_pending:
            self.drain()
        if self.command not in ("GET", "HEAD"):
            return self.ota_send(405, "text/plain; charset=utf-8", b"method not allowed\n")
        m = OTA_PATH_RE.fullmatch(path)
        try:
            found = ota_entry(self.server.vault, m.group(1), self.server.now) if m else None
        except OSError:
            found = None  # deleted under us by a new publish or a prune
        name = (m.group(2) or "index.html") if m else None
        if not found or (name.endswith(".ipa") and name != found[1]["ipa"]):
            return self.ota_send(404, "text/plain; charset=utf-8", b"not found\n")
        self.route = "/ota/" + {"index.html": "page", "manifest.plist": "manifest"}.get(name, "ipa")
        file_path = os.path.join(found[0], name)
        try:
            fd = os.open(file_path, os.O_RDONLY | os.O_NOFOLLOW)
        except OSError:
            return self.ota_send(404, "text/plain; charset=utf-8", b"not found\n")
        with os.fdopen(fd, "rb") as f:
            self.ota_send(200, OTA_CONTENT_TYPES[os.path.splitext(name)[1]], f, os.fstat(f.fileno()).st_size)

    def ota_send(self, code, content_type, body, length=None):
        """One OTA reply: `body` bytes, or an open file streamed in chunks; headers only for HEAD."""
        length = len(body) if isinstance(body, bytes) else length
        sent = 0
        try:
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Robots-Tag", "noindex")
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                if isinstance(body, bytes):
                    self.wfile.write(body)
                    sent = len(body)
                else:
                    for chunk in iter(lambda: body.read(1 << 20), b""):
                        self.wfile.write(chunk)
                        sent += len(chunk)
        except OSError:
            self.close_connection = True  # the client went away
        method = self.command if self.command in ("GET", "HEAD") else "-"
        line = (f"{utc_iso(time.time())} {method} {self.route} {code} {sent}B - "
                f"{int((time.monotonic() - self.started) * 1000)}ms\n")
        with self.server.log_lock, contextlib.suppress(Exception):
            self.server.log.write(line)
            self.server.log.flush()

    def answer(self, path):
        want = ROUTES.get(path)
        if want is None:
            return 404, {"ok": False, "error": "not found"}
        if self.command not in want:
            return 405, {"ok": False, "error": "method not allowed"}
        dev = token_device(self.server.vault, self.headers.get("Authorization"))
        if dev is None:
            return 401, {"ok": False, "error": "not authorized"}
        self.device_id = dev
        if path == "/v1/ping":
            self.warm()
            return 200, {"ok": True, "hub": hub_name(), "deviceID": dev}
        if path == "/v1/transcribe":
            return self.transcribe(dev)
        if path.startswith("/v1/transcribe/"):
            return self.stream(dev, path.rpartition("/")[2])
        if path == "/v1/context":
            return self.context(dev)
        return self.upload(path, dev)

    def warm(self):
        if self.server.hub_socket:
            threading.Thread(target=warm_hub_socket, args=(self.server.hub_socket,), daemon=True).start()

    def context(self, dev):
        """What the owner is doing now, or a dictation a device just finished: {"text": "...", "dictationId": "..."}."""
        if self.command == "GET":
            return 200, self.server.context.answer()
        try:
            body = json.loads(self.read_body(CONTEXT_BODY_MAX, TRANSCRIBE_TIMEOUT).getvalue().decode("utf-8"))
            text, dictation = body["text"], body.get("dictationId")
            if not isinstance(text, str) or not isinstance(dictation, (str, type(None))):
                raise TypeError
        except PullError as e:
            return e.status, {"ok": False, "error": str(e)}
        except (ValueError, KeyError, TypeError):
            return 400, {"ok": False, "error": "a JSON object with a text is required"}
        self.server.context.record(dev, text, "dictation", dictation)
        return 200, {"ok": True}

    def transcribe(self, dev):
        """The body (16 kHz mono Int16 PCM) through the Mac app's warm Cohere 2B, answered with the app's own reply."""
        try:
            self.check_sample_rate()
            locale = (self.headers.get("X-Afterword-Locale") or "").strip()
            if locale and not TRANSCRIBE_LOCALE_RE.match(locale):
                raise PullError("invalid locale")
            pcm = self.read_body(TRANSCRIBE_MAX_BYTES, TRANSCRIBE_TIMEOUT).getvalue()
            if not pcm or len(pcm) % 2:
                raise PullError("invalid PCM byte length")
        except PullError as e:
            code = "too-long" if isinstance(e, TooLarge) else "invalid"
            return e.status, {"ok": False, "code": code, "error": str(e)}
        header = {"v": 1, "sampleRate": TRANSCRIBE_SAMPLE_RATE, "bytes": len(pcm)}
        if locale:
            header["locale"] = locale
        return self.relay(dev, header, pcm, TRANSCRIBE_TIMEOUT)

    def check_sample_rate(self):
        rate = (self.headers.get("X-Afterword-Sample-Rate") or str(TRANSCRIBE_SAMPLE_RATE)).strip()
        if rate != str(TRANSCRIBE_SAMPLE_RATE):
            raise PullError("sample rate must be 16000")

    def stream(self, dev, step):
        """A dictation sent while its owner speaks: `chunk` by `chunk` (16 kHz mono Int16 PCM), then `finish` with the
        rest of it and what cleanup needs (`split_finish`), or `abort`."""
        streams, stream_id = self.server.streams, (self.headers.get("X-Afterword-Stream-ID") or "").strip()
        try:
            if step == "abort" and not stream_id:
                with contextlib.suppress(ValueError, AttributeError):
                    body = json.loads(self.read_body(4096, TRANSCRIBE_TIMEOUT).getvalue().decode("utf-8"))
                    stream_id = body.get("streamId")
            if not isinstance(stream_id, str) or not STREAM_ID_RE.match(stream_id):
                raise PullError("a stream id is required")
            if step == "abort":
                streams.abort(dev, stream_id)
                return 200, {"ok": True}
            seq = (self.headers.get("X-Afterword-Seq") or "").strip()
            if not STREAM_SEQ_RE.match(seq):
                raise PullError("a chunk number is required")
            self.check_sample_rate()
            if step == "chunk":
                pcm = self.read_body(TRANSCRIBE_MAX_BYTES, TRANSCRIBE_TIMEOUT).getvalue()
                if not pcm or len(pcm) % 2:
                    raise PullError("invalid PCM byte length")
                next_seq = streams.append(dev, stream_id, int(seq), pcm)
                if next_seq == 1:
                    self.warm()
                return 200, {"ok": True, "nextSeq": next_seq}
            meta, tail = split_finish(self.read_body(4 + STREAM_META_MAX + TRANSCRIBE_MAX_BYTES,
                                                     TRANSCRIBE_TIMEOUT).getvalue())
            pcm = streams.take(dev, stream_id, int(seq))
            pcm.extend(tail)
            if not pcm:
                raise PullError("invalid PCM byte length")
            if len(pcm) > TRANSCRIBE_MAX_BYTES:
                raise TooLarge("the stream is too long")
        except PullError as e:
            if isinstance(stream_id, str):
                streams.abort(dev, stream_id)
            code = {409: "out-of-order", 413: "too-long", 503: "busy"}.get(e.status, "invalid")
            return e.status, {"ok": False, "code": code, "error": str(e)}
        header, cleanup = {"v": 1, "sampleRate": TRANSCRIBE_SAMPLE_RATE, "bytes": len(pcm)}, meta.get("cleanup")
        if meta.get("locale"):
            header["locale"] = meta["locale"]
        header = stream_socket_header(header, cleanup, self.server.context.answer())
        return self.relay(dev, header, pcm, STREAM_FINISH_TIMEOUT, stream_id)

    def relay(self, dev, header, pcm, timeout, dictation=None):
        """One request to the Mac app (Cohere 2B, then cleanup when `header` asks for it) and its own reply."""
        try:
            if not self.server.hub_socket:
                raise ConnectionRefusedError
            downstream = self.connection if header.get("cleanup") else None
            reply = hub_socket_request(self.server.hub_socket, header, pcm, timeout=timeout, downstream=downstream)
        except socket.timeout:
            return 504, {"ok": False, "code": "timeout", "error": "hub engine timed out"}
        except OSError:
            return 503, {"ok": False, "code": "unavailable", "error": "hub engine unavailable"}
        except (ValueError, PullError):
            reply = None
        if not isinstance(reply, dict):
            return 502, {"ok": False, "code": "failed", "error": "invalid hub engine reply"}
        if reply.get("ok") is True:
            if not header.get("cleanup", {}).get("blocksCleanup"):  # a secure field's text
                self.server.context.record(dev, reply.get("cleanedText") or reply.get("text"), "transcribe", dictation)
            return 200, reply
        return {"busy": 503, "unavailable": 503, "invalid": 400}.get(str(reply.get("code")), 502), reply

    def upload(self, path, dev):
        lim, vault = self.server.limits, self.server.vault
        os.makedirs(vault.root, exist_ok=True)
        try:
            with self.read_body(lim["max_bytes"], lim["deadline"], ensure_dir(vault.root, HANDOFF_DIR)) as body:
                if path == "/v1/handoff":
                    code, reply = handoff(vault, body, device=dev, now=self.server.now, limits=lim, via="tailnet")
                    return (200 if code == 0 else 422), reply
                return 200, {"ok": True, "files": store_diagnostics(vault, body, dev, lim)}
        except PullError as e:
            return e.status, {"ok": False, "error": str(e)}

    def read_body(self, limit, deadline, folder=None):
        """The request's body, at most `limit` bytes and inflated if it came deflated, as an open file at its start: in
        memory, or on disk in `folder` (with no name there, so nothing is left behind)."""
        length = content_length(self.headers)
        if length > limit:
            raise TooLarge("the upload is too large")
        encoding = (self.headers.get("X-Afterword-Encoding") or "identity").strip().lower()
        if encoding not in ("identity", "deflate"):
            raise PullError("unknown X-Afterword-Encoding")

        def file():
            return tempfile.TemporaryFile(dir=folder) if folder else io.BytesIO()
        body = file()
        self.receive(length, body, deadline)
        body.seek(0)
        if encoding == "deflate":
            with body as packed:
                body = file()
                inflate(packed, body, limit)
            body.seek(0)
        return body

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
            left = content_length(self.headers)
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
    sys.setswitchinterval(0.0002)  # filing an upload mustn't hold up a live /v1/transcribe
    srv = HubServer(vault, (bind, port), log=log)
    srv.context.refresh_phrases_if_due()  # so the first dictation already has them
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


def serve_command(tailscale, https_port, *target):
    """The `tailscale serve` command that puts the listener on the tailnet, or (`off`) takes it off."""
    return [tailscale, "serve", *(["--bg"] if target != ("off",) else []), f"--https={https_port}", *target]


def install_listener(vault, port=DEFAULT_LISTEN_PORT, https_port=DEFAULT_HTTPS_PORT, dry_run=False, out=sys.stdout,
                     run=subprocess.run, tailscale=None, now=None, **restart):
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
    path = vault.p(HUB_DIR, HTTP_FILE)
    conf = http_config(f"https://{name}:{https_port}", port, https_port, time.time() if now is None else now)
    listener, serve_on = listener_agent(vault, port), serve_command(tailscale, https_port, f"http://127.0.0.1:{port}")
    install_agents(vault, [listener], dry_run, out, run, **restart)
    if dry_run:
        print(f"# would run: {shlex.join(serve_on)}\n# would write {path}:\n"
              f"{json.dumps(conf, indent=2, sort_keys=True)}", file=out)
        return listener
    r = run(serve_on, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise PullError(f"{shlex.join(serve_on)} failed: {(r.stderr or r.stdout or '').strip()[-300:]}")
    hub_dir(vault)
    write_json(path, conf)
    print(f"Served on the tailnet at {conf['url']}. Each iPhone gets the address and its token at its next pull.", file=out)
    return listener


def uninstall_listener(vault, https_port=None, dry_run=False, out=sys.stdout, run=subprocess.run, tailscale=None):
    """Turns `tailscale serve` off on the listener's port, removes the LaunchAgent and `hub/http.json` (so pulls stop
    handing out the address). The vault and the pairings (tokens.json) stay."""
    if https_port is None:
        conf = load_http_config(vault) or {}
        https_port = conf["httpsPort"] if is_int(conf.get("httpsPort")) else DEFAULT_HTTPS_PORT
    check_https_port(https_port)
    path = vault.p(HUB_DIR, HTTP_FILE)
    serve_off = serve_command(tailscale or find_tailscale() or "tailscale", https_port, "off")
    if dry_run:
        print(f"# would run: {shlex.join(serve_off)}\n# would remove {path}", file=out)
    else:
        try:
            r = run(serve_off, capture_output=True, text=True, timeout=60)
            failed = (r.stderr or r.stdout or "").strip()[-300:] if r.returncode != 0 else None
        except (OSError, subprocess.SubprocessError) as e:
            failed = content_free(e)
        if failed is not None:
            print(f"tailscale serve off failed (turn it off by hand): {failed}", file=out)
    uninstall_agents([LISTENER_LABEL], dry_run, out, run)
    if not dry_run:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)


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


def agent(vault, label, command, log, port=None, **keys):
    """A LaunchAgent running this tool's `command` (`keys`: when launchd runs it) with the launchctl commands for it.
    `port`: where it answers on loopback once it is up (the listener)."""
    plist_path = os.path.expanduser(f"~/Library/LaunchAgents/{label}.plist")
    domain, log = f"gui/{os.getuid()}", vault.p("logs", log)
    return {"plist_path": plist_path, "port": port,
            "plist": {"Label": label,
                      "ProgramArguments": ["/usr/bin/python3", "-I", vault.p("bin", "training-pull.py"), *command],
                      **keys, "StandardOutPath": log, "StandardErrorPath": log},
            "bootout": ["launchctl", "bootout", f"{domain}/{label}"],
            "print": ["launchctl", "print", f"{domain}/{label}"],
            "bootstrap": ["launchctl", "bootstrap", domain, plist_path]}


def pull_agent(vault, device, group, interval):
    return agent(vault, LABEL, ["pull", "--device", device, "--app-group", group, "--vault", vault.root], "agent.log",
                 StartInterval=int(interval), RunAtLoad=True, ProcessType="Background")


def nightly_agent(vault, device, group, at, app=None):
    """The nightly analysis at `at` ("HH:MM", local time)."""
    m = re.fullmatch(r"(\d{1,2}):(\d{2})", at)
    if not m or int(m.group(1)) > 23 or int(m.group(2)) > 59:
        raise PullError(f"--nightly-at needs a local time like 03:30, not {at!r}")
    return agent(vault, NIGHTLY_LABEL, ["nightly", "--device", device, "--app-group", group, "--vault", vault.root,
                                        "--app", app_binary(app)], "nightly.log",
                 StartCalendarInterval={"Hour": int(m.group(1)), "Minute": int(m.group(2))}, ProcessType="Background")


def listener_agent(vault, port):
    return agent(vault, LISTENER_LABEL, ["serve-http", "--vault", vault.root, "--port", str(port)], "listener.log",
                 port=port, RunAtLoad=True, KeepAlive=True)


def listen_agent(vault, interval, codex, include_unflagged=False, workers=1, max_clips=None):
    args = ["listen-auto", "--vault", vault.root, "--codex", codex]
    if include_unflagged:
        args.append("--all")
    if workers != 1:
        args += ["--workers", str(workers)]
    if max_clips is not None:
        args += ["--max", str(max_clips)]
    return agent(vault, LISTEN_LABEL, args, "listen.log",
                 EnvironmentVariables={"PATH": f"{os.path.dirname(codex)}:/usr/bin:/bin:/usr/sbin:/sbin"},
                 StartInterval=int(interval), RunAtLoad=True, ProcessType="Background")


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


def restart_agent(a, run=subprocess.run, probe=listener_answers, sleep=time.sleep, wait=AGENT_RESTART_WAIT):
    """Replaces the running agent with the plist's. `launchctl bootout` can return before launchd has let the old
    job go, and a bootstrap then fails (error 5, Input/output error): this waits until launchd no longer knows the
    label, retries a failed bootstrap, then waits until one with a port answers on loopback, all within `wait`
    seconds. Raises PullError otherwise, so an agent that isn't up is never reported installed."""
    deadline = time.monotonic() + wait
    run(a["bootout"], capture_output=True)
    while run(a["print"], capture_output=True).returncode == 0 and time.monotonic() < deadline:
        sleep(0.2)
    while True:
        r = run(a["bootstrap"], capture_output=True, text=True, timeout=60)
        if r.returncode == 0:
            break
        if time.monotonic() >= deadline:
            raise PullError(f"{shlex.join(a['bootstrap'])} failed: {(r.stderr or r.stdout or '').strip()[-300:]}")
        sleep(0.5)
    while a["port"] is not None and not probe(a["port"]):
        if time.monotonic() >= deadline:
            raise PullError(f"{a['plist']['Label']} is loaded but nothing answers on 127.0.0.1:{a['port']} after "
                            f"{wait:.0f} s (see {a['plist']['StandardOutPath']})")
        sleep(0.2)


def install_script(vault):
    """Copies this tool (and the G2 corpus) to `<vault>/bin`, the stable path the agents and the SSH forced command
    run."""
    os.makedirs(vault.root, exist_ok=True)
    bindir = ensure_dir(vault.root, "bin")
    for path, name in ((os.path.abspath(__file__), "training-pull.py"), (g2_corpus(), G2_CORPUS)):
        if path and os.path.realpath(path) != os.path.realpath(os.path.join(bindir, name)):
            copy_file(path, bindir, name)
    os.chmod(os.path.join(bindir, "training-pull.py"), 0o755)


def install_agents(vault, agents, dry_run, out, run=subprocess.run, **restart):
    """Copies this tool into the vault and starts each agent on it, replacing one already running."""
    if dry_run:
        print(f"# would copy {os.path.abspath(__file__)} and {G2_CORPUS} -> {vault.p('bin')}", file=out)
        for a in agents:
            print(f"# would write {a['plist_path']}:\n{plistlib.dumps(a['plist']).decode()}", file=out)
            print(f"# would run: {shlex.join(a['bootout'])} (failure ignored), then {shlex.join(a['bootstrap'])} "
                  "(retried until it takes)", file=out)
        return
    install_script(vault)
    ensure_dir(vault.root, "logs")
    for a in agents:
        os.makedirs(os.path.dirname(a["plist_path"]), exist_ok=True)
        atomic_write(a["plist_path"], plistlib.dumps(a["plist"]))
        restart_agent(a, run, **restart)
        print(f"Installed {a['plist']['Label']}; log {a['plist']['StandardOutPath']}", file=out)


def uninstall_agents(labels, dry_run=False, out=sys.stdout, run=subprocess.run):
    """Stops these agents and removes their plists (the vault is untouched)."""
    for a in [agent(Vault(DEFAULT_VAULT), label, [], "-") for label in labels]:
        if dry_run:
            print(f"# would run: {shlex.join(a['bootout'])}\n# would remove {a['plist_path']}", file=out)
            continue
        run(a["bootout"], capture_output=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(a["plist_path"])
        print(f"Removed {a['plist']['Label']}", file=out)


def install_agent(vault, device, group, interval, dry_run, out=sys.stdout, nightly_at=None, app=None,
                  run=subprocess.run, **restart):
    """The hourly pull and, with `nightly_at`, the nightly analysis; without it a nightly installed before goes. The
    tailnet listener, when there is one, restarts too: it keeps the code it started with until then."""
    agents = [pull_agent(vault, device, group, interval)]
    if nightly_at is not None:
        agents.append(nightly_agent(vault, device, group, nightly_at, app))
    conf = load_http_config(vault)
    if conf and is_int(conf.get("port")):
        listener = listener_agent(vault, conf["port"])
        agents += [listener] if is_file(listener["plist_path"]) else []
    if nightly_at is None:
        uninstall_agents([NIGHTLY_LABEL], dry_run, out, run)
    install_agents(vault, agents, dry_run, out, run, **restart)
    return agents


def install_listen_agent(vault, interval, codex=None, dry_run=False, out=sys.stdout, include_unflagged=False, workers=1,
                         max_clips=None):
    codex = os.path.abspath(os.path.expanduser(codex or shutil.which("codex") or "~/.local/bin/codex"))
    if not os.access(codex, os.X_OK):
        raise PullError(f"no Codex CLI at {codex} (pass --codex)")
    install_agents(vault, [listen_agent(vault, interval, codex, include_unflagged, workers, max_clips)], dry_run, out)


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
    def __init__(self, phone):
        self.phone, self.fail = phone, None

    def copy_from(self, rel, dest):
        if self.fail:
            raise PullError(self.fail)
        src = os.path.join(self.phone, rel)
        if not os.path.isdir(src):
            return False
        shutil.copytree(src, dest)
        return True

    def copy_file_from(self, rel, dest):
        """Best-effort single-file copy from the phone's App Group container. Returns True iff copied."""
        r = self._run(["device", "copy", "from", *self._domain(), "--source", rel, "--destination", dest,
                       "--timeout", "30", "--quiet"], 60)
        return r.returncode == 0 and is_file(dest)

    def copy_to(self, src, rel):
        shutil.copyfile(src, os.path.join(self.phone, rel))

    def transport(self):
        return "wired"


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
        self.home = os.path.join(self.tmp.name, "home")  # `~`, so no test reaches the real LaunchAgents
        self.env = dict(os.environ)
        os.environ["HOME"] = self.home

    def tearDown(self):
        globals()["NOTIFIER"] = osascript_notify
        os.environ.clear()
        os.environ.update(self.env)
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

    def test_a_line_cut_short_in_the_hubs_own_file_is_filed_again(self):
        self.dictation(1, NOW - 60)
        self.pull()
        path = self.vault.p("devices", DEV, utc_day(NOW - 60), "dictations.jsonl")
        whole = read_bytes(path)
        with open(path, "wb") as f:  # the hub lost power while writing the line; its audio was filed before
            f.write(whole[:-20])
        self.pull()
        self.assertEqual(read_bytes(path), whole)
        self.assertEqual(self.receipt()["audioIDs"], [uid(1)])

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
        self.assertEqual(ledger, [uid(4)])  # only what was forgotten; what is filed is in the day files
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
        buf = io.StringIO()
        [plan] = install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf)
        self.assertEqual(plan["plist_path"], f"{self.home}/Library/LaunchAgents/{LABEL}.plist")
        self.assertEqual(plan["plist"]["ProgramArguments"],
                         ["/usr/bin/python3", "-I", self.vault.p("bin", "training-pull.py"), "pull", "--device",
                          "iPhone", "--app-group", "group.x", "--vault", self.vault.root])
        self.assertEqual(plan["plist"]["StandardOutPath"], self.vault.p("logs", "agent.log"))
        self.assertTrue(plan["plist"]["RunAtLoad"])
        self.assertIn("<key>StartInterval</key>", buf.getvalue())
        self.assertFalse(os.path.exists(self.home) or os.path.exists(self.vault.root))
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
        self.assertEqual([sorted(o) for o in swept][0], sorted(set(ALERT_WATERMARK) - {"t3"}))  # no T3 thread is named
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

    def test_listen_auto_waits_out_a_codex_outage(self):
        now = round(time.time())
        fell = {"selectedEngine": "Cohere Nano", "actualEngine": "apple-speech", "fallbackReason": "still loading"}
        for n in (1, 2, 3):
            self.dictation(n, now - 300 + n, extra=fell)
        self.pull(now=now)
        works = []  # clips sent in this run (1 the first) that Codex answers

        def fake(cmd, **kw):
            if cmd[0] == "/usr/bin/afconvert":
                shutil.copyfile(cmd[-2], cmd[-1])
                return subprocess.CompletedProcess(cmd, 0)
            sent.append(1)
            if len(sent) not in works:
                return subprocess.CompletedProcess(cmd, 1, "", "ERROR: not signed in")
            with open(cmd[cmd.index("-o") + 1], "w") as f:
                json.dump({"heard": True, "transcript": "fine", "defects": [], "notes": ""}, f)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        for _ in range(4):  # signed out for hours: two clips tried a run, none given up on
            sent = []
            rec = listen_auto(self.vault, codex="codex", now=now, run=fake, out=io.StringIO())
            self.assertEqual((rec["heard"], rec["failed"], rec["skipped"], len(sent)), (0, 2, 0, 2))
            self.assertIn("isn't answering", rec["note"])
            self.assertEqual(read_json(self.vault.p(LISTEN_STATE))["tries"], {})
        works, sent = [1, 3], []  # back: the two it failed on last go last, and one it still refuses costs a try
        rec = listen_auto(self.vault, codex="codex", now=now, run=fake, out=io.StringIO())
        self.assertEqual((rec["heard"], rec["failed"], len(sent)), (2, 1, 3))
        self.assertEqual(list(read_json(self.vault.p(LISTEN_STATE))["tries"].values()), [1])
        works, sent = [], []  # the one left never works, and Codex never answers for another: not sent for ever
        for _ in range(LISTEN_RUNS):
            listen_auto(self.vault, codex="codex", now=now, run=fake, out=io.StringIO())
        sent = []
        rec = listen_auto(self.vault, codex="codex", now=now, run=fake, out=io.StringIO())
        self.assertEqual((rec["skipped"], sent), (1, []))

    def test_calibration_asks_for_a_clip_three_times(self):
        app, log = os.path.join(self.tmp.name, "Afterword-Mac"), os.path.join(self.tmp.name, "log")
        with open(app, "w") as f:
            f.write(f'#!/bin/sh\necho ran >> "{log}"\n')
        os.chmod(app, 0o755)
        tag = {"run": "r1", "place": "home", "round": 1, "mode": "airpods", "sentence": 0, "reference": "secret one"}
        rid = self.dictation(1, NOW - 60, extra={"calibration": tag})
        self.dictation(2, NOW - 50, extra={"calibration": tag})  # pressed again for the same sentence: not scored
        self.dictation(3, NOW - 7200, wav=None, extra={"calibration": dict(tag, sentence=1)})  # no audio to ask with
        os.environ["AFTERWORD_APP"] = app
        for _ in range(5):
            self.pull()
        self.assertEqual(read_bytes(log), b"ran\n" * 3)
        derived = ensure_dir(self.vault.p("devices", DEV, utc_day(NOW - 60)), "derived")
        write_json(os.path.join(derived, f"{rid}.asr.json"), {"transcripts": [{"engine": "cohere-2b", "text": "secret one"}]})
        self.pull()  # the nightly heard it since: scored, without asking again
        m = calibration_manifest(self.vault, "r1")
        self.assertEqual((read_bytes(log), m["asked"]), (b"ran\n" * 3, {rid: 3}))
        self.assertEqual([c["hub2bErrors"] for c in m["clips"]], [None, 0])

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
        all_clips = {c["id"]: c for c in listen_queue(self.vault, 2.0, now, include_unflagged=True)}
        self.assertIn(uid(7), all_clips)
        self.assertEqual(all_clips[uid(7)]["flags"], [])
        self.assertEqual(all_clips[uid(7)]["selection"], "unflagged")
        self.assertEqual(all_clips[uid(1)]["selection"], "flagged")

    def test_listen_auto_all_tags_unflagged_clips_separately(self):
        now = round(time.time())
        self.dictation(1, now - 200)
        self.dictation(2, now - 100)
        self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(2),
                                    "capturedAt": now - 100, "observedAt": now - 95, "outcome": "undone"}, now - 100)
        self.pull(now=now)

        def fake(cmd, **kw):
            if cmd[0] == "/usr/bin/afconvert":
                shutil.copyfile(cmd[-2], cmd[-1])
                return subprocess.CompletedProcess(cmd, 0)
            with open(cmd[cmd.index("-o") + 1], "w") as f:
                json.dump({"heard": True, "transcript": "hello world", "defects": [], "notes": ""}, f)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        rec = listen_auto(self.vault, codex="codex", now=now, run=fake, out=io.StringIO(),
                          include_unflagged=True, workers=2)
        self.assertEqual((rec["queued"], rec["heard"], rec["failed"]), (2, 2, 0))
        d = self.vault.p("devices", DEV, utc_day(now - 200), "derived")
        self.assertEqual(read_json(os.path.join(d, f"{uid(1)}.{LISTEN_SUFFIX}"))["selection"], "unflagged")
        self.assertEqual(read_json(os.path.join(d, f"{uid(2)}.{LISTEN_SUFFIX}"))["selection"], "flagged")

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
        globals()["NOTIFIER"] = lambda title, message: False  # the hub can't post: what T3 took isn't raised again
        self.dictation(8, NOW - 30, extra={"zeroSeconds": 1.7})
        self.pull(now=NOW + 60)
        self.assertEqual(len(sent), 3)
        sweep_alerts(self.vault.p(ALERTS), lambda o: NOW - 400)
        self.pull(now=NOW + 60)
        self.assertEqual(len(sent), 3)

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
        self.assertNotIn("--propose", args)
        self.assertEqual(args[args.index("--g2-corpus") + 1], corpus)
        self.assertEqual(args[args.index("--max-clips") + 1], "5")
        # Default nightly omits --propose (DEC-139), while keeping --g2-corpus safe for older binaries.
        rec_default = nightly(self.vault, [], None, app=app, weekly=False, now=NOW)
        self.assertTrue(rec_default["ok"], rec_default["error"])
        with open(args_file) as f:
            default_args = f.read().split("\n")
        self.assertNotIn("--propose", default_args)
        rec_propose = nightly(self.vault, [], None, app=app, weekly=False, propose=True, now=NOW)
        self.assertTrue(rec_propose["ok"], rec_propose["error"])
        with open(args_file) as f:
            propose_args = f.read().split("\n")
        self.assertIn("--propose", propose_args)
        logged = [o for _, o, _ in jsonl(read_bytes(self.vault.p("nightly.jsonl")))]
        self.assertEqual(len(logged), 3)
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
        buf = io.StringIO()
        _, nightly = install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf, nightly_at="03:30",
                                   app="/Applications/Afterword.app")
        n = nightly["plist"]
        self.assertEqual(n["StartCalendarInterval"], {"Hour": 3, "Minute": 30})
        self.assertEqual(n["ProgramArguments"][3:7], ["nightly", "--device", "iPhone", "--app-group"])
        self.assertEqual(n["ProgramArguments"][-1], "/Applications/Afterword.app/Contents/MacOS/Afterword-Mac")
        self.assertIn(NIGHTLY_LABEL, buf.getvalue())
        self.assertFalse(os.path.exists(self.home))
        with self.assertRaises(PullError):
            nightly_agent(self.vault, "x", "g", "25:00")
        buf = io.StringIO()  # --no-nightly takes down a nightly agent installed earlier
        self.assertEqual(len(install_agent(self.vault, "iPhone", "group.x", 3600, dry_run=True, out=buf)), 1)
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
        buf = io.StringIO()
        status(self.vault, out=buf)
        self.assertIn(f"last collected {utc_iso(NOW)}", buf.getvalue())
        self.assertNotIn("hubURL", r)
        self.write_http_json("https://hub.tail.ts.net:10000")  # its Mac keeps up with the listener's address
        code, r = self.ask(["handoff"], self.mac_tar())  # again: nothing new
        self.assertEqual((code, r["reasons"].get("duplicate"), r["hubURL"]), (0, 2, "https://hub.tail.ts.net:10000"))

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
        self.assertEqual({k: devs[DEV][k] for k in ("isLocal", "lastCollectedAt", "dictations", "audio")},
                         {"isLocal": False, "lastCollectedAt": NOW - 50, "dictations": 2, "audio": 2})
        self.assertEqual((devs[hub]["isLocal"], devs[hub]["lastCollectedAt"]), (True, None))
        self.assertEqual([(c["id"], c["deviceID"], c["outcome"], c["expected"]) for c in r["cases"]],
                         [(uid(3), hub, "unchanged", "after word rocks"), (a, DEV, "edited", "Afterword rocks")])
        self.assertEqual(r["daily"]["markdown"], "a quote")
        self.assertIsNone(r["weekly"])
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

    def hub_server(self, limits=None, hub_socket=None, context=None):
        self.http_log = io.StringIO()
        context = context or HubContext(self.vault, NOW, t3_database=None, vocabulary=None, words="")
        srv = HubServer(self.vault, ("127.0.0.1", 0), limits=dict({"idle": 5.0}, **(limits or {})), now=NOW,
                        log=self.http_log, hub_socket=hub_socket, context=context)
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
        self.assertEqual(os.listdir(self.vault.p(HANDOFF_DIR)), [])
        deadline = time.monotonic() + 2.0
        while len(self.http_log.getvalue().splitlines()) < 4 and time.monotonic() < deadline:
            time.sleep(0.01)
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

    def fake_hub_socket(self):
        """A stand-in for the Mac app's `hub-transcribe.sock`: (its path, the (header, PCM) of each request, {"reply"})."""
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
                    elif "wait_for_disconnect" in mode:
                        started, disconnected = mode["wait_for_disconnect"]
                        started.set()
                        c.settimeout(2)
                        with contextlib.suppress(socket.timeout):
                            if c.recv(1) == b"":
                                disconnected.set()
                    else:
                        c.sendall(dump_line(mode["reply"]))

        t = threading.Thread(target=serve_sock, daemon=True)
        t.start()
        self.addCleanup(lambda: (stop_ev.set(), srv_sock.close(), t.join(2)))
        return sock_path, seen, mode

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

        sock_path, seen, mode = self.fake_hub_socket()
        context = HubContext(self.vault, NOW, t3_database=None, vocabulary=None, words="")
        port = self.hub_server(hub_socket=sock_path, context=context)
        self.assertEqual(self.call(port, "POST", "/v1/transcribe", pcm, token=token,
                                   headers={"X-Afterword-Locale": "en-US"}),
                         (200, {"ok": True, "text": "hello from 2b", "engine": "cohere-2.0", "asrMs": 31, "audioMs": 100}))
        self.assertEqual(seen[-1][0], {"v": 1, "sampleRate": 16000, "bytes": len(pcm), "locale": "en-US"})
        self.assertEqual(seen[-1][1], pcm)
        self.assertNotIn("hello from 2b", self.http_log.getvalue())
        self.assertEqual([r["text"] for r in context.answer()["recentDictations"]], ["hello from 2b"])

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

    def stream_headers(self, stream_id, seq, **more):
        return {"X-Afterword-Stream-ID": stream_id, "X-Afterword-Seq": str(seq), "X-Afterword-Sample-Rate": "16000", **more}

    def finish_body(self, meta, tail=b""):
        data = json.dumps(meta).encode()
        return struct.pack(">I", len(data)) + data + tail

    def test_stream_store(self):
        clock = [1000.0]
        store = HubStreamStore(clock=lambda: clock[0])
        self.assertEqual([store.append(DEV, "stream-1", i, bytes([i, 0])) for i in range(3)], [1, 2, 3])
        store.append(uid(9), "stream-1", 0, b"\x09\x00")  # another device's stream of the same name
        self.assertEqual(store.take(DEV, "stream-1", 3), b"\x00\x00\x01\x00\x02\x00")
        self.assertEqual(store.take(uid(9), "stream-1", 1), b"\x09\x00")
        self.assertEqual((store.streams, store.take(DEV, "short-one", 0)), ({}, b""))

        # A missing, repeated or unknown chunk drops the stream.
        for seq in (0, 2):
            store.append(DEV, "stream-2", 0, b"ab")
            with self.assertRaises(OutOfOrder):
                store.append(DEV, "stream-2", seq, b"ab")
            self.assertEqual(store.streams, {})
        store.append(DEV, "stream-2", 0, b"ab")
        with self.assertRaises(OutOfOrder):
            store.take(DEV, "stream-2", 2)
        self.assertEqual(store.streams, {})

        # 30 s without a chunk, or 330 s in all.
        store.append(DEV, "idle-one", 0, b"ab")
        clock[0] += 30
        store.reap()
        self.assertEqual(len(store.streams), 1)
        clock[0] += 1
        store.reap()
        self.assertEqual(store.streams, {})
        for i in range(17):
            store.append(DEV, "long-one", i, b"ab")
            clock[0] += 20
        with self.assertRaises(OutOfOrder):
            store.append(DEV, "long-one", 17, b"ab")

        # Eight at once, 10 MiB each, 24 MiB in all.
        for i in range(STREAM_MAX_COUNT):
            store.append(DEV, f"stream-{i}", 0, b"ab")
        with self.assertRaises(Busy):
            store.append(DEV, "one-more", 0, b"ab")
        self.assertEqual(len(store.streams), STREAM_MAX_COUNT)
        for i in range(2):
            store.append(DEV, f"stream-{i}", 1, bytes(TRANSCRIBE_MAX_BYTES - 2))
        with self.assertRaises(TooLarge):
            store.append(DEV, "stream-0", 2, b"ab")
        self.assertNotIn((DEV, "stream-0"), store.streams)
        store.append(DEV, "stream-2", 1, bytes(TRANSCRIBE_MAX_BYTES - 2))
        with self.assertRaises(Busy):
            store.append(DEV, "stream-3", 1, bytes(5 << 20))
        self.assertNotIn((DEV, "stream-3"), store.streams)

    def test_stream_over_http(self):
        phone, mac = mint_token(self.vault, DEV, NOW), mint_token(self.vault, uid(9), NOW)
        sock_path, seen, mode = self.fake_hub_socket()
        context = HubContext(self.vault, NOW, t3_database=None, vocabulary=None, words="")
        context.record(uid(9), "Look at the shot clock.", "dictation")
        port = self.hub_server(hub_socket=sock_path, context=context)

        def post(step, body, stream_id="stream-0001", seq=0, token=phone, **kw):
            return self.call(port, "POST", f"/v1/transcribe/{step}", body, token=token,
                             headers=self.stream_headers(stream_id, seq), **kw)

        # Chunks (one of them deflated), then the finish: one request to the app, with the hub's context.
        first, second, tail = b"\x01\x02" * 2400, b"\x03\x04" * 2400, b"\x05\x06" * 100
        self.assertEqual(post("chunk", first), (200, {"ok": True, "nextSeq": 1}))
        self.assertEqual(post("chunk", self.deflate(second), seq=1, deflated=True), (200, {"ok": True, "nextSeq": 2}))
        mode["reply"] = {"ok": True, "text": "the shock walk", "engine": "cohere-2.0", "asrMs": 31, "audioMs": 300,
                         "cleanedText": "The shot clock.", "cleanupStatus": "applied"}
        cleanup = {"style": "clean", "wantsCleanup": True, "textBefore": "é"}
        self.assertEqual(post("finish", self.finish_body({"locale": "en-US", "cleanup": cleanup}, tail), seq=2),
                         (200, mode["reply"]))
        header, pcm = [item for item in seen if not item[0].get("op")][-1]
        self.assertEqual(pcm, first + second + tail)
        hub_context = header["cleanup"].pop("hubContext")
        self.assertEqual(header, {"v": 1, "sampleRate": 16000, "bytes": len(pcm), "locale": "en-US", "cleanup": cleanup})
        self.assertEqual([r["text"] for r in hub_context["recentDictations"]], ["Look at the shot clock."])
        self.assertEqual((hub_context["activeT3"], hub_context["domainPhrases"]), ([], []))
        self.assertEqual([r["text"] for r in context.answer()["recentDictations"]],
                         ["Look at the shot clock.", "The shot clock."])
        # The phone inserted that, so it posts nothing. A dictation this hub never heard doesn't take its place; the
        # phone's own text for the stream does.
        for text, dictation in (("Heard on the phone.", uid(8)), ("The shot clock parser.", "stream-0001")):
            self.assertEqual(self.call(port, "POST", "/v1/context", json.dumps(
                {"text": text, "dictationId": dictation}).encode(), token=phone), (200, {"ok": True}))
            if dictation != "stream-0001":
                self.assertEqual([r["text"] for r in context.answer()["recentDictations"]],
                                 ["Look at the shot clock.", "The shot clock.", "Heard on the phone."])
        self.assertEqual([r["text"] for r in context.answer()["recentDictations"]],
                         ["Look at the shot clock.", "Heard on the phone.", "The shot clock parser."])
        warm_deadline = time.monotonic() + 2.0
        while not any(h.get("op") for h, _ in seen) and time.monotonic() < warm_deadline:
            time.sleep(0.01)
        self.assertEqual([h for h, _ in seen if h.get("op")], [{"v": 1, "op": "warm"}])  # the first chunk woke it
        self.assertEqual(post("finish", self.finish_body({}, tail), seq=2)[0], 409)  # taken: nothing left to finish

        # A short dictation is one finish. Without `cleanup`, the app gets the plain request it always did.
        self.assertEqual(post("finish", self.finish_body({}, tail), "short-0001")[0], 200)
        self.assertEqual([item for item in seen if not item[0].get("op")][-1],
                         ({"v": 1, "sampleRate": 16000, "bytes": len(tail)}, tail))
        self.assertEqual(post("finish", self.finish_body({}), "short-0002")[0], 400)

        # Out of order: 409, and the stream is gone. Another device can't reach a stream.
        post("chunk", first, "stream-0002")
        self.assertEqual(post("chunk", second, "stream-0002", seq=2),
                         (409, {"ok": False, "code": "out-of-order", "error": "a chunk is missing or came twice"}))
        self.assertEqual(post("chunk", second, "stream-0002", seq=1)[0], 409)
        post("chunk", first, "stream-0003")
        self.assertEqual(post("finish", self.finish_body({}, tail), "stream-0003", seq=1, token=mac)[0], 409)
        self.assertEqual(post("abort", None, "stream-0003", token=mac), (200, {"ok": True}))
        self.assertEqual(post("chunk", second, "stream-0003", seq=1)[0], 200)

        # Abort, by header or in the body.
        self.assertEqual(post("abort", None, "stream-0003"), (200, {"ok": True}))
        self.assertEqual(post("chunk", second, "stream-0003", seq=2)[0], 409)
        post("chunk", first, "stream-0004")
        self.assertEqual(self.call(port, "POST", "/v1/transcribe/abort", b'{"streamId": "stream-0004"}', token=phone),
                         (200, {"ok": True}))
        self.assertEqual(post("chunk", second, "stream-0004", seq=1)[0], 409)

        # Refused: no token, a bad id or number, half a sample, another rate, a broken finish body.
        self.assertEqual(self.call(port, "POST", "/v1/transcribe/chunk", first)[0], 401)
        self.assertEqual(self.call(port, "GET", "/v1/transcribe/finish", token=phone)[0], 405)
        self.assertEqual(post("chunk", first, "short")[0], 400)
        self.assertEqual(post("chunk", first, seq="-1")[0], 400)
        self.assertEqual(post("chunk", b"")[0], 400)
        self.assertEqual(post("chunk", b"\x00")[0], 400)
        self.assertEqual(self.call(port, "POST", "/v1/transcribe/chunk", first, token=phone,
                                   headers=dict(self.stream_headers("stream-0005", 0), **{"X-Afterword-Sample-Rate": "48000"}))[0], 400)
        for body in (b"\x00\x00", struct.pack(">I", 9) + b"{}", self.finish_body([]), self.finish_body({"cleanup": 1}),
                     self.finish_body({"locale": "../x"}, tail), self.finish_body({}, b"\x00")):
            self.assertEqual(post("finish", body, "stream-0006")[0], 400, body)
        self.assertEqual(post("finish", struct.pack(">I", STREAM_META_MAX + 1) + bytes(STREAM_META_MAX + 1), "stream-0006")[0], 413)

        # A failure of the app comes back as it does for /v1/transcribe.
        mode["reply"] = {"ok": False, "code": "busy", "error": "hub engine busy"}
        self.assertEqual(post("finish", self.finish_body({}, tail), "short-0003"), (503, mode["reply"]))
        log = self.http_log.getvalue()
        for text in ("shot clock", "shock walk", "stream-0001", phone):
            self.assertNotIn(text, log)

        # A local winner closes the pending HTTP finish. The Mac socket must close before its reply.
        started, disconnected = threading.Event(), threading.Event()
        mode["wait_for_disconnect"] = started, disconnected
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
        headers = self.stream_headers("short-0004", 0, Authorization=f"Bearer {phone}")
        try:
            conn.request("POST", "/v1/transcribe/finish", body=self.finish_body({"cleanup": cleanup}, tail), headers=headers)
            self.assertTrue(started.wait(2))
        finally:
            conn.close()
        self.assertTrue(disconnected.wait(1))

    def test_stream_header_fits_the_app(self):
        header, context = {"v": 1, "bytes": 2}, {"domainPhrases": ["shot clock"]}
        self.assertEqual(stream_socket_header(header, {"style": "clean"}, context),
                         dict(header, cleanup={"style": "clean", "hubContext": context}))
        near = {"textBefore": "x" * (SOCKET_HEADER_MAX - 60)}
        self.assertEqual(stream_socket_header(header, near, context), dict(header, cleanup=near))
        self.assertEqual(stream_socket_header(header, {"textBefore": "x" * SOCKET_HEADER_MAX}, context), header)
        self.assertEqual(stream_socket_header(header, None, {"autoDomainTerms": ["Kalshi"]}),
                         dict(header, learnedTerms=["Kalshi"]))

    def test_stream_reaper_stops_with_the_server(self):
        server = HubServer(self.vault, ("127.0.0.1", 0), log=io.StringIO(), hub_socket=None,
                           context=HubContext(self.vault, NOW, t3_database=None, vocabulary=None, words=""))
        self.assertTrue(server.reaper.is_alive())
        server.server_close()
        server.reaper.join(5)
        self.assertFalse(server.reaper.is_alive())

    def t3_database(self, *tables):
        """A stand-in for T3 Code's database: `tables` of (name, extra column, rows)."""
        path = os.path.join(self.tmp.name, "statev2.sqlite")
        with contextlib.closing(sqlite3.connect(path)) as db:
            db.execute("CREATE TABLE projection_projects (project_id TEXT PRIMARY KEY, title TEXT)")
            db.executemany("INSERT INTO projection_projects VALUES (?, ?)", [("p1", "nba_darko"), ("p2", "Afterword")])
            for name, extra, rows in tables:
                db.execute(f"CREATE TABLE {name} (thread_id TEXT, project_id TEXT, title TEXT, updated_at TEXT, "
                           f"archived_at TEXT, deleted_at TEXT, {extra} TEXT)")
                db.executemany(f"INSERT INTO {name} VALUES (?, ?, ?, ?, ?, ?, ?)", rows)
            db.commit()
        return path

    def test_context_reads_t3_threads(self):
        self.assertEqual(t3_threads(None), [])
        self.assertEqual(t3_threads(os.path.join(self.tmp.name, "missing.sqlite")), [])
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "missing.sqlite")))
        top, child = "{}", json.dumps({"lineage": {"relationshipToParent": "subagent"}})
        current = [("a", "p1", "Shot Clock\nResearch", "2026-12-26T15:00:00Z", None, None, top),
                   ("b", "p2", "CBT-118", "2026-12-26T16:00:00Z", None, None, top),
                   ("c", "p2", "A subagent", "2026-12-26T17:00:00Z", None, None, child),
                   ("d", "p2", "Delegated", "2026-12-26T17:00:00Z", None, None, json.dumps({"delegatedFrom": {}})),
                   ("e", "p2", "Archived", "2026-12-26T17:00:00Z", "2026-12-26T17:00:00Z", None, top),
                   ("f", "p2", "Deleted", "2026-12-26T17:00:00Z", None, "2026-12-26T17:00:00Z", top),
                   ("g", "gone", "No project", "2026-12-26T17:00:00Z", None, None, top)]
        older = [("h", "p1", "Older table", "2026-12-26T10:00:00Z", None, None, "2026-12-26T18:00:00Z")]
        path = self.t3_database(("orchestration_v2_projection_threads", "payload_json", current),
                                ("projection_threads", "latest_user_message_at", older))
        before = read_bytes(path)
        self.assertEqual([(t["project"], t["title"]) for t in t3_threads(path)],
                         [("Afterword", "CBT-118"), ("nba_darko", "Shot Clock Research")])
        self.assertEqual([t["title"] for t in t3_threads(path, limit=1)], ["CBT-118"])
        self.assertEqual(read_bytes(path), before)
        with contextlib.closing(sqlite3.connect(path)) as db:
            db.execute("DROP TABLE orchestration_v2_projection_threads")
            db.commit()
        self.assertEqual(t3_threads(path), [{"project": "nba_darko", "title": "Older table",
                                             "updatedAt": "2026-12-26T18:00:00Z"}])
        with contextlib.closing(sqlite3.connect(path, isolation_level=None)) as db:  # a writer holds it: no wait past 250 ms
            db.execute("BEGIN EXCLUSIVE")
            started = time.monotonic()
            self.assertEqual(t3_threads(path), [])
            self.assertLess(time.monotonic() - started, 2.0)
            db.execute("ROLLBACK")
        with open(path, "wb") as f:
            f.write(b"not a database")
        self.assertEqual(t3_threads(path), [])

    def t3_messages(self, path, *rows):
        """Adds (thread, role, who wrote it, minute, text) rows to a `t3_database`."""
        with contextlib.closing(sqlite3.connect(path)) as db:
            db.execute("CREATE TABLE IF NOT EXISTS orchestration_v2_projection_messages "
                       "(thread_id TEXT, role TEXT, created_at TEXT, updated_at TEXT, payload_json TEXT)")
            db.executemany("INSERT INTO orchestration_v2_projection_messages VALUES (?, ?, ?, ?, ?)", [
                (thread, role, f"2026-12-26T15:{minute:02}:00Z", f"2026-12-26T15:{minute:02}:00Z",
                 json.dumps({"createdBy": by, "text": text})) for thread, role, by, minute, text in rows])
            db.commit()

    def test_context_reads_what_the_owner_is_saying_in_t3(self):
        self.assertEqual(t3_snippet(None), "")
        self.assertEqual(t3_snippet(os.path.join(self.tmp.name, "missing.sqlite")), "")
        path = self.t3_database(("orchestration_v2_projection_threads", "payload_json", [
            # Agents keep these two busier than the thread the owner is in.
            ("fleet", "p2", "A lead agents talk to", "2026-12-26T15:59:00Z", None, None, "{}"),
            ("child", "p2", "A subagent", "2026-12-26T15:58:00Z", None, None, json.dumps({"delegatedFrom": {}})),
            ("mine", "p1", "Shot Clock Research", "2026-12-26T15:50:00Z", None, None, "{}"),
            ("old", "p2", "Yesterday", "2026-12-26T15:20:00Z", None, None, "{}")]))
        self.assertEqual(t3_snippet(path), "")  # a T3 Code without that table
        self.t3_messages(
            path, ("fleet", "user", "agent", 59, "Lead to lead"), ("fleet", "user", "user", 10, "Written long ago"),
            ("child", "user", "user", 58, "In a subagent"), ("old", "user", "user", 20, "Older thread"),
            ("mine", "user", "user", 30, "An older turn"),
            ("mine", "user", "user", 35, "Check `pbpstats` and **DARKO** for $NVDA.\n\n[Product workstreams: sibling Leads]"),
            ("mine", "assistant", "agent", 40, "## Update\nOpened [PR #1470](https://github.com/k/n/pull/1470), see "
             "[challenge.py](file:///Users/k/challenge.py#L10).\n```python\nprint('code')\n```\n| a | b |\n|---|---|\n"
             "- `shot_clock` for Oluwaseun Adeyemi, task 0ad3c620-ca23-48cd-82c5-8b82d7392feb"),
            ("mine", "user", "agent", 45, "[T3 Code: the agent in another thread sent this] Not the owner's words"),
            ("mine", "user", "user", 50, "Yeah, go ahead."))
        before = read_bytes(path)
        self.assertEqual(t3_snippet(path), "nba_darko — Shot Clock Research | User: Check pbpstats and DARKO for $NVDA. | "
                         "Assistant: Update Opened PR #1470, see challenge.py. a b shot_clock for Oluwaseun Adeyemi, task | "
                         "User: Yeah, go ahead.")
        self.assertEqual(read_bytes(path), before)
        # An agent at work: the owner's newest message stays beside its two newest updates, and the long ones share the room.
        self.t3_messages(path, *(("mine", "assistant", "agent", 51 + i, f"Step{i} " + "ShotClockParser " * 120) for i in range(4)))
        snippet = t3_snippet(path)
        self.assertEqual(re.findall(r"User: Yeah, go ahead\.|Step\d", snippet), ["User: Yeah, go ahead.", "Step2", "Step3"])
        self.assertTrue(CONTEXT_T3_SNIPPET_CHARS - 40 < len(snippet) <= CONTEXT_T3_SNIPPET_CHARS, len(snippet))
        with contextlib.closing(sqlite3.connect(path, isolation_level=None)) as db:  # a writer holds it: no wait past 250 ms
            db.execute("BEGIN EXCLUSIVE")
            started = time.monotonic()
            self.assertEqual(t3_snippet(path), "")
            self.assertLess(time.monotonic() - started, 2.0)
            db.execute("ROLLBACK")

    def test_context_domain_phrases(self):
        texts = ["I built a shot clock parser into pbpstats.", "The shot clock data is in DARKO.",
                 "Look at the shot clock. The DARKO numbers in pbpstats are odd.", "Is pbpstats down?", "DARKO again",
                 "Shot Clock Clock.", "Shut clockwork.", "Did you call mom?"]
        english = {"built", "shot", "clock", "parser", "data", "number", "look", "odd", "call"}
        self.assertEqual(domain_phrases(texts, (), english), ["shot clock", "pbpstats", "DARKO"])
        # Not what the prompt has already: a term, a word of one, or one spelled apart.
        self.assertEqual(domain_phrases(texts, ["Siobhan", "darko", "Shot Clock Parser", "PBP stat"], english), [])
        self.assertEqual(domain_phrases(["one shot clock"], (), english), [])  # once may be a mishearing
        many = [f"alpha{c}{d} beta{c}{d}" for c in "abcdefghijklmnopqrstuvwxyz" for d in "xyz"] * 3
        self.assertEqual(len(domain_phrases(many, (), english)), CONTEXT_PHRASES)

        # A word the dictionary has is a name when it mostly has a capital inside a sentence. Fillers, months and an
        # ordinary phrase that came up three times are nothing.
        english |= {"opus", "granite", "ask", "review", "merge", "quiet", "room", "march", "nice"}
        texts = ["Ask Opus to review it in March.", "Then Opus can merge, gonna be nice.", "We gave Opus the quiet room.",
                 "Merge it on granite in March.", "Granite again, gonna review.", "The granite, gonna merge in March.",
                 "A quiet room.", "In a quiet room."]
        self.assertEqual(domain_phrases(texts, (), english), ["Opus"])
        self.assertEqual(domain_phrases(texts + ["That quiet room."], (), english), ["quiet room", "Opus"])

    def test_context_auto_domain_terms(self):
        english = {"built", "check", "update", "data", "shot", "clock", "parser", "totally", "understand", "proof", "ship",
                   "explain", "review", "today", "tomorrow", "room", "quiet", "number", "manual", "singleton", "scraper"}
        records = [("Check the collats proof and real gm scraper.", "Check the Collatz proof and RealGM scraper."),
                   ("Update collats numbers on real gm.", "Update Collatz numbers on RealGM."),
                   ("Ship the shockwalk parser for PvP stats.", "Ship the shot clock parser for pbpstats."),
                   ("Check the shockwalk parser on PvP stats.", "Check the shot clock parser on pbpstats."),
                   ("Explain the review today. SingletonXyz.",) * 2,
                   ("Explain ManualTerm tomorrow. Thirty nine seconds.",) * 2,
                   ("Explain ManualTerm today. Thirty nine seconds.",) * 2,
                   ("I totally understand in a quiet room.",) * 2, ("I totally understand in a quiet room.",) * 2, (None, None)]
        # Heard right every time, an ordinary phrase says nothing; heard wrong twice, "shot clock parser" does.
        self.assertEqual(auto_domain_terms(records, ["manualterm"], english), ["shot clock parser", "pbpstats", "Collatz", "RealGM"])
        # A dictionary term isn't learned again, whole, in part or spelled apart.
        self.assertEqual(auto_domain_terms([("PVP stats", "See the PBP Stats.")] * 3, ["pbpstats"], english), [])
        self.assertNotIn("Check", auto_domain_terms(records * 3, (), english))  # a sentence's first word isn't a name
        many = [(None, f"ZetaTerm{i}") for i in range(90)] * 2
        self.assertEqual(len(auto_domain_terms(many, (), english)), CONTEXT_AUTO_TERMS)

    def test_context_auto_terms_heard_once_or_opening_a_clause(self):
        english = {"astra", "best", "brier", "call", "contract", "data", "disagree", "evaluated", "events", "ask", "lean", "lemon", "lemma", "evaluate", "grinding", "side", "prove",
                   "main", "market", "proof", "result", "saul", "score", "sol", "source", "thought", "verify", "check", "wiki"}
        def terms(records, messages=()):
            return auto_domain_terms(records, (), english, extra_texts=messages)
        # A name that only ever opens its clause when it's said has its capital from what the owner typed.
        sol = [("Saul thought this", "Astra disagrees, Sol thought this."), ("Sol, check", "Sol, check the proof.")]
        self.assertNotIn("Sol", terms(sol))
        self.assertEqual(terms(sol, ["Ask the main Sol thread", "check with Sol"])[0], "Sol")
        # Said once, it takes a mishearing that sounds like it, or the owner having typed it.
        self.assertEqual(terms([("contract data is spot track", "Contract data is Spotrac.")]), ["Spotrac"])
        self.assertEqual(terms([("evaluated using briar score", "Evaluated using Brier score.")]), ["Brier"])
        self.assertEqual(terms([("the market", "The Zorblatt market.")]), [])
        self.assertEqual(terms([("the market", "The Zorblatt market.")], ["Zorblatt events"]), ["Zorblatt"])
        # So does an ordinary word they don't otherwise use (including repeated sound-alike corrections); one they type,
        # or another form of what was heard, doesn't.
        self.assertEqual(terms([("grinding on side lemons", "Grinding on side lemmas.")]), ["lemmas"])
        self.assertEqual(terms([("check the lemons", "Check the lemmas."), ("prove those lemons", "Prove those lemmas.")]), ["lemmas"])
        self.assertEqual(terms([("grinding on side lemons", "Grinding on side lemmas.")], ["Prove the lemmas"]), [])
        self.assertEqual(terms([("the evaluated data", "The evaluate data.")]), [])
        # Non-adjacent or reversed words never fabricate a sound-alike bigram ("track ... spot" != "Spotrac").
        self.assertEqual(terms([("track the best spot", "Use Spotrac.")]), [])
        # Spoken email spans are excluded so standalone handle fragments aren't added beside the full address.
        self.assertEqual(
            auto_domain_terms([("use kmedvinovsky at gmail dot com", "Use Kmedvedovsky at Gmail dot com.")],
                              (), english, seed_emails=["kmedvedovsky@gmail.com"]),
            ["kmedvedovsky@gmail.com"],
        )
        self.assertEqual(auto_domain_terms([("on the after word", "On the Afterworld.")], ["Afterword"], english), [])
        self.assertEqual(auto_domain_terms([("on spot track", "On Spotrac.")], ["SSH", "PyTorch"], english), ["Spotrac"])
        # A word the speaker broke off is none.
        self.assertEqual(terms([("the forek we", "The forec- we check."), ("the four", "The forec- check.")]), [])
        # "Lean verify" is a name, "lean on it" isn't.
        lean = [("trying to lean verify", "Trying to Lean verify."), ("be lean verified", "May be Lean verified.")]
        self.assertEqual(terms(lean + [("we lean on data", "We lean on data.")] * 3), ["Lean verify"])
        self.assertEqual(terms(lean + [("we lean on data", "We lean on data.")] * 3 + [("to lean verify", "To lean verify.")]), [])

    def test_context_auto_records(self):
        now = round(time.time())  # listen_record checks the window against the wall clock
        for n, text in ((11, "check collats"), (12, "typed as heard"), (13, "undone text"), (14, "long gone")):
            self.dictation(n, now - (40 if n == 14 else n - 10) * DAY, extra={"rawText": text, "insertedText": text})
        self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(13), "capturedAt": now - 3 * DAY,
                                    "observedAt": now - 3 * DAY + 5, "outcome": "undone"}, now - 3 * DAY)
        self.pull(now=now)
        listen_record(self.vault, uid(11), "codex:gpt-6.3-astra",
                      json.dumps({"transcript": "Check [sigh] Collatz.", "defects": []}), now=now)
        records = vault_auto_records(self.vault, now, kept_dictations(self.vault, now), exclude_eval=False)
        self.assertEqual([(heard, said and " ".join(said.split())) for heard, said in records], [
            ("check collats", "Check Collatz."), ("typed as heard", "typed as heard"), ("undone text", None)])

    def test_context_counts_no_word_that_only_cleanup_wrote(self):
        # The lists are in cleanup's prompt. What it wrote from them, for dictations nobody has listened to, must not
        # keep them there; a blind listen and the owner's own edit do count, over what was typed.
        now = round(time.time())
        for n in range(1, 5):
            self.dictation(n, now - n * DAY, extra={"rawText": "ask about the cold lattice proof",
                                                    "insertedText": "Ask about the Collatz proof"})
        for n, final in ((5, None), (6, "Ask the Zorblatt parser"), (7, "Try the Zorblatt parser")):
            self.dictation(n, now - n * DAY, extra={"rawText": "ask the sore blood parser", "insertedText": "Ask the sore blood parser"})
            if final:
                self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n), "capturedAt": now - n * DAY,
                                            "observedAt": now - n * DAY + 5, "outcome": "edited", "finalText": final}, now - n * DAY)
        self.pull(now=now)
        listen_record(self.vault, uid(5), "codex:gpt-6.3-astra",
                      json.dumps({"transcript": "Ask the Zorblatt parser.", "defects": []}), now=now)
        context = HubContext(self.vault, now, t3_database=None, vocabulary=None, words="", exclude_eval=False)
        context.refresh_phrases()
        self.assertEqual((context.phrases, context.auto_terms), ([], ["Zorblatt parser"]))

    def test_context_auto_seeds_emails_t3_terms_learned_words_and_kept_unchanged_repairs(self):
        # 1. Email tokenization preserves complete email addresses, strips URI credentials, and never splits into "gmail com".
        self.assertEqual(extract_emails("Use Kmedvedovsky@gmail.com, postgres://user:sampleword@db.example.com, noreply@github.com, or bibigon@gmail.com."),
                         ["kmedvedovsky@gmail.com", "bibigon@gmail.com"])
        self.assertEqual(term_clauses("Use kmedvedovsky@gmail.com path"), [["Use", "path"]])

        # 2. T3 settings.json (displayName only, ignoring secrets) + ~/.gitconfig user.email.
        settings_path = os.path.join(self.tmp.name, "t3-settings.json")
        write_json(settings_path, {
            "providerInstances": {
                "claudeAgent": {"displayName": "Direct Claude (kmedvedovsky@gmail.com)", "config": {"apiKey": "secret@leak.example"}},
                "bg": {"displayName": "bibigon@gmail.com"},
            }
        })
        self.assertEqual(t3_settings_emails(settings_path), ["bibigon@gmail.com", "kmedvedovsky@gmail.com"])

        gitconfig_path = os.path.join(self.tmp.name, "gitconfig")
        with open(gitconfig_path, "w") as f:
            f.write("[core]\n\teditor = vim\n[user]\n\tname = Owner\n\temail = owner@example.com\n[alias]\n\tco = checkout\n")
        self.assertEqual(gitconfig_emails(gitconfig_path), ["owner@example.com"])

        # 3. Pulled Duo keyboard.learnedWords plist extraction ignores every other plist key.
        plist_bytes = plistlib.dumps({
            "keyboard.learnedWords": json.dumps(["xhigh", "thenautocror", "power", "rapm"]).encode("utf-8"),
            "unrelated.secret": "never-read",
        })
        self.assertEqual(extract_learned_words(plist_bytes), ["xhigh", "thenautocror", "power", "rapm"])

        # 4. Kept unchanged cleanup repairs (outcome == "unchanged") survive what_was_said so xhigh is learned,
        # while unconfirmed outcomes (outcome == None) cannot invent email subaddress tags like jsmith+2@gmail.com.
        now = round(time.time())
        for n, raw in ((1, "Record Opus 5.6 X High as default."), (2, "Use Opus 5.6 XI going forward.")):
            self.dictation(n, now - n * DAY, extra={"rawText": raw, "insertedText": "Use Opus 5.6 xhigh."})
            self.put("outcomes.jsonl", {"schema": "afterword.training.outcome", "v": 1, "id": uid(n), "capturedAt": now - n * DAY,
                                        "observedAt": now - n * DAY + 5, "outcome": "unchanged"}, now - n * DAY)
        for n in (3, 4):
            self.dictation(n, now - n * DAY, extra={"rawText": "jsmith at gmail dot com",
                                                    "insertedText": "jsmith+2@gmail.com"})
        self.pull(now=now)
        write_json(self.vault.p("devices", DEV, LEARNED_WORDS_FILE),
                   {"schema": "afterword.training.learnedWords", "v": 1, "words": ["xhigh", "thenautocror", "power", "rapm"]})

        # 5. T3 statev2.sqlite owner messages contribute recurring non-English terms, mid-sentence capitalized proper
        # nouns ("Fable" even when "fable" is in the dictionary), and emails, while skipping heading-initial English words.
        t3_path = self.t3_database(("orchestration_v2_projection_threads", "payload_json",
                                    [("t1", "p1", "Afterword", "2026-12-27T15:00:00Z", None, None, "{}")]))
        self.t3_messages(
            t3_path,
            ("t1", "user", "user", 10, "## Review\nAsk Fable 5.2 xhigh with rapm metrics."),
            ("t1", "user", "user", 20, "## Review\nRun Fable 5.2 xhigh on team@example.com."),
            ("t1", "user", "user", 30, "## Review\nCheck Fable xhigh and team@example.com again."),
            ("t1", "user", "agent", 40, "AgentSpamToken AgentSpamToken AgentSpamToken"),
        )
        words_path = os.path.join(self.tmp.name, "words")
        with open(words_path, "w") as f:
            f.write("\n".join(["use", "ask", "run", "check", "with", "again", "default", "power", "record", "going", "forward", "metrics", "review", "fable"]) + "\n")

        context = HubContext(self.vault, now, t3_database=t3_path, vocabulary=None, words=words_path,
                             t3_settings=settings_path, git_config=gitconfig_path, exclude_eval=False)
        context.refresh_phrases()
        terms = context.auto_terms
        # Pinned seed emails come first, followed by repeated T3 emails and kept/T3/corroborated terms.
        self.assertEqual(terms[:4], ["bibigon@gmail.com", "kmedvedovsky@gmail.com", "owner@example.com", "team@example.com"])
        self.assertIn("xhigh", terms)
        self.assertIn("rapm", terms)
        self.assertIn("Fable", terms)
        # Ordinary English words, heading-initial words, unconfirmed email tags, long typos, and agent tokens are excluded.
        self.assertNotIn("power", terms)
        self.assertNotIn("Review", terms)
        self.assertNotIn("jsmith+2@gmail.com", terms)
        self.assertNotIn("thenautocror", terms)
        self.assertNotIn("AgentSpamToken", terms)

        # 6. Deleting learnedWords on the phone clears devices/<id>/learned-words.json; generation bumps purge it too.
        class FakePlistDev:
            group = "group.com.kmedved.afterword"
            def __init__(self, payload): self.payload = payload
            def copy_file_from(self, rel, dest):
                with open(dest, "wb") as fh: fh.write(self.payload)
                return True
        dev_dir = self.vault.p("devices", DEV)
        self.assertTrue(os.path.exists(os.path.join(dev_dir, LEARNED_WORDS_FILE)))
        pull_learned_words(FakePlistDev(plistlib.dumps({})), dev_dir)
        self.assertFalse(os.path.exists(os.path.join(dev_dir, LEARNED_WORDS_FILE)))
        write_json(os.path.join(dev_dir, LEARNED_WORDS_FILE), {"schema": "afterword.training.learnedWords", "v": 1, "words": ["xhigh"]})
        purge_device(self.vault, dev_dir, DEV, 2, [{"all": True, "at": now}], now)
        self.assertFalse(os.path.exists(os.path.join(dev_dir, LEARNED_WORDS_FILE)))

    def test_context_over_http(self):
        phone, mac = mint_token(self.vault, DEV, NOW), mint_token(self.vault, uid(9), NOW)
        for i in range(4):
            text = "Look, the Shot Clock parser works. Press the microphone button."
            self.dictation(i + 1, NOW - DAY * (i + 1), extra={"rawText": text, "insertedText": text})
        self.dictation(7, NOW - DAY, extra={"insertedText": "Wrong clock data. Wrong clock data. Wrong clock data."})
        self.pull()
        vocabulary = os.path.join(self.tmp.name, "vocabulary.json")
        write_json(vocabulary, {"terms": ["Siobhan"], "replacements": []})
        path = self.t3_database(("orchestration_v2_projection_threads", "payload_json",
                                 [("a", "p1", "Shot Clock Research", "2026-12-26T15:00:00Z", None, None, "{}")]))
        self.t3_messages(path, ("a", "user", "user", 0, "Check pbpstats shot clock"))
        context = HubContext(self.vault, NOW, t3_database=path, vocabulary=vocabulary, words="", exclude_eval=False)
        context.refresh_phrases()
        port = self.hub_server(context=context)

        self.assertEqual(self.call(port, "GET", "/v1/context")[0], 401)
        self.assertEqual(self.call(port, "POST", "/v1/context", b'{"text":"no"}')[0], 401)
        self.assertEqual(self.call(port, "PUT", "/v1/context", b"{}", token=phone)[0], 405)
        self.assertEqual(self.call(port, "GET", "/v1/context", token=phone), (200, {
            "ok": True, "recentDictations": [], "domainPhrases": ["microphone button"],
            "activeT3": [{"project": "nba_darko", "title": "Shot Clock Research", "updatedAt": "2026-12-26T15:00:00Z"}],
            "activeT3Snippet": "nba_darko — Shot Clock Research | User: Check pbpstats shot clock",
            "autoDomainTerms": ["Shot Clock parser"]}))

        def post(text, token):
            return self.call(port, "POST", "/v1/context", json.dumps({"text": text}).encode(), token=token)

        def recent():
            return [r["text"] for r in self.call(port, "GET", "/v1/context", token=mac)[1]["recentDictations"]]
        self.assertEqual(post("On the\n phone", phone), (200, {"ok": True}))
        for bad in (b"", b"[]", b"{}", b'{"text":7}', b'{"text":"a","dictationId":7}', b"\xff"):
            self.assertEqual(self.call(port, "POST", "/v1/context", bad, token=phone)[0], 400, bad)
        self.assertEqual(self.call(port, "POST", "/v1/context", b" " * (CONTEXT_BODY_MAX + 1), token=phone)[0], 413)
        context.fixed_now = NOW + 100
        context.record(DEV, "shockwalk", "transcribe")  # what the hub heard, then the phone's finished text for it
        context.record(uid(9), "On the Mac", "dictation")
        self.assertEqual(recent(), ["On the phone", "shockwalk", "On the Mac"])
        post("Shot clock.", phone)
        self.assertEqual(recent(), ["On the phone", "On the Mac", "Shot clock."])
        post("y" * 900, phone)
        self.assertEqual(recent()[-1], "y" * CONTEXT_TEXT_CHARS)
        context.fixed_now = NOW + 301  # five minutes after the first
        self.assertEqual(recent(), ["On the Mac", "Shot clock.", "y" * CONTEXT_TEXT_CHARS])
        for i in range(8):
            post(f"Dictation {i}", mac)
        self.assertEqual(recent(), [f"Dictation {i}" for i in range(3, 8)])
        context.fixed_now = NOW + 1000
        self.assertEqual(recent(), [])
        log = self.http_log.getvalue()
        self.assertIn("GET /v1/context 200 ", log)
        for secret in ("Shot", "phone", phone, "nba"):
            self.assertNotIn(secret, log)
        self.assertEqual(self.call(port, "GET", "/v1/ping", token=phone)[1], {"ok": True, "hub": "Test Hub", "deviceID": DEV})

    # held-out days (CBT-167, DEC-121)
    def test_splits_are_fixed_by_name_alone(self):
        names = [f"dictation-day:{utc_day(NOW + n * DAY)}" for n in range(2000)]
        splits = [eval_cluster_split(n) for n in names]
        self.assertEqual(splits, [eval_cluster_split(n) for n in names])
        for name, percent in SPLIT_PERCENT:
            self.assertAlmostEqual(100 * splits.count(name) / len(splits), percent, delta=3)
        self.assertEqual([eval_cluster_split(f"dictation-day:2026-12-{d}") for d in (13, 22, 23, 26, 28)],
                         ["train", "train", "eval", "eval", "train"])  # changing these re-splits the owner's corpus
        self.assertTrue(is_eval_dictation_day(day_start("2026-12-23")) and is_eval_dictation_day(day_start("2026-12-24") - 1))
        self.assertFalse(is_eval_dictation_day(day_start("2026-12-24")))
        self.assertNotEqual(splits, [eval_cluster_split(n, seed=1) for n in names])

    def test_nothing_is_learned_from_a_held_out_day(self):
        now, n = day_start("2026-12-28"), 0
        by_split = {}
        for d in range(1, 20):
            by_split.setdefault(eval_cluster_split(dictation_cluster(now - d * DAY)), []).append(now - d * DAY)
        for split, term in (("eval", "Zorblatt"), ("dev", "Quuxly"), ("train", "Frobnitz")):
            for k in range(4):
                n += 1
                at = by_split[split][k % len(by_split[split])] + n
                self.dictation(n, at, extra={"rawText": f"ask the {term} parser", "insertedText": f"Ask the {term} parser"})
        self.pull(now=now)
        kept = kept_dictations(self.vault, now)
        self.assertEqual(len(kept), 12)

        def learned(**options):
            context = HubContext(self.vault, now, t3_database=None, vocabulary=None, words="", **options)
            context.refresh_phrases()
            return " ".join(context.phrases + context.auto_terms)
        self.assertIn("Quuxly", learned())
        self.assertIn("Frobnitz", learned())
        self.assertNotIn("Zorblatt", learned())
        self.assertIn("Zorblatt", learned(exclude_eval=False))
        # Nor from T3 messages sent that day: many are dictated.
        path = self.t3_database(("orchestration_v2_projection_threads", "payload_json",
                                 [("a", "p1", "Afterword", "2026-12-26T15:00:00Z", None, None, "{}")]))
        self.t3_messages(path, *[("a", "user", "user", minute, "ask the Wibblex parser") for minute in range(4)])  # 2026-12-26
        self.assertTrue(is_eval_dictation_day(day_start("2026-12-26")))
        for exclude_eval in (True, False):
            context = HubContext(self.vault, now, t3_database=path, vocabulary=None, words="", exclude_eval=exclude_eval)
            context.refresh_phrases()
            self.assertEqual("Wibblex" in " ".join(context.auto_terms), not exclude_eval)
        said = [text for _, text in vault_auto_records(self.vault, now, kept)]
        self.assertEqual((len(said), any("Zorblatt" in text for text in said)), (8, False))

    # the permanent archive (CBT-166, DEC-122)
    def corpus(self, *parts):
        return os.path.join(self.tmp.name, CORPUS_DIR, *parts)

    def archived(self):
        return sorted(rid for _, rid in archived_dictations(self.corpus()))

    def corpus_text(self):
        return "".join(read_bytes(os.path.join(folder, name)).decode("utf-8", "replace")
                       for folder, _, names in os.walk(self.corpus()) for name in names if not name.endswith(".wav"))

    def test_the_archive_is_off_by_default(self):
        self.vault_dictation(1, NOW - DAY)
        sweep(self.vault, now=NOW)
        sweep(self.vault, now=NOW + 30 * DAY)
        self.assertEqual((self.ids(), os.path.exists(self.corpus())), ([], False))

    def test_permanent_archives_before_expiry_and_flips_back(self):
        out = io.StringIO()
        old = self.vault_dictation(1, NOW - 40 * DAY, "edited", "What I meant", raw="SECRET ENGINE WORDS")  # past the window
        new = self.vault_dictation(2, NOW - DAY, "unchanged", raw="SECRET ENGINE WORDS")
        derived = ensure_dir(self.vault.p("devices", DEV, utc_day(NOW - DAY)), "derived")
        self.settings(retentionDays=21, localDeviceID=uid(9), purgeBefore=None)
        set_archive_policy(self.vault, True, now=NOW)
        self.assertEqual(read_json(self.vault.p("settings.json"))["localDeviceID"], uid(9))
        sweep(self.vault, now=NOW)
        self.assertEqual((self.ids(), self.archived()), ([new], [old, new]))
        folder = self.corpus(ARCHIVE_DIR, DEV, utc_day(NOW - 40 * DAY))
        record = read_json(os.path.join(folder, f"{old}.json"))
        self.assertEqual((record["outcome"]["outcome"], record["outcome"]["finalText"]), ("edited", "What I meant"))
        self.assertEqual((record["capture"]["source"], record["capturedAt"]), ("ios-keyboard", NOW - 40 * DAY))
        self.assertEqual(record["audioSHA256"], file_sha256(os.path.join(folder, f"{old}.wav")))
        self.assertNotIn("SECRET", self.corpus_text())  # never what an engine or cleanup wrote
        # What was heard, or an outcome, that comes later updates the copy.
        write_json(os.path.join(derived, f"{new}.{LISTEN_SUFFIX}"),
                   {"generation": 1, "listener": "codex:gpt-6.3-astra", "transcript": "heard it", "defects": []})
        sweep(self.vault, now=NOW)
        copy = os.path.join(self.corpus(ARCHIVE_DIR, DEV, utc_day(NOW - DAY)), f"{new}.json")
        self.assertEqual(read_json(copy)["listen"]["transcript"], "heard it")
        stamp = os.stat(copy).st_mtime_ns
        sweep(self.vault, now=NOW)
        self.assertEqual(os.stat(copy).st_mtime_ns, stamp, "nothing new, nothing written")
        # The Mac app rewrites settings.json with only the keys it knows.
        self.settings(retentionDays=21, localDeviceID=uid(9))
        self.assertTrue(archive_settings(self.vault)[0])
        archive_status(self.vault, out)
        self.assertIn("kept permanently", out.getvalue())
        set_archive_policy(self.vault, False, now=NOW)
        late = self.vault_dictation(3, NOW - 60)
        sweep(self.vault, now=NOW + 30 * DAY)
        self.assertEqual((self.ids(), self.archived()), ([], [old, new]))
        self.assertNotIn(late, self.archived())
        archive_status(self.vault, out)
        self.assertIn("for 21 days (rolling)", out.getvalue())
        # An edit of settings.json by hand counts, and outlives the app's next rewrite.
        self.settings(archiveDictationsPermanently=True)
        sweep(self.vault, now=NOW)
        self.settings()
        self.assertTrue(archive_settings(self.vault)[0])
        with self.assertRaises(PullError):
            set_archive_policy(self.vault, True, self.vault.p("devices"))

    def test_what_could_not_be_archived_does_not_expire(self):
        rid = self.vault_dictation(1, NOW - 40 * DAY)
        set_archive_policy(self.vault, True, now=NOW)
        os.makedirs(self.corpus())
        open(self.corpus(ARCHIVE_DIR), "w").close()  # something in the way
        with contextlib.redirect_stderr(io.StringIO()) as err:
            sweep(self.vault, now=NOW)
        self.assertIn("stays here", err.getvalue())
        self.assertEqual((self.ids(), self.archived()), ([rid], []))
        os.unlink(self.corpus(ARCHIVE_DIR))
        sweep(self.vault, now=NOW)
        self.assertEqual((self.ids(), self.archived()), ([], [rid]))

    def corpus_clips(self, *rids):
        """Clips and labels as bench_vault.py makes them, in the corpus and its pilot."""
        clips = [{"id": f"d{rid[-3:]}", "source_kind": "dictation", "source_id": rid} for rid in rids]
        clips.append({"id": "xrec", "source_kind": "recording", "source_id": "rec"})
        for root in (self.corpus(), self.corpus(CORPUS_PILOT)):
            for clip in clips:
                for path in (f"audio/{clip['id']}.wav", f"labels/step1/{clip['id']}.json", f"labels/step2/{clip['id']}.json",
                             f"labels/superseded/step1/{clip['id']}.0123.json", "corpus.jsonl", "report.md"):
                    os.makedirs(os.path.dirname(os.path.join(root, path)), exist_ok=True)
                    open(os.path.join(root, path), "w").close()
            write_json(os.path.join(root, "manifest.json"), {"clips": clips, "sources": {
                f"{c['source_kind']}:{c['source_id']}": {} for c in clips}})
            os.utime(os.path.join(root, "manifest.json"), (NOW, NOW))

    def corpus_sources(self, root=()):
        files = {name.split(".")[0] for folder in ("audio", "labels") for _, _, names in os.walk(self.corpus(*root, folder))
                 for name in names}
        manifest = read_json(self.corpus(*root, "manifest.json"))
        self.assertEqual({c["id"] for c in manifest["clips"]}, files)
        self.assertEqual({f"{c['source_kind']}:{c['source_id']}" for c in manifest["clips"]}, set(manifest["sources"]))
        return sorted(files)

    def test_forgetting_reaches_the_archive_and_everything_made_from_it(self):
        set_archive_policy(self.vault, True, now=NOW)
        ids = [self.dictation(n, NOW - n * DAY) for n in (1, 2, 3, 4)]
        self.pull()
        self.pull(now=NOW + 25 * DAY)  # out of the window: only the archive has them
        self.assertEqual((self.ids(), self.archived()), ([], ids))
        self.corpus_clips(*ids)
        self.tomb(NOW + 26 * DAY, n=1)  # Forget Last on the phone
        self.pull(now=NOW + 26 * DAY)
        self.assertEqual(self.archived(), ids[1:])
        for root in ((), (CORPUS_PILOT,)):
            self.assertEqual(self.corpus_sources(root), ["d002", "d003", "d004", "xrec"])
        self.assertFalse(os.path.exists(self.corpus("corpus.jsonl")), "the suite quoted it")
        self.assertTrue(forget_dictation(self.vault, ids[1], now=NOW + 26 * DAY))
        self.assertFalse(forget_dictation(self.vault, uid(77), now=NOW + 26 * DAY))
        self.assertEqual((self.archived(), self.corpus_sources()), (ids[2:], ["d003", "d004", "xrec"]))
        self.pull(now=NOW + 26 * DAY)
        self.assertEqual(self.archived(), ids[2:], "and stays forgotten")
        self.device(generation=2)  # Delete Everything on the phone
        self.pull(now=NOW + 27 * DAY)
        self.assertEqual((self.archived(), self.corpus_sources()), ([], ["xrec"]))
        self.assertNotIn("secret", self.corpus_text())

    def test_forgetting_reaches_a_pilot_when_nothing_is_archived(self):
        ids = [self.dictation(n, NOW - n * DAY) for n in (1, 2, 3)]
        self.pull()
        self.corpus_clips(*ids)
        path = self.corpus(CORPUS_PILOT, "manifest.json")
        manifest = read_json(path)
        for n, clip in enumerate(manifest["clips"][:3], 1):
            clip.update(device_id=DEV, generation=1, captured_at=NOW - n * DAY)
        write_json(path, manifest)
        os.utime(path, (NOW, NOW))
        self.tomb(NOW, n=2)
        self.pull(now=NOW + 60)
        self.assertEqual(self.corpus_sources((CORPUS_PILOT,)), ["d001", "d003", "xrec"])
        self.device(generation=2)
        self.pull(now=NOW + 120)
        self.assertEqual(self.corpus_sources((CORPUS_PILOT,)), ["xrec"])

    def test_forgetting_while_bench_vault_runs(self):
        set_archive_policy(self.vault, True, now=NOW)
        rid = self.dictation(1, NOW - DAY)
        self.pull()
        self.corpus_clips(rid)
        with flocked(self.corpus(".lock")):
            forget_dictation(self.vault, rid, now=NOW)
            self.assertEqual(self.archived(), [])
            self.assertFalse(os.path.exists(self.corpus("labels/step1/d001.json")))
            self.assertEqual(len(read_json(self.corpus("manifest.json"))["clips"]), 2, "the running command's to write")
            self.assertEqual(corpus_forgotten(self.corpus()), {rid})
        sweep(self.vault, now=NOW)
        self.assertEqual(self.corpus_sources(), ["xrec"])

    def test_deleting_everything_empties_the_archive_and_a_shorter_window_does_not(self):
        set_archive_policy(self.vault, True, now=NOW)
        a, b = self.vault_dictation(1, NOW - 20 * DAY), self.vault_dictation(2, NOW - DAY)
        sweep(self.vault, now=NOW)
        policy = {"archiveDictationsPermanently": True}
        # Keep For 21 -> 7 days in the Mac app: its purge is the window's new start.
        self.settings(retentionDays=7, purgeBefore=NOW - 7 * DAY, updatedAt=NOW, **policy)
        sweep(self.vault, now=NOW + 60)
        self.assertEqual((self.ids(), self.archived()), ([b], [a, b]))
        self.settings(retentionDays=30, purgeBefore=NOW - 7 * DAY, updatedAt=NOW + 90, **policy)  # and wider again
        sweep(self.vault, now=NOW + 120)
        self.assertEqual(self.archived(), [a, b])
        # Delete Everything in the Mac app: the folders go and the purge is that moment.
        shutil.rmtree(self.vault.p("devices", DEV))
        self.settings(retentionDays=30, purgeBefore=NOW + 200, updatedAt=NOW + 200)
        c = self.vault_dictation(3, NOW + 300)
        sweep(self.vault, now=NOW + 400)
        self.assertEqual(self.archived(), [c])
        self.assertEqual(delete_hub(self.vault, now=NOW + 500), NOW + 500)  # and by this tool, at once
        self.assertEqual((self.archived(), archive_settings(self.vault)[0]), ([], True))

    def test_delete_everything_followed_by_later_settings_edit_still_clears_archive(self):
        set_archive_policy(self.vault, True, now=NOW)
        a = self.vault_dictation(1, NOW - DAY)
        sweep(self.vault, now=NOW)
        self.assertEqual(self.archived(), [a])
        # Delete Everything happens at NOW+200, then owner edits fixtureCap 2 days later before sweep runs.
        shutil.rmtree(self.vault.p("devices", DEV))
        self.settings(retentionDays=21, purgeBefore=NOW + 200, updatedAt=NOW + 2 * DAY + 200, fixtureCap=400)
        sweep(self.vault, now=NOW + 2 * DAY + 300)
        self.assertEqual(self.archived(), [])

    def test_changing_archive_vault_still_cascades_forget_and_delete_to_previous_vault(self):
        first = os.path.join(self.tmp.name, "corpus-first")
        second = os.path.join(self.tmp.name, "corpus-second")
        set_archive_policy(self.vault, True, first, now=NOW)
        a = self.vault_dictation(1, NOW - DAY)
        sweep(self.vault, now=NOW)
        self.assertEqual([rid for _, rid in archived_dictations(first)], [a])
        set_archive_policy(self.vault, True, second, now=NOW + 10)
        self.assertTrue(forget_dictation(self.vault, a, now=NOW + 20))
        self.assertEqual(archived_dictations(first), {})

    def test_listening_is_one_run_at_a_time(self):
        os.makedirs(self.vault.root)
        held = claim_listening(self.vault)
        self.assertIsNone(claim_listening(self.vault))
        self.assertIn("another run", listen_auto(self.vault, codex="codex", now=NOW, out=io.StringIO())["note"])
        os.close(held)
        os.close(claim_listening(self.vault))

    def test_listen_agent_options(self):
        codex = os.path.join(self.tmp.name, "codex")
        with open(codex, "w") as f:
            f.write("#!/bin/sh\n")
        os.chmod(codex, 0o755)
        base = ["listen-auto", "--vault", self.vault.root, "--codex", codex]
        self.assertEqual(listen_agent(self.vault, 3600, codex)["plist"]["ProgramArguments"][3:], base)
        args = parse_args(["install-listen-agent", "--all", "--workers", "4", "--max", "60", "--codex", codex, "--dry-run"])
        buf = io.StringIO()
        install_listen_agent(self.vault, args.interval, args.codex, args.dry_run, buf, args.all, args.workers, args.max)
        plist = plistlib.loads(buf.getvalue().split(".plist:\n", 1)[1].split("\n# would run", 1)[0].encode())
        self.assertEqual(plist["ProgramArguments"][3:], base + ["--all", "--workers", "4", "--max", "60"])
        again = parse_args(plist["ProgramArguments"][3:])
        self.assertEqual((again.workers, again.max, again.all), (4, 60, True))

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

    # over the air (DEC-89 Option 1b)
    def ota_app(self, env="Development", marker=True):
        app = os.path.join(self.tmp.name, "Afterword-iPhone.app")
        shutil.rmtree(app, ignore_errors=True)
        os.makedirs(os.path.join(app, "Frameworks"))
        with open(os.path.join(app, "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.kmedved.afterword", "CFBundleExecutable": "Afterword-iPhone",
                           "CFBundleShortVersionString": "1.0", "CFBundleVersion": "42",
                           "CFBundleSupportedPlatforms": ["iPhoneOS"]}, f)
        with open(os.path.join(app, "Afterword-iPhone"), "wb") as f:
            f.write(b"\xcf\xfa\xed\xfe" + (OWNER_BUILD_MARKER + b"dictation" if marker else b"") + os.urandom(4096))
        os.symlink("Afterword-iPhone", os.path.join(app, "Frameworks", "link"))

        def run(cmd, **kw):
            if cmd[0] == "codesign" and "--verify" in cmd:
                return subprocess.CompletedProcess(cmd, 0, "", "")
            if cmd[0] == "codesign":
                ents = {"com.apple.developer.icloud-container-environment": env} if env else {}
                return subprocess.CompletedProcess(cmd, 0, plistlib.dumps(ents), b"")
            return subprocess.run(cmd, **kw)
        return app, run

    def http_raw(self, port, method, path):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
        try:
            conn.request(method, path)
            r = conn.getresponse()
            return r.status, {k.lower(): v for k, v in r.getheaders()}, r.read()
        finally:
            conn.close()

    def test_ota_capability_urls_on_the_listener(self):
        port = self.hub_server()
        base = f"http://127.0.0.1:{port}"
        app, run = self.ota_app()
        out = io.StringIO()
        url = publish_ota(self.vault, app, base_url=base, run=run, now=NOW, out=out)  # verifies over HTTP too
        self.assertIn(url, out.getvalue())
        token = url.split("/")[-2]
        self.assertGreaterEqual(len(token), 40)
        folder = self.vault.p(OTA_DIR, ota_token_digest(token))
        meta = read_json(os.path.join(folder, OTA_META))
        self.assertEqual((meta["bundleID"], meta["version"], meta["build"], meta["expiresAt"]),
                         ("com.kmedved.afterword", "1.0", "42", NOW + 3600))
        self.assertNotIn(token, json.dumps(meta))  # only its hash is kept
        self.assertEqual((stat.S_IMODE(os.stat(folder).st_mode), stat.S_IMODE(os.stat(self.vault.p(OTA_DIR)).st_mode)),
                         (0o700, 0o700))
        status, h, page = self.http_raw(port, "GET", f"/ota/{token}/")
        self.assertEqual((status, h["content-type"], h["cache-control"]), (200, "text/html; charset=utf-8", "no-store"))
        manifest_url = f"{base}/ota/{token}/manifest.plist"
        self.assertIn(b"itms-services://?action=download-manifest&amp;url=" +
                      urllib.parse.quote(manifest_url, safe="").encode(), page)
        self.assertIn(b"Don't delete it first", page)
        self.assertEqual(self.http_raw(port, "GET", f"/ota/{token}/index.html")[2], page)
        status, h, body = self.http_raw(port, "GET", f"/ota/{token}/manifest.plist")
        item = plistlib.loads(body)["items"][0]
        self.assertEqual((status, item["metadata"]["bundle-identifier"], item["assets"][0]["url"]),
                         (200, "com.kmedved.afterword", f"{base}/ota/{token}/{meta['ipa']}"))
        status, h, body = self.http_raw(port, "HEAD", f"/ota/{token}/{meta['ipa']}")
        self.assertEqual((status, h["content-length"], body), (200, str(meta["bytes"]), b""))
        status, h, body = self.http_raw(port, "GET", f"/ota/{token}/{meta['ipa']}")
        self.assertEqual((status, h["content-type"], hashlib.sha256(body).hexdigest()),
                         (200, "application/octet-stream", meta["sha256"]))
        with zipfile_open(body) as z:
            names = z.namelist()
            self.assertIn("Payload/Afterword-iPhone.app/Info.plist", names)
            self.assertIn("Payload/Afterword-iPhone.app/Afterword-iPhone", names)
        # Anything else under /ota is a plain 404: another token, a traversal, the meta file, another .ipa.
        for path in (f"/ota/{secrets.token_urlsafe(32)}/", f"/ota/{token}/meta.json", f"/ota/{token}/../meta.json",
                     f"/ota/{token}/%2e%2e/meta.json", f"/ota/{token}/Afterword-000000000000.ipa", f"/ota/{token}",
                     f"/ota/{token[:-1]}/", "/ota/../hub/tokens.json", f"/ota/{token}//manifest.plist"):
            status, h, body = self.http_raw(port, "GET", path)
            self.assertEqual((status, body), (404, b"not found\n"), path)
        self.assertEqual(self.http_raw(port, "HEAD", f"/ota/{token}/meta.json")[::2], (404, b""))
        self.assertEqual(self.http_raw(port, "POST", f"/ota/{token}/")[0], 405)
        # The bearer-token routes are as they were.
        self.assertEqual(self.call(port, "GET", "/v1/ping"), (401, {"ok": False, "error": "not authorized"}))
        self.assertEqual(self.http_raw(port, "HEAD", "/v1/ping")[0], 501)
        self.assertEqual(self.call(port, "GET", f"/v1/ping/{token}")[0], 404)
        self.assertNotIn(token, self.http_log.getvalue())
        self.assertIn(" GET /ota/ipa 200 ", self.http_log.getvalue())
        # A new publish replaces it: the old link is gone at once.
        newer = publish_ota(self.vault, app, base_url=base, run=run, now=NOW, out=io.StringIO(), verify=False)
        self.assertEqual(self.http_raw(port, "GET", f"/ota/{token}/")[0], 404)
        self.assertFalse(os.path.exists(folder))
        self.assertEqual(self.http_raw(port, "GET", f"/ota/{newer.split('/')[-2]}/")[0], 200)
        # Expired: refused and deleted at the first request (the server's clock is NOW).
        stale = publish_ota(self.vault, app, ttl_minutes=1, base_url=base, run=run, now=NOW - 61, out=io.StringIO(),
                            verify=False)
        self.assertEqual(self.http_raw(port, "GET", f"/ota/{stale.split('/')[-2]}/manifest.plist")[0], 404)
        self.assertEqual(os.listdir(self.vault.p(OTA_DIR)), [])

    def test_publish_ota_refuses_what_must_not_reach_the_phone(self):
        for env, marker, why in (("Production", True, "CloudKit environment is Production"),
                                 (None, True, "CloudKit environment is unset"),
                                 ("Development", False, "not a personal build")):
            app, run = self.ota_app(env, marker)
            with self.assertRaises(PullError) as e:
                publish_ota(self.vault, app, base_url="https://hub.tail.ts.net:10000", run=run, now=NOW, verify=False)
            self.assertIn(why, str(e.exception))
        app, run = self.ota_app()

        def unsigned(cmd, **kw):
            if cmd[:2] == ["codesign", "--verify"]:
                return subprocess.CompletedProcess(cmd, 1, "", "code object is not signed at all")
            return run(cmd, **kw)
        with self.assertRaises(PullError) as e:
            publish_ota(self.vault, app, base_url="https://hub.tail.ts.net:10000", run=unsigned, now=NOW, verify=False)
        self.assertIn("codesign --verify --deep --strict failed", str(e.exception))
        for bad in (dict(ttl_minutes=0), dict(ttl_minutes=OTA_MAX_TTL_MINUTES + 1),
                    dict(base_url="http://hub.tail.ts.net:10000"), dict(base_url="https://hub.tail.ts.net:10000/x")):
            with self.assertRaises(PullError):
                publish_ota(self.vault, app, **dict(dict(base_url="https://hub.tail.ts.net:10000"), **bad), run=run,
                            now=NOW, verify=False)
        with self.assertRaises(PullError):  # no base URL and no hub/http.json
            publish_ota(self.vault, app, run=run, now=NOW, verify=False)
        self.assertEqual([n for n in os.listdir(self.vault.p(OTA_DIR)) if not n.startswith(".")]
                         if os.path.isdir(self.vault.p(OTA_DIR)) else [], [])

    # cloud cleanup refused
    def test_cleanup_refusals_alert_once_per_run_and_again_after_it_worked(self):
        refused = {"cleanupStatus": "failed", "cleanupReason": "http_402", "cleanupEngine": "claude-sonnet-5-5",
                   "cleanupTier": "anthropicCloud"}
        self.dictation(1, NOW - 9000, extra={"cleanupStatus": "applied", "cleanupEngine": "claude-sonnet-5-5"})
        self.dictation(2, NOW - 3000, extra=refused)
        self.dictation(3, NOW - 2900, extra=dict(refused, cleanupReason="http_400"))  # not a key or credit problem
        self.dictation(4, NOW - 2800, extra=refused)
        self.pull()
        self.assertEqual(self.notified, [])  # 2 refusals: not yet
        self.dictation(5, NOW - 2700, extra=refused)
        self.pull()
        self.assertEqual(len(self.notified), 1)
        self.assertIn("cloud cleanup (Anthropic) was refused with HTTP 402 on 3 of 4 dictations since", self.notified[0])
        self.assertIn("Fix: add credits to the Anthropic account, or switch the cleanup provider in Afterword › "
                      "Settings › Keyboard › Cleanup on the iPhone.", self.notified[0])
        self.dictation(6, NOW - 2600, extra=refused)  # the same run: no second alert
        self.pull()
        self.assertEqual(len(self.notified), 1)
        self.dictation(7, NOW - 2000, extra={"cleanupStatus": "applied", "cleanupEngine": "claude-sonnet-5-5"})
        for n in (8, 9):  # it worked, then a new run (a structured status, as CBT-108 will send)
            self.dictation(n, NOW - 1900 + n, extra={"cleanupStatus": "failed", "cleanupHTTPStatus": 401,
                                                     "cleanupEngine": "gemini-3.5-flash-lite"})
        self.pull()
        self.assertEqual(len(self.notified), 1)
        self.dictation(10, NOW - 1800, extra={"cleanupStatus": "failed", "cleanupError": "HTTP 403 Forbidden",
                                              "cleanupEngine": "gemini-3.5-flash-lite"})
        self.pull()
        self.assertEqual(len(self.notified), 2)
        self.assertIn("cloud cleanup (Google Gemini) was refused with HTTP 401/403 on 3 of 3 dictations",
                      self.notified[1])
        self.assertIn("Fix: update the Google Gemini API key, or switch the cleanup provider, in", self.notified[1])
        log = read_bytes(self.vault.p(ALERTS))
        self.assertEqual([o["kind"] for _, o, _ in jsonl(log)], ["cleanup", "cleanup"])
        self.assertNotIn(b"secret", log)
        self.assertEqual(check_alerts(self.vault, now=NOW, dry_run=True), [])

    def test_cleanup_refusals_from_the_keyboard_log_count_once(self):
        def line(at, cleanup, reason=None):
            stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))  # as the keyboard writes it
            return (f"{stamp} [INFO] dictation: engine=cohere-nano result=text audio=3.1s cleanup={cleanup} "
                    f"cleanupEngine=claude-sonnet-5-5 cleanupMs=452" + (f" cleanupReason={reason}" if reason else "")
                    + " field=kb=0,ret=0 stop=page\n")
        os.makedirs(self.vault.root, exist_ok=True)
        folder = ensure_dir(self.vault.root, DIAGNOSTICS_DIR, DEV)
        with open(os.path.join(folder, "keyboard.log"), "w") as f:
            f.write(line(NOW - 5000, "applied") + "2025-12-12T15:00:00Z [INFO] typing model: loaded\n")
            for at in (NOW - 600, NOW - 500):
                f.write(line(at, "failed", "http_402"))
        self.assertEqual(check_alerts(self.vault, now=NOW, dry_run=True), [])  # 2 in the log alone: not yet
        self.dictation(1, NOW - 498, extra={"cleanupStatus": "failed", "cleanupReason": "http_402",
                                            "cleanupEngine": "claude-sonnet-5-5"})  # the log's second one, kept
        self.pull()
        self.assertEqual(self.notified, [])  # still 2 dictations, not 3
        with open(os.path.join(folder, "keyboard.log"), "a") as f:
            f.write(line(NOW - 100, "failed", "http_402"))
        alerts = check_alerts(self.vault, now=NOW, dry_run=True)
        self.assertEqual([(a["kind"], a["count"], a["of"]) for a in alerts], [("cleanup", 3, 3)])

    # dead pull channel & live-vs-hub truncation (DEC-141)
    def test_pull_failures_alert_once_per_outage_and_rearm_after_success(self):
        ch = "00008160-000221483A980036"
        # Works even before devices/ exists: 9 failures over 8 h (normal away streak) don't alert.
        os.makedirs(self.vault.root, exist_ok=True)
        def write_pulls(rows):
            append_lines(self.vault.p("pulls.jsonl"), [dump_line(r) for r in rows])
        fail = lambda at, err="devicectl copy from failed: device locked": {
            "at": at, "ok": False, "device": ch, "deviceID": None, "error": err}
        ok = lambda at, device=ch: {
            "at": at, "ok": True, "device": device, "deviceID": DEV, "error": None}
        write_pulls([fail(NOW - (30 - i) * 3600) for i in range(9)])
        self.assertEqual(check_alerts(self.vault, now=NOW, dry_run=True), [])
        # Reach 12+ consecutive failures spanning >= 24 h: alerts once.
        write_pulls([fail(NOW - (21 - i) * 3600) for i in range(18)])
        alerts = check_alerts(self.vault, now=NOW)
        self.assertEqual([(a["kind"], a["deviceID"], a["count"]) for a in alerts], [("pull", ch, 27)])
        self.assertIn("27 consecutive pulls failed over 26 h", alerts[0]["message"])
        self.assertIn("no other channel has synced in the last 24 h", alerts[0]["message"])
        # Additional failures (including past the 21-day dictation retention window & Delete Everything) do not re-alert.
        write_pulls([fail(NOW + 3600)])
        self.assertEqual(check_alerts(self.vault, now=NOW + 3600), [])
        later_outage = NOW + 25 * DAY
        write_pulls([fail(later_outage, err="latest transport error")])
        self.settings(purgeBefore=later_outage)
        sweep(self.vault, now=later_outage)
        self.assertEqual(check_alerts(self.vault, now=later_outage), [])
        self.settings(purgeBefore=0)
        # A successful pull ends the outage and teaches the friendly name + re-arms for a future outage.
        t_ok = later_outage + 3600
        with open(os.path.join(self.train, "device.json"), "w") as f:
            json.dump({"schema": "afterword.training.device", "v": 1, "deviceID": DEV, "platform": "ios",
                       "name": "Konstantin's iPhone", "generation": 1, "retentionDays": 21}, f)
        self.dictation(1, t_ok)
        self.pull(now=t_ok)
        write_pulls([ok(t_ok)])
        # New outage while tailnet HTTPS still syncs within the last 24 h (and reports the actual latest error).
        t0 = t_ok + 3600
        write_pulls([fail(t0 + i * 3600) for i in range(24)]
                    + [fail(t0 + 24 * 3600, err="brand new latest error")]
                    + [ok(t0 + 10 * 3600, device=f"tailnet:{DEV}")])
        alerts2 = check_alerts(self.vault, now=t0 + 25 * 3600)
        self.assertEqual([(a["kind"], a["deviceID"], a["count"]) for a in alerts2], [("pull", ch, 25)])
        self.assertIn("Konstantin's iPhone", alerts2[0]["message"])
        self.assertIn("another channel for this device is still syncing", alerts2[0]["message"])
        self.assertIn("last error: brand new latest error", alerts2[0]["message"])
        # If the other channel also went silent > 24 h ago, do not claim it is still syncing.
        t_both = t0 + 60 * 3600
        write_pulls([ok(t_both - 3600), fail(t_both)]
                    + [fail(t_both + i * 3600) for i in range(1, 30)])
        alerts3 = check_alerts(self.vault, now=t_both + 30 * 3600)
        self.assertEqual(len(alerts3), 1)
        self.assertIn("no other channel has synced in the last 24 h", alerts3[0]["message"])
        # Abandoned channel whose last failure is > ALERT_LOOKBACK old stays quiet.
        self.assertEqual(check_alerts(self.vault, now=t_both + 30 * 3600 + ALERT_LOOKBACK + 60, dry_run=True), [])

    def test_truncation_alerts_on_hub_2b_or_blind_listening_without_words(self):
        t0 = time.time() - ALERT_COOLDOWN - 600
        t1 = time.time()
        secret_50 = " ".join(f"secretword{i}" for i in range(50))
        secret_20 = " ".join(f"secretword{i}" for i in range(20))
        secret_30 = " ".join(f"secretword{i}" for i in range(30))
        # Clip 1: 20 of 50 words (<50% and 30 missing) against hub 2B -> alerts without leaking words.
        id1 = self.dictation(1, t0 - 600, extra={"rawText": secret_20, "insertedText": secret_20})
        # Clip 2: 30 of 50 words (60% >= 50%) -> no alert.
        id2 = self.dictation(2, t0 - 500, extra={"rawText": secret_30, "insertedText": secret_30})
        # Clip 3: 8 of 20 words (<50% but only 12 missing < 20) -> no alert.
        id3 = self.dictation(3, t0 - 400, extra={"rawText": " ".join(f"w{i}" for i in range(8)),
                                                 "insertedText": " ".join(f"w{i}" for i in range(8))})
        # Clip 4: rawText matches hub 2B (50 words), cleanup shortened insertedText (8 words) -> no alert.
        id4 = self.dictation(4, t0 - 300, extra={"rawText": secret_50, "insertedText": "short cleaned text"})
        # Clip 5: calibration clip with <50% & >=20 missing -> never alerts (wav=None avoids live app call in test).
        id5 = self.dictation(5, t0 - 200, wav=None, extra={
            "rawText": secret_20, "insertedText": secret_20,
            "calibration": {"run": "r1", "round": 1, "mode": "iphone-mic", "sentence": 1, "reference": secret_50}})
        self.pull(now=t0)
        for rid, at, text in ((id1, t0 - 600, secret_50), (id2, t0 - 500, secret_50), (id3, t0 - 400, secret_20),
                              (id4, t0 - 300, secret_50), (id5, t0 - 200, secret_50)):
            day = self.vault.p("devices", DEV, utc_day(at), "derived")
            os.makedirs(day, exist_ok=True)
            write_json(os.path.join(day, f"{rid}.asr.json"), {
                "schema": "afterword.training.asr", "v": 1, "id": rid,
                "transcripts": [{"engine": "cohere-2b", "text": text}]})
        alerts = check_alerts(self.vault, now=t0)
        self.assertEqual([(a["kind"], a["count"], a["of"]) for a in alerts], [("truncation", 1, 4)])
        self.assertIn("kept under half the spoken words (worst: 20 of 50 words vs hub 2B, 30 missing", alerts[0]["message"])
        self.assertNotIn(b"secretword", read_bytes(self.vault.p(ALERTS)))
        # Blind listening alone triggers too (after cooldown).
        id6 = self.dictation(6, t1 - 60, extra={"rawText": secret_20, "insertedText": secret_20})
        self.pull(now=t1)
        listen_record(self.vault, id6, "codex:gpt-6.3-astra",
                      json.dumps({"transcript": secret_50, "defects": []}), now=t1)
        alerts2 = check_alerts(self.vault, now=t1)
        self.assertEqual([(a["kind"], a["count"]) for a in alerts2], [("truncation", 1)])
        self.assertIn("20 of 50 words vs blind listening, 30 missing", alerts2[0]["message"])
        self.assertNotIn(b"secretword", read_bytes(self.vault.p(ALERTS)))

    def test_install_listener(self):
        home, ts, calls = self.home, "/fake/tailscale", []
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

        def install(https_port=10000, dry=True, out=None, wait=AGENT_RESTART_WAIT):
            return install_listener(self.vault, 8765, https_port, dry_run=dry, out=out or io.StringIO(), run=fake_run,
                                    tailscale=ts, now=NOW, probe=answers, sleep=lambda s: None, wait=wait)
        serve_on = [ts, "serve", "--bg", "--https=10000", "http://127.0.0.1:8765"]
        serve_off = [ts, "serve", "--https=10000", "off"]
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
        self.assertIn(shlex.join(serve_on), text)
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
                                     serve_on])
        self.assertEqual(read_json(self.vault.p(HUB_DIR, HTTP_FILE)),
                         {"schema": HTTP_SCHEMA, "v": 1, "url": "https://m5-hub.tail1234.ts.net:10000", "port": 8765,
                          "httpsPort": 10000, "updatedAt": NOW})
        self.assertEqual(stat.S_IMODE(os.lstat(self.vault.p(HUB_DIR, HTTP_FILE)).st_mode), 0o600)
        self.assertEqual(plistlib.loads(read_bytes(plan["plist_path"])), plan["plist"])
        self.assertTrue(is_file(self.vault.p("bin", "training-pull.py")))
        # Updating the tool with install-agent rides out the same race, and restarts the listener on the new code.
        launchd.update({"print": [0], "bootstrap": [5]})
        calls.clear()
        pulls, nightly, listener = install_agent(self.vault, "iPhone", "group.x", 3600, False, io.StringIO(), "03:30",
                                                 run=fake_run, probe=answers, sleep=lambda s: None)
        self.assertEqual(calls, [pulls["bootout"], pulls["print"], pulls["print"], pulls["bootstrap"], pulls["bootstrap"],
                                 nightly["bootout"], nightly["print"], nightly["bootstrap"],
                                 plan["bootout"], plan["print"], plan["bootstrap"]])
        self.assertEqual(listener, plan)
        # A listener that never comes up fails loudly: no tailscale serve, no hub/http.json written.
        os.unlink(self.vault.p(HUB_DIR, HTTP_FILE))
        for stuck in ({"bootstrap": [5] * 3}, {"answers": [False] * 3}):
            launchd.update(stuck)
            calls.clear()
            with self.assertRaises(PullError):
                install(dry=False, wait=0)
            self.assertNotIn(serve_on, calls)
            launchd.update({"bootstrap": [], "answers": []})
        self.assertFalse(os.path.lexists(self.vault.p(HUB_DIR, HTTP_FILE)))
        calls.clear()
        buf = io.StringIO()
        uninstall_listener(self.vault, dry_run=True, out=buf, run=fake_run, tailscale=ts)
        self.assertEqual(calls, [])
        self.assertIn(f"{ts} serve --https=10000 off", buf.getvalue())
        uninstall_listener(self.vault, out=io.StringIO(), run=fake_run, tailscale=ts)
        self.assertEqual(calls, [serve_off, plan["bootout"]])
        self.assertFalse(os.path.lexists(plan["plist_path"]) or os.path.lexists(self.vault.p(HUB_DIR, HTTP_FILE)))
        with self.assertRaises(PullError):
            uninstall_listener(self.vault, https_port=443, dry_run=True, out=io.StringIO(), run=fake_run, tailscale=ts)
        with self.assertRaises(PullError):
            serve_http(self.vault, 0, "0.0.0.0", log=io.StringIO())


def zipfile_open(data):
    import zipfile
    return zipfile.ZipFile(io.BytesIO(data))


def self_test():
    global _HUB_NAME
    os.environ["AFTERWORD_TRAINING_SKIP_TMUTIL"] = "1"  # temporary folders need no Time Machine exclusion
    os.environ["AFTERWORD_TRAINING_HUB_NAME"] = "Test Hub"  # no scutil, and the same name on every Mac
    _HUB_NAME = None
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(TrainingPullTests)
    return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


# ---------------------------------------------------------------------------------------------- CLI

def interval(text):
    if not text.isdigit() or int(text) < 60:
        raise argparse.ArgumentTypeError("must be at least 60 seconds")
    return int(text)


def parse_args(argv):
    ap = argparse.ArgumentParser(prog="training-pull.py", description="Afterword Training Capture on the hub "
                                 "(M5 Hub): collect iPhones by devicectl and over the tailnet, and Macs by SSH "
                                 "handoff, into the vault, analyse, report (docs/TRAINING_CAPTURE.md).")
    common, group, dry = (argparse.ArgumentParser(add_help=False) for _ in range(3))
    common.add_argument("--vault", help=f"vault folder (default: $AFTERWORD_TRAINING_VAULT or {DEFAULT_VAULT})")
    group.add_argument("--app-group", help="App Group (default: $AFTERWORD_APP_GROUP, then the repo's xcconfigs)")
    dry.add_argument("--dry-run", action="store_true", help="print what it would do; change nothing")
    sub = ap.add_subparsers(dest="cmd", metavar="COMMAND")
    sub.required = True
    p = sub.add_parser("pull", parents=[common, group], help="copy the phone's Training folder into the vault")
    p.add_argument("--device", required=True, help="devicectl identifier, UDID or name")
    p.add_argument("--transfer-timeout", type=int, default=600, help="devicectl copy timeout in seconds")
    sub.add_parser("sweep", parents=[common], help="delete everything past retention now (and leftover copies)")
    sub.add_parser("status", parents=[common], help="list the devices, their size and when each was last collected")
    n = sub.add_parser("nightly", parents=[common, group],
                       help="pull, then re-transcribe, attribute and write the reports")
    n.add_argument("--device", action="append", default=[], help="pull this phone first (repeatable)")
    n.add_argument("--app", help=f"Afterword personal build (.app or its binary; default $AFTERWORD_APP or {DEFAULT_APP})")
    w = n.add_mutually_exclusive_group()
    w.add_argument("--weekly", dest="weekly", action="store_true", default=None, help="also write the weekly report")
    w.add_argument("--no-weekly", dest="weekly", action="store_false", help="no weekly report (default: Sundays)")
    n.add_argument("--no-retranscribe", action="store_true", help="analyse with the transcripts already made")
    n.add_argument("--max-clips", type=int, help="most clips to re-transcribe this run (newest first)")
    n.add_argument("--propose", action="store_true", help="also generate and score rule/dictionary proposals (off by default)")
    ck = sub.add_parser("check", parents=[common, dry],
                        help="raise clip-health alerts now (also runs after every pull and handoff)")
    ck.add_argument("--now", type=float, help="as if at this Unix time (replay a past day)")
    at3 = sub.add_parser("alerts-to-t3", parents=[common],
                         help="also send clip-health alerts to a T3 Code thread (and the last day's now), or stop")
    at3.add_argument("--thread", help="T3 Code thread id to message")
    at3.add_argument("--t3", help="t3 CLI (default: on PATH, else ~/.local/bin/t3)")
    at3.add_argument("--off", action="store_true", help="stop sending alerts to T3 Code")
    ls = sub.add_parser("listen", parents=[common],
                        help="list clips for a blind listener (paths and flags only), or keep what it heard")
    ls.add_argument("--days", type=float, default=2.0, help="clips captured in the last N days (default 2)")
    ls.add_argument("--all", action="store_true", help="include unflagged clips too")
    ls.add_argument("--record", metavar="ID", help="keep what a listener heard in this clip (JSON on stdin)")
    ls.add_argument("--listener", help="who listened (a model name), with --record")
    ls.add_argument("--selection", choices=("flagged", "unflagged"), help="why this clip was chosen, with --record")
    la = sub.add_parser("listen-auto", parents=[common, dry],
                        help="send clips nobody has heard yet to an audio-capable model and keep what it "
                             "heard (the listen agent's command)")
    la.add_argument("--days", type=float, default=LISTEN_DAYS, help=f"clips captured in the last N days (default "
                    f"{LISTEN_DAYS:g})")
    la.add_argument("--max", type=int, default=LISTEN_MAX, help=f"most clips this run (default {LISTEN_MAX})")
    la.add_argument("--all", action="store_true", help="include unflagged clips too (tagged selection=unflagged)")
    la.add_argument("--workers", type=int, default=1, help="concurrent Codex listeners (1-8, default 1)")
    la.add_argument("--codex", help="Codex CLI (default: on PATH, else ~/.local/bin/codex)")
    ila = sub.add_parser("install-listen-agent", parents=[common, dry],
                         help="listen to clips by themselves: run listen-auto hourly (LaunchAgent)")
    ila.add_argument("--interval", type=interval, default=3600, help="seconds between runs (default 3600)")
    ila.add_argument("--all", action="store_true", help="include unflagged clips too in hourly runs")
    ila.add_argument("--workers", type=int, choices=range(1, 9), default=1, metavar="N",
                     help="concurrent Codex listeners in each run (1-8, default 1)")
    ila.add_argument("--max", type=int, help=f"most clips per run (default {LISTEN_MAX})")
    ila.add_argument("--codex", help="Codex CLI (default: on PATH, else ~/.local/bin/codex)")
    sub.add_parser("uninstall-listen-agent", parents=[dry], help="stop listening by itself (keeps what was heard)")
    cal = sub.add_parser("calibration", parents=[common],
                         help="score Mic Calibration runs against their sentences (hub Cohere 2B re-score included)")
    cal.add_argument("--app", help=f"the Afterword Mac app for the 2B re-score (default: $AFTERWORD_APP or {DEFAULT_APP})")
    cal.add_argument("--no-retranscribe", action="store_true", help="score with the transcripts already on the hub")
    ar = sub.add_parser("archive-policy", parents=[common],
                        help="keep dictations for good in the permanent corpus, or only for the rolling window")
    how = ar.add_mutually_exclusive_group(required=True)
    how.add_argument("--permanent", action="store_true", help="copy every dictation into the corpus before it expires")
    how.add_argument("--rolling", action="store_true", help="let them expire with the window again (keeps the archive)")
    how.add_argument("--status", action="store_true", help="show which it is, and what is archived")
    ar.add_argument("--archive-vault", help=f"the corpus's folder, with --permanent (default: {CORPUS_DIR} beside the vault)")
    fg = sub.add_parser("forget", parents=[common],
                        help="forget one dictation on the hub for good, its archived copy and labels included")
    fg.add_argument("--id", required=True, help="the dictation's id")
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
    i = sub.add_parser("install-agent", parents=[common, group, dry],
                       help="install or update the hourly pull and nightly analysis LaunchAgents (and restart an "
                            "installed listener on this version)")
    i.add_argument("--device", required=True, help="devicectl identifier, UDID or name")
    i.add_argument("--interval", type=interval, default=3600, help="seconds between pulls (default 3600)")
    i.add_argument("--nightly-at", default="03:30", help="local time of the nightly pull + analysis (default 03:30)")
    i.add_argument("--no-nightly", action="store_true", help="install only the hourly pull")
    i.add_argument("--app", help=f"Afterword personal build for the nightly (default {DEFAULT_APP})")
    sub.add_parser("uninstall-agent", parents=[dry], help="remove both LaunchAgents (keeps the vault)")
    a = sub.add_parser("authorize-mac", parents=[common, dry],
                       help="let a Mac hand off over SSH: install its training key (stdin) as a restricted key")
    a.add_argument("--authorized-keys", help="authorized_keys file (default ~/.ssh/authorized_keys)")
    sv = sub.add_parser("serve", parents=[common],
                        help="answer one request from a Mac's restricted key ($SSH_ORIGINAL_COMMAND; the forced command)")
    sv.add_argument("--device", help="the Mac this key belongs to (its handoffs must carry this device id)")
    il = sub.add_parser("install-listener", parents=[common, dry],
                        help="let iPhones hand off over the tailnet: a loopback listener (LaunchAgent) behind "
                             "`tailscale serve`")
    il.add_argument("--port", type=int, default=DEFAULT_LISTEN_PORT,
                    help=f"loopback port of the listener (default {DEFAULT_LISTEN_PORT})")
    il.add_argument("--https-port", type=int, default=DEFAULT_HTTPS_PORT,
                    help=f"tailnet HTTPS port (default {DEFAULT_HTTPS_PORT}; not 443 or 8443)")
    ul = sub.add_parser("uninstall-listener", parents=[common, dry],
                        help="stop the tailnet listener and its `tailscale serve` (keeps the vault and pairings)")
    ul.add_argument("--https-port", type=int, help=f"(default: the installed one, else {DEFAULT_HTTPS_PORT})")
    sh = sub.add_parser("serve-http", parents=[common], help="run the tailnet listener (the LaunchAgent's command)")
    sh.add_argument("--port", type=int, help=f"(default: hub/http.json's, else {DEFAULT_LISTEN_PORT})")
    sh.add_argument("--bind", default="127.0.0.1", help="loopback address to listen on (default 127.0.0.1)")
    po = sub.add_parser("publish-ota", parents=[common],
                        help="put a signed personal-build Afterword-iPhone.app on the tailnet listener for one "
                             "over-the-air install (scripts/publish-ios-ota.sh builds one first)")
    po.add_argument("--app", required=True, help="the signed Afterword-iPhone.app")
    po.add_argument("--ttl-minutes", type=int, default=OTA_DEFAULT_TTL_MINUTES,
                    help=f"how long the install link lives (default {OTA_DEFAULT_TTL_MINUTES}, at most "
                         f"{OTA_MAX_TTL_MINUTES})")
    po.add_argument("--base-url", help="the listener's https:// address (default: hub/http.json's)")
    po.add_argument("--no-verify", action="store_true", help="don't fetch the page, manifest and .ipa headers after")
    sub.add_parser("self-test", help="run the offline unit tests")
    return ap.parse_args(argv)


def run_command(args):
    """Runs one command and returns its exit code (None is 0)."""
    cmd = args.cmd
    if cmd == "self-test":
        return self_test()
    if cmd == "uninstall-agent":
        return uninstall_agents([LABEL, NIGHTLY_LABEL], args.dry_run)
    if cmd == "uninstall-listen-agent":
        return uninstall_agents([LISTEN_LABEL], args.dry_run)
    vault = Vault(args.vault or os.environ.get("AFTERWORD_TRAINING_VAULT") or DEFAULT_VAULT)
    if cmd == "serve":
        if args.device is not None and not is_uuid(args.device):
            sys.stdout.buffer.write(dump_line({"ok": False, "error": "--device is not a device id"}))
            return 1
        try:
            request = shlex.split(os.environ.get("SSH_ORIGINAL_COMMAND", ""))
        except ValueError:
            request = None
        return serve(vault, request, sys.stdin.buffer, sys.stdout.buffer, device=args.device)
    if cmd == "authorize-mac":
        return authorize_mac(vault, sys.stdin.read(65536), args.authorized_keys, args.dry_run)
    if cmd == "serve-http":
        return serve_http(vault, args.port, args.bind)
    if cmd == "publish-ota":
        publish_ota(vault, args.app, args.ttl_minutes, args.base_url, verify=not args.no_verify)
        return 0
    if cmd == "install-listener":
        install_listener(vault, args.port, args.https_port, args.dry_run)
    elif cmd == "uninstall-listener":
        uninstall_listener(vault, args.https_port, args.dry_run)
    elif cmd == "install-listen-agent":
        install_listen_agent(vault, args.interval, args.codex, args.dry_run, include_unflagged=args.all,
                             workers=args.workers, max_clips=args.max)
    elif cmd == "install-agent":
        install_agent(vault, args.device, resolve_app_group(args.app_group), args.interval, args.dry_run,
                      nightly_at=None if args.no_nightly else args.nightly_at, app=args.app)
    elif cmd == "pull":
        dev = Devicectl(args.device, resolve_app_group(args.app_group), args.transfer_timeout)
        rec = pull(vault, dev, args.device)
        print(json.dumps(rec, sort_keys=True), flush=True)
        return 0 if rec["ok"] else 1
    elif cmd == "nightly":
        group = resolve_app_group(args.app_group) if args.device else None
        rec = nightly(vault, args.device, group, app=args.app, weekly=args.weekly,
                      retranscribe=not args.no_retranscribe, max_clips=args.max_clips, propose=args.propose)
        print(json.dumps(rec, sort_keys=True), flush=True)
        return 0 if rec["ok"] and all(p["ok"] for p in rec["pulls"]) else 1
    elif cmd == "sweep":
        sweep(vault)
    elif cmd == "status":
        status(vault)
    elif cmd == "check":
        for alert in check_alerts(vault, now=args.now, dry_run=args.dry_run):
            print(json.dumps(alert, sort_keys=True), flush=True)
    elif cmd == "alerts-to-t3":
        alerts_to_t3(vault, args.thread, args.t3, args.off)
    elif cmd == "listen" and args.record:
        print(listen_record(vault, args.record, args.listener, sys.stdin.read(1 << 20), selection=args.selection))
        try:
            check_alerts(vault)
        except Exception as e:
            print(f"[check_alerts] {type(e).__name__}: {e}", file=sys.stderr)
    elif cmd == "listen":
        for clip in listen_queue(vault, args.days, include_unflagged=args.all):
            print(json.dumps(clip, sort_keys=True), flush=True)
    elif cmd == "listen-auto":
        rec = listen_auto(vault, args.codex, max(0.0, args.days), max(0, args.max), args.dry_run,
                          include_unflagged=args.all, workers=args.workers)
        return 1 if rec["failed"] and not rec["heard"] else 0
    elif cmd == "archive-policy":
        if args.archive_vault and not args.permanent:
            raise PullError("--archive-vault goes with --permanent")
        if not args.status:
            set_archive_policy(vault, args.permanent, args.archive_vault)
        archive_status(vault)
        if args.permanent:
            print("Every pull's sweep archives from now on (`sweep` does it at once), once install-agent has put this "
                  "version in the vault's bin/.")
    elif cmd == "forget":
        found = forget_dictation(vault, args.id)
        print("Forgotten." if found else "Nothing here has that id.")
        return 0 if found else 1
    elif cmd == "calibration":
        calibration(vault, app=args.app, retranscribe=not args.no_retranscribe)
    elif cmd == "report":
        path = latest_report(vault, "weekly" if args.weekly else "daily")
        if not path:
            print("No report yet: run `training-pull.py nightly`.")
            return 1
        print(f"# {path}\n")
        print(read_bytes(path).decode("utf-8", "replace"))
    elif cmd == "cases":
        cases(vault, args.days, args.all)
    elif cmd == "promote":
        fixture = promote(vault, args.id, args.expected, args.note)
        print(f"Approved {fixture['id']}: “{fixture['producedText']}” → “{fixture['expectedText']}” (text only)")
    elif cmd == "fixtures" and args.remove:
        removed = remove_fixture(vault, args.remove)
        print(f"Removed {removed} test case(s).")
        return 0 if removed else 1
    elif cmd == "fixtures":
        items = load_fixtures(vault)
        for fx in items:
            print(f"{fx['id']}  {fx.get('source', '?')}  “{fx.get('producedText') or fx.get('rawText', '')}” → "
                  f"“{fx.get('expectedText', '')}”" + (f"  ({fx['note']})" if fx.get("note") else ""))
        print(f"{len(items)} approved test case(s); cap {vault.settings()[1]}.")


def main(argv=None):
    try:
        return run_command(parse_args(argv)) or 0
    except PullError as e:
        raise SystemExit(str(e))


if __name__ == "__main__":
    sys.exit(main())
