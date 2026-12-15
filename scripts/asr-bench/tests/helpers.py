"""Small fixtures shared by the bench's tests (standard library only, no files outside a temp dir)."""

from asrbench.suite import Suite, finish_row


class FakeNormalizer:
    """Lowercases and splits, optionally mapping words (so two normalizers can disagree)."""

    def __init__(self, name, version, mapping=None):
        self.name = name
        self.version = version
        self.mapping = mapping or {}

    def normalize_many(self, texts):
        return [[self.mapping.get(w, w) for w in (t or "").lower().replace(",", "").replace(".", "").split()] for t in texts]


def normalizers():
    return {"keyboard-bench": FakeNormalizer("keyboard-bench", "keyboard-bench/test"),
            "whisper-en": FakeNormalizer("whisper-en", "whisper-en/test", {"colour": "color"})}


def row(clip_id, ref, cluster="c1", stratum="s", provenance="human-checked", dur=5.0, audio_sha="a" * 64, **extra):
    base = {"id": clip_id, "audio": f"audio/{clip_id}.aac", "codec": "adts-aac", "dur_s": dur, "ref_text": ref,
            "ref_provenance": provenance, "cluster_id": cluster, "stratum": stratum, "audio_sha256": audio_sha}
    base.update(extra)
    return finish_row(base)


def suite(rows, suite_id="test-suite", kind="dictation"):
    meta = {"schema": "afterword.asr-bench.suite/1", "suite_id": suite_id, "version": 1, "created": "test", "license": "test",
            "sources": [], "privacy_tier": "public", "encoder": {}, "normalizers": [], "kind": kind}
    return Suite("/nonexistent", meta, list(rows))
