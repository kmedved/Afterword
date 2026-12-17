#!/usr/bin/env python3
"""Real-tap replay bench for the iPhone keyboard (CBT-57 / DEC-47).

Replays the owner's own taps, read from the hub's Training Capture vault at run time, through the
real keyboard engine (`TypingReplayBenchTests`, on an iOS Simulator) and scores each configuration
the way Function's model card does: per-tap error, then Missed, Wrong fix and Undone per 100 words.

Labels come from the field's own later text: what a word finally read as once you moved on (the
next word's context, a later text change, or the stretch's end). Words you rewrote, and words with
no later text, are typed for context but not scored. Evaluation is strictly in time order: every
word is replayed with only what the keyboard learned from earlier words (test, then train), and the
scorecard is also reported for the later half alone.

Nothing private leaves the vault: the episodes file (typed text and its context) is written under
`TrainingVault/.replay/<random>/` (mode 0700, excluded from backups like the vault), read by the
simulator test, and deleted when the run ends. The test writes aggregate counts only.

Usage (on the hub, Xcode app closed; xcodebuild only):
  python3 -I scripts/typing-replay.py run [--vault PATH] [--device ID] [--typing-lm ZIP]
      [--simulator "iPhone 17"] [--keep]
  python3 -I scripts/typing-replay.py label --out FILE   # episodes only (for debugging; delete it after)
"""
import argparse
import datetime
import glob
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time

DEFAULT_VAULT = os.path.expanduser("~/Library/Application Support/Afterword/TrainingVault")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKAGE = os.path.join(ROOT, "Packages", "AfterwordKeyboardKit")
PUNCT = ".,!?;:)\"'”’…"
# The Duo's cover screen is 466 pt wide; iOS sets a third-party keyboard in from its sides.
COVER_SCREEN = (466.0, 678.0)


def norm(word):
    return word.replace("’", "'").strip(PUNCT).strip("(\"“‘").lower()


def lev(a, b):
    """Damerau-Levenshtein (optimal string alignment)."""
    d = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) + 1):
        d[i][0] = i
    for j in range(len(b) + 1):
        d[0][j] = j
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
    return d[-1][-1]


def retention_cutoff(vault, device_dir):
    days = []
    for path in (os.path.join(vault, "settings.json"), os.path.join(device_dir, "device.json")):
        try:
            value = json.load(open(path)).get("retentionDays")
            if isinstance(value, (int, float)) and value > 0:
                days.append(value)
        except (OSError, ValueError):
            pass
    return time.time() - min(days or [21]) * 86400


def load_stretches(vault, device):
    devices = sorted(glob.glob(os.path.join(vault, "devices", "*")))
    if device:
        devices = [d for d in devices if os.path.basename(d) == device]
    stretches = []
    for device_dir in devices:
        cutoff = retention_cutoff(vault, device_dir)
        for path in sorted(glob.glob(os.path.join(device_dir, "*", "keystrokes.jsonl"))):
            with open(path, encoding="utf-8") as handle:
                for line in handle:
                    if not line.strip():
                        continue
                    record = json.loads(line)
                    if record.get("schema") != "afterword.training.keystrokes" or record.get("capturedAt", 0) < cutoff:
                        continue
                    stretches.append(record)
    stretches.sort(key=lambda r: r["capturedAt"])
    return stretches


def snapshots_by_document(stretches):
    """Every later view of a document's text before the cursor, in time order."""
    docs = {}
    for si, record in enumerate(stretches):
        doc = record.get("document") or f"stretch-{si}"
        base = record["capturedAt"]
        snaps = docs.setdefault(doc, [])
        snaps.append((base, si, -1, (record.get("start") or {}).get("before", ""), "start"))
        for ei, event in enumerate(record["events"]):
            if event["kind"] == "word_decision":
                snaps.append((base + event["dt"] / 1000, si, ei, event["ctx"], "ctx"))
            elif event["kind"] == "text" and "before" in event:
                snaps.append((base + event["dt"] / 1000, si, ei, event["before"], "text"))
        snaps.append((record.get("endedAt", base), si, 10**9, (record.get("end") or {}).get("before", ""), "end"))
    for snaps in docs.values():
        snaps.sort(key=lambda s: (s[0], s[1], s[2]))
    return docs


def locate(prefix, text):
    if text.startswith(prefix):
        return len(prefix)
    anchor = prefix[-25:]
    if not anchor:
        return 0
    if len(anchor) < 8 and len(prefix) > len(anchor):
        return None
    at = text.find(anchor)
    if at < 0 or text.find(anchor, at + 1) >= 0:
        return None
    return at + len(anchor)


def final_text(snaps, after, prefix, tokens):
    """What the word read as in the last later view that still shows it, or None."""
    final = None
    for (ts, si, ei, text, kind) in snaps:
        if (ts, si, ei) <= after:
            continue
        pos = locate(prefix, text)
        if pos is None:
            continue
        rest = text[pos:]
        words = re.findall(r"\S+", rest)
        if not words:
            continue
        match = re.match(r"\s*" + r"\s+".join([r"\S+"] * min(tokens, len(words))), rest)
        # A context view ending in the word is its own retyping, not where it ended up.
        if not match or (kind == "ctx" and match.end() >= len(rest)):
            continue
        final = " ".join(words[:tokens])
    return final


def label(stretches):
    docs = snapshots_by_document(stretches)
    out = []
    skipped = {}

    def skip(reason):
        skipped[reason] = skipped.get(reason, 0) + 1

    for si, record in enumerate(stretches):
        field = record.get("field") or {}
        doc = record.get("document") or f"stretch-{si}"
        layout = None
        width = None
        height = None
        last_touch = None
        words = []
        for ei, event in enumerate(record["events"]):
            kind = event["kind"]
            if kind == "layout" and event.get("layer") == "letters":
                layout = event
            elif kind == "geometry":
                width, height = event.get("w"), event.get("h")
            elif kind == "touch" and event.get("phase") == "ended":
                last_touch = event
            elif kind == "word_decision":
                if field.get("kind") != "text" or field.get("keyboardType", 0) != 0 or field.get("autocorrection") == 1:
                    skip("field without autocorrect")
                    continue
                if layout is None or layout.get("posture") != "cover" or layout.get("split"):
                    skip("not the folded cover screen")
                    continue
                ctx, typed, taps = event["ctx"], event["typed"], event.get("taps") or []
                if not ctx.endswith(typed) or len(taps) != len(typed) or not typed.isalpha():
                    skip("taps don't cover the word")
                    continue
                if event.get("src") != "space" or not last_touch or last_touch.get("key") != "space":
                    skip("not ended by a space tap")
                    continue
                before = ctx[: len(ctx) - len(typed)]
                live = event.get("replacement") or typed
                stamp = record["capturedAt"] + event["dt"] / 1000
                tokens = live.count(" ") + 1
                final = final_text(docs[doc], (stamp, si, ei), before, tokens)
                if final is None:
                    kind_ = "unresolved"
                else:
                    f, o, t = norm(final), norm(live), norm(typed)
                    if o == t:
                        kind_ = "kept" if f == t else "missed"
                    else:
                        kind_ = "fixed" if f == o else ("undone" if f == t else "wrongFix")
                    if kind_ in ("missed", "wrongFix") and lev(t, f) > max(3, len(f) // 2):
                        kind_ = "rewrite"
                keys = {k["k"]: k["f"] for k in layout["keys"] if k["k"] in ("q", "p", "a", "m", "space")}
                words.append({
                    "t": stamp,
                    "before": before,
                    "typed": typed,
                    "taps": taps,
                    "space": [last_touch["x"], last_touch["y"]],
                    "live": live,
                    "label": final,
                    "labelKind": kind_,
                    "layoutWidth": layout["width"],
                    "viewWidth": width or layout["width"],
                    "viewHeight": height or layout["height"],
                    "keys": keys,
                })
        if words:
            out.append({"index": si, "capturedAt": record["capturedAt"], "words": words})
    return out, skipped


def write_episodes(path, stretches, skipped):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    payload = {
        "schema": "afterword.typing-replay.episodes",
        "v": 1,
        "coverScreen": list(COVER_SCREEN),
        "stretches": stretches,
        "skipped": skipped,
    }
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(payload, handle)


def summary(stretches, skipped):
    words = [w for s in stretches for w in s["words"]]
    kinds = {}
    for w in words:
        kinds[w["labelKind"]] = kinds.get(w["labelKind"], 0) + 1
    first = datetime.datetime.fromtimestamp(stretches[0]["capturedAt"]).strftime("%Y-%m-%d %H:%M") if stretches else "-"
    last = datetime.datetime.fromtimestamp(stretches[-1]["capturedAt"]).strftime("%Y-%m-%d %H:%M") if stretches else "-"
    print(f"stretches {len(stretches)}  words {len(words)}  ({first} → {last})")
    print("labels   " + "  ".join(f"{k} {v}" for k, v in sorted(kinds.items())))
    if skipped:
        print("skipped  " + "  ".join(f"{k}: {v}" for k, v in sorted(skipped.items())))


def print_results(path):
    data = json.load(open(path))
    print(f"\nreplay fidelity (vs the phone): typed letters {data['fidelity']['typed']:.1%}, "
          f"committed word {data['fidelity']['committed']:.1%}, layout match {data['fidelity']['layout']:.1%}")
    head = f"{'configuration':<28}{'split':<9}{'words':>6}{'taps':>6}{'tap err':>9}{'Missed':>8}{'WrongFix':>9}{'Undone':>8}{'Wrong':>7}{'p95 ms':>8}"
    print("\n" + head + "\n" + "-" * len(head))
    for config in data["configs"]:
        for split in ("holdout", "all"):
            s = config[split]
            print(f"{config['name']:<28}{split:<9}{s['words']:>6}{s['taps']:>6}{s['tapError']:>8.1%} "
                  f"{s['missed']:>7.1f}{s['wrongFix']:>9.1f}{s['undone']:>8.1f}{s['wrong']:>7.1f}{config['p95ms']:>8.1f}")
    print("\nper 100 scored words; tap err over words typed letter-for-letter")
    for config in data["configs"][1:]:
        for split in ("holdout", "all"):
            p = config["pairedVsBaseline"][split]
            print(f"{config['name']:<28} vs baseline ({split}): {p['better']} words better, {p['worse']} worse; "
                  f"taps {p['tapsFixed']} fixed, {p['tapsBroken']} broken")


def run(args):
    stretches = load_stretches(args.vault, args.device)
    episodes, skipped = label(stretches)
    summary(episodes, skipped)
    if not episodes:
        sys.exit("no replayable words in the vault")
    scratch = os.path.join(args.vault, ".replay", secrets.token_hex(8))
    episodes_path = os.path.join(scratch, "episodes.json")
    results_path = os.path.join(scratch, "results.json")
    try:
        write_episodes(episodes_path, episodes, skipped)
        env = dict(os.environ)
        env["TEST_RUNNER_AFTERWORD_TYPING_REPLAY"] = episodes_path
        env["TEST_RUNNER_AFTERWORD_TYPING_REPLAY_OUT"] = results_path
        if args.typing_lm:
            env["TEST_RUNNER_HEX_TYPING_LM_ZIP"] = os.path.abspath(args.typing_lm)
        cmd = [
            "xcodebuild", "test", "-quiet",
            "-scheme", "AfterwordKeyboardKit",
            "-destination", f"platform=iOS Simulator,name={args.simulator}",
            "-only-testing:AfterwordKeyboardKitTests/TypingReplayBenchTests",
        ]
        log = os.path.join(scratch, "xcodebuild.log")
        with open(log, "w") as handle:
            code = subprocess.run(cmd, cwd=PACKAGE, env=env, stdout=handle, stderr=subprocess.STDOUT).returncode
        if code != 0 or not os.path.exists(results_path):
            tail = open(log).read()[-3000:]
            # The log is the build's and the test's: it holds no typed text (the test prints counts only).
            sys.exit(f"replay failed (xcodebuild exit {code}):\n{tail}")
        print_results(results_path)
        if args.results:
            shutil.copyfile(results_path, args.results)
    finally:
        if not args.keep:
            shutil.rmtree(scratch, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("run", "label"):
        p = sub.add_parser(name)
        p.add_argument("--vault", default=DEFAULT_VAULT)
        p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
        if name == "run":
            p.add_argument("--typing-lm", help="HexTypingLM-38M-v1-fp16.zip, to replay with Smart context autocorrect on")
            p.add_argument("--simulator", default="iPhone 17")
            p.add_argument("--results", help="also copy the aggregate results JSON here")
            p.add_argument("--keep", action="store_true", help="keep the scratch episodes (delete them yourself)")
        else:
            p.add_argument("--out", required=True)
    args = parser.parse_args()
    if args.command == "label":
        episodes, skipped = label(load_stretches(args.vault, args.device))
        summary(episodes, skipped)
        write_episodes(args.out, episodes, skipped)
    else:
        run(args)


if __name__ == "__main__":
    main()
