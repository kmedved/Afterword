#!/usr/bin/env bash
set -euo pipefail

# One-command local verification gate. Stops at the first failure.
#
# Usage: scripts/verify-all.sh [--skip-bench] [--derived-data DIR]
#
#   1. Packaging: THIRD_PARTY_NOTICES.md matches AfterwordKeyboardKit's bundled copy byte for byte,
#      every PrivacyInfo.xcprivacy passes `plutil -lint` with the required keys, personal builds
#      compile Training Capture while Distribution.xcconfig compiles it out (AfterwordCore's
#      stores and nightly analysis included), the Mac Studio's scripts/training-pull.py passes
#      its self-test, the ASR bench's standard-library unit tests pass (scripts/asr-bench), and
#      `afterword mcp` passes its stdio end-to-end check in both builds.
#   2. AfterwordCore unit tests (`swift test`).
#   3. AfterwordKeyboardKit tests on an iOS Simulator (iPhone 17, or any available iPhone).
#   4. Unsigned Mac build; the app carries its privacy manifest and notices.
#   5. Unsigned iPhone + embedded Watch, Share, and Keyboard build for the iOS Simulator; every
#      bundle carries its privacy manifest.
#   6. Bench build: Afterword-iPhone with AFTERWORD_BENCH (scripts/keyboard-bench), unless --skip-bench.
#
# A compiler warning in our own Swift code fails the step that built it.
#
# Builds use per-worktree DerivedData under ~/Library/Developer/Xcode/DerivedData, so re-runs are
# incremental; logs go there too and nothing is left in /tmp.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKIP_BENCH=0
DERIVED_DATA=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-bench) SKIP_BENCH=1; shift ;;
    --derived-data) DERIVED_DATA="${2:?--derived-data needs a directory}"; shift 2 ;;
    -h|--help) sed -n '4,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$DERIVED_DATA" ]]; then
  DERIVED_DATA="$HOME/Library/Developer/Xcode/DerivedData/AfterwordVerifyAll-$(printf '%s' "$REPO_ROOT" | shasum | cut -c1-8)"
fi
mkdir -p "$DERIVED_DATA"
LOGS="$DERIVED_DATA/logs"
mkdir -p "$LOGS"

STEP=0
STARTED=$SECONDS
section() {
  STEP=$((STEP + 1))
  STEP_STARTED=$SECONDS
  printf '\n==== [%d/6] %s ====\n' "$STEP" "$1"
}
done_step() { printf -- '---- [%d/6] OK (%ds)\n' "$STEP" $((SECONDS - STEP_STARTED)); }
fail() { printf '\n**** [%d/6] FAILED: %s\n' "$STEP" "$1" >&2; exit 1; }

# A compiler warning in our own Swift code fails the build step (packages we depend on don't count).
# Builds are incremental and a file that isn't recompiled doesn't warn again, so each warned file is
# touched: the warning comes back on every run until it's fixed.
# UITextChecker is main-actor in the SDK; the keyboard's word check uses it off the main thread on purpose.
KNOWN_WARNINGS='/CommonEnglishWords\.swift:[0-9:]* warning: call to main actor-isolated'
own_warnings() {
  { grep -hE "^$REPO_ROOT/(App|Packages/[^/]+/(Sources|Tests))/.*\.swift:[0-9]+:[0-9]+: warning:" "$1" || true; } \
    | { grep -vE "$KNOWN_WARNINGS" || true; } | sort -u
}

# Runs a build or test quietly into a log; on failure prints the errors and the log's path.
run_logged() {
  local log="$1" status=0 warnings; shift
  "$@" > "$log" 2>&1 || status=$?
  warnings="$(own_warnings "$log")"
  if [[ -n "$warnings" ]]; then
    printf '%s\n' "$warnings" | sed -E 's/\.swift:[0-9]+:[0-9]+: warning:.*/.swift/' | sort -u | tr '\n' '\0' | xargs -0 touch
  fi
  if [[ "$status" != 0 ]]; then
    grep -E "error:|\*\* (BUILD|TEST) FAILED|Test .* failed|✘|FAIL" "$log" | head -40 >&2 || true
    tail -15 "$log" >&2
    fail "$* (log: $log)"
  fi
  if [[ -n "$warnings" ]]; then
    printf '%s\n' "$warnings" >&2
    fail "compiler warnings in our own code (log: $log)"
  fi
}

require_in_bundle() {
  local bundle="$1"; shift
  [[ -d "$bundle" ]] || fail "missing build product $bundle"
  local file
  for file in "$@"; do
    [[ -f "$bundle/$file" ]] || fail "$(basename "$bundle") is missing $file"
    if [[ "$file" == *PrivacyInfo.xcprivacy ]]; then
      plutil -lint -s "$bundle/$file" || fail "$bundle/$file does not lint"
    fi
  done
  echo "[OK] $(basename "$bundle") carries $*"
}

# ---------------------------------------------------------------------------------------------
section "Packaging hygiene: notices parity and privacy manifests"
NOTICES="$REPO_ROOT/THIRD_PARTY_NOTICES.md"
BUNDLED_NOTICES="$REPO_ROOT/Packages/AfterwordKeyboardKit/Sources/AfterwordKeyboardKit/Resources/THIRD_PARTY_NOTICES.md"
cmp -s "$NOTICES" "$BUNDLED_NOTICES" \
  || fail "THIRD_PARTY_NOTICES.md differs from AfterwordKeyboardKit's copy; run: cp THIRD_PARTY_NOTICES.md ${BUNDLED_NOTICES#"$REPO_ROOT/"}"
echo "[OK] THIRD_PARTY_NOTICES.md matches AfterwordKeyboardKit's bundled copy byte for byte"

MANIFESTS=()
while IFS= read -r manifest; do MANIFESTS+=("$manifest"); done < <(
  find "$REPO_ROOT/App" "$REPO_ROOT/Packages" -name PrivacyInfo.xcprivacy -not -path '*/.build/*' | sort)
[[ ${#MANIFESTS[@]} -gt 0 ]] || fail "no PrivacyInfo.xcprivacy found"
for manifest in "${MANIFESTS[@]}"; do
  plutil -lint "$manifest" || fail "plutil -lint $manifest"
  for key in NSPrivacyTracking NSPrivacyTrackingDomains NSPrivacyCollectedDataTypes NSPrivacyAccessedAPITypes; do
    plutil -extract "$key" raw -o /dev/null "$manifest" 2>/dev/null \
      || plutil -extract "$key" json -o /dev/null "$manifest" 2>/dev/null \
      || fail "$manifest is missing $key"
  done
done
PBXPROJ="$REPO_ROOT/Afterword.xcodeproj/project.pbxproj"
plutil -lint -s "$PBXPROJ" || fail "project.pbxproj does not parse"
refs="$(grep -c 'PrivacyInfo.xcprivacy in Resources \*/,' "$PBXPROJ" || true)"
[[ "$refs" -ge 5 ]] || fail "PrivacyInfo.xcprivacy is in $refs Copy Bundle Resources phases (expected all 5 targets)"
echo "[OK] PrivacyInfo.xcprivacy is in the Copy Bundle Resources phase of all 5 targets"

CKDB="$REPO_ROOT/App/Config/CloudKitSchema.ckdb"
[[ -f "$CKDB" ]] || fail "missing $CKDB"
for plist in "$REPO_ROOT"/App/Config/*-Info.plist; do
  plutil -lint -s "$plist" || fail "plutil -lint $plist"
done
/usr/bin/python3 -I - "$CKDB" "$REPO_ROOT/App/Shared/CloudKitSchema.swift" "$REPO_ROOT/App/Shared/CloudSyncEngine.swift" <<'PY'
import re, sys
ckdb_path, schema_swift, sync_swift = sys.argv[1:4]
ckdb = open(ckdb_path).read()
swift_code = open(schema_swift).read() + "\n" + open(sync_swift).read()
expected_types = {"Recording", "AudioFile", "Transcript", "DictationTerm", "DictationReplacement", "DictationProfile", "DictationProjectSymbols"}
declared_types = set(re.findall(r'RECORD\s+TYPE\s+"?([A-Za-z0-9_]+)"?\s*\(', ckdb))
missing_types = sorted(expected_types - declared_types)
if missing_types:
    sys.exit(f"CloudKitSchema.ckdb is missing record types: {missing_types}")
written_fields = set(re.findall(r'record\["([A-Za-z0-9_]+)"\]\s*=', swift_code))
missing_fields = [f for f in sorted(written_fields) if not re.search(rf'\b"?{re.escape(f)}"?\s+(?:STRING|INT64|TIMESTAMP|ASSET|REFERENCE|DOUBLE|BYTES|LIST<)', ckdb)]
if missing_fields:
    sys.exit(f"CloudKitSchema.ckdb is missing fields written in Swift: {missing_fields}")
print(f"[OK] CloudKitSchema.ckdb declares all {len(expected_types)} record types and {len(written_fields)} written fields")
PY

# Training Capture is personal-build only (docs/TRAINING_CAPTURE.md): personal builds of every app
# target compile AFTERWORD_OWNER_BUILD and say so in their mic prompts; Distribution.xcconfig must
# swap in AFTERWORD_DISTRIBUTION and the plain prompts. scripts/release-archive.sh checks the binaries.
check_build_condition() {
  local mode="$1" extra=()
  [[ "$mode" == distribution ]] && extra=(-xcconfig "$REPO_ROOT/App/Config/Distribution.xcconfig")
  xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -alltargets -configuration Release ${extra[@]+"${extra[@]}"} \
    -showBuildSettings 2>/dev/null | /usr/bin/python3 -I -c '
import re, sys
mode = sys.argv[1]
targets, current = {}, None
for line in sys.stdin:
    m = re.match(r"Build settings for action \w+ and target \"?([^\":]+)\"?:", line)
    if m:
        current = targets.setdefault(m.group(1), {})
        continue
    m = re.match(r"\s+(\w+) = (.*)", line)
    if m and current is not None:
        current[m.group(1)] = m.group(2)
apps = {t: v for t, v in targets.items() if t.startswith("Afterword-")}
required = {"Afterword-Mac", "Afterword-iPhone", "Afterword-Watch", "Afterword-Share", "Afterword-Keyboard"}
if not required <= apps.keys():
    sys.exit(f"xcodebuild -showBuildSettings is missing targets {sorted(required - apps.keys())}")
for target, settings in sorted(apps.items()):
    conditions = settings.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "").split()
    flags = ("AFTERWORD_OWNER_BUILD" in conditions, "AFTERWORD_DISTRIBUTION" in conditions)
    if flags != ((True, False) if mode == "personal" else (False, True)):
        sys.exit(f"{target} {mode} build compiles {conditions}")
    for key in ("AFTERWORD_KEYBOARD_MIC_USAGE", "AFTERWORD_MAC_MIC_USAGE"):
        if ("personal build" in settings.get(key, "")) != (mode == "personal"):
            sys.exit(f"{target} {mode} build resolves {key} = {settings.get(key)!r}")
kind = "AFTERWORD_OWNER_BUILD" if mode == "personal" else "AFTERWORD_DISTRIBUTION, no owner code"
names = " ".join(sorted(apps))
print(f"[OK] {mode} builds: {len(apps)} app targets ({names}) compile {kind}")
' "$mode" || fail "Training Capture build gating ($mode builds)"
}
check_build_condition personal
check_build_condition distribution
/usr/bin/python3 -I "$REPO_ROOT/scripts/training-pull.py" self-test > "$LOGS/training-pull-self-test.log" 2>&1 \
  || { tail -20 "$LOGS/training-pull-self-test.log" >&2; fail "scripts/training-pull.py self-test"; }
echo "[OK] scripts/training-pull.py self-test: $(tail -1 "$LOGS/training-pull-self-test.log")"
/usr/bin/python3 -I -B -m unittest discover -s "$REPO_ROOT/scripts/asr-bench/tests" \
  -t "$REPO_ROOT/scripts/asr-bench" > "$LOGS/asr-bench-tests.log" 2>&1 \
  || { tail -30 "$LOGS/asr-bench-tests.log" >&2; fail "scripts/asr-bench unit tests"; }
echo "[OK] scripts/asr-bench unit tests: $(grep -E '^Ran ' "$LOGS/asr-bench-tests.log")"

# The stores and the nightly analysis live in AfterwordCore. The `afterword` CLI links all of it:
# build it both ways and check the Training Capture code is in the personal build only.
TRAINING_MARKERS='afterword\.training\.|TrainingStore|TrainingNightly|TrainingAttributor|TrainingCandidates|TrainingHubUploader|training-upload|ios-warm-session|collectorName|hubHost'
for mode in personal distribution; do
  flags=()
  [[ "$mode" == distribution ]] && flags=(-Xswiftc -DAFTERWORD_DISTRIBUTION)
  scratch="$DERIVED_DATA/Core-$mode"
  run_logged "$LOGS/core-$mode-build.log" swift build --package-path "$REPO_ROOT/Packages/AfterwordCore" \
    --product afterword --scratch-path "$scratch" ${flags[@]+"${flags[@]}"}
  cli="$(swift build --package-path "$REPO_ROOT/Packages/AfterwordCore" --scratch-path "$scratch" \
    ${flags[@]+"${flags[@]}"} --show-bin-path)/afterword"
  [[ -x "$cli" ]] || fail "no afterword CLI at $cli"
  found="$(strings -a "$cli" | grep -cE "$TRAINING_MARKERS" || true)"
  if [[ "$mode" == personal && "$found" == 0 ]]; then
    fail "the Training Capture marker check finds nothing in a personal build of AfterwordCore"
  elif [[ "$mode" == distribution && "$found" != 0 ]]; then
    fail "AfterwordCore built with AFTERWORD_DISTRIBUTION still contains Training Capture code ($found markers)"
  fi
  # `afterword mcp` (docs/MCP.md) must work the same in both builds: real stdio pipes, synthetic library.
  /usr/bin/python3 -I "$REPO_ROOT/scripts/mcp-stdio-check.py" "$cli" > "$LOGS/mcp-stdio-$mode.log" 2>&1 \
    || { cat "$LOGS/mcp-stdio-$mode.log" >&2; fail "afterword mcp stdio check ($mode build)"; }
done
echo "[OK] AfterwordCore: Training Capture (capture, nightly analysis) compiled in personal builds, out of distribution builds"
echo "[OK] afterword mcp: stdio end-to-end check passes in personal and distribution builds"
done_step

# ---------------------------------------------------------------------------------------------
section "AfterwordCore unit tests (swift test)"
run_logged "$LOGS/core-tests.log" swift test --package-path "$REPO_ROOT/Packages/AfterwordCore"
grep -E "Test run with .* passed|Executed .* tests" "$LOGS/core-tests.log" | tail -2 || true
done_step

# ---------------------------------------------------------------------------------------------
section "AfterwordKeyboardKit tests (iOS Simulator)"
SIMULATOR="$(xcrun simctl list devices available -j | /usr/bin/python3 -I -c '
import json, sys
devices = [d for runtime, ds in json.load(sys.stdin)["devices"].items() if "iOS" in runtime for d in ds
           if d.get("isAvailable") and d["name"].startswith("iPhone")]
preferred = [d for d in devices if d["name"] == "iPhone 17"] or devices
if preferred:
    print(preferred[0]["udid"] + "\t" + preferred[0]["name"])
')"
[[ -n "$SIMULATOR" ]] || fail "no available iPhone Simulator (install one in Xcode → Settings → Components)"
SIM_ID="${SIMULATOR%%$'\t'*}"
echo "Simulator: ${SIMULATOR#*$'\t'} ($SIM_ID)"
(
  cd "$REPO_ROOT/Packages/AfterwordKeyboardKit"
  run_logged "$LOGS/keyboardkit-tests.log" xcodebuild test -scheme AfterwordKeyboardKit \
    -destination "platform=iOS Simulator,id=$SIM_ID" -derivedDataPath "$DERIVED_DATA/KeyboardKit"
)
grep -E "Test run with .* passed|Executed .* tests, with" "$LOGS/keyboardkit-tests.log" | tail -2 || true
done_step

# ---------------------------------------------------------------------------------------------
section "Unsigned Mac build (Afterword-Mac)"
run_logged "$LOGS/mac-build.log" xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -scheme Afterword-Mac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DERIVED_DATA/App" CODE_SIGNING_ALLOWED=NO build
require_in_bundle "$DERIVED_DATA/App/Build/Products/Debug/Afterword-Mac.app/Contents/Resources" \
  PrivacyInfo.xcprivacy THIRD_PARTY_NOTICES.md
[[ ! -e "$DERIVED_DATA/App/Build/Products/Debug/Afterword-Mac.app/Contents/Resources/FluidAudio_LuxTtsG2pResources.bundle" ]] \
  || fail "Afterword-Mac.app still contains unused FluidAudio_LuxTtsG2pResources.bundle"
echo "[OK] FluidAudio_LuxTtsG2pResources.bundle stripped from Afterword-Mac.app"
done_step

# ---------------------------------------------------------------------------------------------
section "Unsigned iPhone + embedded Watch, Share, and Keyboard build (iOS Simulator)"
run_logged "$LOGS/iphone-build.log" xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -scheme Afterword-iPhone \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED_DATA/App" CODE_SIGNING_ALLOWED=NO build
PHONE_APP="$DERIVED_DATA/App/Build/Products/Debug-iphonesimulator/Afterword-iPhone.app"
require_in_bundle "$PHONE_APP" PrivacyInfo.xcprivacy \
  AfterwordKeyboardKit_AfterwordKeyboardKit.bundle/THIRD_PARTY_NOTICES.md
cmp -s "$NOTICES" "$PHONE_APP/AfterwordKeyboardKit_AfterwordKeyboardKit.bundle/THIRD_PARTY_NOTICES.md" \
  || fail "the iPhone app's bundled notices are stale"
WATCH_APP="$(find "$PHONE_APP" -maxdepth 2 -name 'Afterword-Watch.app' -type d | head -1)"
[[ -n "$WATCH_APP" ]] || fail "Afterword-iPhone.app does not embed Afterword-Watch.app"
require_in_bundle "$WATCH_APP" PrivacyInfo.xcprivacy
require_in_bundle "$PHONE_APP/PlugIns/Afterword-Share.appex" PrivacyInfo.xcprivacy
require_in_bundle "$PHONE_APP/PlugIns/Afterword-Keyboard.appex" PrivacyInfo.xcprivacy
LEFTOVER_TTS="$(find "$PHONE_APP" -name 'FluidAudio_LuxTtsG2pResources.bundle' 2>/dev/null || true)"
[[ -z "$LEFTOVER_TTS" ]] || fail "iOS bundle still contains unused FluidAudio_LuxTtsG2pResources.bundle: $LEFTOVER_TTS"
echo "[OK] FluidAudio_LuxTtsG2pResources.bundle stripped from Afterword-iPhone.app and embedded targets"
done_step

# ---------------------------------------------------------------------------------------------
section "Bench build (Afterword-iPhone with AFTERWORD_BENCH)"
if [[ "$SKIP_BENCH" == 1 ]]; then
  echo "Skipped (--skip-bench)"
else
  # Its own DerivedData: the compilation condition applies to every target, packages included.
  run_logged "$LOGS/bench-build.log" xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -scheme Afterword-iPhone \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED_DATA/Bench" CODE_SIGNING_ALLOWED=NO \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) AFTERWORD_BENCH' build
  echo "[OK] Bench build compiled"
fi
done_step

printf '\nAll checks passed in %dm%02ds (logs: %s)\n' $(((SECONDS - STARTED) / 60)) $(((SECONDS - STARTED) % 60)) "$LOGS"
