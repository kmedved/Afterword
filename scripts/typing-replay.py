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
`TrainingVault/.replay/<random>/` (mode 0600, excluded from backups like the vault), read by the
simulator test, and deleted when the run ends, on SIGTERM / SIGHUP / Ctrl-C too; anything a killed run
left there is deleted by the next run, by the vault's hourly sweep once it is an hour old, and by Delete Everything. Only records the vault still keeps are read (its window, a
purge, the device's current generation). The test writes aggregate counts only.

Usage (on the hub, Xcode app closed; xcodebuild only):
  python3 -I scripts/typing-replay.py score [--vault PATH] [--device ID] [--since YYYY-MM-DD]
  python3 -I scripts/typing-replay.py run [--vault PATH] [--device ID] [--typing-lm ZIP]
      [--simulator "iPhone 17"] [--keep]
"""
import argparse
import datetime
import glob
import json
import os
import re
import secrets
import shutil
import signal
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


def read_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def device_floor(vault, device_dir):
    """What the vault still keeps for a device, as `training-pull.py`'s `device_floor` reads it: records
    captured at or before the returned time are expired or purged, and older generations are forgotten."""
    settings = read_json(os.path.join(vault, "settings.json"))
    device = read_json(os.path.join(device_dir, "device.json"))
    receipt = read_json(os.path.join(device_dir, "collected.json"))
    days = [d for d in (number(settings.get("retentionDays")), number(device.get("retentionDays")),
                        number(receipt.get("studioRetentionDays"))) if d and d > 0]
    floor = time.time() - min(days or [21]) * 86400
    for purge in (number(settings.get("purgeBefore")), number(receipt.get("purgeBefore"))):
        if purge is not None:
            floor = max(floor, purge)
    return floor, number(device.get("generation")) or 0


def load_stretches(vault, device):
    devices = sorted(glob.glob(os.path.join(vault, "devices", "*")))
    if device:
        devices = [d for d in devices if os.path.basename(d) == device]
    stretches = []
    for device_dir in devices:
        floor, generation = device_floor(vault, device_dir)
        for path in sorted(glob.glob(os.path.join(device_dir, "*", "keystrokes.jsonl"))):
            with open(path, encoding="utf-8") as handle:
                for line in handle:
                    if not line.strip():
                        continue
                    record = json.loads(line)
                    if (record.get("schema") != "afterword.training.keystrokes"
                            or (number(record.get("capturedAt")) or 0) <= floor
                            or (number(record.get("generation")) or 0) < generation):
                        continue
                    stretches.append(record)
    stretches.sort(key=lambda r: r["capturedAt"])
    return stretches


def view(state, kind):
    """(text before the cursor, kind) of a logged field state. The keyboard leaves an empty side out, so a state with
    nothing on either side is an empty field: the message was sent or cleared (kind "cleared")."""
    state = state or {}
    if not any(state.get(side) for side in ("before", "after", "selected")):
        return "", "cleared"
    return state.get("before") or "", kind


def snapshots_by_document(stretches):
    """Every later view of a document's text before the cursor, in time order."""
    docs = {}
    for si, record in enumerate(stretches):
        doc = record.get("document") or f"stretch-{si}"
        base = record["capturedAt"]
        snaps = docs.setdefault(doc, [])
        if isinstance(record.get("start"), dict):
            snaps.append((base, si, -1, *view(record["start"], "start")))
        for ei, event in enumerate(record["events"]):
            if event["kind"] == "word_decision" and isinstance(event.get("ctx"), str):
                snaps.append((base + event["dt"] / 1000, si, ei, event["ctx"], "ctx"))
            elif event["kind"] == "text":
                snaps.append((base + event["dt"] / 1000, si, ei, *view(event, "text")))
        if isinstance(record.get("end"), dict):
            snaps.append((record.get("endedAt", base), si, 10**9, *view(record["end"], "end")))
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


def final_text(snaps, after, prefix, typed, live):
    """What the word read as in the last later view that still shows it, or None.

    The reading takes as many of the view's words (one to three) as best cover the letters typed,
    so a run split by hand ("ofthe" -> "of the") is read whole. After a short prefix (the start of
    a field, or a few characters) a later view may be another message in the same compose field:
    one whose word doesn't resemble what was typed or committed ends the search. An empty field always ends it: what
    is typed there next is another message."""
    final = None
    letters = norm(typed).replace(" ", "")
    for (ts, si, ei, text, kind) in snaps:
        if (ts, si, ei) <= after:
            continue
        if kind == "cleared":
            break
        pos = locate(prefix, text)
        if pos is None:
            continue
        rest = text[pos:]
        words = re.findall(r"\S+", rest)
        if not words:
            continue
        count = min(range(1, min(3, len(words)) + 1),
                    key=lambda n: (lev(norm(" ".join(words[:n])).replace(" ", ""), letters), n))
        reading = " ".join(words[:count])
        if len(prefix) < 12 and min(lev(norm(reading), norm(typed)), lev(norm(reading), norm(live))) > max(3, len(letters) // 2):
            break
        match = re.match(r"\s*" + r"\s+".join([r"\S+"] * count), rest)
        # A context view ending in the word is its own retyping, not where it ended up.
        if not match or (kind == "ctx" and match.end() >= len(rest)):
            continue
        final = reading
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
        downs = {}
        words = []
        for ei, event in enumerate(record["events"]):
            kind = event["kind"]
            if kind == "layout" and event.get("layer") == "letters":
                layout = event
            elif kind == "geometry":
                width, height = event.get("w"), event.get("h")
            elif kind == "touch" and event.get("phase") == "began":
                downs[event.get("id")] = event
            elif kind == "touch" and event.get("phase") == "ended":
                last_touch = event
            elif kind == "word_decision":
                if field.get("kind") != "text" or field.get("keyboardType", 0) != 0 or field.get("autocorrection") == 1:
                    skip("field without autocorrect")
                    continue
                if layout is None:
                    skip("no layout")
                    continue
                ctx, typed, taps = event.get("ctx"), event.get("typed") or "", event.get("taps") or []
                if not isinstance(ctx, str) or not typed or not ctx.endswith(typed) or len(taps) != len(typed) or not typed.isalpha():
                    skip("taps don't cover the word")
                    continue
                if event.get("src") != "space" or not last_touch or last_touch.get("key") != "space":
                    skip("not ended by a space tap")
                    continue
                before = ctx[: len(ctx) - len(typed)]
                live = event.get("replacement") or typed
                stamp = record["capturedAt"] + event["dt"] / 1000
                final = final_text(docs[doc], (stamp, si, ei), before, typed, live)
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
                    # Where that touch went down: a thumb that lands low on the bottom row and slides
                    # onto the bar is read as space when it lifts (`rowTwoSlideToSpace`).
                    "spaceDown": [downs[last_touch.get("id")]["x"], downs[last_touch.get("id")]["y"]]
                    if last_touch.get("id") in downs else None,
                    "live": live,
                    "label": final,
                    "labelKind": kind_,
                    "posture": layout.get("posture"),
                    "split": bool(layout.get("split")),
                    "folded": layout.get("posture") == "cover" and not layout.get("split"),
                    "unfolded": layout.get("posture") in ("unfoldedWide", "unfoldedTall") or bool(layout.get("split")),
                    "layoutWidth": layout["width"],
                    "viewWidth": width or layout["width"],
                    "viewHeight": height or layout["height"],
                    "keys": keys,
                })
        if words:
            out.append({"index": si, "capturedAt": record["capturedAt"], "words": words})
    return out, skipped


def folded_only(stretches, skipped):
    """The words the simulator can replay: its keyboard is the Duo's cover screen."""
    kept = [dict(s, words=[w for w in s["words"] if w["folded"]]) for s in stretches]
    unfolded = sum(not w["folded"] for s in stretches for w in s["words"])
    return [s for s in kept if s["words"]], dict(skipped, **({"not the folded cover screen": unfolded} if unfolded else {}))


def scorecard(stretches):
    """What the phone itself did, folded and unfolded apart: the labels alone, nothing replayed."""
    words = [w for s in stretches for w in s["words"]]
    print(f"\n{'as typed on the phone':<24}{'scored':>8}{'Missed':>16}{'Wrong fix':>16}{'Undone':>16}")
    rows = [
        ("folded", [w for w in words if w["folded"]]),
        ("unfolded", [w for w in words if w["unfolded"]]),
    ]
    phone_only = [w for w in words if not w["folded"] and not w["unfolded"]]
    if phone_only:
        rows.append(("phone", phone_only))
    rows.append(("all", words))
    for name, chosen in rows:
        counts = {}
        for w in chosen:
            counts[w["labelKind"]] = counts.get(w["labelKind"], 0) + 1
        scored = sum(counts.get(k, 0) for k in ("kept", "fixed", "missed", "wrongFix", "undone"))
        cells = "".join(f"{counts.get(k, 0):>8} {counts.get(k, 0) / max(1, scored):>6.2%}" for k in ("missed", "wrongFix", "undone"))
        print(f"{name:<24}{scored:>8}{cells}")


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
        for split in ("training", "holdout", "all"):
            if split not in config:
                continue
            s = config[split]
            print(f"{config['name']:<28}{split:<9}{s['words']:>6}{s['taps']:>6}{s['tapError']:>8.1%} "
                  f"{s['missed']:>7.1f}{s['wrongFix']:>9.1f}{s['undone']:>8.1f}{s['wrong']:>7.1f}{config['p95ms']:>8.1f}")
    print(f"\nheld-out words still missed ({data.get('missedHoldout', '-')} for {data['configs'][0]['name']}) but offered "
          "in the strip before space: " + ", ".join(f"{c['name']} {c.get('offeredWhenMissedHoldout', '-')}" for c in data["configs"]))
    classes = data.get("missClassesTrainingHalf") or {}
    if classes:
        print(f"\n{data['configs'][0]['name']}'s misses and wrong fixes on the earlier half, by kind "
              "(typed a real word or not | the word meant known | offered in the strip | how it differs | length):")
        for kind, count in sorted(classes.items(), key=lambda item: -item[1])[:12]:
            print(f"  {count:>4}  {kind}")
    print("\nper 100 scored words; tap err over words typed letter-for-letter; "
          "previous word changed by the replay: " + ", ".join(f"{c['name']} {c.get('changedPreviousWord', 0)}" for c in data["configs"]))
    for config in data["configs"][1:]:
        for split in ("training", "holdout", "all"):
            p = config["pairedVsBaseline"].get(split)
            if p is None:
                continue
            print(f"{config['name']:<28} vs baseline ({split}): {p['better']} words better, {p['worse']} worse; "
                  f"taps {p['tapsFixed']} fixed, {p['tapsBroken']} broken")


def sweep_leftovers(vault):
    """Episodes a killed run left behind: the next run removes them before writing its own."""
    for leftover in glob.glob(os.path.join(vault, ".replay", "*")):
        shutil.rmtree(leftover, ignore_errors=True)


def end_on_signals():
    """SIGTERM / SIGHUP end the run through its `finally`, so the episodes are deleted then too."""
    def stop(signum, _frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)


def run(args):
    end_on_signals()
    if args.command == "run" and not args.keep:
        sweep_leftovers(args.vault)
    stretches = load_stretches(args.vault, args.device)
    if getattr(args, "since", None):
        since = datetime.datetime.strptime(args.since, "%Y-%m-%d").timestamp()
        stretches = [s for s in stretches if s["capturedAt"] >= since]
    labelled, skipped = label(stretches)
    if args.command == "score":
        summary(labelled, skipped)
        scorecard(labelled)
        return
    episodes, skipped = folded_only(labelled, skipped)
    summary(episodes, skipped)
    scorecard(labelled)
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
    p = sub.add_parser("run")
    p.add_argument("--vault", default=DEFAULT_VAULT)
    p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
    p.add_argument("--typing-lm", help="HexTypingLM-38M-v1-fp16.zip, to replay with Smart context autocorrect on")
    p.add_argument("--simulator", default="iPhone 17")
    p.add_argument("--results", help="also copy the aggregate results JSON (counts only) here")
    p.add_argument("--keep", action="store_true",
                   help="keep the scratch episodes under the vault's .replay/ (the next run, the vault's hourly sweep "
                        "after an hour, or Delete Everything deletes them)")
    p = sub.add_parser("score", help="only the scorecard from the phone's own log, folded and unfolded: reads the vault, "
                                     "writes nothing, starts no simulator")
    p.add_argument("--vault", default=DEFAULT_VAULT)
    p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
    p.add_argument("--since", help="only stretches from this local day on (YYYY-MM-DD)")
    run(parser.parse_args())


if __name__ == "__main__":
    main()
