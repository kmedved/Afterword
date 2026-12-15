"""Disagreement-span drafts for the private gold set, and the audit's shared-miss math.

A draft starts from three or more engine families' transcripts of one excerpt:

1. Each transcript becomes tokens (whitespace words) with a comparison key: the keyboard-bench normalizer applied
   to the single word ("20" and "twenty" agree, "Hello," and "hello" agree). Words whose key is empty (fillers,
   bare punctuation) are dropped; both scoring normalizers drop them too.
2. The pivot is the transcript closest to all the others (smallest summed word edit distance). Every other
   transcript is aligned to it with `align.align` (exact minimum edit distance).
3. A pivot word is agreed when every other transcript matched it exactly. An agreement region is a run of agreed
   words with nothing inserted between them by anyone. Everything between two agreement regions is one
   disagreement span; each family's alternative is its words there.
4. Alternatives with the same keys collapse into one option; options are shown in lowercase without surrounding
   punctuation (so house style doesn't hint at the engine) and shuffled per span with a seeded RNG. The draft
   names no engine and doesn't say how many families backed an option.

Times come from the engines' segment timings (words spread evenly inside a segment) where the transcript's words
match its segments, else from the word's position in the transcript times the excerpt length.

The audit compares a from-scratch reference with the draft's agreement regions only: spans become wildcards that
absorb any reference words, so what's left counts exactly the words every family agreed on and got wrong (plus
reference words all of them missed inside an agreement region): what span labeling can't catch.
"""

import re
from collections import namedtuple

from . import align
from .suite import UNSURE_TOKEN

DRAFT_SCHEMA = "afterword.bench-vault.draft/1"
Token = namedtuple("Token", "text key start end")
EMPTY_OPTION = ""


def display_word(text):
    """Lowercase, without leading or trailing punctuation (inner apostrophes, hyphens and decimals stay)."""
    return re.sub(r"^[^\w']+|[^\w']+$", "", text.lower().replace("’", "'"))


def hyp_tokens(hyp, segments, dur_s, keys_for):
    """Tokens with keys and times. `keys_for(words)` returns one key string per word ("" to drop it)."""
    words = (hyp or "").split()
    pieces = []
    seg_words = [(seg, (seg.get("text") or "").split()) for seg in (segments or [])]
    timed = seg_words and all("s" in seg and "e" in seg for seg, _ in seg_words)
    if timed and [w for _, ws in seg_words for w in ws] == words:
        for seg, ws in seg_words:
            start, end = seg["s"] / 1000.0, max(seg["e"], seg["s"]) / 1000.0
            for k, word in enumerate(ws):
                pieces.append((word, start + (end - start) * k / len(ws), start + (end - start) * (k + 1) / len(ws)))
    else:
        for k, word in enumerate(words):
            pieces.append((word, dur_s * k / len(words), dur_s * (k + 1) / len(words)))
    keys = keys_for([p[0] for p in pieces]) if pieces else []
    return [Token(text, key, round(start, 3), round(end, 3)) for (text, start, end), key in zip(pieces, keys) if key]


def pick_pivot(keys):
    """Index of the transcript with the smallest summed edit distance to the others (lowest index on ties)."""
    totals = [sum(align.distance(keys[a], keys[b]) for b in range(len(keys)) if b != a) for a in range(len(keys))]
    return min(range(len(keys)), key=lambda a: (totals[a], a))


def _project(pivot_keys, other_keys):
    """For each pivot word: the other's aligned token index (or None) and whether it matched; and per gap g (before
    pivot word g, g == n is the end) the other's inserted token indices."""
    n = len(pivot_keys)
    at, matched, inserted = [None] * n, [False] * n, [[] for _ in range(n + 1)]
    i = j = 0
    for op in align.align(pivot_keys, other_keys).ops:
        if op in "CS":
            at[i], matched[i] = j, op == "C"
            i, j = i + 1, j + 1
        elif op == "D":
            i += 1
        else:
            inserted[i].append(j)
            j += 1
    return at, matched, inserted


def build_draft(token_lists, dur_s, rng):
    """The draft for one excerpt from >= 2 token lists (one per family, in any order). Returns a dict with
    `items` (text and span items, in order) and `stats`; nothing in it identifies a family."""
    if len(token_lists) < 2:
        raise ValueError("a draft needs at least two transcripts")
    keys = [[t.key for t in tokens] for tokens in token_lists]
    pivot = pick_pivot(keys)
    pivot_tokens = token_lists[pivot]
    n = len(pivot_tokens)
    others = [o for o in range(len(token_lists)) if o != pivot]
    projected = {o: _project(keys[pivot], keys[o]) for o in others}
    agreed = [all(projected[o][1][i] for o in others) for i in range(n)]
    gap_busy = [any(projected[o][2][g] for o in others) for g in range(n + 1)]
    anchors = [i for i in range(n) if agreed[i]]

    def alternative(h, a, b):
        if h == pivot:
            return [pivot_tokens[i] for i in range(a + 1, b)]
        at, _, inserted = projected[h]
        picked = list(inserted[a + 1])
        for i in range(a + 1, b):
            if at[i] is not None:
                picked.append(at[i])
            picked.extend(inserted[i + 1])
        return [token_lists[h][j] for j in picked]

    items, run, spans = [], [], 0

    def flush():
        if run:
            items.append({"type": "text", "text": " ".join(pivot_tokens[i].text for i in run),
                          "start_s": pivot_tokens[run[0]].start, "end_s": pivot_tokens[run[-1]].end})
            run.clear()

    bounds = [-1] + anchors + [n]
    span_words = 0
    for a, b in zip(bounds, bounds[1:]):
        if b > a + 1 or gap_busy[b]:
            flush()
            alternatives = [alternative(h, a, b) for h in range(len(token_lists))]
            options = {}
            for tokens in alternatives:
                key = tuple(t.key for t in tokens)
                shown = " ".join(display_word(t.text) for t in tokens).strip()
                options[key] = min(options.get(key, shown), shown)
            texts = sorted(set(options.values()))
            rng.shuffle(texts)
            timed = [t for tokens in alternatives for t in tokens]
            start = min((t.start for t in timed), default=pivot_tokens[a].end if a >= 0 else 0.0)
            end = max((t.end for t in timed), default=pivot_tokens[b].start if b < n else dur_s)
            items.append({"type": "span", "n": spans, "options": texts, "start_s": round(start, 3),
                          "end_s": round(max(end, start), 3)})
            spans += 1
            span_words += b - a - 1
        if b < n:
            run.append(b)
    flush()
    return {"schema": DRAFT_SCHEMA, "dur_s": dur_s, "items": items,
            "stats": {"pivot_words": n, "agreed_words": len(anchors), "span_pivot_words": span_words, "spans": spans,
                      "families": len(token_lists)}}


def shared_misses(reference_text, draft, normalizer):
    """Errors of the draft's agreement regions against a from-scratch reference, under one normalizer.

    Spans (and unsure marks in the reference) are wildcards. Returns counts: `errors` (S + D + I outside
    wildcards), `agreement_ref_words` (reference words aligned to agreement regions), `ref_words` (all reference
    words except unsure marks), and S/D/I."""
    texts = [item["text"] for item in draft["items"] if item["type"] == "text"]
    normalized = normalizer.normalize_many(texts + [reference_text or ""])
    ref = normalized[-1]
    regions = iter(normalized[:-1])
    hyp = []
    for item in draft["items"]:
        if item["type"] == "text":
            hyp.extend(next(regions))
        elif not hyp or hyp[-1] != UNSURE_TOKEN:
            hyp.append(UNSURE_TOKEN)
    result = align.align_wildcards(ref, hyp, UNSURE_TOKEN)
    return {"errors": result.substitutions + result.deletions + result.insertions,
            "agreement_ref_words": result.hits + result.substitutions + result.deletions,
            "ref_words": sum(1 for w in ref if w != UNSURE_TOKEN),
            "S": result.substitutions, "D": result.deletions, "I": result.insertions}
