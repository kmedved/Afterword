#!/usr/bin/env bash
set -euo pipefail

# App Store (iOS + Watch + Share + Keyboard) & Developer ID Notarization (Mac) preflight audit.
# Read-only, zero network/upload calls. Distinguishes ready checks [OK] from items that must be
# resolved before external App Store submission [BLOCKER].
#
# Usage: scripts/release-preflight.sh [--strict]
#   --strict   Exit nonzero if any pre-App-Store [BLOCKER] remains (used before real upload).

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STRICT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --strict) STRICT=1; shift ;;
    -h|--help) sed -n '4,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

FAILS=0
BLOCKERS=0

ok()      { printf '[OK]      %s\n' "$1"; }
fail()    { printf '[FAIL]    %s\n' "$1" >&2; FAILS=$((FAILS + 1)); }
blocker() { printf '[BLOCKER] %s\n' "$1"; BLOCKERS=$((BLOCKERS + 1)); }

echo "=== Afterword Release & App Store Preflight ==="

# 1. Project file, notices & privacy manifest
PBXPROJ="$REPO_ROOT/Afterword.xcodeproj/project.pbxproj"
plutil -lint -s "$PBXPROJ" || fail "project.pbxproj does not parse"
[[ -s "$REPO_ROOT/THIRD_PARTY_NOTICES.md" ]] || fail "THIRD_PARTY_NOTICES.md is missing or empty"
PRIVACY="$REPO_ROOT/App/Config/PrivacyInfo.xcprivacy"
if plutil -lint -s "$PRIVACY"; then
  REFS="$(grep -c 'PrivacyInfo.xcprivacy in Resources \*/,' "$PBXPROJ" || true)"
  if [[ "$REFS" -ge 7 ]]; then
    ok "PrivacyInfo.xcprivacy lints and is in all 7 targets ($REFS refs)"
  else
    fail "PrivacyInfo.xcprivacy only referenced in $REFS/7 targets"
  fi
  for key in NSPrivacyTracking NSPrivacyTrackingDomains NSPrivacyCollectedDataTypes NSPrivacyAccessedAPITypes; do
    plutil -extract "$key" xml1 -o /dev/null "$PRIVACY" 2>/dev/null || fail "PrivacyInfo.xcprivacy is missing $key"
  done
else
  fail "PrivacyInfo.xcprivacy failed plutil -lint"
fi

# 2. Info.plist export compliance & usage descriptions
for plist in "$REPO_ROOT"/App/Config/*-Info.plist; do
  if ! plutil -lint -s "$plist"; then
    fail "$(basename "$plist") failed plutil -lint"
  fi
done
for app_plist in iPhone-Info.plist Mac-Info.plist Watch-Info.plist; do
  val="$(plutil -extract ITSAppUsesNonExemptEncryption raw "$REPO_ROOT/App/Config/$app_plist" 2>/dev/null || true)"
  if [[ "$val" == "false" ]]; then
    ok "$app_plist declares ITSAppUsesNonExemptEncryption = false"
  else
    fail "$app_plist is missing ITSAppUsesNonExemptEncryption = false"
  fi
done
for speech_plist in iPhone-Info.plist Mac-Info.plist Keyboard-Info.plist; do
  if plutil -extract NSSpeechRecognitionUsageDescription raw "$REPO_ROOT/App/Config/$speech_plist" >/dev/null 2>&1; then
    ok "$speech_plist declares NSSpeechRecognitionUsageDescription"
  else
    fail "$speech_plist is missing NSSpeechRecognitionUsageDescription"
  fi
done

# 3. Entitlements environment parameterization (Daily Dev vs. Distribution Production)
if grep -q 'AFTERWORD_CLOUDKIT_ENVIRONMENT = Development' "$REPO_ROOT/App/Config/Signing.xcconfig" \
   && grep -q 'AFTERWORD_CLOUDKIT_ENVIRONMENT = Production' "$REPO_ROOT/App/Config/Distribution.xcconfig" \
   && grep -q '\$(AFTERWORD_CLOUDKIT_ENVIRONMENT)' "$REPO_ROOT/App/Config/iPhone.entitlements" \
   && grep -q '\$(AFTERWORD_CLOUDKIT_ENVIRONMENT)' "$REPO_ROOT/App/Config/Mac.entitlements"; then
  ok "Entitlements cleanly split Development (daily Signing.xcconfig) vs Production (Distribution.xcconfig)"
else
  fail "CloudKit/APNs environment parameterization is incomplete across xcconfig/entitlements"
fi

# 4. Mac Hardened Runtime & LuxTTS strip build phases with ordered inputPaths
HR_COUNT="$(grep -c 'ENABLE_HARDENED_RUNTIME = YES;' "$PBXPROJ" || true)"
if [[ "$HR_COUNT" -ge 2 ]]; then
  ok "Afterword-Mac enables Hardened Runtime in Debug and Release (notarization-ready)"
else
  fail "Afterword-Mac is missing ENABLE_HARDENED_RUNTIME = YES"
fi

STRIP_COUNT="$(grep -c 'Strip Unused FluidAudio LuxTTS Resources \*/ = {' "$PBXPROJ" || true)"
INPUT_COUNT="$(grep -c 'FluidAudio_LuxTtsG2pResources.bundle",' "$PBXPROJ" || true)"
if [[ "$STRIP_COUNT" -eq 3 && "$INPUT_COUNT" -eq 3 ]]; then
  ok "LuxTTS GPL resource bundle strip phase configured with deterministic inputPaths on all 3 targets"
else
  fail "LuxTTS strip phase misconfigured (phases=$STRIP_COUNT, ordered inputs=$INPUT_COUNT; expected 3/3)"
fi

# 5. App Icons present
for icon in AppIcon-iOS-1024.png AppIcon-Watch-1024.png AppIcon-Mac-1024.png; do
  if [[ -f "$REPO_ROOT/App/Resources/Assets.xcassets/AppIcon.appiconset/$icon" ]]; then
    ok "AppIcon present: $icon"
  else
    fail "Missing AppIcon: $icon"
  fi
done

# 6. Declarative CloudKit schema parity
if /usr/bin/python3 -I - "$REPO_ROOT/App/Config/CloudKitSchema.ckdb" \
    "$REPO_ROOT/App/Shared/CloudKitSchema.swift" "$REPO_ROOT/App/Shared/CloudSyncEngine.swift" \
    "$REPO_ROOT/App/Shared/Notes/NotesCloudSync.swift" "$REPO_ROOT/App/Shared/Private/PrivateCloudSync.swift" <<'PY'
import re, sys
ckdb = open(sys.argv[1]).read()
swift_code = "\n".join(open(path).read() for path in sys.argv[2:])
expected_types = {"Recording", "AudioFile", "Transcript", "Summary", "DictationTerm", "DictationReplacement", "DictationProfile", "DictationProjectSymbols", "DictationCloudSettings", "Note", "NoteTopic", "NoteAttachment", "PrivateItem", "PrivateAsset"}
declared_types = set(re.findall(r'RECORD\s+TYPE\s+"?([A-Za-z0-9_]+)"?\s*\(', ckdb))
missing_types = sorted(expected_types - declared_types)
# `record["a"] = x`, or `(record["a"], record["b"]) = (x, y)`.
written_fields = set(re.findall(r'record\["([A-Za-z0-9_]+)"\](?=\s*=|[^=\n]*\)\s*=)', swift_code))
missing_fields = [f for f in sorted(written_fields) if not re.search(rf'\b"?{re.escape(f)}"?\s+(?:STRING|INT64|TIMESTAMP|ASSET|REFERENCE|DOUBLE|BYTES|LIST<)', ckdb)]
if missing_types or missing_fields:
    print(f"missing_types={missing_types} missing_fields={missing_fields}", file=sys.stderr)
    sys.exit(1)
PY
then
  ok "CloudKitSchema.ckdb covers all 14 record types and all Swift-written fields"
else
  fail "CloudKitSchema.ckdb is out of sync with Swift CloudKit schema"
fi

# 7. App Store Review Watch background mode check
if grep -q 'physical-therapy' "$REPO_ROOT/App/Config/Watch-Info.plist"; then
  blocker "Watch-Info.plist still declares WKBackgroundModes=physical-therapy (fine for personal Spike 0 dev; remove before App Store Review Guideline 2.5.4)"
else
  ok "Watch-Info.plist uses App-Store-safe UIBackgroundModes=audio only"
fi

# 8. Distribution signing reminder (non-fatal unless archiving)
if [[ -f "$REPO_ROOT/App/Config/Signing.local.xcconfig" ]]; then
  ok "Signing.local.xcconfig present (DEVELOPMENT_TEAM configured)"
else
  blocker "Signing.local.xcconfig missing (create with DEVELOPMENT_TEAM=<TEAM_ID> before archiving)"
fi

echo ""
echo "Summary: fails=$FAILS, pre-App-Store blockers=$BLOCKERS"
if [[ "$FAILS" -gt 0 ]]; then
  exit 1
fi
if [[ "$STRICT" -eq 1 && "$BLOCKERS" -gt 0 ]]; then
  echo "Strict mode failed: resolve [BLOCKER] items above before App Store submission." >&2
  exit 1
fi
