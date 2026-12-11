#!/usr/bin/env bash
set -euo pipefail

# Pull opt-in local typing & dictation diagnostics from a paired iPhone's App Group container
# (or copy local Mac dictation diagnostics) into gitignored .diagnostics/<timestamp>/.
#
# Usage:
#   ./scripts/pull-diagnostics.sh [iPhone-device-UUID-or-name]
#   ./scripts/pull-diagnostics.sh --mac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT_DIR="${REPO_ROOT}/.diagnostics/${STAMP}"
mkdir -p "${OUT_DIR}"

if [[ "${1:-}" == "--mac" ]]; then
    MAC_SRC="${HOME}/Library/Application Support/Afterword/Diagnostics"
    if [[ ! -d "${MAC_SRC}" ]]; then
        echo "No Mac diagnostics directory found at: ${MAC_SRC}" >&2
        exit 1
    fi
    cp -R "${MAC_SRC}" "${OUT_DIR}/mac-diagnostics"
    echo "Copied Mac diagnostics to ${OUT_DIR}/mac-diagnostics"
    ls -lh "${OUT_DIR}/mac-diagnostics"
    exit 0
fi

DEVICE="${1:-}"
if [[ -z "${DEVICE}" ]]; then
    # Pick the first available connected iPhone from devicectl.
    DEVICE="$(xcrun devicectl list devices --columns Name Identifier State 2>/dev/null \
        | awk '/iPhone/ && /available|connected/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{4}-/) {print $i; exit}}')"
fi

if [[ -z "${DEVICE}" ]]; then
    echo "No available iPhone found. Pass a devicectl device identifier or name, or use --mac." >&2
    xcrun devicectl list devices || true
    exit 1
fi

echo "Pulling App Group diagnostics from device ${DEVICE} into ${OUT_DIR}/ios-diagnostics ..."
xcrun devicectl device copy from \
    --device "${DEVICE}" \
    --domain-type appGroupDataContainer \
    --domain-identifier group.com.afterword.app \
    --source "Library/Application Support/Diagnostics" \
    --destination "${OUT_DIR}/ios-diagnostics"

echo "Done:"
find "${OUT_DIR}/ios-diagnostics" -maxdepth 2 -ls
