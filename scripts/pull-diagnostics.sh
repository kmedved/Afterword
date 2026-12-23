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
        | awk '/iPhone/ && /available|connected/ && !/unavailable|disconnected/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{4}-/) {print $i; exit}}')"
fi

if [[ -z "${DEVICE}" ]]; then
    echo "No available iPhone found. Pass a devicectl device identifier or name, or use --mac." >&2
    xcrun devicectl list devices || true
    exit 1
fi

# The App Group follows the bundle ID (App/Config/Signing.xcconfig, overridden by the gitignored
# Signing.local.xcconfig): group.$(AFTERWORD_BUNDLE_ID). AFTERWORD_APP_GROUP overrides both.
read_bundle_id() {
    local file="$1"
    [[ -f "${file}" ]] || return 1
    sed -nE 's/^[[:space:]]*AFTERWORD_BUNDLE_ID[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p' "${file}" | tail -1
}
BUNDLE_ID="$(read_bundle_id "${REPO_ROOT}/App/Config/Signing.local.xcconfig" || true)"
[[ -n "${BUNDLE_ID}" ]] || BUNDLE_ID="$(read_bundle_id "${REPO_ROOT}/App/Config/Signing.xcconfig" || true)"
APP_GROUP="${AFTERWORD_APP_GROUP:-group.${BUNDLE_ID:-com.kmedved.afterword}}"

echo "Pulling App Group (${APP_GROUP}) diagnostics from device ${DEVICE} into ${OUT_DIR}/ios-diagnostics ..."
xcrun devicectl device copy from \
    --device "${DEVICE}" \
    --domain-type appGroupDataContainer \
    --domain-identifier "${APP_GROUP}" \
    --source "Library/Application Support/Diagnostics" \
    --destination "${OUT_DIR}/ios-diagnostics"

echo "Done:"
find "${OUT_DIR}/ios-diagnostics" -maxdepth 2 -ls
