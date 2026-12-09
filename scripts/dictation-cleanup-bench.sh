#!/usr/bin/env bash
set -euo pipefail

# 150-pair Mac cleanup comparison benchmark: rulesOnly vs. on-device Apple Foundation Models
# using the exact shipping DictationPipeline and DictationCleanupPromptBuilder from AfterwordCore.
#
# Usage: scripts/dictation-cleanup-bench.sh [--json-out PATH]

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT/scripts/cleanup-bench"
exec swift run -c release AfterwordCleanupBench "$@"
