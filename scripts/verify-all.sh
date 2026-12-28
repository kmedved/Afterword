#!/usr/bin/env bash
set -euo pipefail

# One-command local verification gate.
#
# Usage: scripts/verify-all.sh [--derived-data DIR]
#
# These run side by side:
#   hygiene       release-preflight.sh (privacy manifest, plists, entitlements, CloudKit schema); personal builds
#                 compile Training Capture and Distribution.xcconfig compiles it out; training-pull.py's self-test;
#                 the ASR bench's unit tests.
#   distribution  AfterwordCore built for distribution holds no Training Capture code.
#   keyboard      AfterwordKeyboardKit tests on an iOS Simulator (iPhone 17, or any available iPhone).
#   mac           Unsigned Mac build; the app carries its privacy manifest and notices.
#   iphone        Unsigned iPhone + embedded Watch, Share, and Keyboard build for the iOS Simulator; every bundle
#                 carries its privacy manifest.
#   vault         VaultCore tests (Notes).
#   core          Builds AfterwordCore and its tests; makes the distribution lane's check on a personal build.
# Then the AfterwordCore tests run on their own: several have deadlines a Mac busy with builds can miss.
#
# A compiler warning in our own Swift code fails the lane that built it.
#
# Builds use per-worktree DerivedData under ~/Library/Developer/Xcode/DerivedData, so re-runs are
# incremental; logs go there too and nothing is left in /tmp.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$REPO_ROOT/Packages/AfterwordCore"
DERIVED_DATA=""
while [[ $# -gt 0 ]]; do
  case "$1" in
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

fail() { printf '**** FAILED: %s\n' "$1" >&2; exit 1; }

# A compiler warning in our own Swift code fails the build step (packages we depend on don't count).
# Builds are incremental and a file that isn't recompiled doesn't warn again, so each warned file is
# touched when the lanes are done: the warning comes back on every run until it's fixed.
# UITextChecker is main-actor in the SDK; the keyboard's word check uses it off the main thread on purpose.
KNOWN_WARNINGS='/CommonEnglishWords\.swift:[0-9:]* warning: call to main actor-isolated'
own_warnings() {
  { grep -hE "^$REPO_ROOT/(App|Packages/[^/]+/(Sources|Tests))/.*\.swift:[0-9]+:[0-9]+: warning:" "$1" || true; } \
    | { grep -vE "$KNOWN_WARNINGS" || true; } | sort -u
}

WARNED="$LOGS/warned-files"
: > "$WARNED"

# Runs a build or test quietly into a log; on failure prints the errors and the log's path.
run_logged() {
  local log="$1" status=0 warnings; shift
  "$@" > "$log" 2>&1 || status=$?
  warnings="$(own_warnings "$log")"
  if [[ -n "$warnings" ]]; then
    printf '%s\n' "$warnings" | sed -E 's/\.swift:[0-9]+:[0-9]+: warning:.*/.swift/' | sort -u >> "$WARNED"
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

# An unsigned Debug build of a scheme into its own DerivedData.
build_app() {
  local lane="$1" scheme="$2" destination="$3"
  run_logged "$LOGS/$lane-build.log" xcodebuild -project "$REPO_ROOT/Afterword.xcodeproj" -scheme "$scheme" \
    -destination "$destination" -derivedDataPath "$DERIVED_DATA/$lane" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
}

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
required = {"Afterword-Mac", "Afterword-iPhone", "Afterword-Watch", "Afterword-WatchWidgets", "Afterword-Share", "Afterword-Keyboard"}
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

check_hygiene() {
  "$REPO_ROOT/scripts/release-preflight.sh"
  check_build_condition personal
  check_build_condition distribution
  /usr/bin/python3 -I "$REPO_ROOT/scripts/training-pull.py" self-test > "$LOGS/training-pull-self-test.log" 2>&1 \
    || { tail -20 "$LOGS/training-pull-self-test.log" >&2; fail "scripts/training-pull.py self-test"; }
  echo "[OK] scripts/training-pull.py self-test: $(tail -1 "$LOGS/training-pull-self-test.log")"
  /usr/bin/python3 -I -B -m unittest discover -s "$REPO_ROOT/scripts/asr-bench/tests" \
    -t "$REPO_ROOT/scripts/asr-bench" > "$LOGS/asr-bench-tests.log" 2>&1 \
    || { tail -30 "$LOGS/asr-bench-tests.log" >&2; fail "scripts/asr-bench unit tests"; }
  echo "[OK] scripts/asr-bench unit tests: $(grep -E '^Ran ' "$LOGS/asr-bench-tests.log")"
}

# The stores and the nightly analysis live in AfterwordCore. The `afterword` CLI links all of it:
# build it both ways and check the Training Capture code is in the personal build only.
# Streaming requests build the /v1 prefix separately, so match their stored path suffix too.
TRAINING_MARKERS='afterword\.training\.|TrainingStore|TrainingNightly|TrainingAttributor|TrainingCandidates|TrainingHubUploader|training-upload|ios-warm-session|collectorName|hubHost|/v1/context|transcribe/(chunk|finish|abort)|HubStreamingSession|HubCleanupPipeline|HubContext|clipboard_context|autoDomainTerms'
check_core() {
  local mode="$1" scratch="$DERIVED_DATA/Core-$1" cli found; shift
  run_logged "$LOGS/core-$mode-build.log" swift build --package-path "$CORE" --scratch-path "$scratch" "$@"
  cli="$scratch/debug/afterword"
  [[ -x "$cli" ]] || fail "no afterword CLI at $cli"
  found="$(strings -a "$cli" | grep -cE "$TRAINING_MARKERS" || true)"
  if [[ "$mode" == personal && "$found" == 0 ]]; then
    fail "the Training Capture marker check finds nothing in a personal build of AfterwordCore"
  elif [[ "$mode" == distribution && "$found" != 0 ]]; then
    fail "AfterwordCore built with AFTERWORD_DISTRIBUTION still contains Training Capture code ($found markers)"
  fi
  echo "[OK] AfterwordCore ($mode build): $found Training Capture markers"
}

check_keyboard() {
  local simulator
  simulator="$(xcrun simctl list devices available -j | /usr/bin/python3 -I -c '
import json, sys
devices = [d for runtime, ds in json.load(sys.stdin)["devices"].items() if "iOS" in runtime for d in ds
           if d.get("isAvailable") and d["name"].startswith("iPhone")]
preferred = [d for d in devices if d["name"] == "iPhone 17"] or devices
if preferred:
    print(preferred[0]["udid"] + "\t" + preferred[0]["name"])
')"
  [[ -n "$simulator" ]] || fail "no available iPhone Simulator (install one in Xcode → Settings → Components)"
  echo "Simulator: ${simulator#*$'\t'} (${simulator%%$'\t'*})"
  cd "$REPO_ROOT/Packages/AfterwordKeyboardKit"
  run_logged "$LOGS/keyboardkit-tests.log" xcodebuild test -scheme AfterwordKeyboardKit \
    -destination "platform=iOS Simulator,id=${simulator%%$'\t'*}" -derivedDataPath "$DERIVED_DATA/KeyboardKit"
  grep -E "Test run with .* passed|Executed .* tests, with" "$LOGS/keyboardkit-tests.log" | tail -2 || true
}

check_vault() {
  run_logged "$LOGS/vault-tests.log" swift test --package-path "$REPO_ROOT/Packages/VaultCore" --scratch-path "$DERIVED_DATA/Vault"
  grep -E "Test run with .* passed" "$LOGS/vault-tests.log" || true
}

# Binaries under a bundle that contain VaultCore or libsodium, which is linked statically: only symbols show it.
vault_binaries() {
  find "$1" -type f \( -perm +111 -o -name '*.dylib' \) | while IFS= read -r binary; do
    if nm "$binary" 2>/dev/null | grep -E '9VaultCore|_crypto_secretstream' > /dev/null; then echo "$binary"; fi
  done
}

check_mac() {
  build_app Mac Afterword-Mac 'platform=macOS,arch=arm64'
  local resources="$DERIVED_DATA/Mac/Build/Products/Debug/Afterword-Mac.app/Contents/Resources"
  require_in_bundle "$resources" PrivacyInfo.xcprivacy THIRD_PARTY_NOTICES.md
  # The repository's notices are a link; a link in the app would point nowhere.
  [[ ! -L "$resources/THIRD_PARTY_NOTICES.md" ]] || fail "Afterword-Mac.app holds a link instead of its notices"
  [[ ! -e "$resources/FluidAudio_LuxTtsG2pResources.bundle" ]] \
    || fail "Afterword-Mac.app still contains unused FluidAudio_LuxTtsG2pResources.bundle"
  echo "[OK] FluidAudio_LuxTtsG2pResources.bundle stripped from Afterword-Mac.app"
}

check_iphone() {
  build_app iPhone Afterword-iPhone 'generic/platform=iOS Simulator'
  local phone="$DERIVED_DATA/iPhone/Build/Products/Debug-iphonesimulator/Afterword-iPhone.app" watch leftover
  require_in_bundle "$phone" PrivacyInfo.xcprivacy \
    AfterwordKeyboardKit_AfterwordKeyboardKit.bundle/THIRD_PARTY_NOTICES.md
  watch="$(find "$phone" -maxdepth 2 -name 'Afterword-Watch.app' -type d | head -1)"
  [[ -n "$watch" ]] || fail "Afterword-iPhone.app does not embed Afterword-Watch.app"
  require_in_bundle "$watch" PrivacyInfo.xcprivacy
  require_in_bundle "$watch/PlugIns/Afterword-WatchWidgets.appex" PrivacyInfo.xcprivacy
  require_in_bundle "$phone/PlugIns/Afterword-Share.appex" PrivacyInfo.xcprivacy
  require_in_bundle "$phone/PlugIns/Afterword-Keyboard.appex" PrivacyInfo.xcprivacy
  # Notes stays out of the Watch app and every extension.
  [[ -n "$(vault_binaries "$phone")" ]] || fail "the VaultCore check finds nothing in Afterword-iPhone.app"
  leftover="$(vault_binaries "$watch"; vault_binaries "$phone/PlugIns")"
  [[ -z "$leftover" ]] || fail "VaultCore is linked outside the iPhone app: $leftover"
  echo "[OK] VaultCore is in Afterword-iPhone.app only, not in the Watch app or an extension"
  leftover="$(find "$phone" -name 'FluidAudio_LuxTtsG2pResources.bundle' 2>/dev/null || true)"
  [[ -z "$leftover" ]] || fail "iOS bundle still contains unused FluidAudio_LuxTtsG2pResources.bundle: $leftover"
  echo "[OK] FluidAudio_LuxTtsG2pResources.bundle stripped from Afterword-iPhone.app and embedded targets"
}

# ---------------------------------------------------------------------------------------------
NAMES=()
PIDS=()
lane() {
  local name="$1"; shift
  (
    trap 'printf -- "---- %s: %ds\n" "$name" "$SECONDS"' EXIT
    SECONDS=0
    "$@"
  ) > "$LOGS/lane-$name.out" 2>&1 &
  NAMES+=("$name")
  PIDS+=("$!")
}
stop_lanes() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
}
trap stop_lanes EXIT

lane hygiene check_hygiene
lane core check_core personal --build-tests
lane vault check_vault
lane distribution check_core distribution --product afterword -Xswiftc -DAFTERWORD_DISTRIBUTION
lane keyboard check_keyboard
lane mac check_mac
lane iphone check_iphone
echo "Running side by side: ${NAMES[*]} (output in $LOGS/lane-*.out)"

FAILED=()
for i in "${!PIDS[@]}"; do
  wait "${PIDS[i]}" || FAILED+=("${NAMES[i]}")
  printf '\n==== %s ====\n' "${NAMES[i]}"
  cat "$LOGS/lane-${NAMES[i]}.out"
done
PIDS=()

if [[ " ${FAILED[*]-} " != *" core "* ]]; then
  printf '\n==== AfterwordCore tests ====\n'
  # Swift Testing starts every test at once, and one with a deadline can miss it waiting for a thread. Eight at a time
  # takes as long.
  if (export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8
      run_logged "$LOGS/core-tests.log" swift test --skip-build --package-path "$CORE" --scratch-path "$DERIVED_DATA/Core-personal"); then
    grep -E "Test run with .* passed|Executed .* tests" "$LOGS/core-tests.log" | tail -2 || true
  else
    FAILED+=("AfterwordCore tests")
  fi
fi

sort -u "$WARNED" | tr '\n' '\0' | xargs -0 touch
if [[ ${#FAILED[@]} -gt 0 ]]; then
  printf '\nFAILED in %dm%02ds:' $((SECONDS / 60)) $((SECONDS % 60)) >&2
  printf ' %s;' "${FAILED[@]}" >&2
  printf ' logs: %s\n' "$LOGS" >&2
  exit 1
fi
printf '\nAll checks passed in %dm%02ds (logs: %s)\n' $((SECONDS / 60)) $((SECONDS % 60)) "$LOGS"
