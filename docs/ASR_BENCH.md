# ASR Bench: Hub Bench Ledger

The ASR bench measures transcription engines the way Afterword runs them, on fixed suites of audio, and keeps every
run in an append-only ledger on the hub Mac. It answers two separate questions: how accurate an engine is on a
suite (accuracy runs), and how fast it is on a given Mac (latency runs). The frontier joins the two.

Nothing the bench downloads or measures goes into the repo. Corpora, suites and the bench's Python environment live
in `~/Library/Caches/afterword-bench/`; runs live in `~/Library/Application Support/Afterword/Bench/` on the hub
(hub-private).

| Path | What |
|---|---|
| `scripts/asr-bench/run.py` | Runs engines over a suite through the Mac app and writes one ledger run per engine. |
| `scripts/asr-bench/score.py` | Scores a rows file (or re-scores a ledger run) under the bench's rules. |
| `scripts/asr-bench/compare.py` | Paired cluster-bootstrap comparisons, LocalVQE on/off pairs, and the adoption gate. |
| `scripts/asr-bench/frontier.py` | Accuracy-vs-speed Pareto frontiers per Mac model, written to `frontier.json`. |
| `scripts/asr-bench/bench_vault.py` | BenchVault: the owner's own recordings as a suite, with references written by a listening model (hub only). |
| `scripts/asr-bench/corpora/prep.py` | Downloads and prepares the public meeting and far-field suites. |
| `scripts/asr-bench/corpora/keyboard_fixtures.py` | Makes `keyboard-fixtures-v1` from the keyboard bench's clips. |
| `scripts/asr-bench/asrbench/` | The library: suites, ledger, scoring, alignment, statistics, normalizers. |
| `scripts/asr-bench/tests/` | Standard-library unit tests (run by `scripts/verify-all.sh`). |

## Setup

The bench's own logic is standard-library Python 3.9 (the system `python3`). Corpus preparation, MeetEval and the
Whisper English normalizer run in a pinned venv outside the repo:

```bash
scripts/asr-bench/setup-env.sh        # needs uv; creates ~/Library/Caches/afterword-bench/venv
```

It installs `scripts/asr-bench/requirements.txt` (exact pins) and extracts OpenAI's normalizers, unmodified, from the
`openai-whisper==20250625` sdist (SHA-256 checked; `asrbench/textnorm.py` re-checks the files before every use).

The bench drives the app's `--verify-asr-bench` verifier, which exists only in Debug builds. Build Debug with Swift
optimizations on, or every run is marked not timing-valid (in a worktree without `Signing.local.xcconfig`, add
`DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates`):

```bash
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath ~/Library/Caches/afterword-bench/build/dd \
  SWIFT_OPTIMIZATION_LEVEL=-O build
APP=~/Library/Caches/afterword-bench/build/dd/Build/Products/Debug/Afterword-Mac.app/Contents/MacOS/Afterword-Mac
```

The bench never downloads or changes models. It reads installed models from
`~/Library/Application Support/Afterword/Models`; pass `--cohere-models-root DIR` to read Cohere models from a copy
(for example an APFS clone made with `cp -cR`), so a Release app's background FP16-to-Q8 upgrade can't swap the
folder mid-run. An engine that isn't installed is skipped and said so.

## Running

```bash
# Accuracy: two engines on a suite (whole suite, or a slice)
python3 -I scripts/asr-bench/run.py --app $APP --suite notsofar1-eval-sc \
  --engine cohere-2b --engine parakeet [--limit-clusters 3 | --clip-ids a,b] \
  [--cohere-models-root DIR] [--diarize] [--denoise]

# Latency: repeats each clip (default 11, the first is dropped as warm-up); refuse to start unless idle
python3 -I scripts/asr-bench/run.py --app $APP --suite keyboard-fixtures --engine cohere-2b --mode latency --require-idle
```

A push-to-talk latency run leaves out clips over 30 s and says how many (`keyboard-fixtures` has two), because the
gate and the frontier accept no run with longer ones. `--clip-ids` runs exactly the clips it names.

`--ledger` defaults to `~/Library/Application Support/Afterword/Bench/`; a ledger inside a git checkout is refused.
Before every run the suite's audio is checked against its SHA-256s (a size and modification-time cache keeps that
quick), and a suite without `suite_sha256` doesn't load.

`--engine` takes any catalog preset ID (`cohere-2.0`, `cohere-2.0-nano`, `fluid-speech-pro`, `parakeet-tdt-v3`,
`large-v3-v20240930_turbo`, ...), `family:preset` (`parakeet:parakeet-tdt-v3`), `apple-speech`, or the shorthands
`cohere-2b`, `cohere-nano` and `parakeet` (the Mac default preset). `ASRBenchEngineID` in AfterwordCore resolves
them, so a preset added to a catalog is benchable without bench changes.

`--bench-path` picks how audio reaches the engine:
- `dictation` (the default for latency runs on short-clip suites; `auto`, the default for their accuracy runs, is
  the same runners) feeds 16 kHz samples to the dictation runners, as push-to-talk does. Cohere's dictation window
  is 30 s; a longer clip is an error row, not a silent truncation.
- `recording` (the default for meeting and long-form suites) decodes the whole file through the app's recording
  read path and transcribes it as `TranscriptionCoordinator` does: optional LocalVQE (`--denoise`), optional
  speaker identification (`--diarize`, which gives MeetEval speaker-attributed output), then the engine. The
  warm-up uses the first clip that loads (or generated audio), so a missing or corrupt clip is only its own error
  row. `--denoise` and `--diarize` need this path; anywhere else they are refused, and a run records a stage as on
  only when the app reports it ran.

`apple-speech` uses the en_US model only if it is already installed; the bench reports it as not installed rather
than starting a download.

### Accuracy runs and the cache

An accuracy run is reused instead of re-run when nothing it depends on changed: engine, variant, the model folder's
SHA-256, the suite's SHA-256 and its `corpus.jsonl` SHA-256 (which also covers clusters and strata), the clip
selection, the normalizer versions, the bench path, and the LocalVQE and speaker-identification settings with their
model folders' SHA-256. The key can't see engine code: pass `--force` after changing it.

### Latency runs and timing validity

Timing is trusted only when, before and after the run, the GPU was at most 10% busy (`ioreg`), `pmset` reported no
thermal or performance warning, the Mac was on AC power, the app reported a nominal thermal state, and the build
was optimized, and every clip transcribed (a run with failed clips timed a different workload, so it reports no
p50/p95). Otherwise the run is kept but marked `timing_valid: false` with the reasons. `--require-idle` aborts
before running instead. Screen recording or another app animating the display keeps the GPU busy enough to fail
this check. Push-to-talk p95 comes only from runs on the `dictation` path over clips of at most 30 s.

## The ledger

Each run is a new directory `Bench/runs/<UTC>_<run_id>/` holding `rows.jsonl` (the app's rows), `scores.json`,
`app.log` and `run.json`. A directory is created exclusively and its files are written once and made read-only;
`run.json` is written last, by rename, so a directory without it was interrupted and is ignored (an unreadable
`run.json` is skipped with a warning). If scoring a run fails, its directory keeps the rows, `app.log` and
`unscored.json` (what ran and the error) but no `run.json`; `run.py` goes on with the next engine and exits non-zero.
`run.json` records the bench scripts' git commit and whether their tree was dirty (`scripts_git_sha`,
`scripts_git_dirty`; the app may come from another commit), the bench scripts' SHA-256, the build
configuration and optimization, the app binary's SHA-256, the engine, variant, backend, model folder and its
SHA-256, the bench path, LocalVQE and diarization, the Mac's model, chip, RAM and macOS build, power source, `pmset`
thermal state, GPU busy and load average before and after, the app's thermal state before and after, the suite ID,
suite and corpus SHA-256, the clip selection and its longest clip, the normalizer versions and the mode.

## Reading reports

- **Failures count.** A clip with no row, an `error` row, or no hypothesis counts as deleting every reference word,
  and is listed. Two rows for one clip is an error.
- **Two normalizers.** Every number is computed under the keyboard bench's normalizer
  (`scripts/keyboard-bench/score.py`) and under Whisper's English normalizer. A win must hold under both; a
  comparison that wins under one and ties under the other is a tie, and one that disagrees is "mixed".
- **Provenance groups.** Clips are grouped by how their reference was made (`script`, `edited-span`,
  `human-checked`, `human-transcribed`, `silver`) and never blended. A clip whose reference came from an engine's own
  model family (`ref_produced_by`) is left out of that engine's numbers, and the report says so.
- **Per cluster.** Meetings and long recordings are reported as mean per-cluster WER (every meeting counts once),
  next to corpus WER, S/D/I and per-stratum tables. Clips with no reference words (silence) are left out of WER
  and of the cluster count; the silence check judges them.
- **Other checks.** Words inserted per minute of non-speech (silence clips and reference gaps), repetition loops,
  long dropouts (20 or more consecutive reference words deleted), and MeetEval cpWER, tcpWER (5 s collar) and DER
  when the run has speaker output, per provenance group. A meeting that failed is scored as an empty transcript
  (every word deleted) and listed.

### Comparisons

`compare.py` resamples whole clusters (meetings, speakers, sentences) with replacement, pairing both engines in
every draw (10,000 draws, fixed seed), and reports the difference with a 95% interval. Runs must have scored the
same suite, corpus and clips under both normalizers with identical versions, or the comparison is refused. Each pair
is compared only on the clips both engines were eligible for (so a clip one engine is excluded from can't decide it)
and only on clusters with reference words. Each verdict names its metric (mean per-cluster WER for meeting and
long-form suites, corpus WER otherwise) and shows the other one for context:
- `too small to rank` with fewer than 20 clusters;
- `tie` when the interval includes 0 (with several challengers, also when the Holm-adjusted p is 0.05 or more);
- `better` or `worse` otherwise.

```bash
python3 -I scripts/asr-bench/compare.py --incumbent cohere:cohere-2.0@notsofar1-eval-sc \
  --challenger parakeet:fluid-speech-pro@notsofar1-eval-sc
python3 -I scripts/asr-bench/compare.py --denoise-pair cohere:cohere-2.0 --suite ami-sdm-test
python3 -I scripts/asr-bench/compare.py gate --incumbent cohere:cohere-2.0 --challenger parakeet:fluid-speech-pro \
  --noisy notsofar1-eval-sc,dipco-farfield --clean keyboard-fixtures --silence keyboard-fixtures
```

The adoption gate passes only if, under both normalizers, the challenger improves noisy meetings by at least 10%
relative with an interval excluding 0, regresses clean speech by at most 0.5 points, puts no text on silence, and
has a push-to-talk p95 of at most 300 ms in a timing-valid latency run on this Mac model.

### Frontier

```bash
python3 -I scripts/asr-bench/frontier.py [--markdown FILE]
```

It joins each configuration's latest accuracy run on a suite with its latest timing-valid latency run on each Mac
model, and writes `Bench/frontier.json` (schema `afterword.asr-bench.frontier/1`, described in the script). A
configuration is engine, variant, weights SHA-256 and LocalVQE model (or off). Accuracy runs are compared only over
the identical suite SHA-256, corpus and clips (the hashes are reported), and speeds only over one shared latency
workload per Mac; push-to-talk speed comes only from dictation-path runs on clips of at most 30 s, recording speed
from recording-path runs. Speeds within 100 ms (push-to-talk p95) or 1 minute per hour of audio are a tie. One
configuration dominates another only if it is significantly better under both normalizers and no slower, or tied
under both and faster; `too small to rank` and `mixed` comparisons never dominate, so a faster configuration can't
eliminate one that may be more accurate. `--markdown` rewrites the block between `<!-- BENCH:FRONTIER -->` and
`<!-- /BENCH:FRONTIER -->` in a file you choose. Private suites are left out of both outputs unless
`--include-private`, which refuses to write inside a git checkout. Timing comes only from runs of the accuracy
suite's privacy tier (a public frontier never uses private timing), and a private suite is timed only on its own
suite version. It never generates Swift.

## Suites

A suite is a folder with `suite.json`, `corpus.jsonl` and its audio. `suite.json` has `suite_id`, `version`,
`created`, `license`, `sources`, `privacy_tier` (`public` or `private`), `encoder` and `normalizers`, plus the
`suite_sha256` written by `write_suite`. Each `corpus.jsonl` row has `id`, `audio` (a path inside the folder),
`codec`, `dur_s`, `ref_text`, `ref_provenance`, `cluster_id`, `stratum`, `audio_sha256` and `ref_sha256`, and
optionally `segments` (speaker, start, end, text) and `ref_produced_by`. The suite's identity is the SHA-256 over
the sorted (id, audio SHA-256, reference SHA-256) triples. Loading a suite validates it and refuses duplicate ids,
missing or wrong hashes and unknown provenance.

To add a suite, write the rows and call `asrbench.suite.write_suite` (see `corpora/*.py`). Choose clusters so that
clips in different clusters are independent (a meeting, a speaker, or one sentence and all its recordings), and
re-encode audio to the capture format (ADTS AAC, 24 kHz mono, 48 kbps) with the app's own importer
(`--bench-encode`, which calls `AudioImportService`), so engines hear what they hear in the app.

### Public corpora

```bash
~/Library/Caches/afterword-bench/venv/bin/python -I scripts/asr-bench/corpora/prep.py CORPUS --app $APP [--limit N]
```

Downloads are cached and checked (SHA-256, or the publisher's MD5) and recorded in `suite.json`; a download that
would leave less than 50 GB free is refused. `--limit N` writes a `-smoke` suite.

| Suite | Corpus | License | What is used | Clusters |
|---|---|---|---|---|
| `notsofar1-eval-sc-v1` | NOTSOFAR-1, Hugging Face `microsoft/NOTSOFAR` (eval set) | CC BY 4.0 | Whole meetings, one single-channel device per meeting (picked by hash) | meeting |
| `ami-sdm-test-v1` | AMI Meeting Corpus, annotations 1.6.2 | CC BY 4.0 | The 16 full-corpus-ASR test meetings, Array1-01 | meeting |
| `dipco-farfield-v1` | DiPCo, Zenodo 8122551 | CDLA-Permissive-1.0 | Whole sessions, one far-field device (CH1, picked by hash), close-talk references on that device's clock | session |
| `wildasr-en-v1` | WildASR, Hugging Face `bosonai/WildASR` | Apache 2.0 | English far-field, reverberation and phone-codec splits of FLEURS | sentence |
| `earnings21-longform-v1` | Earnings-21, Hugging Face `hf-audio/asr-leaderboard-longform` | CC BY-SA 4.0 | The first 10 calls in shard order | call |
| `keyboard-fixtures-v1` | The keyboard bench's 545 clips (`scripts/keyboard-bench/fixtures.py`) | LibriSpeech and FLEURS CC BY 4.0 | All, in place | speaker or sentence |

Notes: AMI's 16 meetings are 4 series with the same participants, so AMI alone can't rank engines. WildASR repeats
some rows verbatim within a split; they are kept once. Every WildASR row has the same speaker label, so clusters are
sentences. NOTSOFAR-1's eval set needs a Hugging Face token (`~/.cache/huggingface/token`).

### BenchVault: the owner's own recordings (CBT-162 / DEC-108)

3-minute excerpts of the library's recordings of at least 3 minutes, with references written by the hub's blind
listener (`listen-auto`'s, [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md)). Nobody labels anything by hand. On the hub:

```bash
python3 -I scripts/asr-bench/bench_vault.py sample --dry-run     # what it would cut; decodes and writes nothing
python3 -I scripts/asr-bench/bench_vault.py sample               # 40 excerpts; --count 60 later adds 20
python3 -I scripts/asr-bench/bench_vault.py label --limit 3      # sends 3 to the Codex listener; check they run to the end
python3 -I scripts/asr-bench/bench_vault.py label                # the rest
python3 -I scripts/asr-bench/bench_vault.py run --app $APP       # all five engines, then the report
python3 -I scripts/asr-bench/bench_vault.py run --app $APP --mode latency --repeats 3 --limit-clusters 10 --require-idle
python3 -I scripts/asr-bench/bench_vault.py score                # the report again, from the ledger
```

Each command picks up where it stopped. `run` passes any option it doesn't know to `run.py`. Everything is in
`~/Library/Application Support/Afterword/BenchVault/` (`--vault`): the excerpts and `manifest.json`, one label per
excerpt, the suite, and `report.md` and `report.json`. The recordings themselves are only read (`--library` reads
another library).

- **Sampling:** at most one excerpt per recording, taking the sources (capture device and app) in turn, so the small
  ones are over-represented on purpose. `--seed` fixes the recordings and offsets. Mostly quiet windows are skipped;
  noisy ones aren't. The manifest has each excerpt's recording ID, offset, SHA-256, device, app, noise floor and SNR.
- **Labels:** the listener gets the audio and a prompt, nothing else. It has not been tried on 3 minutes yet: the longest
  clip it had heard by 2026-12-28 was 119 s. A label is reused until its audio, the listener
  or the prompt changes. When Codex is out of usage or not answering, `label` stops and says so.
- **Reading the report:** references are `silver`, so WER here is disagreement with the listener, not an engine's true
  error rate. Use it to compare engines, with `compare.py` (`--incumbent cohere:cohere-2.0@bench-vault`) for which
  differences are real. A `[word]` the listener wasn't sure of counts as said. Speech it couldn't make out (`[...]`) is
  left out of the reference, which charges an engine that did hear it, so "Fully heard" shows WER without those
  excerpts. "References to doubt" lists excerpts where every engine is at least 50% off.
- **More labels make a new suite version,** and the report shows only runs on the current one, so finish labeling first.
- **Deleting a recording doesn't delete its excerpt or label.** Delete the BenchVault folder to remove them all.

## Invariants

1. Nothing measured or downloaded is committed; results stay on the hub.
2. A ledger run is never overwritten or edited.
3. A failure is a 100% deletion, never a skipped clip.
4. Provenance groups are never blended, and an engine is never scored on references its own family produced.
5. A win must hold under both normalizers and, for ranking, a cluster bootstrap with at least 20 clusters.
6. Timing comes only from timing-valid latency runs; accuracy runs may be cached, latency runs never are.
7. The bench never downloads, changes or upgrades installed models.

## Tests

```bash
python3 -I -B -m unittest discover -s scripts/asr-bench/tests -t scripts/asr-bench
cd Packages/AfterwordCore && swift test --filter ASRBenchEngineIDTests
```

`tests/test_app_integration.py` also drives the app (missing clips on the recording path, stages off it, Apple
Speech's model check) when `AFTERWORD_BENCH_APP` names a Debug `-O` binary (`AFTERWORD_BENCH_MODELS_ROOT` for a
models clone); otherwise it is skipped.
