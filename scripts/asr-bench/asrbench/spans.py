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
4. Each alternative is shown exactly as its engine wrote it (casing, punctuation and symbols like "$" kept, so
   what gets saved is never a normalized stand-in); only exact duplicates collapse. Options are shuffled per span
   with a seeded RNG. The draft names no engine and doesn't say how many families backed an option.

Times come from the engines' segment timings (words spread evenly inside a segment) where the transcript's words
match its segments, else from the word's position in the transcript times the excerpt length.

The audit compares a from-scratch reference with the draft's agreement regions only. Regions stay anchored in
order; each span stands in for at most as many reference words as its longest alternative (after normalization),
so a span can't swallow words that belong to its neighbors. What's left counts the words every family agreed on
and got wrong, plus reference words all of them missed: what span labeling can't catch.
"""

from collections import namedtuple

from . import align
from .suite import UNSURE_TOKEN

DRAFT_SCHEMA = "afterword.bench-vault.draft/1"
Token = namedtuple("Token", "text key start end")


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
            texts = sorted({" ".join(t.text for t in tokens) for tokens in alternatives})  # raw; exact dupes only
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

    Agreement words align in order; a span absorbs 0..k reference words, k = its longest alternative's normalized
    length (bounded, so a span never eats a neighbor's words); unsure marks in the reference absorb agreement words
    (that audio can't be judged). Returns counts: `errors` (S + D + I outside spans and unsure marks),
    `agreement_ref_words` (reference words aligned to agreement words, or missed outside any span), `ref_words`
    (all reference words except unsure marks), and S/D/I."""
    texts = [item["text"] for item in draft["items"] if item["type"] == "text"]
    options = [opt for item in draft["items"] if item["type"] == "span" for opt in item["options"]]
    normalized = normalizer.normalize_many(texts + options + [reference_text or ""])
    ref = normalized[-1]
    regions = iter(normalized[:len(texts)])
    option_words = iter(normalized[len(texts):-1])
    units = []  # ("w", word) or ("span", most reference words it may stand for)
    for item in draft["items"]:
        if item["type"] == "text":
            units.extend(("w", word) for word in next(regions))
        else:
            lengths = [len(next(option_words)) for _ in item["options"]]
            units.append(("span", max(lengths, default=0)))
    S, D, I, C = _anchored_alignment(ref, units)
    return {"errors": S + D + I, "agreement_ref_words": C + S + D,
            "ref_words": sum(1 for w in ref if w != UNSURE_TOKEN), "S": S, "D": D, "I": I}


def _anchored_alignment(ref, units):
    """(S, D, I, C) of the cheapest in-order alignment of reference words to agreement words and bounded spans."""
    n, m = len(ref), len(units)
    unsure = [w == UNSURE_TOKEN for w in ref]
    big = n + m + 1
    cost = [[big] * (n + 1) for _ in range(m + 1)]  # cost[j][i]: units[:j] against ref[:i]
    back = [[None] * (n + 1) for _ in range(m + 1)]
    cost[0][0] = 0
    for j in range(m + 1):
        row, prev = cost[j], cost[j - 1] if j else None
        kind, value = units[j - 1] if j else (None, None)
        for i in range(n + 1):
            if i == 0 and j == 0:
                continue
            best, move = big, None
            if kind == "span":
                for t in range(0, min(value, i) + 1):  # the span stands for ref[i-t:i]
                    if prev[i - t] < best:
                        best, move = prev[i - t], ("span", t)
            elif kind == "w":
                if i:
                    step = 0 if unsure[i - 1] or ref[i - 1] == value else 1
                    if prev[i - 1] + step < best:
                        best, move = prev[i - 1] + step, ("diag", step)
                step = 0 if i and unsure[i - 1] else 1  # an agreement word with no reference word (I)
                if prev[i] + step < best:
                    best, move = prev[i] + step, ("ins", step)
            if i:
                step = 0 if unsure[i - 1] else 1  # a reference word every family missed (D)
                if row[i - 1] + step < best:
                    best, move = row[i - 1] + step, ("del", step)
            row[i], back[j][i] = best, move
    S = D = I = C = 0
    j, i = m, n
    while i or j:
        move, amount = back[j][i]
        if move == "span":
            i, j = i - amount, j - 1
        elif move == "diag":
            if not unsure[i - 1]:
                S, C = S + amount, C + (1 - amount)
            i, j = i - 1, j - 1
        elif move == "ins":
            I += amount
            j -= 1
        else:
            D += amount
            i -= 1
    return S, D, I, C
