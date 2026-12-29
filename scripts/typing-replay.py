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

Two more numbers go beside those (CBT-177 / DEC-126):
- Backspaced: words with one to three of their own letters taken back before space. They count as
  right above, since only the letters that stayed are read. Words with more taken back (usually
  another word), or gone back into after their space, are counted apart.
- Reach: for each miss, where the word meant stood in the decoder's whole list of candidates. The
  phone's log keeps three readings and two near misses, so a word missing there may only be further
  down. TapSpanNet-10M is worth building only if 25-30% of misses are on no list at all.

Nothing private leaves the vault: the episodes file (typed text and its context) is written under
`TrainingVault/.replay/<random>/` (mode 0600, excluded from backups like the vault), read by the
simulator test, and deleted when the run ends, on SIGTERM / SIGHUP / Ctrl-C too; anything a killed run
left there is deleted by the next run, by the vault's hourly sweep once it is an hour old, and by Delete Everything. Only records the vault still keeps are read (its window, a
purge, the device's current generation). The test writes aggregate counts only.

Usage (on the hub, Xcode app closed; xcodebuild only):
  python3 -I scripts/typing-replay.py score [--vault PATH] [--device ID] [--since YYYY-MM-DD]
  python3 -I scripts/typing-replay.py run [--vault PATH] [--device ID] [--typing-lm ZIP]
      [--limit WORDS] [--simulator "iPhone 17"] [--derived-data PATH] [--keep]
  python3 -I scripts/typing-replay.py reach [--vault PATH] [--device ID] [--since YYYY-MM-DD]
      [--simulator "iPhone 17"] [--derived-data PATH]
  python3 -I scripts/typing-replay.py self-test
`run` types every word and takes many minutes; `score` takes seconds, and `reach` seconds once built.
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
import tempfile
import time
import unittest

DEFAULT_VAULT = os.path.expanduser("~/Library/Application Support/Afterword/TrainingVault")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKAGE = os.path.join(ROOT, "Packages", "AfterwordKeyboardKit")
PUNCT = ".,!?;:)\"'”’…"
# The Duo's cover screen is 466 pt wide; iOS sets a third-party keyboard in from its sides.
COVER_SCREEN = (466.0, 678.0)
SCORED = ("kept", "fixed", "missed", "wrongFix", "undone")
WRONG = ("missed", "wrongFix", "undone")
# The most of its own letters a word can have taken back and still be the same word, repaired.
REPAIR_LETTERS = 3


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


def is_letters(text):
    return bool(text) and all(c.isalpha() or c in "'’" for c in text)


def backspaces(events):
    """How each finished word (by its `word_decision`'s index) was typed: "clean", "repaired" (one to
    `REPAIR_LETTERS` of its own letters taken back before space), "rewritten" (more than that),
    "afterSpace" (Backspace went back past its first letter, into a word already finished) or
    "untraced" (the letters logged aren't the word's: the cursor moved, or the app changed the text)."""
    out = {}
    own, erased, reopened = "", 0, False
    for index, event in enumerate(events):
        if event["kind"] == "word_decision":
            typed = event.get("typed") or ""
            if reopened:
                out[index] = "afterSpace"
            elif own == typed or (not erased and own and (own.endswith(typed) or typed.endswith(own))):
                out[index] = "clean" if not erased else "repaired" if erased <= REPAIR_LETTERS else "rewritten"
            else:
                out[index] = "untraced"
            continue
        if event["kind"] == "text" and own and not (event.get("before") or "").endswith(own):
            own, erased, reopened = "", 0, False
        if event["kind"] != "edit" or event["op"] in ("autocorrect_handfix", "kept_typed"):
            continue  # those two say what a word became: nothing was typed or erased
        inserted, deleted = event.get("inserted") or "", event.get("deleted") or ""
        if event["op"] == "insert" and is_letters(inserted):
            own += inserted
        elif event["op"] == "delete" and own and len(deleted) <= 1:
            own, erased = own[:-1], erased + 1
        else:
            # Anything else ends the word, or goes back into one already finished.
            own, erased, reopened = "", 0, event["op"] in ("delete", "delete_word")
    return out


def reach_in_log(event, meant):
    """Where the word meant stood in what the phone logged for a word: whether its strip, three readings or two
    near misses had it, and its place in the deeper list newer builds log (None: not there, including an empty
    candidates list; "unlogged": an older build with no candidates key)."""
    def texts(key):
        return [norm(c["text"] if isinstance(c, dict) else c) for c in event.get(key) or []]
    has_list = isinstance(event.get("candidates"), list)
    ranked = texts("candidates") if has_list else []
    return {
        "logged": meant in texts("strip") + texts("readings") + texts("nearMisses"),
        "rank": (ranked.index(meant) + 1 if meant in ranked else None) if has_list else "unlogged",
    }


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
        typed_how = backspaces(record["events"])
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
                    "backspaced": typed_how[ei],
                    "reach": reach_in_log(event, norm(final)) if kind_ in WRONG else None,
                    "posture": layout.get("posture"),
                    "split": bool(layout.get("split")),
                    "folded": layout.get("posture") == "cover" and not layout.get("split"),
                    "unfolded": layout.get("posture") in ("unfoldedWide", "unfoldedTall") or bool(layout.get("split")),
                    "layoutWidth": layout["width"],
                    "layoutHeight": layout["height"],
                    "handedOn": [c["text"] for key in ("readings", "nearMisses") for c in event.get(key) or []]
                    if kind_ in WRONG else None,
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
        scored = sum(counts.get(k, 0) for k in SCORED)
        cells = "".join(f"{counts.get(k, 0):>8} {counts.get(k, 0) / max(1, scored):>6.2%}" for k in WRONG)
        print(f"{name:<24}{scored:>8}{cells}")
    print("\n" + "\n".join(repair_lines([(name, repair_card(chosen)) for name, chosen in rows])))
    print("\n" + "\n".join(logged_reach_lines(words)))


def repair_card(words):
    """Scored words by how they were typed, and what became of the clean and the repaired ones."""
    scored = [w for w in words if w["labelKind"] in SCORED]
    def group(how):
        chosen = [w for w in scored if w["backspaced"] == how]
        return {"words": len(chosen), "wrong": sum(w["labelKind"] in WRONG for w in chosen)}
    return dict({"words": len(scored), "wrong": sum(w["labelKind"] in WRONG for w in scored)},
                **{how: group(how) for how in ("clean", "repaired", "rewritten", "afterSpace", "untraced")})


def repair_lines(cards):
    """`cards`: (name, `repair_card`, or the same counts from the replay)."""
    lines = [f"{'backspaced mid-word':<28}{'scored':>8}{'repaired':>10}{'per 100':>9}{'still wrong':>13}{'counted right':>15}"
             f"{'wrong or repaired per 100':>27}{'clean words wrong':>19}"]
    for name, card in cards:
        repaired, clean = card["repaired"], card["clean"]
        right = repaired["words"] - repaired["wrong"]
        share = 100 / max(1, card["words"])
        lines.append(f"{name:<28}{card['words']:>8}{repaired['words']:>10}{repaired['words'] * share:>9.1f}{repaired['wrong']:>13}{right:>15}"
                     f"{(card['wrong'] + right) * share:>27.1f}{clean['wrong']:>10} of {clean['words']:>5}")
    total = cards[-1][1]
    lines.append(f"({cards[-1][0]}: apart from these, {total['rewritten']['words']} words had more than {REPAIR_LETTERS} letters taken back, "
                 f"{total['afterSpace']['words']} were gone back into after their space, {total['untraced']['words']} can't be traced)")
    return lines


def logged_reach_lines(words):
    """The misses whose word meant was nowhere in the phone's own log."""
    misses = [w["reach"] for w in words if w["labelKind"] == "missed"]
    absent = sum(not r["logged"] for r in misses)
    deep = [r["rank"] for r in misses if r["rank"] != "unlogged"]
    lines = [f"misses whose word meant isn't in the phone's log (strip, 3 readings, 2 near misses): {absent} of {len(misses)} "
             f"({absent / max(1, len(misses)):.1%}); too short a list to say it was unreachable: see `reach`"]
    if deep:
        gone = sum(r is None for r in deep)
        lines.append(f"of the {len(deep)} logged with the deeper list: {gone} not on it ({gone / len(deep):.1%})")
    return lines


def reach_lines(name, card):
    """One configuration's misses by where the word meant stood in the decoder's list (`TypingReplayBenchTests.Reach`)."""
    lines = [f"can the decoder reach the word meant? ({name})", f"  {'':<52}" + "".join(f"{title:>16}" for title, _ in card)]
    rows = [("words", "missed or wrongly fixed"), ("notLogged", "not in the 3 readings and 2 near misses"),
            ("notInDeeperLog", "not in the 20 the phone's log keeps since CBT-177"),
            ("rank1to3", "on its whole list, 1st to 3rd"), ("rank4to10", "4th to 10th"), ("rank11to20", "11th to 20th"),
            ("rankPast20", "further down"), ("absent", "on no list"),
            ("absentNear", "- one or two edits from what was typed"),
            ("absentFar", "- three or more: seldom a slip of the thumbs"),
            ("absentUnknownWord", "- a word its word list lacks"),
            ("absentNotDecoded", "- it wasn't asked, e.g. one letter typed"),
            ("absentOffered", "(of those, in the strip all the same)"),
            ("pastShippedBeam", "(on its list only by a search wider than it ships)")]
    for key, text in rows:
        cells = "".join(f"{counts[key]:>8} {counts[key] / max(1, counts['words']):>6.1%} " for _, counts in card)
        lines.append(f"  {text:<52}{cells}")
    lines.append("  TapSpanNet-10M's bar is 25-30% of Missed on no list")
    return lines


def episodes_payload(stretches, skipped):
    return {
        "schema": "afterword.typing-replay.episodes",
        "v": 1,
        "coverScreen": list(COVER_SCREEN),
        "stretches": stretches,
        "skipped": skipped,
    }


def misses_payload(stretches):
    """The phone's own misses and wrong fixes, folded and unfolded, for `testReachOfLoggedMisses`."""
    return {"misses": [
        dict({key: w[key] for key in ("before", "typed", "taps", "posture", "layoutWidth", "layoutHeight", "keys", "handedOn")},
             meant=w["label"], kind=w["labelKind"], offered=w["reach"]["logged"], group="folded" if w["folded"] else "unfolded")
        for s in stretches for w in s["words"] if w["labelKind"] in ("missed", "wrongFix")
    ]}


def latest(stretches, limit):
    """The last `limit` words, in their stretches."""
    kept = []
    for stretch in reversed(stretches):
        if limit <= 0:
            break
        kept.append(dict(stretch, words=stretch["words"][-limit:]))
        limit -= len(kept[-1]["words"])
    return kept[::-1]


def write_private(path, payload):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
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


def print_reach(path):
    data = json.load(open(path))
    print("\n" + "\n".join(reach_lines("the phone's misses, from their logged taps", [
        (f"{title} {group}"[:15], data["reach"][kind][group]) for kind, title in (("missed", "Missed"), ("wrongFix", "WrongFix"))
        for group in ("folded", "unfolded", "all") if group in data["reach"].get(kind, {})])))
    print(f"  check: {data['handedOnAgain']} of the {data['handedOn']} readings the phone logged for these words are on the list again; "
          f"{data['otherLayout']} words left out, their keys not where this build puts them")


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
    main = data["configs"][0]
    if "reach" in main:
        print("\n" + "\n".join(reach_lines(main["name"], [
            (f"{kind} {split}", main["reach"][split][key]) for key, kind in (("missed", "Missed"), ("wrongFix", "WrongFix"))
            for split in ("holdout", "all")])))
        print("\n" + "\n".join(repair_lines([(split, main["backspaced"][split]) for split in ("training", "holdout", "all")])))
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
    """Episodes a killed run left behind: the next run removes them before writing its own. Only this script's folders:
    the hub's listening job works in `listen-*` ones beside them."""
    for leftover in glob.glob(os.path.join(vault, ".replay", "*")):
        if re.fullmatch(r"[0-9a-f]{16}", os.path.basename(leftover)):
            shutil.rmtree(leftover, ignore_errors=True)


def end_on_signals():
    """SIGTERM / SIGHUP end the run through its `finally`, so the episodes are deleted then too."""
    def stop(signum, _frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)


def run(args):
    end_on_signals()
    if args.command == "reach" or args.command == "run" and not args.keep:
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
    if args.command == "reach":
        summary(labelled, skipped)
        in_simulator(args, "testReachOfLoggedMisses", "TEST_RUNNER_AFTERWORD_TYPING_MISSES", misses_payload(labelled), print_reach)
        return
    episodes, skipped = folded_only(labelled, skipped)
    if args.limit:
        episodes = latest(episodes, args.limit)
    summary(episodes, skipped)
    scorecard(labelled)
    if not episodes:
        sys.exit("no replayable words in the vault")
    in_simulator(args, "testReplayBench", "TEST_RUNNER_AFTERWORD_TYPING_REPLAY", episodes_payload(episodes, skipped), print_results)


def in_simulator(args, test, variable, payload, show):
    """Runs one of `TypingReplayBenchTests` on `payload` (typed text: only under the vault, only while it runs) and
    shows the counts it writes."""
    keep = getattr(args, "keep", False)
    scratch = os.path.join(args.vault, ".replay", secrets.token_hex(8))
    episodes_path = os.path.join(scratch, "episodes.json")
    results_path = os.path.join(scratch, "results.json")
    try:
        write_private(episodes_path, payload)
        env = dict(os.environ)
        env[variable] = episodes_path
        env["TEST_RUNNER_AFTERWORD_TYPING_REPLAY_OUT"] = results_path
        if getattr(args, "typing_lm", None):
            env["TEST_RUNNER_HEX_TYPING_LM_ZIP"] = os.path.abspath(args.typing_lm)
        cmd = [
            "xcodebuild", "test", "-quiet",
            "-scheme", "AfterwordKeyboardKit",
            "-destination", f"platform=iOS Simulator,name={args.simulator}",
            "-only-testing:AfterwordKeyboardKitTests/TypingReplayBenchTests/" + test,
        ]
        if args.derived_data:
            cmd += ["-derivedDataPath", os.path.abspath(args.derived_data)]
        log = os.path.join(scratch, "xcodebuild.log")
        with open(log, "w") as handle:
            code = subprocess.run(cmd, cwd=PACKAGE, env=env, stdout=handle, stderr=subprocess.STDOUT).returncode
        if code != 0 or not os.path.exists(results_path):
            tail = open(log).read()[-3000:]
            # The log is the build's and the test's: it holds no typed text (the test prints counts only).
            sys.exit(f"replay failed (xcodebuild exit {code}):\n{tail}")
        show(results_path)
        if args.results:
            shutil.copyfile(results_path, args.results)
    finally:
        if not keep:
            shutil.rmtree(scratch, ignore_errors=True)


def self_test():
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(TypingReplayTests)
    return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1


def typing(script, typed):
    """Events for keys pressed one by one: "<" is Backspace, a capital "W" deletes a word. Ends with `typed` finished."""
    events = []
    for key in script:
        if key == "<":
            events.append({"kind": "edit", "op": "delete", "deleted": "x"})
        elif key == "W":
            events.append({"kind": "edit", "op": "delete_word", "deleted": "word "})
        else:
            events.append({"kind": "edit", "op": "insert", "inserted": key})
    return events + [{"kind": "word_decision", "typed": typed}]


class TypingReplayTests(unittest.TestCase):
    def how(self, script, typed):
        events = typing(script, typed)
        return backspaces(events)[len(events) - 1]

    def test_letters_taken_back_before_space_are_a_repair(self):
        self.assertEqual(self.how("the", "the"), "clean")
        self.assertEqual(self.how("say thr<e", "the"), "repaired")
        self.assertEqual(self.how("r<the", "the"), "repaired")  # its first letter
        self.assertEqual(self.how("tge<<he", "the"), "repaired")
        self.assertEqual(self.how("don't<t", "don't"), "repaired")
        self.assertEqual(self.how("thanks<<<<ese", "these"), "rewritten")

    def test_going_back_past_the_space_is_not_mid_word(self):
        self.assertEqual(self.how("teh <<<he", "the"), "afterSpace")
        self.assertEqual(self.how("the r<<n", "n"), "afterSpace")
        self.assertEqual(self.how("teh Wthe", "the"), "afterSpace")
        self.assertEqual(self.how("teh <<<he next", "next"), "clean")  # the word after it starts fresh

    def test_notes_and_cleared_fields(self):
        note = {"kind": "edit", "op": "autocorrect_handfix", "deleted": "the", "inserted": "tea"}
        events = typing("te<ea", "tea")
        self.assertEqual(backspaces(events[:-1] + [note] + events[-1:])[6], "repaired")
        # Sent mid-word: what was typed before belongs to the message that went.
        sent = typing("wor<", "")[:-1] + [{"kind": "text"}] + typing("hi", "hi")
        self.assertEqual(backspaces(sent)[len(sent) - 1], "clean")
        self.assertEqual(self.how("ab<", "zebra"), "untraced")

    def test_repairs_are_counted_beside_the_scorecard_not_in_it(self):
        def words(kind, how, count):
            return [{"labelKind": kind, "backspaced": how}] * count
        card = repair_card(words("kept", "clean", 90) + words("missed", "clean", 4) + words("kept", "repaired", 5)
                           + words("undone", "repaired", 1) + words("rewrite", "repaired", 7) + words("unresolved", "clean", 9))
        self.assertEqual((card["words"], card["wrong"]), (100, 5))
        self.assertEqual(card["repaired"], {"words": 6, "wrong": 1})
        self.assertEqual(card["clean"], {"words": 94, "wrong": 4})
        row = repair_lines([("all", card)])[1].split()
        self.assertEqual(row, ["all", "100", "6", "6.0", "1", "5", "10.0", "4", "of", "94"])

    def test_the_latest_words_keep_their_stretches(self):
        stretches = [{"index": i, "words": list(words)} for i, words in enumerate(("abc", "de", "f"))]
        self.assertEqual(latest(stretches, 4), [{"index": 0, "words": ["c"]}, {"index": 1, "words": ["d", "e"]}, {"index": 2, "words": ["f"]}])
        self.assertEqual(latest(stretches, 99), stretches)

    def test_the_sweep_leaves_the_listening_jobs_folders(self):
        with tempfile.TemporaryDirectory() as vault:
            for name in ("listen-k1gx2wf6", secrets.token_hex(8)):
                os.makedirs(os.path.join(vault, ".replay", name))
            sweep_leftovers(vault)
            self.assertEqual(os.listdir(os.path.join(vault, ".replay")), ["listen-k1gx2wf6"])

    def test_reach_in_the_phones_log(self):
        old = {"strip": ["thr"], "readings": [{"text": "three"}], "nearMisses": [{"text": "The"}]}
        self.assertEqual(reach_in_log(old, "the"), {"logged": True, "rank": "unlogged"})
        deeper = {"readings": [{"text": "three"}], "candidates": [{"text": "three"}, {"text": "thru"}, {"text": "the"}]}
        empty_list = {"readings": [], "candidates": []}
        self.assertEqual(reach_in_log(deeper, "the"), {"logged": False, "rank": 3})
        self.assertEqual(reach_in_log(deeper, "tea"), {"logged": False, "rank": None})
        self.assertEqual(reach_in_log(empty_list, "tea"), {"logged": False, "rank": None})
        misses = [{"labelKind": "missed", "reach": reach_in_log(e, w)} for e, w in ((old, "the"), (deeper, "the"), (deeper, "tea"), (empty_list, "tea"))]
        lines = logged_reach_lines(misses)
        self.assertIn("3 of 4 (75.0%)", lines[0])
        self.assertIn("of the 3 logged with the deeper list: 2 not on it (66.7%)", lines[1])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("run")
    p.add_argument("--vault", default=DEFAULT_VAULT)
    p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
    p.add_argument("--typing-lm", help="HexTypingLM-38M-v1-fp16.zip, to replay with Smart context autocorrect on")
    p.add_argument("--limit", type=int, help="only the latest so many words: a quick check, not a score")
    p.add_argument("--keep", action="store_true",
                   help="keep the scratch episodes under the vault's .replay/ (the next run, the vault's hourly sweep "
                        "after an hour, or Delete Everything deletes them)")
    p = sub.add_parser("score", help="only the scorecard from the phone's own log, folded and unfolded: reads the vault, "
                                     "writes nothing, starts no simulator")
    p.add_argument("--vault", default=DEFAULT_VAULT)
    p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
    p.add_argument("--since", help="only stretches from this local day on (YYYY-MM-DD)")
    p = sub.add_parser("reach", help="only where the word meant stood in the decoder's list, for the phone's own misses, folded "
                                     "and unfolded, from their logged taps: types nothing, so it takes seconds once built")
    p.add_argument("--vault", default=DEFAULT_VAULT)
    p.add_argument("--device", help="vault device id (default: every device with keystrokes)")
    p.add_argument("--since", help="only stretches from this local day on (YYYY-MM-DD)")
    for p in (sub.choices["run"], p):
        p.add_argument("--simulator", default="iPhone 17")
        p.add_argument("--derived-data", help="build in this folder (xcodebuild's -derivedDataPath)")
        p.add_argument("--results", help="also copy the aggregate results JSON (counts only) here")
    sub.add_parser("self-test", help="run the offline unit tests")
    args = parser.parse_args()
    if args.command == "self-test":
        sys.exit(self_test())
    run(args)


if __name__ == "__main__":
    main()
