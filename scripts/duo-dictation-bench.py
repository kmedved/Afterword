#!/usr/bin/env python3
"""Dictates generated speech into the Afterword keyboard on a paired physical iPhone Duo.

A fixture app (scripts/duo-dictation) plays each clip through the phone's speaker while the installed Afterword
keyboard listens; a UI test checks what reached the field, and the keyboard's log is checked for the engines,
fallbacks, cleanup and memory. --lane picks the test:

  automatic     Cohere Nano before and after typing, and Apple Speech for a clip over 35 s (default)
  keyboard      one short clip on whatever capture mode is set
  silence       a silent clip inserts nothing and falls back to nothing
  fast-local    Fast Local cleanup in the keyboard
  cloud-gemini  the owner's own Gemini key from the shared Keychain (or AFTERWORD_TEST_GEMINI_KEY for this run)
  apple-fm      Apple Foundation Models from the keyboard, whatever its outcome
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple
import uuid
import wave


ROOT = Path(__file__).resolve().parents[1]
TARGET = "AfterwordDuoFixtures"
TESTS = "AfterwordDuoKeyboardTests"
BUNDLE = "local.afterword.duobench"
DEVICE_TYPE = "iPhone19,4"
KEYBOARD_GROUP = "group.com.kmedved.afterword"
KEYBOARD_LOG = "Library/Application Support/diagnostics/keyboard.log"
FOOTPRINT = r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)"
LIMIT = r"\blimitMB=(\d+(?:\.\d+)?)"


class Clip(NamedTuple):
    reference: str
    spoken: str = ""  # when it differs from the reference


CLIPS = {
    "quick-message": Clip("I can meet at the coffee shop after work."),
    "silence": Clip(""),
    # Spoken with a self-correction, graded against the cleaned sentence.
    "fast-local-correction": Clip(
        "Tell Maya I will arrive Wednesday, and bring the blue folder.",
        spoken="Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder."),
    "keyboard-long": Clip(
        "Bring the green bag when you leave the house. Walk down the street and stop at the corner. "
        "There is a little shop beside the library, and the door is usually open by now. Go inside "
        "and ask for a cup of tea. Find a table near the window so you can watch the people walking past. "
        "Take your time and read the letter again. When you have finished your tea, walk back to the park. "
        "Follow the path around the pond and look for the bench under the big tree. You should see a "
        "small bridge and a field just beyond it. If the grass is dry, we can have lunch outside. "
        "I will bring some bread and apples. You can bring the blue blanket from the closet. If it "
        "starts to rain, we can go back to the house. Wait there until I arrive, and please save me "
        "a seat on the bench."),
}


class Lane(NamedTuple):
    test: str
    clips: tuple
    # Lanes that check text cleanup: how many dictations the test makes, the engine the last one must report, and
    # whether it must have run on Cohere Nano and been applied.
    dictations: int = 0
    cleanup: str = ""
    must_apply: bool = True


LANES = {
    "automatic": Lane("testAutomaticFromIdle", ("quick-message", "keyboard-long")),
    "keyboard": Lane("testDictateIntoAnotherApp", ("quick-message",)),
    "silence": Lane("testSilenceInKeyboard", ("silence",)),
    "fast-local": Lane("testFastLocalInKeyboard", ("quick-message", "fast-local-correction"), 5, "fast-local"),
    "cloud-gemini": Lane("testCloudGeminiInKeyboard", ("quick-message", "fast-local-correction"), 2, "gemini-3.5-flash-lite"),
    "apple-fm": Lane("testAppleFMInKeyboard", ("quick-message", "fast-local-correction"), 2, "apple-fm", must_apply=False),
}


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def duo_id(requested):
    listing = run("xcrun", "devicectl", "list", "devices", "--quiet", "--json-output", "-", capture_output=True)
    devices = json.loads(listing.stdout)["result"]["devices"]
    matches = [hardware["udid"] for device in devices if
               (hardware := device.get("hardwareProperties", {})).get("productType") == DEVICE_TYPE
               and hardware.get("reality") == "physical"
               and device.get("connectionProperties", {}).get("pairingState") == "paired"
               and (requested is None or hardware.get("udid") == requested)]
    if len(matches) != 1:
        raise SystemExit("Expected one paired physical iPhone Duo. Use --device if several are paired.")
    return matches[0]


def make_fixtures(folder, names):
    folder.mkdir(exist_ok=True)
    cases = []
    for name in names:
        clip = CLIPS[name]
        wav = folder / (name + ".wav")
        if name == "silence":
            with wave.open(str(wav), "wb") as quiet:
                quiet.setparams((1, 2, 16_000, 0, "NONE", "not compressed"))
                quiet.writeframes(bytes(32_000 * 3))
        else:
            aiff = folder / (name + ".aiff")
            rate = "115" if name == "keyboard-long" else "170"
            run("say", "-v", "Samantha", "-r", rate, "-o", str(aiff), clip.spoken or clip.reference)
            run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav))
            aiff.unlink()
        with wave.open(str(wav), "rb") as audio:
            seconds = audio.getnframes() / audio.getframerate()
        if name == "keyboard-long" and seconds <= 35:
            raise SystemExit(f"The long keyboard fixture must exceed 35 seconds. It is {seconds:.1f} seconds.")
        cases.append({"id": name, "reference": clip.reference, "seconds": seconds})
    (folder / "index.json").write_text(json.dumps(cases, indent=2) + "\n")


def generate_project(output, team, profile):
    spec = {
        "name": TARGET,
        "options": {"deploymentTarget": {"iOS": "26.0"}},
        "settings": {"base": {
            "DEVELOPMENT_TEAM": team,
            "CODE_SIGN_STYLE": "Manual",
            "CODE_SIGN_IDENTITY": "Apple Development",
            "PROVISIONING_PROFILE_SPECIFIER": profile,
            "GENERATE_INFOPLIST_FILE": "YES",
            "TARGETED_DEVICE_FAMILY": "1",
            "SWIFT_VERSION": "6.0",
        }},
        "targets": {TARGET: {
            "type": "application", "platform": "iOS",
            "sources": [
                str(ROOT / "scripts/duo-dictation/FixtureApp.swift"),
                {"path": "Fixtures", "type": "folder", "buildPhase": "resources"},
            ],
            "settings": {"base": {
                "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE,
                "INFOPLIST_KEY_CFBundleDisplayName": "Afterword Fixtures",
            }},
        }, TESTS: {
            "type": "bundle.ui-testing", "platform": "iOS",
            "sources": [str(ROOT / "scripts/duo-dictation/KeyboardTests.swift"),
                        {"path": "Fixtures/index.json", "buildPhase": "resources"}],
            "dependencies": [{"target": TARGET}],
            "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": BUNDLE + ".tests"}},
        }},
        "schemes": {TARGET: {
            "build": {"targets": {TARGET: "all"}},
            "test": {"targets": [TESTS], "config": "Release"},
        }},
    }
    # JSON is accepted by XcodeGen as a project spec.
    (output / "project.json").write_text(json.dumps(spec))
    run("xcodegen", "generate", "--spec", "project.json", cwd=output, stdout=subprocess.DEVNULL)


def build_for_device(output):
    log = output / "build.log"
    print(f"Building fixture app. Log: {log}", flush=True)
    run_xcode(output, log, "-destination", "generic/platform=iOS", "-quiet", "build-for-testing")


def run_xcode(output, log_path, *args, extra_env=None):
    env = {**os.environ, **(extra_env or {})}
    with log_path.open("w") as log:
        run("xcodebuild", "-project", TARGET + ".xcodeproj", "-scheme", TARGET, "-configuration", "Release",
            "-derivedDataPath", str(output / "DerivedData"), "-jobs", "6", *args,
            cwd=output, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
            start_new_session=True, timeout=420)


def await_test_device(device, seconds, open_settings):
    deadline = time.monotonic() + seconds
    while True:
        query = subprocess.run(("xcrun", "devicectl", "device", "info", "lockState", "--device", device,
                                "--quiet", "--json-output", "-", "--timeout", "8"), capture_output=True, text=True)
        if query.returncode == 0 and not json.loads(query.stdout)["result"]["passcodeRequired"]:
            if not open_settings:
                return
            launch = subprocess.run(("xcrun", "devicectl", "device", "process", "launch", "--device", device,
                                     "--payload-url", "afterword://keyboard/setup", "--timeout", "20",
                                     "com.kmedved.afterword"), capture_output=True, text=True)
            if launch.returncode == 0:
                return
            failure = launch.stdout + launch.stderr
            if "locked" not in failure.lower():
                raise SystemExit(failure.strip())
        if time.monotonic() >= deadline:
            raise SystemExit("The Duo remained locked or unavailable. The UI test did not start.")
        time.sleep(5)


def keyboard_logs(device, output, suffix):
    path = output / f"device-keyboard-{suffix}.log"
    run("xcrun", "devicectl", "device", "copy", "from", "--device", device, "--domain-type", "appGroupDataContainer",
        "--domain-identifier", KEYBOARD_GROUP, "--source", KEYBOARD_LOG, "--destination", str(path),
        "--timeout", "15", "--quiet")
    return path.read_text().splitlines()


def nano_fallback_reason(detail):
    structured = re.search(r'\bfallback="([^"]+)"', detail)
    if structured:
        return structured[1]
    legacy = re.match(r" \(cohere-nano ([^)]+)\)", detail)
    return legacy[1] if legacy else None


def fresh_keyboard_logs(before, after):
    if before:
        # AppLog may trim the beginning of the file during the run. Its tail identifies the boundary.
        anchor = before[-20:]
        ends = [i for i in range(len(anchor), len(after) + 1) if after[i - len(anchor):i] == anchor]
        if len(ends) != 1:
            raise SystemExit("Could not uniquely match the pre-test diagnostics in the device log.")
        after = after[ends[0]:]
    return after


def verify_keyboard_routes(before, after, output, require_typing_ready):
    after = fresh_keyboard_logs(before, after)
    events = [match for line in after if (match := re.search(r"\bdictation: engine=([\w-]+)(.*)", line))]
    rows = [match.group(0) for match in events]
    (output / "keyboard-routes.txt").write_text("\n".join(rows) + "\n")
    if len(events) != 3:
        raise SystemExit(f"Expected three new engine results, found {len(events)}. See keyboard-routes.txt.")
    for event in events:
        result = re.search(r"\bresult=(\w+)\b", event[2])
        if result and result[1] != "text":
            raise SystemExit(f"A spoken fixture did not produce text. {event[0]}")
    first, long_clip, after_typing = events
    if first[1] != "cohere-nano" and not (
        first[1] == "apple-speech" and nano_fallback_reason(first[2]) in ("still loading", "not loaded")
    ):
        raise SystemExit(f"Unexpected route for first short fixture. {first[0]}")
    if long_clip[1] != "apple-speech" or nano_fallback_reason(long_clip[2]) != "longer than 35 s":
        raise SystemExit(f"The long fixture did not demonstrate the 35-second fallback. {long_clip[0]}")
    if after_typing[1] != "cohere-nano":
        raise SystemExit(f"Nano did not handle the short fixture after typing. {after_typing[0]}")
    typing_report = re.search(r"\btypingReady=(true|false)\b", after_typing[2])
    if require_typing_ready and (typing_report is None or typing_report[1] != "true"):
        raise SystemExit(f"The typing model was not loaded during the last dictation. {after_typing[0]}")
    print("The current run's engine routes:\n" + "\n".join(rows), flush=True)
    footprints = [float(value) for line in after for value in re.findall(FOOTPRINT, line)]
    if footprints:
        print(f"Largest logged keyboard footprint: {max(footprints):.1f} MB.", flush=True)
    if typing_report is None:
        print("Typing and dictation reached the field. The installed build did not report typing-model residency.", flush=True)


def verify_keyboard_silence(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    (output / "keyboard-silence.txt").write_text("\n".join(results) + "\n")
    if len(results) != 1 or not results[0].startswith("engine=cohere-nano result=empty "):
        raise SystemExit(f"Expected one empty Nano result. Found {results}.")
    if " fallback=" in results[0] or any("inserted: " in line for line in fresh):
        raise SystemExit("The silent recording fell back or inserted text.")
    print(f"Silent recording produced no text and no fallback. {results[0]}", flush=True)


def verify_keyboard_cleanup(lane, before, after, output):
    fresh = fresh_keyboard_logs(before, after)

    def logged(prefix, pattern=""):
        return [line.split(prefix, 1)[1] for line in fresh if prefix + pattern in line]

    loads, results, inserted = logged("cleanup model: "), logged("dictation: ", "engine="), logged("inserted: ")
    report = output / f"keyboard-{lane.cleanup}.txt"
    report.write_text("\n".join(loads + results + inserted) + "\n")
    if len(results) != lane.dictations:
        raise SystemExit(f"Expected {lane.dictations} dictations, found {len(results)}. See {report.name}.")
    last = results[-1]
    if lane.must_apply and not last.startswith("engine=cohere-nano result=text "):
        raise SystemExit(f"The last clip did not run on Cohere Nano. {last}")
    if f"cleanupEngine={lane.cleanup}" not in last or (lane.must_apply and "cleanup=applied" not in last):
        raise SystemExit(f"{lane.cleanup} did not clean the last dictation in the keyboard. {last}")
    if lane.cleanup == "fast-local" and not any(load.startswith("result=loaded") for load in loads):
        raise SystemExit(f"The keyboard never logged a Fast Local model load. {loads}")

    def field(name, pattern=r"\S+"):
        match = re.search(rf"\b{name}=({pattern})", last)
        return match[1] if match else "?"

    def largest(pattern):
        values = [float(value) for line in fresh for value in re.findall(pattern, line)]
        return f"{max(values):.1f} MB" if values else "unknown"

    for title, lines in (("Model loads", loads), ("Dictations", results), ("Insertions", inserted)):
        if lines:
            print(f"{title}:\n" + "\n".join(lines), flush=True)
    reason = field("cleanupReason", r'"[^"]+"|\S+')
    print(f"{lane.cleanup} on the last clip: {field('cleanup')} in {field('cleanupMs')} ms"
          + (f" ({reason})" if reason != "?" else "")
          + f"; typing model loaded: {field('typingReady')}; peak keyboard footprint "
          f"{largest(FOOTPRINT)} of {largest(LIMIT)}.", flush=True)


def keyboard_test(device, output, name, wait_for_unlock, require_typing_ready):
    lane = LANES[name]
    reads_log = name != "keyboard"  # the other lanes set up and check the keyboard's own engines
    result = output / f"Keyboard-{uuid.uuid4().hex[:8]}.xcresult"
    log = output / f"{name}.log"
    # The Gemini lane's key and clean-up flag, when given; never logged.
    test_env = {f"TEST_RUNNER_{key}": os.environ[key].strip()
                for key in ("AFTERWORD_TEST_GEMINI_KEY", "AFTERWORD_TEST_REMOVE_KEY_AFTER")
                if name == "cloud-gemini" and os.environ.get(key, "").strip()}
    print("Waiting for the Duo to be ready for the UI test.", flush=True)
    await_test_device(device, wait_for_unlock, open_settings=reads_log)
    before = keyboard_logs(device, output, "before-" + result.stem) if reads_log else []
    print(f"Running installed keyboard test. Log: {log}", flush=True)
    try:
        run_xcode(output, log, "-destination", f"platform=iOS,id={device}", "-resultBundlePath", str(result),
                  "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                  f"-only-testing:{TESTS}/KeyboardTests/{lane.test}",
                  "-default-test-execution-time-allowance", "180", "test-without-building",
                  extra_env=test_env)
    finally:
        if reads_log:
            xcode_failed = sys.exc_info()[0] is not None
            try:
                after = keyboard_logs(device, output, "after-" + result.stem)
                if lane.cleanup:
                    verify_keyboard_cleanup(lane, before, after, output)
                elif name == "silence":
                    verify_keyboard_silence(before, after, output)
                else:
                    verify_keyboard_routes(before, after, output, require_typing_ready)
            except (OSError, subprocess.SubprocessError, SystemExit) as error:
                if not xcode_failed:
                    raise
                print(f"Engine route verification also failed. {error}", file=sys.stderr, flush=True)
    print(f"Keyboard test passed. Result: {result}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--lane", choices=tuple(LANES), default="automatic")
    parser.add_argument("--device", help="Physical Duo UDID, required if more than one is paired.")
    parser.add_argument("--profile", default="iPhone Duo Development Wildcard")
    parser.add_argument("--output", type=Path, help="Run directory, defaults to a fresh temporary directory.")
    parser.add_argument("--team", help="Development team, defaults to App/Config/Signing.local.xcconfig.")
    parser.add_argument("--wait-for-unlock", type=int, default=240, help="Seconds to wait for the Duo's UI to become available.")
    parser.add_argument("--build-only", action="store_true", help="Sign the harness without installing or launching anything.")
    parser.add_argument("--require-typing-ready", action="store_true", help="Require the typing model to be loaded for the final Nano clip.")
    args = parser.parse_args()
    device = duo_id(args.device)
    config = ROOT / "App/Config/Signing.local.xcconfig"
    team = args.team or re.search(r"^DEVELOPMENT_TEAM\s*=\s*(\w+)", config.read_text(), re.MULTILINE)[1]
    output = args.output.resolve() if args.output else Path(tempfile.mkdtemp(prefix="afterword-duo-fixtures-"))
    output.mkdir(parents=True, exist_ok=True)
    print(f"Results: {output}", flush=True)
    make_fixtures(output / "Fixtures", LANES[args.lane].clips)
    generate_project(output, team, args.profile)
    build_for_device(output)
    if args.build_only:
        return 0
    try:
        keyboard_test(device, output, args.lane, args.wait_for_unlock, args.require_typing_ready)
    except (subprocess.SubprocessError, SystemExit) as error:
        print(f"Keyboard test did not pass. {error}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
