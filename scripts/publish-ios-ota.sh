#!/usr/bin/env bash
# Puts a signed personal-build Afterword iPhone app on the hub's tailnet listener for one over-the-air install
# (DEC-89 Option 1b; docs/RELEASE_PIPELINE.md): an expiring capability URL under https://<hub>:10000/ota/<token>/,
# opened on the iPhone in Safari. Tailnet-only (`tailscale serve`, never Funnel).
#
# Usage:
#   scripts/publish-ios-ota.sh --app /path/to/Afterword-iPhone.app [--ttl-minutes N] [--base-url URL] [--no-verify]
#   scripts/publish-ios-ota.sh --build [--ttl-minutes N] [--base-url URL] [--no-verify]
#
# --build makes a signed personal Release with xcodebuild (never the Xcode app, which must be closed), then publishes
# it. training-pull.py publish-ota refuses an app that fails `codesign --verify --deep --strict`, carries the
# Production CloudKit environment, or isn't a personal build.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
app="" build=0 pass=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) app="${2:?--app needs a path}"; shift 2 ;;
    --build) build=1; shift ;;
    --ttl-minutes|--base-url|--vault) pass+=("$1" "${2:?$1 needs a value}"); shift 2 ;;
    --no-verify) pass+=("$1"); shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ $build -eq 1 && -n "$app" ]] || [[ $build -eq 0 && -z "$app" ]]; then
  echo "Pass exactly one of --app PATH or --build." >&2
  exit 2
fi

if [[ $build -eq 1 ]]; then
  if pgrep -x Xcode >/dev/null; then
    echo "Xcode is open: quit it first (--build uses xcodebuild only)." >&2
    exit 1
  fi
  dd="${AFTERWORD_OTA_DERIVED_DATA:-$HOME/Library/Caches/afterword-ota-build}"
  log="$dd/build.log"
  mkdir -p "$dd"
  echo "Building a signed personal Release of Afterword-iPhone (log: $log)…"
  # As docs/RELEASE_PIPELINE.md builds for your own devices: the commit count tells builds apart on the phone.
  build_number="$(git -C "$repo" rev-list --count HEAD)"
  if ! xcodebuild -project "$repo/Afterword.xcodeproj" -scheme Afterword-iPhone -configuration Release \
      -destination 'generic/platform=iOS' -derivedDataPath "$dd" -allowProvisioningUpdates \
      CURRENT_PROJECT_VERSION="$build_number" build >"$log" 2>&1; then
    grep -E " error: " "$log" | sort -u | head -20 >&2 || true
    echo "xcodebuild failed (log: $log)." >&2
    exit 1
  fi
  app="$dd/Build/Products/Release-iphoneos/Afterword-iPhone.app"
fi

exec python3 -I "$repo/scripts/training-pull.py" publish-ota --app "$app" ${pass[@]+"${pass[@]}"}
