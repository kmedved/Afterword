#!/usr/bin/env bash
set -euo pipefail

# Cleanup comparison on 205 synthetic pairs: rules only, one cleanup stage, and Automatic with that stage, through the
# shipping DictationPipeline and prompts from AfterwordCore.
#
# Usage: scripts/dictation-cleanup-bench.sh [--stage fm|tagger-prod|<cloud model>] [--concurrency N] [--json-out PATH]
#
# The options are described at the top of scripts/cleanup-bench/Sources/main.swift.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT/scripts/cleanup-bench"
exec swift run -c release AfterwordCleanupBench "$@"
