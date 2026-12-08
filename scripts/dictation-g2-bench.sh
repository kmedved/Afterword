#!/usr/bin/env bash
set -euo pipefail

# Gate G2 coding-accuracy & prose-control benchmark fixture generator + runner.
# Usage: scripts/dictation-g2-bench.sh <path-to-Debug-Afterword-Mac-binary> [--download-ctc]

BINARY="${1:?Usage: scripts/dictation-g2-bench.sh <Afterword-Mac-binary> [--download-ctc]}"
shift || true
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="/tmp/afterword-dictation-g2"
mkdir -p "$OUT_DIR"

say_clip() {
  local name="$1"
  local text="$2"
  local voice="${3:-Samantha}"
  local wav="$OUT_DIR/${name}.wav"
  if [[ ! -f "$wav" ]]; then
    local aiff="$OUT_DIR/${name}.aiff"
    say -v "$voice" -o "$aiff" "$text"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$aiff" "$wav"
    rm -f "$aiff"
  fi
}

# Coding prompt fixtures
say_clip "code_cli_flags" "run swift test dash dash verbose and check docs slash decisions dot md"
say_clip "code_kubectl" "kubectl apply dash f deployment dot yaml and edit dot gitignore"
say_clip "code_casing" "rename camel case foo bar baz and update snake case max retry count in main dot swift"
say_clip "code_project_symbols" "refactor DictationPipeline and CloudSyncEngine in AfterwordCore"
say_clip "code_replacements" "migrate post gress queries for after word using FastAPI and WhisperKit"

# Prose control fixtures (must have zero false code rewrites)
say_clip "prose_camel" "we should use camel case for variable names when writing documentation"
say_clip "prose_dot_slash" "there is a dot on the map near the trail and a dash of salt in the soup"
say_clip "prose_meeting" "let us schedule the quarterly review for tomorrow morning at nine"

cat > "$OUT_DIR/manifest.json" <<JSON
{
  "terms": ["kubectl", "swift", "AfterwordCore", "Afterword", "PostgreSQL", "FastAPI", "WhisperKit", "CloudKit", "Parakeet"],
  "replacements": [
    ["after word", "Afterword"],
    ["afterward", "Afterword"],
    ["post gress", "PostgreSQL"],
    ["postgres", "PostgreSQL"],
    ["fast api", "FastAPI"],
    ["whisper kit", "WhisperKit"]
  ],
  "projectFolders": ["$REPO_ROOT"],
  "clips": [
    {
      "id": "cli_flags",
      "file": "code_cli_flags.wav",
      "kind": "code",
      "expectedTokens": ["swift", "--verbose", "docs/decisions.md"]
    },
    {
      "id": "kubectl",
      "file": "code_kubectl.wav",
      "kind": "code",
      "expectedTokens": ["kubectl", "-f", "deployment.yaml", ".gitignore"]
    },
    {
      "id": "casing",
      "file": "code_casing.wav",
      "kind": "code",
      "expectedTokens": ["fooBarBaz", "max_retry_count", "main.swift"]
    },
    {
      "id": "project_symbols",
      "file": "code_project_symbols.wav",
      "kind": "code",
      "expectedTokens": ["DictationPipeline", "CloudSyncEngine", "AfterwordCore"]
    },
    {
      "id": "replacements",
      "file": "code_replacements.wav",
      "kind": "code",
      "expectedTokens": ["PostgreSQL", "Afterword", "FastAPI", "WhisperKit"]
    },
    {
      "id": "prose_camel",
      "file": "prose_camel.wav",
      "kind": "prose",
      "expectedTokens": ["camel case", "variable names"],
      "forbiddenTokens": ["camelCase", "--", "/", "_"]
    },
    {
      "id": "prose_dot_slash",
      "file": "prose_dot_slash.wav",
      "kind": "prose",
      "expectedTokens": ["dot on the map", "dash of salt"],
      "forbiddenTokens": [".on", "-of", "--"]
    },
    {
      "id": "prose_meeting",
      "file": "prose_meeting.wav",
      "kind": "prose",
      "expectedTokens": ["quarterly review", "tomorrow morning"],
      "forbiddenTokens": ["--", "_", "/"]
    }
  ]
}
JSON

"$BINARY" --seed-demo -ApplePersistenceIgnoreState YES \
  --verify-dictation-g2 "$OUT_DIR/manifest.json" --parakeet-variant fluid-speech-pro "$@"
