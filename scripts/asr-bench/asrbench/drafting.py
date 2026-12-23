"""Engine drafts for the private gold set: run three or more engine families over unlabeled excerpts through the
Mac app's `--verify-asr-bench --bench-path recording` (installed models only, never a download), keep each
transcript privately in the vault, and build each excerpt's disagreement-span draft (asrbench/spans.py).

The draft (`draft.json`, what the labeling page reads) names no engine; which families seeded it is kept in
`draft-meta.json`, which the page never sees, and recorded with the saved reference as provenance.
"""

import json
import re
import subprocess
from collections import Counter
from pathlib import Path

from . import spans
from .audio import seeded_rng
from .scoring import MODEL_FAMILY
from .util import canonical_json, sha256_file, sha256_text
from .vault import iso

DEFAULT_ENGINES = ("cohere-2b", "parakeet", "large-v3-v20240930_turbo")
OPTIONAL_ENGINES = ("apple-speech",)
MIN_FAMILIES = 3
HYP_SCHEMA = "afterword.bench-vault.hyp/1"


def engine_key(name):
    return re.sub(r"[^A-Za-z0-9._-]", "_", name)


def _base(app, engine, manifest, out, cohere_root, scratch):
    # --seed-demo: the app opens its demo library, never the real one; it reads the installed models either way.
    # --bench-scratch-dir: the app warms up on synthetic audio and keeps any audio it writes under the vault's
    # scratch folder (never the system temp folder).
    cmd = [str(app), "--seed-demo", "-ApplePersistenceIgnoreState", "YES", "--verify-asr-bench", str(manifest),
           "--bench-engine", engine, "--json-out", str(out), "--bench-path", "recording",
           "--bench-scratch-dir", str(Path(scratch) / "app")]
    if cohere_root:
        cmd += ["--cohere-models-root", str(cohere_root)]
    return cmd


def describe(app, engine, scratch, cohere_root=None):
    out = Path(scratch) / f"describe-{engine_key(engine)}.json"
    subprocess.run(_base(app, engine, "/dev/null", out, cohere_root, scratch) + ["--bench-describe"],
                   capture_output=True, text=True, timeout=600)
    if not out.exists():
        raise RuntimeError("the app didn't describe this engine")
    return json.loads(out.read_text())


def run_engine(app, engine, clips, scratch, cohere_root=None, log_path=None, timeout=None):
    """Rows (one per clip, `error` rows included) from the app for [(excerpt id, wav path)]."""
    manifest = Path(scratch) / f"manifest-{engine_key(engine)}.jsonl"
    rows_path = Path(scratch) / f"rows-{engine_key(engine)}.jsonl"
    manifest.write_text("".join(json.dumps({"id": cid, "wav": str(wav)}) + "\n" for cid, wav in clips))
    proc = subprocess.run(_base(app, engine, manifest, rows_path, cohere_root, scratch), capture_output=True,
                          text=True, timeout=timeout)
    if log_path:
        Path(log_path).write_text(proc.stdout[-20000:] + proc.stderr[-20000:])
    rows = []
    if rows_path.exists():
        for line in rows_path.read_text().splitlines():
            if line.strip():
                rows.append(json.loads(line))
    return rows, proc.returncode


def keyboard_keys():
    """keys_for() for spans.hyp_tokens: each word through the keyboard-bench normalizer on its own."""
    from .textnorm import KeyboardBenchNormalizer
    normalizer = KeyboardBenchNormalizer()
    return lambda words: [" ".join(w) for w in normalizer.normalize_many(words)]


def draft(vault, app, engines=DEFAULT_ENGINES, optional=OPTIONAL_ENGINES, cohere_root=None, redraft=False,
          limit=None, keys_for=None, progress=print):
    """Collects missing transcripts and drafts every visible excerpt that has none (with `redraft`, also redrafts
    excerpts nobody has opened or labeled). Returns counts (no private text)."""
    counts = Counter()
    targets = []
    for meta in vault.excerpts():
        if meta.get("visibility") != "visible":
            continue
        excerpt_id = meta["excerpt_id"]
        has_draft = vault.has(excerpt_id, "draft.json")
        untouched = not meta.get("seen_at") and not vault.has(excerpt_id, "reference.json")
        if not has_draft or (redraft and untouched):
            targets.append(meta)
    if limit is not None:
        targets = targets[:limit]
    counts["excerpts to draft"] = len(targets)
    if not targets:
        return counts
    app_sha = sha256_file(app)
    order = []
    with vault.scratch(prefix="draft-") as scratch:
        (scratch / "app").mkdir(mode=0o700)
        for engine in list(engines) + list(optional):
            required = engine in engines
            try:
                described = describe(app, engine, scratch, cohere_root)
            except (RuntimeError, ValueError, subprocess.SubprocessError, OSError):
                counts[f"engine unavailable: {engine}"] += 1
                progress(f"{'SKIP' if required else 'skip (optional)'} {engine}: the app couldn't describe it")
                continue
            if described.get("installed") is False:
                counts[f"engine not installed: {engine}"] += 1
                progress(f"{'SKIP' if required else 'skip (optional)'} {engine}: not installed (never downloaded)")
                continue
            if not described.get("scratch_dir"):
                counts[f"app build lacks --bench-scratch-dir: {engine}"] += 1
                progress(f"SKIP {engine}: this app build doesn't support --bench-scratch-dir, so private audio could "
                         "land in the system temp folder; rebuild it")
                continue
            engine_id = described.get("engine_id") or engine
            family = MODEL_FAMILY.get(engine_id, engine_id)
            canonical = described.get("canonical") or engine
            key = engine_key(canonical)
            order.append((key, family))
            need = [m for m in targets if not _ok(vault.read(m["excerpt_id"], f"hyps/{key}.json"))]
            if not need:
                continue
            progress(f"{canonical}: transcribing {len(need)} excerpts")
            rows, code = run_engine(app, engine, [(m["excerpt_id"], vault.excerpt_dir(m["excerpt_id"]) / "audio.wav")
                                                  for m in need], scratch, cohere_root,
                                    log_path=vault.logs_dir / f"draft-{key}.log")
            by_id = {row.get("id"): row for row in rows}
            for meta in need:
                row = by_id.get(meta["excerpt_id"]) or {"error": f"no row (app exit {code})"}
                vault.write(meta["excerpt_id"], f"hyps/{key}.json", {
                    "schema": HYP_SCHEMA, "engine_arg": engine, "canonical": canonical, "engine_id": engine_id,
                    "family": family, "variant": described.get("variant"), "model_dir": described.get("model_dir"),
                    "app_sha256": app_sha, "created": iso(vault.now()), "hyp": row.get("hyp"),
                    "segments": row.get("segments"), "error": row.get("error"), "path": row.get("path")})
                counts["transcripts ok" if _ok(row) else "transcripts failed"] += 1
        keys_for = keys_for or keyboard_keys()
        for meta in targets:
            made = build_one(vault, meta, order, keys_for)
            counts["drafted" if made else f"not enough families (< {MIN_FAMILIES})"] += 1
    return counts


def _ok(row):
    return bool(row) and not row.get("error") and isinstance(row.get("hyp"), str)


def build_one(vault, meta, order, keys_for):
    """Writes draft.json + draft-meta.json from one transcript per family (the first engine in `order` that has
    one). Returns False with fewer than MIN_FAMILIES families."""
    excerpt_id = meta["excerpt_id"]
    chosen = {}
    hyp_dir = vault.excerpt_dir(excerpt_id) / "hyps"
    available = {p.stem: vault.read(excerpt_id, f"hyps/{p.name}") for p in sorted(hyp_dir.glob("*.json"))} \
        if hyp_dir.exists() else {}
    ranked = [key for key, _ in order] + sorted(k for k in available if k not in {key for key, _ in order})
    for key in ranked:
        record = available.get(key)
        if _ok(record) and record["family"] not in chosen:
            chosen[record["family"]] = record
    if len(chosen) < MIN_FAMILIES:
        return False
    families = sorted(chosen)
    tokens = [spans.hyp_tokens(chosen[f]["hyp"], chosen[f].get("segments"), meta["dur_s"], keys_for) for f in families]
    rng = seeded_rng("afterword-private-gold-shuffle", vault.shuffle_seed(excerpt_id))
    result = spans.build_draft(tokens, meta["dur_s"], rng)
    result["excerpt_id"] = excerpt_id
    vault.write(excerpt_id, "draft.json", result)
    vault.write(excerpt_id, "draft-meta.json", {
        "families": families, "engines": [chosen[f]["canonical"] for f in families],
        "draft_sha256": sha256_text(canonical_json(result)), "created": iso(vault.now()), "stats": result["stats"]})
    return True
