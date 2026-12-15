"""Exact word alignment (unit-cost Levenshtein) fast enough for hour-long meetings in pure Python.

1. The exact edit distance comes from Hyyrö/Myers bit-parallel dynamic programming on Python integers
   (one pass over the hypothesis, each step a handful of big-integer operations).
2. An alignment is built from difflib's matching blocks with an exact banded DP inside every gap between them.
3. If that alignment's cost isn't the exact distance (anchors can be misplaced on repetitive text), the whole
   pair is re-aligned with a banded DP whose band is derived from the exact distance, which provably contains
   every optimal path. So the reported errors are always the true minimum; only the S/D/I split among several
   equally cheap alignments can depend on tie-breaking (substitution/match first, then deletion, then insertion).
"""

import difflib
from collections import namedtuple

Alignment = namedtuple("Alignment", "substitutions deletions insertions hits ops")


def distance(ref, hyp):
    """Exact Levenshtein distance between two word lists (bit-parallel, Hyyrö 2001)."""
    m = len(ref)
    if m == 0:
        return len(hyp)
    if not hyp:
        return m
    peq = {}
    for i, word in enumerate(ref):
        peq[word] = peq.get(word, 0) | (1 << i)
    full = (1 << m) - 1
    top = 1 << (m - 1)
    pv, mv, score = full, 0, m
    for word in hyp:
        eq = peq.get(word, 0)
        xv = eq | mv
        xh = (((((eq & pv) + pv) & full) ^ pv) | eq)
        ph = mv | (~(xh | pv) & full)
        mh = pv & xh
        if ph & top:
            score += 1
        elif mh & top:
            score -= 1
        ph = ((ph << 1) | 1) & full
        mh = (mh << 1) & full
        pv = mh | (~(xv | ph) & full)
        mv = ph & xv
    return score


def _banded(ref, hyp, cost):
    """Optimal alignment ops given the exact cost: cells off diagonals [lo, hi] can't be on an optimal path."""
    m, n = len(ref), len(hyp)
    if m == 0:
        return "I" * n
    if n == 0:
        return "D" * m
    slack = (cost - abs(n - m)) // 2
    lo = min(0, n - m) - slack
    hi = max(0, n - m) + slack
    big = m + n + 1
    width = hi - lo + 1
    # back[i][j - i - lo] in {0: diag, 1: up (deletion), 2: left (insertion)}
    back = [bytearray(width) for _ in range(m + 1)]
    prev = [big] * width
    for j in range(0, min(n, hi) + 1):
        if lo <= j <= hi:
            prev[j - lo] = j
            back[0][j - lo] = 2
    for i in range(1, m + 1):
        cur = [big] * width
        word = ref[i - 1]
        row = back[i]
        j_start = max(0, i + lo)
        j_end = min(n, i + hi)
        for j in range(j_start, j_end + 1):
            k = j - i - lo
            best = big
            move = 0
            if j > 0:
                # diagonal: same k in prev row
                diag = prev[k]
                if diag < big:
                    best = diag + (word != hyp[j - 1])
                    move = 0
            # up: (i-1, j) -> k + 1 in prev row
            if k + 1 < width:
                up = prev[k + 1] + 1
                if up < best:
                    best, move = up, 1
            # left: (i, j-1) -> k - 1 in this row
            if j > 0 and k - 1 >= 0:
                left = cur[k - 1] + 1
                if left < best:
                    best, move = left, 2
            cur[k] = best
            row[k] = move
        prev = cur
    ops = []
    i, j = m, n
    while i > 0 or j > 0:
        move = back[i][j - i - lo]
        if i == 0:
            move = 2
        elif j == 0:
            move = 1
        if move == 0:
            ops.append("C" if ref[i - 1] == hyp[j - 1] else "S")
            i, j = i - 1, j - 1
        elif move == 1:
            ops.append("D")
            i -= 1
        else:
            ops.append("I")
            j -= 1
    return "".join(reversed(ops))


def _summary(ops):
    return Alignment(ops.count("S"), ops.count("D"), ops.count("I"), ops.count("C"), ops)


def align(ref, hyp):
    """Exact minimum-cost alignment of two word lists, with its operation string (C/S/D/I in order)."""
    ref, hyp = list(ref), list(hyp)
    exact = distance(ref, hyp)
    pieces = []
    i = j = 0
    for block in difflib.SequenceMatcher(None, ref, hyp).get_matching_blocks():
        gap_r, gap_h = ref[i:block.a], hyp[j:block.b]
        pieces.append(_banded(gap_r, gap_h, distance(gap_r, gap_h)))
        pieces.append("C" * block.size)
        i, j = block.a + block.size, block.b + block.size
    ops = "".join(pieces)
    result = _summary(ops)
    if result.substitutions + result.deletions + result.insertions != exact:
        result = _summary(_banded(ref, hyp, exact))
    return result


def align_wildcards(ref, hyp, wildcard):
    """Minimum-cost alignment where `wildcard` tokens on either side match any run of the other side's tokens
    (including none) at no cost: an unsure stretch of a reference, or a disagreement span standing in for words
    nobody resolved. Plain O(nm) DP (only used when a wildcard is present).

    Ops: C/S/D/I as in `align`, plus "w" for every step that involves a wildcard (a wildcard token itself, or a
    token a wildcard absorbed); "w" steps cost nothing and count as nothing. Ties prefer the diagonal, then a
    deletion, then an insertion, like `align`."""
    ref, hyp = list(ref), list(hyp)
    m, n = len(ref), len(hyp)
    ref_wild = [w == wildcard for w in ref]
    hyp_wild = [w == wildcard for w in hyp]
    big = m + n + 1
    cost = [[big] * (n + 1) for _ in range(m + 1)]
    back = [bytearray(n + 1) for _ in range(m + 1)]  # 0 diag, 1 up (ref token), 2 left (hyp token)
    cost[0][0] = 0
    for i in range(m + 1):
        row, prev = cost[i], cost[i - 1] if i else None
        for j in range(n + 1):
            if i == 0 and j == 0:
                continue
            best, move = big, 0
            if i and j:
                step = 0 if (ref_wild[i - 1] or hyp_wild[j - 1] or ref[i - 1] == hyp[j - 1]) else 1
                best, move = prev[j - 1] + step, 0
            if i:
                up = prev[j] + (0 if ref_wild[i - 1] or (j and hyp_wild[j - 1]) else 1)
                if up < best:
                    best, move = up, 1
            if j:
                left = row[j - 1] + (0 if hyp_wild[j - 1] or (i and ref_wild[i - 1]) else 1)
                if left < best:
                    best, move = left, 2
            row[j], back[i][j] = best, move
    ops = []
    i, j = m, n
    while i > 0 or j > 0:
        move = back[i][j] if i and j else (1 if i else 2)
        if move == 0:
            if ref_wild[i - 1] or hyp_wild[j - 1]:
                ops.append("w")
            else:
                ops.append("C" if ref[i - 1] == hyp[j - 1] else "S")
            i, j = i - 1, j - 1
        elif move == 1:
            ops.append("w" if ref_wild[i - 1] or (j and hyp_wild[j - 1]) else "D")
            i -= 1
        else:
            ops.append("w" if hyp_wild[j - 1] or (i and ref_wild[i - 1]) else "I")
            j -= 1
    return _summary("".join(reversed(ops)))


def naive_alignment_cost(ref, hyp):
    """Textbook O(nm) DP, for tests."""
    prev = list(range(len(hyp) + 1))
    for i, word in enumerate(ref, 1):
        cur = [i]
        for j, other in enumerate(hyp, 1):
            cur.append(min(cur[-1] + 1, prev[j] + 1, prev[j - 1] + (word != other)))
        prev = cur
    return prev[-1]
