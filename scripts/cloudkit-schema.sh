#!/usr/bin/env bash
set -euo pipefail

# Manage Afterword's declarative CloudKit schema (App/Config/CloudKitSchema.ckdb) via xcrun cktool.
#
# Usage:
#   scripts/cloudkit-schema.sh validate                  # Validate local .ckdb against Development
#   scripts/cloudkit-schema.sh import                    # Validate & import local .ckdb into Development
#   scripts/cloudkit-schema.sh export [development|production] [OUTFILE]
#
# Authentication:
#   Set CLOUDKIT_MANAGEMENT_TOKEN (or run `xcrun cktool save-token --type management` once).
#   Create a Management Token in CloudKit Console -> Settings -> Tokens.
#
# Note on Production promotion:
#   Apple's cktool intentionally blocks direct writes to Production. Run `import` first so every
#   record type and nullable field exists in Development, then click "Deploy Schema Changes..."
#   in CloudKit Console:
#     https://icloud.developer.apple.com/dashboard/database/iCloud.com.kmedved.afterword/schema/deploy

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCHEMA="$REPO_ROOT/App/Config/CloudKitSchema.ckdb"
SIGNING_BASE="$REPO_ROOT/App/Config/Signing.xcconfig"
SIGNING_LOCAL="$REPO_ROOT/App/Config/Signing.local.xcconfig"

read_xcconfig() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 1
  awk -F'=' -v k="$key" '$1 ~ "^[[:space:]]*" k "[[:space:]]*$" { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }' "$file"
}

BUNDLE_ID="${AFTERWORD_BUNDLE_ID:-$(read_xcconfig AFTERWORD_BUNDLE_ID "$SIGNING_BASE")}"
CONTAINER_ID="${AFTERWORD_CLOUDKIT_CONTAINER:-iCloud.${BUNDLE_ID}}"
TEAM_ID="${DEVELOPMENT_TEAM:-$(read_xcconfig DEVELOPMENT_TEAM "$SIGNING_LOCAL" || true)}"

[[ -n "$TEAM_ID" ]] || { echo "Missing DEVELOPMENT_TEAM (set env var or App/Config/Signing.local.xcconfig)." >&2; exit 2; }
[[ -f "$SCHEMA" ]] || { echo "Missing schema file: $SCHEMA" >&2; exit 2; }

TOKEN_ARGS=() # expanded as ${A[@]+"${A[@]}"}: macOS's own bash calls an empty array unbound
if [[ -n "${CLOUDKIT_MANAGEMENT_TOKEN:-}" ]]; then
  TOKEN_ARGS=(--token "$CLOUDKIT_MANAGEMENT_TOKEN")
fi

CMD="${1:-help}"
shift || true

case "$CMD" in
  validate)
    echo "[CloudKit] Validating $SCHEMA against $CONTAINER_ID (development, team $TEAM_ID)..."
    xcrun cktool validate-schema ${TOKEN_ARGS[@]+"${TOKEN_ARGS[@]}"} \
      --team-id "$TEAM_ID" \
      --container-id "$CONTAINER_ID" \
      --environment development \
      --file "$SCHEMA"
    echo "[OK] Schema validated cleanly."
    ;;
  import)
    echo "[CloudKit] Validating & importing $SCHEMA into $CONTAINER_ID (development, team $TEAM_ID)..."
    xcrun cktool import-schema ${TOKEN_ARGS[@]+"${TOKEN_ARGS[@]}"} \
      --team-id "$TEAM_ID" \
      --container-id "$CONTAINER_ID" \
      --environment development \
      --validate \
      --file "$SCHEMA"
    echo "[OK] Development schema updated with all 7 record types and fields."
    echo ""
    echo "Next step (required by Apple for Production promotion):"
    echo "  Open https://icloud.developer.apple.com/dashboard/database/${CONTAINER_ID}/schema/deploy"
    echo "  and click \"Deploy Schema Changes...\"."
    ;;
  export)
    ENV_NAME="${1:-development}"
    OUT_FILE="${2:-}"
    if [[ -n "$OUT_FILE" ]]; then
      xcrun cktool export-schema ${TOKEN_ARGS[@]+"${TOKEN_ARGS[@]}"} \
        --team-id "$TEAM_ID" \
        --container-id "$CONTAINER_ID" \
        --environment "$ENV_NAME" \
        --output-file "$OUT_FILE"
      echo "[OK] Exported $ENV_NAME schema to $OUT_FILE"
    else
      xcrun cktool export-schema ${TOKEN_ARGS[@]+"${TOKEN_ARGS[@]}"} \
        --team-id "$TEAM_ID" \
        --container-id "$CONTAINER_ID" \
        --environment "$ENV_NAME"
    fi
    ;;
  *)
    sed -n '4,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac
