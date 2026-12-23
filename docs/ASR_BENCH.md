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
| `scripts/asr-bench/rescore_legacy.py` | Re-scores old shootout rows (the 545-clip keyboard fixtures) old way vs new way. |
| `scripts/asr-bench/corpora/prep.py` | Downloads and prepares the public meeting and far-field suites. |
| `scripts/asr-bench/vault.py` | The hub-only private gold set: sample, draft, label, audit, build the private suite ([below](#private-gold-set-p4)). |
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
  row; private suites pass `--bench-scratch-dir`, which warms up on generated audio and keeps denoised audio in the
  vault instead of the system temp folder. `--denoise` and `--diarize` need this path; anywhere else they are refused, and a run records a stage as on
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
`run.json` records the git commit and whether the tree was dirty, the bench scripts' SHA-256, the build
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
  model family (`ref_produced_by`) is left out of that engine's numbers, and the report says so. A suite can attach
  a note to a group (`provenance_notes`), printed with that group's numbers.
- **Unsure words.** A reference may contain `zzunsurezz` (`suite.UNSURE_TOKEN`) where a person couldn't make out the
  audio. It aligns as a wildcard: it matches any hypothesis words at no cost and counts no reference words, so
  unsure audio is left out rather than guessed.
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
suite version. On a bench vault's ledger both outputs must stay in that ledger folder (mode 0600), where retention
removes them whenever a run goes. It never generates Swift.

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

## Private gold set (P4)

Public corpora don't sound like the owner's own recordings: a Watch on a wrist under a sleeve, an iPhone on a table in
a restaurant, Voice Memos from a car. The private gold set turns recordings the owner marks **Use for testing** into
a private suite with real human references, kept on the hub only. `scripts/asr-bench/vault.py` does all of it.

**Where it lives.** `~/Library/Application Support/Afterword/BenchVault/` (or `--vault` / `$AFTERWORD_BENCH_VAULT`):
mode 0700, excluded from Time Machine (the sticky exclusion `tmutil addexclusion` writes) and Spotlight, outside
`Recordings/` so sync never sees it, never in git, never synced. It refuses to be created inside a git checkout or
inside the library's `Recordings/`, `Imports/`, `ImportStaging/`, `InProgress/`, `CloudKit/`, `TrainingVault/` or
`Models/`. The live library (`--library-root` / `$AFTERWORD_LIBRARY_ROOT`, default
`~/Library/Application Support/Afterword`) is only ever read: `Recordings/*/manifest.json` and the audio file.

**Workflow** (every command first applies retention and audit assignment, and refuses to run if the library can't be
read):

```bash
# 1. Mark recordings in the app (Mac sidebar ⚗ Use for testing, or multi-select → Use for testing).
python3 -I scripts/asr-bench/vault.py status
# 2. Sample: one seeded 3-minute excerpt per marked recording (whole recording if shorter), avoiding windows that are
#    mostly silence. Re-running adds nothing for sampled recordings; --top-up --per-recording 2 adds a second window.
python3 -I scripts/asr-bench/vault.py sample [--per-recording 1] [--excerpt-seconds 180] [--min-active 0.5] [--seed N]
# 3. Draft: Cohere 2.0 (2B), Parakeet (the Mac default preset) and WhisperKit Large v3 Turbo, plus Apple Speech when
#    installed, through the app's recording path (installed models only; never a download).
python3 -I scripts/asr-bench/vault.py draft --app $APP [--cohere-models-root ~/Library/Caches/afterword-bench/models-clone]
# 4. Label: a page on 127.0.0.1 with a per-session token (the printed URL); Ctrl-C to stop.
python3 -I scripts/asr-bench/vault.py label [--open]
# 5. Audit check, then the suite, then the usual bench (private runs stay in the vault's ledger).
python3 -I scripts/asr-bench/vault.py audit-report
python3 -I scripts/asr-bench/vault.py build-suite
python3 -I scripts/asr-bench/run.py --app $APP --suite private-gold --engine cohere-2b --engine parakeet \
  --cohere-models-root ~/Library/Caches/afterword-bench/models-clone
python3 -I scripts/asr-bench/compare.py --ledger ~/Library/Application\ Support/Afterword/BenchVault/ledger \
  --incumbent cohere:cohere-2.0@private-gold --challenger parakeet:fluid-speech-pro@private-gold
```

**Sampling.** Each marked, live recording whose audio is on the hub (and hashes to its manifest) is decoded with
`afconvert` to 16 kHz mono 16-bit WAV in a private temp folder (deleted afterwards). Per-second loudness marks a
second active when it is 6 dB above the recording's quiet floor (10th percentile) and at least −55 dBFS, or louder
than −35 dBFS regardless; a window qualifies when at least `--min-active` (default half) of it is active. The window
is drawn uniformly among qualifying starts with an RNG seeded from `--seed`, the source audio's SHA-256 and the sampler
version, so the same audio always yields the same excerpt. A silent or too-short (< 5 s) recording is remembered and
not decoded again until its audio or the settings change. Each excerpt stores its WAV and metadata: the salted
source hash as `cluster_id` (excerpts of one recording cluster together), offset, duration, capture device, origin
app, month, source audio SHA-256, sampler version, seed and active fraction.

**Drafts.** Each family's transcript is kept privately (`hyps/<engine>.json`). Words are compared after the
keyboard-bench normalizer on each word ("20" and "twenty" agree; fillers drop out). The pivot is the transcript
closest to all the others; every other one is aligned to it with the bench's exact aligner. A pivot word all families
matched is agreed; everything between agreement regions is one disagreement span holding each family's words there.
Each alternative is shown exactly as its engine wrote it (casing, punctuation and symbols such as `$` kept, so what
gets saved is never a normalized stand-in); only exact duplicates collapse, and options are shuffled per span with a
salted seed. `draft.json` (what the page
reads) names no engine and doesn't say how many families backed an option; which families seeded it is kept in
`draft-meta.json`, never served. Span times come from the engines' segment timings (words spread evenly in a
segment), else from word position × excerpt length. A draft needs at least 3 families.

**Labeling.** The page plays the excerpt. Agreement text is plain editable text. Each span shows its anonymized
alternatives plus *type it* and *can't tell*; `R` replays the span with 1 s either side, `1`–`9` picks, `T` types,
`?`/`0`/`U` is can't tell, `N`/`P` (or Tab) move between spans, `Space` plays, `⌘S` saves. Saving writes
`reference.json` with provenance `human-checked`, `label_method: "disagreement-spans"`, the seed families, the
reviewer (`--reviewer`, default `owner`), time spent, how many spans were picked, typed or unsure and how many
agreement regions were edited. Option text comes from the draft on the hub, never from the page. A *can't tell* span
(or `[?]` typed anywhere) becomes `zzunsurezz` and is excluded from scoring. A saved excerpt reopens as editable text.
The server binds 127.0.0.1, checks the token on every request and the Host header (against DNS rebinding), sends a
strict Content-Security-Policy, and logs nothing.

**The 10% from-scratch audit.** Before anything is labeled, excerpts are assigned to the audit: at least 10% of
visible excerpts (half up), and at least one once there are three. The lowest salted audit score among excerpts
nobody has opened or labeled is promoted; nothing is ever demoted, and an excerpt whose draft was shown is never
promoted. Audit excerpts show **no engine text at all**: the person types the transcript from the audio alone
(provenance `human-transcribed`, `label_method: "from-scratch"`). `vault.py audit-report` compares each audit
reference with that excerpt's draft agreement regions, aligned in order: each span stands in for at most as many
reference words as its longest alternative (normalized), so it can't swallow its neighbors' words. The result is the
rate of words every family agreed on and got wrong, plus words they all missed, which is exactly what span labeling
can't catch. Counts and rates only, under both normalizers, with a 95% cluster-bootstrap interval once audit excerpts come
from at least 5 recordings.

**The private suite.** `build-suite` writes `BenchVault/suites/private-gold-v1/` (suite id `private-gold`, kind
`long-form`, `privacy_tier: private`, `vault: true`) from visible, labeled excerpts only, with hard links to their
audio. Rows keep `ref_provenance` (`human-checked` or `human-transcribed`), `label_method`, `ref_seed_families`,
the salted `cluster_id` and `stratum` = capture device / origin app. The seed families are not excluded via
`ref_produced_by` (every family seeded every span reference); instead the suite's `provenance_notes` print with every
`human-checked` number: **the seed families share a known agreement bias** (a word they all got wrong the same way
survives into the reference, flattering every seed family), so read span-method numbers next to the
`human-transcribed` audit subset, the unbiased check. The scorer never blends the two, never pools them with public
suites or `silver`, and frontier and Markdown output leave private suites out unless `--include-private`.

A private suite's runs go to the vault's own ledger (`BenchVault/ledger`, the only ledger `run.py` accepts for it;
public suites may not write there), so a deletion can reach them. Each private run records the excerpt ids it used
(`private_clip_ids`) and is written under the vault lock only if they all still exist. The app runs with
`--bench-scratch-dir` (builds without it are refused) in a scratch folder retention leaves alone while it is held;
the whisper-en text cache stays in the vault, audio hashes skip the shared cache, repetition-loop diagnostics carry
counts and positions but no words, and `score.py --out` writes only inside the vault (mode 0600). `run.py` and
`score.py` apply retention before loading a private suite or run; `compare.py` and `frontier.py` do so for a vault
ledger or an explicit private run directory, and refuse a run retention deleted.

**Retention and the deletion cascade** (`vault.py prune`, run at the start of every vault command, before every
private-suite run, and by the optional hourly agent):

| Source recording | Excerpt |
|---|---|
| Tombstoned (deleted), gone from `Recordings/`, no longer marked for testing, or its audio changed | Deleted with everything derived from it, derived data first: every private ledger run that used it (or names any excerpt that no longer exists), the vault's caches, logs and frontier outputs, its suite row, its sampler index entry, reference, draft and transcripts, then the excerpt |
| In Trash | Hidden: kept, left out of the suite and the labeling queue; back when restored |
| In Trash 30 days | Deleted as above |
| Manifest unreadable | Hidden (never deleted on a guess) |
| Library has no `Recordings/` folder, or isn't the vault's library | Prune refuses and every command stops (fail closed); nothing is deleted |
| One pass would delete more than half the excerpts (and at least 3) | Refused, nothing deleted, until `vault.py prune --force` (or `--max-delete-share`) |

Deletions are journaled (`prune-journal.json`) before anything is removed, so an interrupted prune is finished by
the next one. The vault records a salted fingerprint of its library root (real path plus the `Recordings/` folder's
inode) the first time it reads a library while empty; any other root is refused. After a real move, `vault.py
adopt-library` records the new one (the brake still guards the next prune). Paths are resolved through symlinks before
every location check. The vault never stores a recording UUID, title, filename or library path: identifiers are
HMAC-SHA256 of the UUID with the vault's random salt, and prune finds an excerpt's source by hashing the library's
folder names. A recording that fails during sampling is skipped and logged by its salted hash only, and unexpected
CLI errors print their type only (`AFTERWORD_VAULT_DEBUG=1` shows the traceback).
`vault.py install-agent` installs a LaunchAgent (`com.kmedved.afterword.bench-vault-prune`) that runs `prune --quiet`
hourly (`--dry-run` prints the plist, `--uninstall` removes it); install it from the main checkout, not a worktree.

**Privacy.** Every command prints counts, salted ids and engine names only; never a title, transcript, speaker name,
recording ID or library path (tests grep all CLI output and every vault file for them). The labeling page shows
private text only on the owner's own screen. Tests use generated audio only (tones, noise, `say`).

## Old shootout rows

`rescore_legacy.py LABEL=rows.jsonl ...` builds `keyboard-fixtures-v1` from the fixtures' `index.json` and prints,
per rows file, the old scorer's blended WER next to the new per-provenance numbers under both normalizers, then
paired verdicts against the first file. Under the new rules the dictation sentences (script references) and the
recorded speech (human-checked) are reported apart.

## Invariants

1. Nothing measured or downloaded is committed; results stay on the hub.
2. A ledger run is never overwritten or edited.
3. A failure is a 100% deletion, never a skipped clip.
4. Provenance groups are never blended, and an engine is never scored on references its own family produced.
   Span-method references carry the agreement-bias note; the from-scratch audit is their unbiased check.
5. A win must hold under both normalizers and, for ranking, a cluster bootstrap with at least 20 clusters.
6. Timing comes only from timing-valid latency runs; accuracy runs may be cached, latency runs never are.
7. The bench never downloads, changes or upgrades installed models.
8. Private gold data stays in the hub's bench vault, and a deleted, unmarked or long-trashed recording takes every
   excerpt, label and private run derived from it along.

## Tests

```bash
python3 -I -B -m unittest discover -s scripts/asr-bench/tests -t scripts/asr-bench
cd Packages/AfterwordCore && swift test --filter ASRBenchEngineIDTests
```

`tests/test_app_integration.py` also drives the app (missing clips on the recording path, stages off it, Apple
Speech's model check) when `AFTERWORD_BENCH_APP` names a Debug `-O` binary (`AFTERWORD_BENCH_MODELS_ROOT` for a
models clone); otherwise it is skipped.
