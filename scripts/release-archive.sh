#!/usr/bin/env bash
set -euo pipefail

# Build and verify distribution archives for Afterword without disturbing daily Development installs.
#
# Channels:
#   ios   Archives Afterword-iPhone (with embedded Watch, Share, Keyboard, widgets) using Distribution.xcconfig
#         (CloudKit/APNs = Production) for App Store Connect / TestFlight.
#   mac   Archives Afterword-Mac using Distribution.xcconfig (CloudKit/APNs = Production, Hardened
#         Runtime) for Developer ID notarized direct distribution.
#
# Usage:
#   scripts/release-archive.sh ios [--dry-run] [--export] [--upload] [--version X.Y] [--build N] [--out-dir DIR]
#   scripts/release-archive.sh mac [--dry-run] [--export] [--notarize --notary-profile PROFILE] [--version X.Y] [--build N] [--out-dir DIR]
#
#   --dry-run   Unsigned archive verification (no signing certs, no upload, proves Distribution.xcconfig
#               Production entitlements, PrivacyInfo.xcprivacy, notices, and stripped LuxTTS bundle).
#   --export    Export .ipa (App Store Connect) or Developer ID .app from the signed archive.
#   --upload    (iOS only, implies --export) Upload exported build directly to App Store Connect.
#   --notarize  (Mac only, implies --export) Zip, submit via `xcrun notarytool --wait`, and staple.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHANNEL="${1:-help}"
shift || true

DRY_RUN=0
DO_EXPORT=0
DO_UPLOAD=0
DO_NOTARIZE=0
NOTARY_PROFILE=""
VERSION=""
BUILD_NUM=""
OUT_DIR=""
ALLOW_DEV_WATCH=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --export) DO_EXPORT=1; shift ;;
    --upload) DO_EXPORT=1; DO_UPLOAD=1; shift ;;
    --notarize) DO_EXPORT=1; DO_NOTARIZE=1; shift ;;
    --notary-profile) NOTARY_PROFILE="${2:?--notary-profile requires a keychain profile name}"; shift 2 ;;
    --version) VERSION="${2:?--version requires X.Y}"; shift 2 ;;
    --build) BUILD_NUM="${2:?--build requires an integer}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:?--out-dir requires a directory}"; shift 2 ;;
    --allow-dev-watch-mode) ALLOW_DEV_WATCH=1; shift ;;
    -h|--help) sed -n '4,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$CHANNEL" in
  ios|mac) ;;
  *) sed -n '4,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

read_xcconfig() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 1
  awk -F'=' -v k="$key" '$1 ~ "^[[:space:]]*" k "[[:space:]]*$" { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }' "$file"
}

TEAM_ID="${DEVELOPMENT_TEAM:-$(read_xcconfig DEVELOPMENT_TEAM "$REPO_ROOT/App/Config/Signing.local.xcconfig" || true)}"

# Run preflight first; require strict compliance for real iOS App Store uploads unless explicitly overridden.
if [[ "$CHANNEL" == "ios" && "$DRY_RUN" == 0 && "$ALLOW_DEV_WATCH" == 0 ]]; then
  "$REPO_ROOT/scripts/release-preflight.sh" --strict
else
  "$REPO_ROOT/scripts/release-preflight.sh"
fi

if [[ -z "$OUT_DIR" ]]; then
  OUT_DIR="$HOME/Library/Developer/Xcode/DerivedData/AfterwordRelease-$(printf '%s' "$REPO_ROOT" | shasum | cut -c1-8)/$CHANNEL"
fi
mkdir -p "$OUT_DIR"
DERIVED_DATA="$OUT_DIR/DerivedData"
ARCHIVE_PATH="$OUT_DIR/Afterword-${CHANNEL}.xcarchive"
rm -rf "$ARCHIVE_PATH"

EXTRA_SETTINGS=() # expanded as ${A[@]+"${A[@]}"}: macOS's own bash calls an empty array unbound
# The Mac app is Apple silicon only; without this its packages compile for Intel too.
[[ "$CHANNEL" == mac ]] && EXTRA_SETTINGS+=("ARCHS=arm64")
[[ -n "$VERSION" ]] && EXTRA_SETTINGS+=("MARKETING_VERSION=$VERSION")
[[ -n "$BUILD_NUM" ]] && EXTRA_SETTINGS+=("CURRENT_PROJECT_VERSION=$BUILD_NUM")
if [[ "$DRY_RUN" == 1 ]]; then
  EXTRA_SETTINGS+=("CODE_SIGNING_ALLOWED=NO" "CODE_SIGNING_REQUIRED=NO" "CODE_SIGN_IDENTITY=")
fi

verify_no_luxtts() {
  local root="$1"
  local leftover
  leftover="$(find "$root" -name 'FluidAudio_LuxTtsG2pResources.bundle' 2>/dev/null || true)"
  if [[ -n "$leftover" ]]; then
    echo "[FAIL] Archive still contains FluidAudio_LuxTtsG2pResources.bundle: $leftover" >&2
    exit 1
  fi
  echo "[OK] No FluidAudio_LuxTtsG2pResources.bundle in archive"
}

# Training Capture is personal-build only (docs/TRAINING_CAPTURE.md): an archive built with
# Distribution.xcconfig must not carry any of its code. Checks every Mach-O in the bundle.
verify_no_training_capture() {
  local app_path="$1" binary hits=0
  local markers='afterword\.training\.|afterword\.keyboard\.training|mac\.training|training-nightly|TrainingStore|TrainingNightly|TrainingAttributor|KeyboardTrainingHooks|TypingTrainingFilter|DictationOutcomeTracker|MacTrainingHub|afterword-training|TrainingHubUploader|PhoneTrainingCapture|training-upload|ios-warm-session|collectorName|hubHost|hubReadyMs'
  while IFS= read -r binary; do
    [[ "$(file -b "$binary")" == *Mach-O* ]] || continue
    # Not `strings | grep -q`: under pipefail, grep's early exit fails `strings` and hides the match.
    local found
    found="$(strings -a "$binary" | grep -cE "$markers" || true)"
    if [[ "$found" != 0 ]]; then
      echo "[FAIL] ${binary#"$app_path"/} carries Training Capture code ($found matches)" >&2
      hits=1
    fi
  done < <(find "$app_path" -type f \( -perm -u+x -o -name '*.dylib' \))
  [[ "$hits" == 0 ]] || exit 1
  echo "[OK] No Training Capture code in $(basename "$app_path")"
}

verify_production_entitlements() {
  local target_name="$1"
  local app_path="$2"
  if [[ "$DRY_RUN" == 1 ]]; then
    # Verify Xcode resolved Distribution.xcconfig into the generated .xcent entitlements file.
    local xcent
    xcent="$(find "$DERIVED_DATA/Build/Intermediates.noindex/ArchiveIntermediates" -path "*/${target_name}.build/*" -name '*.xcent' 2>/dev/null | head -1 || true)"
    if [[ -n "$xcent" ]]; then
      local ck_env
      ck_env="$(plutil -extract com.apple.developer.icloud-container-environment raw "$xcent" 2>/dev/null || true)"
      [[ "$ck_env" == "Production" ]] || { echo "[FAIL] $xcent resolved icloud-container-environment='$ck_env' (expected Production)" >&2; exit 1; }
      echo "[OK] $target_name .xcent resolved icloud-container-environment = Production"
    else
      # When CODE_SIGNING_ALLOWED=NO, verify build settings directly via xcodebuild -showBuildSettings.
      local ck_setting
      ck_setting="$(xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -scheme "$target_name" -configuration Release \
        -xcconfig "$REPO_ROOT/App/Config/Distribution.xcconfig" -showBuildSettings 2>/dev/null \
        | awk -F' = ' '$1 ~ /AFTERWORD_CLOUDKIT_ENVIRONMENT$/ { print $2; exit }')"
      [[ "$ck_setting" == "Production" ]] || { echo "[FAIL] $target_name AFTERWORD_CLOUDKIT_ENVIRONMENT='$ck_setting' (expected Production)" >&2; exit 1; }
      echo "[OK] $target_name Distribution.xcconfig resolved AFTERWORD_CLOUDKIT_ENVIRONMENT = Production"
    fi
  else
    local ent_plist="$OUT_DIR/${target_name}-entitlements.plist"
    codesign -d --entitlements - --xml "$app_path" > "$ent_plist" 2>/dev/null
    local ck_env
    ck_env="$(plutil -extract com.apple.developer.icloud-container-environment raw "$ent_plist" 2>/dev/null || true)"
    [[ "$ck_env" == "Production" ]] || { echo "[FAIL] Signed $target_name has icloud-container-environment='$ck_env' (expected Production)" >&2; exit 1; }
    echo "[OK] Signed $target_name carries icloud-container-environment = Production"
  fi
}

if [[ "$CHANNEL" == "ios" ]]; then
  echo "=== Archiving Afterword-iPhone (Distribution.xcconfig -> Production) ==="
  xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" \
    -scheme Afterword-iPhone \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -xcconfig "$REPO_ROOT/App/Config/Distribution.xcconfig" \
    -derivedDataPath "$DERIVED_DATA" \
    -archivePath "$ARCHIVE_PATH" \
    ${EXTRA_SETTINGS[@]+"${EXTRA_SETTINGS[@]}"} \
    archive > "$OUT_DIR/archive.log" 2>&1 || { tail -40 "$OUT_DIR/archive.log" >&2; exit 1; }

  APP_PATH="$ARCHIVE_PATH/Products/Applications/Afterword-iPhone.app"
  [[ -d "$APP_PATH" ]] || { echo "[FAIL] Missing $APP_PATH" >&2; exit 1; }
  [[ -f "$APP_PATH/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing iPhone PrivacyInfo.xcprivacy" >&2; exit 1; }
  [[ -f "$APP_PATH/PlugIns/Afterword-Share.appex/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing Share PrivacyInfo.xcprivacy" >&2; exit 1; }
  [[ -f "$APP_PATH/PlugIns/Afterword-Keyboard.appex/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing Keyboard PrivacyInfo.xcprivacy" >&2; exit 1; }
  [[ -f "$APP_PATH/PlugIns/Afterword-iPhoneWidgets.appex/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing iPhoneWidgets PrivacyInfo.xcprivacy" >&2; exit 1; }
  WATCH_APP="$(find "$APP_PATH" -maxdepth 2 -name 'Afterword-Watch.app' -type d | head -1)"
  [[ -n "$WATCH_APP" && -f "$WATCH_APP/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing Watch PrivacyInfo.xcprivacy" >&2; exit 1; }
  [[ -f "$WATCH_APP/PlugIns/Afterword-WatchWidgets.appex/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing WatchWidgets PrivacyInfo.xcprivacy" >&2; exit 1; }
  echo "[OK] All 6 archived iOS/Watch/Extension bundles carry PrivacyInfo.xcprivacy"
  verify_no_luxtts "$APP_PATH"
  verify_no_training_capture "$APP_PATH"
  verify_production_entitlements "Afterword-iPhone" "$APP_PATH"

  if [[ "$DO_EXPORT" == 1 && "$DRY_RUN" == 0 ]]; then
    [[ -n "$TEAM_ID" ]] || { echo "[FAIL] Missing DEVELOPMENT_TEAM for export" >&2; exit 1; }
    EXPORT_PLIST="$OUT_DIR/ExportOptions-iOS.plist"
    DEST="$([[ "$DO_UPLOAD" == 1 ]] && echo "upload" || echo "export")"
    cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key>
	<string>${DEST}</string>
	<key>method</key>
	<string>app-store-connect</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>teamID</key>
	<string>${TEAM_ID}</string>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
PLIST
    EXPORT_DIR="$OUT_DIR/export"
    rm -rf "$EXPORT_DIR"
    echo "=== Exporting iOS archive (destination=${DEST}) ==="
    xcodebuild -exportArchive \
      -archivePath "$ARCHIVE_PATH" \
      -exportPath "$EXPORT_DIR" \
      -exportOptionsPlist "$EXPORT_PLIST" \
      -allowProvisioningUpdates > "$OUT_DIR/export.log" 2>&1 || { tail -40 "$OUT_DIR/export.log" >&2; exit 1; }
    echo "[OK] iOS export finished: $EXPORT_DIR"
  fi
else
  echo "=== Archiving Afterword-Mac (Distribution.xcconfig -> Production) ==="
  xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" \
    -scheme Afterword-Mac \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -xcconfig "$REPO_ROOT/App/Config/Distribution.xcconfig" \
    -derivedDataPath "$DERIVED_DATA" \
    -archivePath "$ARCHIVE_PATH" \
    ${EXTRA_SETTINGS[@]+"${EXTRA_SETTINGS[@]}"} \
    archive > "$OUT_DIR/archive.log" 2>&1 || { tail -40 "$OUT_DIR/archive.log" >&2; exit 1; }

  APP_PATH="$ARCHIVE_PATH/Products/Applications/Afterword-Mac.app"
  [[ -d "$APP_PATH" ]] || { echo "[FAIL] Missing $APP_PATH" >&2; exit 1; }
  [[ -f "$APP_PATH/Contents/Resources/PrivacyInfo.xcprivacy" ]] || { echo "[FAIL] Missing Mac PrivacyInfo.xcprivacy" >&2; exit 1; }
  [[ -f "$APP_PATH/Contents/Resources/THIRD_PARTY_NOTICES.md" ]] || { echo "[FAIL] Missing Mac THIRD_PARTY_NOTICES.md" >&2; exit 1; }
  echo "[OK] Archived Afterword-Mac.app carries PrivacyInfo.xcprivacy and THIRD_PARTY_NOTICES.md"
  verify_no_luxtts "$APP_PATH"
  verify_no_training_capture "$APP_PATH"
  verify_production_entitlements "Afterword-Mac" "$APP_PATH"

  if [[ "$DO_EXPORT" == 1 && "$DRY_RUN" == 0 ]]; then
    [[ -n "$TEAM_ID" ]] || { echo "[FAIL] Missing DEVELOPMENT_TEAM for export" >&2; exit 1; }
    EXPORT_PLIST="$OUT_DIR/ExportOptions-Mac.plist"
    cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>${TEAM_ID}</string>
</dict>
</plist>
PLIST
    EXPORT_DIR="$OUT_DIR/export"
    rm -rf "$EXPORT_DIR"
    echo "=== Exporting Developer ID Mac app ==="
    xcodebuild -exportArchive \
      -archivePath "$ARCHIVE_PATH" \
      -exportPath "$EXPORT_DIR" \
      -exportOptionsPlist "$EXPORT_PLIST" \
      -allowProvisioningUpdates > "$OUT_DIR/export.log" 2>&1 || { tail -40 "$OUT_DIR/export.log" >&2; exit 1; }
    EXPORTED_APP="$EXPORT_DIR/Afterword-Mac.app"
    codesign --verify --deep --strict --options=runtime "$EXPORTED_APP"
    echo "[OK] Developer ID Mac export verified: $EXPORTED_APP"

    if [[ "$DO_NOTARIZE" == 1 ]]; then
      [[ -n "$NOTARY_PROFILE" ]] || { echo "[FAIL] --notarize requires --notary-profile <keychain-profile>" >&2; exit 1; }
      ZIP_PATH="$OUT_DIR/Afterword-Mac.zip"
      rm -f "$ZIP_PATH"
      ditto -c -k --keepParent "$EXPORTED_APP" "$ZIP_PATH"
      echo "=== Submitting to Apple Notary Service (profile: $NOTARY_PROFILE) ==="
      xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
      xcrun stapler staple "$EXPORTED_APP"
      xcrun stapler validate "$EXPORTED_APP"
      echo "[OK] Notarized and stapled: $EXPORTED_APP"
    fi
  fi
fi

echo "Done. Archive: $ARCHIVE_PATH (log: $OUT_DIR/archive.log)"
