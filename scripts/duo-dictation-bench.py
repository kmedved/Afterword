#!/usr/bin/env python3
"""Run generated-speech recognizer and keyboard tests on a paired physical iPhone Duo."""

import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
import wave


ROOT = Path(__file__).resolve().parents[1]
TARGET = "AfterwordDuoFixtures"
TESTS = "AfterwordDuoKeyboardTests"
BUNDLE = "local.afterword.duobench"
DEVICE_TYPE = "iPhone19,4"
FLUID_MODEL_FOLDER = "fluid-speech-pro-coreml"
KEYBOARD_GROUP = "group.com.kmedved.afterword"
KEYBOARD_LOG = "Library/Application Support/diagnostics/keyboard.log"
SPEECH_CASES = (
    ("quick-message", "Samantha", "I can meet at the coffee shop after work."),
    ("quick-message-repeat", "Samantha", "I can meet at the coffee shop after work."),
    ("coding-prompt", "Daniel", "Open CloudKit and check why the PostgreSQL migration broke in FastAPI."),
    ("self-correction", "Samantha", "Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder."),
    ("names-and-numbers", "Karen", "Ask Priya to send one hundred and twenty five dollars to Jordan before Thursday."),
    ("long-prompt", "Daniel", "Review the latest pull request. First check the retry behavior in the transcription coordinator. Then run the keyboard tests and tell me whether the last word appears when I stop talking."),
    ("silence", None, ""),
)
# Fast Local (Hex's CleanupTaggerV3.1 in the keyboard): spoken with a self-correction, graded
# against the cleaned sentence (Cohere Nano's transcript of this clip, cleaned, in the 540-clip
# bench). The fourth field is what's spoken.
FAST_LOCAL_CASE = (
    "fast-local-correction", "Samantha",
    "Tell Maya I will arrive Wednesday, and bring the blue folder.",
    "Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder.",
)
LONG_KEYBOARD_CASE = (
    "keyboard-long", "Samantha",
    "Bring the green bag when you leave the house. Walk down the street and stop at the corner. "
    "There is a little shop beside the library, and the door is usually open by now. Go inside "
    "and ask for a cup of tea. Find a table near the window so you can watch the people walking past. "
    "Take your time and read the letter again. When you have finished your tea, walk back to the park. "
    "Follow the path around the pond and look for the bench under the big tree. You should see a "
    "small bridge and a field just beyond it. If the grass is dry, we can have lunch outside. "
    "I will bring some bread and apples. You can bring the blue blanket from the closet. If it "
    "starts to rain, we can go back to the house. Wait there until I arrive, and please save me "
    "a seat on the bench."
)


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


def make_fixtures(folder, automatic=False, include_models=True, silence=False, fast_local=False):
    folder.mkdir(exist_ok=True)
    cases = []
    source = SPEECH_CASES if include_models else SPEECH_CASES[:1]
    if automatic:
        source += (LONG_KEYBOARD_CASE,)
    if silence:
        source = tuple(case for case in SPEECH_CASES if case[0] == "silence")
    if fast_local:
        source = tuple(case for case in SPEECH_CASES if case[0].startswith("quick-message")) + (FAST_LOCAL_CASE,)
    for case in source:
        slug, voice, reference = case[:3]
        spoken = case[3] if len(case) > 3 else reference
        wav = folder / (slug + ".wav")
        if voice is None:
            with wave.open(str(wav), "wb") as quiet:
                quiet.setparams((1, 2, 16_000, 0, "NONE", "not compressed"))
                quiet.writeframes(bytes(32_000 * 3))
        else:
            aiff = folder / (slug + ".aiff")
            rate = "115" if slug == LONG_KEYBOARD_CASE[0] else "170"
            run("say", "-v", voice, "-r", rate, "-o", str(aiff), spoken)
            run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav))
            aiff.unlink()
        with wave.open(str(wav), "rb") as audio:
            seconds = audio.getnframes() / audio.getframerate()
        if slug == LONG_KEYBOARD_CASE[0] and seconds <= 35:
            raise SystemExit(f"The long keyboard fixture must exceed 35 seconds. It is {seconds:.1f} seconds.")
        cases.append({"id": slug, "file": wav.name, "reference": reference, "voice": voice, "seconds": seconds})
    (folder / "index.json").write_text(json.dumps(cases, indent=2) + "\n")
    return cases


def generate_project(output, team, profile, include_models):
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
    if include_models:
        resolved = ROOT / "Afterword.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        packages = json.loads(resolved.read_text())["pins"]
        fluid = next(pin for pin in packages if pin["identity"] == "fluidaudio")
        spec["packages"] = {
            "AfterwordCore": {"path": str(ROOT / "Packages/AfterwordCore")},
            "FluidAudio": {"url": fluid["location"], "exactVersion": fluid["state"]["version"]},
        }
        app = spec["targets"][TARGET]
        app["sources"].extend(str(ROOT / path) for path in (
            "App/Keyboard/KeyboardSpeechEngine.swift", "App/Shared/AppLog.swift", "App/Shared/ParakeetTranscriptionEngine.swift"
        ))
        app["dependencies"] = [{"package": "AfterwordCore"}, {"package": "FluidAudio"}]
        app["settings"]["base"]["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) AFTERWORD_MODEL_FIXTURES"
    # JSON is accepted by XcodeGen as a project spec.
    (output / "project.json").write_text(json.dumps(spec))
    run("xcodegen", "generate", "--spec", "project.json", cwd=output, stdout=subprocess.DEVNULL)


def build_for_device(output):
    log = output / "build.log"
    print(f"Building fixture app. Log: {log}", flush=True)
    run_xcode(output, log, "-destination", "generic/platform=iOS", "-quiet", "build-for-testing")


def run_xcode(output, log_path, *args, extra_env=None):
    env = None
    if extra_env:
        env = dict(os.environ)
        env.update(extra_env)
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
    footprints = [float(value) for line in after for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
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


def verify_keyboard_live_preview(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    preview_lines = [line.split("preview: ", 1)[1] for line in fresh if "preview: " in line]
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    (output / "keyboard-live-preview.txt").write_text("\n".join(preview_lines + results) + "\n")
    if not preview_lines:
        raise SystemExit("Expected live preview diagnostics in keyboard.log, found none.")
    if len(results) != 1 or not results[0].startswith("engine=cohere-nano result=text "):
        raise SystemExit(f"Expected one Nano text result during live preview test. Found {results}.")
    footprints = [float(value) for line in fresh for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
    peak = f"{max(footprints):.1f} MB" if footprints else "unknown"
    print("Live preview events:\n" + "\n".join(preview_lines), flush=True)
    print(f"Final dictation result: {results[0]}", flush=True)
    print(f"Largest logged keyboard footprint during live preview: {peak}.", flush=True)


def verify_keyboard_fast_local(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    loads = [line.split("cleanup model: ", 1)[1] for line in fresh if "cleanup model: " in line]
    inserted = [line.split("inserted: ", 1)[1] for line in fresh if "inserted: " in line]
    (output / "keyboard-fast-local.txt").write_text("\n".join(loads + results + inserted) + "\n")
    if len(results) != 5:
        raise SystemExit(f"Expected five dictations, found {len(results)}. See keyboard-fast-local.txt.")
    last = results[-1]
    if not last.startswith("engine=cohere-nano result=text "):
        raise SystemExit(f"The Fast Local clip did not run on Cohere Nano. {last}")
    if "cleanupEngine=fast-local" not in last or "cleanup=applied" not in last:
        raise SystemExit(f"Fast Local did not clean the last dictation in the keyboard. {last}")
    if not any(load.startswith("result=loaded") for load in loads):
        raise SystemExit(f"The keyboard never logged a Fast Local model load. {loads}")
    footprints = [float(value) for line in fresh for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
    limits = [float(value) for line in fresh for value in re.findall(r"\blimitMB=(\d+(?:\.\d+)?)", line)]
    peak = f"{max(footprints):.1f} MB" if footprints else "unknown"
    limit = f"{max(limits):.1f} MB" if limits else "unknown"
    cleanup_ms = re.search(r"\bcleanupMs=(\d+)", last)
    typing = re.search(r"\btypingReady=(true|false)", last)
    print("Fast Local model loads:\n" + "\n".join(loads), flush=True)
    print("Dictations:\n" + "\n".join(results), flush=True)
    print("Insertions:\n" + "\n".join(inserted), flush=True)
    print(f"Fast Local cleanup on the last clip: {cleanup_ms[1] if cleanup_ms else '?'} ms; typing model loaded: "
          f"{typing[1] if typing else '?'}; peak keyboard footprint {peak} of {limit}.", flush=True)


def verify_keyboard_fast_local_live_preview(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    preview_lines = [line.split("preview: ", 1)[1] for line in fresh if "preview: " in line]
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    loads = [line.split("cleanup model: ", 1)[1] for line in fresh if "cleanup model: " in line]
    inserted = [line.split("inserted: ", 1)[1] for line in fresh if "inserted: " in line]
    (output / "keyboard-fast-local-live-preview.txt").write_text(
        "\n".join(preview_lines + loads + results + inserted) + "\n"
    )
    if not preview_lines:
        raise SystemExit("Expected live preview diagnostics in keyboard.log, found none.")
    if len(results) != 5:
        raise SystemExit(f"Expected five dictations, found {len(results)}. See keyboard-fast-local-live-preview.txt.")
    last = results[-1]
    if not last.startswith("engine=cohere-nano result=text "):
        raise SystemExit(f"The Fast Local + Live Preview clip did not run on Cohere Nano. {last}")
    if "cleanupEngine=fast-local" not in last or "cleanup=applied" not in last:
        raise SystemExit(f"Fast Local did not clean the last dictation with Live Preview active. {last}")
    footprints = [float(value) for line in fresh for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
    limits = [float(value) for line in fresh for value in re.findall(r"\blimitMB=(\d+(?:\.\d+)?)", line)]
    peak = f"{max(footprints):.1f} MB" if footprints else "unknown"
    limit = f"{max(limits):.1f} MB" if limits else "unknown"
    cleanup_ms = re.search(r"\bcleanupMs=(\d+)", last)
    typing = re.search(r"\btypingReady=(true|false)", last)
    print(f"Live preview events: {len(preview_lines)} lines", flush=True)
    if loads:
        print("Fast Local model loads:\n" + "\n".join(loads), flush=True)
    print("Dictations:\n" + "\n".join(results), flush=True)
    print("Insertions:\n" + "\n".join(inserted), flush=True)
    print(f"Fast Local + Live Preview concurrent peak: {peak} of {limit}; "
          f"cleanup={cleanup_ms[1] if cleanup_ms else '?'} ms; typingReady={typing[1] if typing else '?'}.", flush=True)


def verify_keyboard_cloud_gemini(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    inserted = [line.split("inserted: ", 1)[1] for line in fresh if "inserted: " in line]
    (output / "keyboard-cloud-gemini.txt").write_text("\n".join(results + inserted) + "\n")
    if len(results) < 2:
        raise SystemExit(f"Expected at least two dictations, found {len(results)}. See keyboard-cloud-gemini.txt.")
    last = results[-1]
    if not last.startswith("engine=cohere-nano result=text "):
        raise SystemExit(f"The Cloud Gemini clip did not run on Cohere Nano. {last}")
    if "cleanupEngine=gemini-3.5-flash-lite" not in last or "cleanup=applied" not in last:
        raise SystemExit(f"Live BYOK Gemini 3.5 Flash-Lite did not apply in the keyboard. {last}")
    footprints = [float(value) for line in fresh for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
    limits = [float(value) for line in fresh for value in re.findall(r"\blimitMB=(\d+(?:\.\d+)?)", line)]
    peak = f"{max(footprints):.1f} MB" if footprints else "unknown"
    limit = f"{max(limits):.1f} MB" if limits else "unknown"
    cleanup_ms = re.search(r"\bcleanupMs=(\d+)", last)
    print("Dictations:\n" + "\n".join(results), flush=True)
    print("Insertions:\n" + "\n".join(inserted), flush=True)
    print(f"In-keyboard BYOK Gemini 3.5 Flash-Lite: cleanup=applied in {cleanup_ms[1] if cleanup_ms else '?'} ms; "
          f"peak keyboard footprint {peak} of {limit}.", flush=True)


def verify_keyboard_apple_fm(before, after, output):
    fresh = fresh_keyboard_logs(before, after)
    results = [line.split("dictation: ", 1)[1] for line in fresh if "dictation: engine=" in line]
    inserted = [line.split("inserted: ", 1)[1] for line in fresh if "inserted: " in line]
    (output / "keyboard-apple-fm.txt").write_text("\n".join(results + inserted) + "\n")
    if len(results) < 2:
        raise SystemExit(f"Expected at least two dictations, found {len(results)}. See keyboard-apple-fm.txt.")
    last = results[-1]
    if "cleanupEngine=apple-fm" not in last:
        raise SystemExit(f"Expected cleanupEngine=apple-fm in keyboard diagnostics. {last}")
    footprints = [float(value) for line in fresh for value in re.findall(r"\bfootprint(?: |MB=)(\d+(?:\.\d+)?)", line)]
    limits = [float(value) for line in fresh for value in re.findall(r"\blimitMB=(\d+(?:\.\d+)?)", line)]
    peak = f"{max(footprints):.1f} MB" if footprints else "unknown"
    limit = f"{max(limits):.1f} MB" if limits else "unknown"
    status = re.search(r"\bcleanup=(\w+)", last)
    cleanup_ms = re.search(r"\bcleanupMs=(\d+)", last)
    reason = re.search(r'\bcleanupReason=("[^"]+"|\S+)', last)
    print("Dictations:\n" + "\n".join(results), flush=True)
    print("Insertions:\n" + "\n".join(inserted), flush=True)
    print(f"In-keyboard Apple Foundation Models XPC: cleanup={status[1] if status else '?'} "
          f"({cleanup_ms[1] if cleanup_ms else '?'} ms, reason={reason[1] if reason else 'none'}); "
          f"peak keyboard footprint {peak} of {limit}.", flush=True)


def keyboard_test(device, output, automatic, wait_for_unlock, require_typing_ready, silence=False, live_preview=False,
                  fast_local=False, fast_local_live_preview=False, cloud_gemini=False, apple_fm=False):
    result = output / f"Keyboard-{uuid.uuid4().hex[:8]}.xcresult"
    log_name = ("fast-local-live-preview.log" if fast_local_live_preview
                else "cloud-gemini.log" if cloud_gemini
                else "apple-fm.log" if apple_fm
                else "live-preview.log" if live_preview
                else "silence.log" if silence
                else "fast-local.log" if fast_local
                else "automatic.log" if automatic
                else "keyboard.log")
    log = output / log_name
    method = "testAutomaticFromIdle" if automatic else "testDictateIntoAnotherApp"
    if silence:
        method = "testSilenceInKeyboard"
    elif live_preview:
        method = "testLivePreviewInKeyboard"
    elif fast_local:
        method = "testFastLocalInKeyboard"
    elif fast_local_live_preview:
        method = "testFastLocalWithLivePreviewInKeyboard"
    elif cloud_gemini:
        method = "testCloudGeminiInKeyboard"
    elif apple_fm:
        method = "testAppleFMInKeyboard"
    extra_env = None
    if cloud_gemini:
        extra_env = {}
        key = os.environ.get("AFTERWORD_TEST_GEMINI_KEY", "").strip()
        if key:
            extra_env["TEST_RUNNER_AFTERWORD_TEST_GEMINI_KEY"] = key
        if os.environ.get("AFTERWORD_TEST_REMOVE_KEY_AFTER") == "1":
            extra_env["TEST_RUNNER_AFTERWORD_TEST_REMOVE_KEY_AFTER"] = "1"
        if not extra_env:
            extra_env = None
    print("Waiting for the Duo to be ready for the UI test.", flush=True)
    await_test_device(device, wait_for_unlock, open_settings=automatic)
    suffix = result.stem
    before = keyboard_logs(device, output, "before-" + suffix) if automatic else []
    print(f"Running installed keyboard test. Log: {log}", flush=True)
    try:
        run_xcode(output, log, "-destination", f"platform=iOS,id={device}", "-resultBundlePath", str(result),
                  "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                  f"-only-testing:{TESTS}/KeyboardTests/{method}",
                  "-default-test-execution-time-allowance", "180", "test-without-building",
                  extra_env=extra_env)
    finally:
        if automatic:
            xcode_failed = sys.exc_info()[0] is not None
            try:
                after = keyboard_logs(device, output, "after-" + suffix)
                if silence:
                    verify_keyboard_silence(before, after, output)
                elif fast_local_live_preview:
                    verify_keyboard_fast_local_live_preview(before, after, output)
                elif cloud_gemini:
                    verify_keyboard_cloud_gemini(before, after, output)
                elif apple_fm:
                    verify_keyboard_apple_fm(before, after, output)
                elif fast_local:
                    verify_keyboard_fast_local(before, after, output)
                elif live_preview:
                    verify_keyboard_live_preview(before, after, output)
                else:
                    verify_keyboard_routes(before, after, output, require_typing_ready)
            except (OSError, subprocess.SubprocessError, SystemExit) as error:
                if not xcode_failed:
                    raise
                print(f"Engine route verification also failed. {error}", file=sys.stderr, flush=True)
    print(f"Keyboard test passed. Result: {result}", flush=True)


def fetch_report(device, nonce, output):
    path = output / "duo-report.json"
    deadline = time.monotonic() + 360
    while time.monotonic() < deadline:
        copy = subprocess.run(("xcrun", "devicectl", "device", "copy", "from", "--device", device,
                               "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                               "--source", "Documents/duo-report.json", "--destination", str(path),
                               "--timeout", "8", "--quiet"), capture_output=True, text=True)
        if copy.returncode == 0:
            report = json.loads(path.read_text())
            if report["run"] == nonce:
                return report
        time.sleep(4)
    raise SystemExit(f"No fresh report after six minutes. The fixture app writes {path.name} when it finishes.")


def words(text):
    return re.findall(r"\w+(?:'\w+)?", text.lower().replace("’", "'"))


def word_edits(reference, actual):
    previous = list(range(len(actual) + 1))
    for index, word in enumerate(reference, 1):
        row = [index]
        for column, other in enumerate(actual, 1):
            row.append(min(row[-1] + 1, previous[column] + 1, previous[column - 1] + (word != other)))
        previous = row
    return previous[-1]


def summarize(report, fixtures, output):
    cases = {case["id"]: case for case in fixtures}
    lines = [f"Physical iPhone Duo, iOS {report['os']}", "Scope: recognizer and formatter, in the fixture app."]
    interrupted = report.get("enteredBackground", False)
    if interrupted:
        lines.append("The fixture app went into the background. Timing is invalid for this run.")
    all_passed = not (report["setupErrors"] or interrupted)
    for engine in ("apple-speech", "fluid-speech-pro"):
        rows = [row for row in report["rows"] if row["engine"] == engine]
        if not rows:
            lines.append(f"{engine}: no runs")
            all_passed = False
            continue
        speech = [row for row in rows if not row.get("error") and cases[row["fixture"]]["reference"]]
        missing = [row["fixture"] for row in speech if not (row.get("raw") or "").strip()]
        errors = [f"{row['fixture']}: {row['error']}" for row in rows if row.get("error")]
        quiet = next((row for row in rows if row["fixture"] == "silence"), {})
        hallucination = bool((quiet.get("raw") or "").strip())
        edits = sum(word_edits(words(cases[row["fixture"]]["reference"]), words(row.get("raw") or "")) for row in speech)
        reference_words = sum(len(words(cases[row["fixture"]]["reference"])) for row in speech)
        warm = [row["formattedMs"] for row in speech if not row["firstInProcess"]]
        lines.append(f"{engine}: {len(speech)}/{len(fixtures) - 1} speech runs, "
                     f"{edits}/{reference_words} word errors, {rows[0]['formattedMs']:.0f} ms first fixture.")
        if warm:
            lines.append(f"  {statistics.median(warm):.0f} ms median for subsequent speech fixtures.")
        lines.append(f"  Peak sampled app footprint {max(row['sampledPeakMiB'] for row in rows):.1f} MiB.")
        if quiet and not quiet.get("error"):
            lines.append(f"  Silence returned {'text' if hallucination else 'no text'}.")
        else:
            lines.append("  Silence check did not complete.")
        lines.extend(f"  {error}" for error in errors)
        if missing:
            lines.append("  Empty speech results: " + ", ".join(missing))
        all_passed = all_passed and [row["fixture"] for row in rows] == list(cases) and not (errors or missing or hallucination)
    lines.extend(f"{engine} preparation: {error}" for engine, error in report["setupErrors"].items())
    (output / "summary.txt").write_text("\n".join(lines) + "\n")
    print("\n".join(lines), flush=True)
    return all_passed


def model_test(device, output, fixtures):
    app = output / "DerivedData/Build/Products/Release-iphoneos" / (TARGET + ".app")
    run("codesign", "--verify", "--deep", "--strict", str(app))
    run("xcrun", "devicectl", "device", "install", "app", "--device", device, str(app), "--timeout", "90", "--quiet")
    cached_model = Path.home() / "Library/Application Support/Afterword/Models/Parakeet" / FLUID_MODEL_FOLDER
    if (cached_model / "parakeet_vocab.json").is_file():
        print("Staging the Mac's Fluid Speech Pro model in the fixture app.", flush=True)
        run("xcrun", "devicectl", "device", "copy", "to", "--device", device,
            "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
            "--source", str(cached_model), "--destination", "Documents/Models/" + FLUID_MODEL_FOLDER,
            "--timeout", "180", "--quiet")
    nonce = str(uuid.uuid4())
    run("xcrun", "devicectl", "device", "process", "launch", "--device", device, "--terminate-existing",
        "--environment-variables", json.dumps({"AFTERWORD_FIXTURE_RUN": nonce}), "--timeout", "45", BUNDLE)
    return summarize(fetch_report(device, nonce, output), fixtures, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="Physical Duo UDID, required if more than one is paired.")
    parser.add_argument("--profile", default="iPhone Duo Development Wildcard")
    parser.add_argument("--output", type=Path, help="Run directory, defaults to a fresh temporary directory.")
    parser.add_argument("--team", help="Development team, defaults to App/Config/Signing.local.xcconfig.")
    parser.add_argument("--lane", choices=(
        "all", "models", "keyboard", "automatic", "silence", "live-preview", "fast-local",
        "fast-local-live-preview", "cloud-gemini", "apple-fm",
    ), default="all",
                        help="Compare recognizers and test the configured route (all), run the in-keyboard Nano suite (automatic), test silent capture (silence), test opt-in live word preview (live-preview), test Fast Local cleanup in the keyboard (fast-local), test Fast Local + Live Preview concurrently (fast-local-live-preview), test live BYOK Gemini 3.5 Flash-Lite via shared Keychain (cloud-gemini), or test Apple Foundation Models XPC in the keyboard (apple-fm).")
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
    include_models = args.lane in ("models", "all")
    silence = args.lane == "silence"
    live_preview = args.lane == "live-preview"
    fast_local = args.lane == "fast-local"
    fast_local_live_preview = args.lane == "fast-local-live-preview"
    cloud_gemini = args.lane == "cloud-gemini"
    apple_fm = args.lane == "apple-fm"
    needs_correction_fixtures = fast_local or fast_local_live_preview or cloud_gemini or apple_fm
    fixtures = make_fixtures(output / "Fixtures", automatic=args.lane == "automatic", include_models=include_models,
                             silence=silence, fast_local=needs_correction_fixtures)
    generate_project(output, team, args.profile, include_models=include_models)
    build_for_device(output)
    if args.build_only:
        return 0
    passed = True
    if args.lane in ("models", "all"):
        try:
            passed = model_test(device, output, fixtures)
        except (subprocess.SubprocessError, SystemExit) as error:
            print(f"Recognizer benchmark did not complete. {error}", file=sys.stderr, flush=True)
            passed = False
    keyboard_lanes = (
        "keyboard", "automatic", "silence", "live-preview", "fast-local",
        "fast-local-live-preview", "cloud-gemini", "apple-fm", "all",
    )
    if args.lane in keyboard_lanes:
        try:
            keyboard_test(device, output,
                          automatic=args.lane in (
                              "automatic", "silence", "live-preview", "fast-local",
                              "fast-local-live-preview", "cloud-gemini", "apple-fm",
                          ),
                          wait_for_unlock=args.wait_for_unlock,
                          require_typing_ready=args.require_typing_ready,
                          silence=silence, live_preview=live_preview, fast_local=fast_local,
                          fast_local_live_preview=fast_local_live_preview,
                          cloud_gemini=cloud_gemini, apple_fm=apple_fm)
        except (subprocess.SubprocessError, SystemExit) as error:
            print(f"Keyboard test did not pass. {error}", file=sys.stderr, flush=True)
            passed = False
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
