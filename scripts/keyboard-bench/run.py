#!/usr/bin/env python3
"""Runs the keyboard bench on a connected iPhone, unattended, and scores it.

Builds Afterword with `AFTERWORD_BENCH` (Release), signs it for the device with the local
development profiles that include it, installs it, pushes the fixtures and a command into the
App Group, and launches Afterword's bench host, which downloads the named Parakeet models and
focuses a text field. The Afterword keyboard opens there and runs every engine over every fixture
inside its own process (`KeyboardBench`); this script follows its results file, relaunches the host
if the keyboard stops making progress (iOS ended it), and scores the run (`score.py`).

    python3 -I scripts/keyboard-bench/run.py --device duo \\
        --engines apple-speech,parakeet-tdt-v2,fluid-speech-pro [--fixtures DIR] [--passes 1]

The iPhone must be unlocked when the run starts (iOS won't launch an app on a locked iPhone); the
bench host keeps the screen awake after that. The Afterword keyboard must be the iPhone's current
keyboard (the last one used); the run reports it if another keyboard opened instead.
"""

import argparse
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
CACHE = Path.home() / "Library/Caches/afterword-keyboard-bench"
BUNDLE = "com.kmedved.afterword"
GROUP = "group.com.kmedved.afterword"
BENCH = "Library/Application Support/bench"
PROFILES = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
DEVICES = {"duo": "iPhone19,4", "17": "iPhone18,2"}


def run(*args, check=True, capture=False, timeout=None):
    result = subprocess.run(args, check=False, capture_output=capture, text=True, timeout=timeout)
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip() if capture else ""
        raise SystemExit(f"Command failed ({result.returncode}): {' '.join(map(str, args[:6]))}…\n{detail[-2000:]}")
    return result


def device_udid(requested):
    listing = run("xcrun", "devicectl", "list", "devices", "--quiet", "--json-output", "-", capture=True)
    devices = json.loads(listing.stdout)["result"]["devices"]
    physical = [d for d in devices if d.get("hardwareProperties", {}).get("reality") == "physical"
                and d["hardwareProperties"].get("platform") == "iOS"]
    product = DEVICES.get(requested)
    matches = [d["hardwareProperties"]["udid"] for d in physical
               if requested in (d["hardwareProperties"].get("udid"), d["identifier"])
               or (product and d["hardwareProperties"].get("productType") == product)]
    if len(matches) != 1:
        names = ", ".join(f"{d['hardwareProperties'].get('productType')} {d['hardwareProperties'].get('udid')}" for d in physical)
        raise SystemExit(f"Expected one iPhone matching {requested!r}; found: {names}")
    return matches[0]


def build(derived, bench=True):
    log = derived.parent / ("build.log" if bench else "build-plain.log")
    print(f"Building the {'bench' if bench else 'everyday'} app (log: {log})", flush=True)
    flags = ["SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) AFTERWORD_BENCH"] if bench else []
    with log.open("w") as out:
        result = subprocess.run(
            ["xcodebuild", "-project", str(ROOT / "Afterword.xcodeproj"), "-scheme", "Afterword-iPhone",
             "-configuration", "Release", "-destination", "generic/platform=iOS", "-derivedDataPath", str(derived),
             *flags, "build"],
            stdout=out, stderr=subprocess.STDOUT, timeout=1800)
    if result.returncode != 0:
        tail = log.read_text().splitlines()[-40:]
        raise SystemExit("Build failed:\n" + "\n".join(line for line in tail if "error" in line.lower() or "BUILD" in line))
    return derived / "Build/Products/Release-iphoneos/Afterword-iPhone.app"


def decode_profile(path):
    return plistlib.loads(run("security", "cms", "-D", "-i", str(path), capture=True).stdout.encode())


def identities():
    """{certificate SHA-1: identity} for local code-signing identities."""
    out = run("security", "find-identity", "-v", "-p", "codesigning", capture=True).stdout
    found = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and len(parts[1]) == 40:
            found[parts[1].upper()] = parts[1]
    return found


def entitlements(bundle):
    data = run("codesign", "-d", "--xml", "--entitlements", ":-", str(bundle), capture=True).stdout
    return plistlib.loads(data.encode()) if data.strip() else {}


def sign_for_device(app, udid, staging):
    """Copies `app` and re-signs each bundle whose embedded profile doesn't include `udid` with a
    local development profile that does (exact app ID first, then the team wildcard)."""
    import hashlib
    target = staging / app.name
    if target.exists():
        shutil.rmtree(target)
    run("ditto", str(app), str(target))
    keys = identities()
    profiles = []
    for path in PROFILES.glob("*.mobileprovision"):
        profile = decode_profile(path)
        if udid not in profile.get("ProvisionedDevices", []):
            continue
        certs = {hashlib.sha1(cert).hexdigest().upper() for cert in profile.get("DeveloperCertificates", [])}
        usable = sorted(certs & set(keys))
        if usable and profile["ExpirationDate"].timestamp() > time.time() + 3600:
            profiles.append((path, profile, keys[usable[0]]))
    bundles = [*target.glob("PlugIns/*.appex"), *target.glob("Watch/*.app"), target]
    resigned = False
    for bundle in bundles:
        embedded = bundle / "embedded.mobileprovision"
        current = decode_profile(embedded) if embedded.exists() else {}
        if udid in current.get("ProvisionedDevices", []) and not resigned:
            continue
        granted = entitlements(bundle)
        app_id = granted.get("application-identifier", "")
        team = app_id.split(".", 1)[0]
        exact = [p for p in profiles if p[1]["Entitlements"].get("application-identifier") == app_id]
        wildcard = [p for p in profiles if p[1]["Entitlements"].get("application-identifier") == f"{team}.*"]
        choice = (exact or wildcard or [None])[0]
        if choice is None:
            raise SystemExit(f"No local development profile for {app_id} includes this iPhone ({udid}).")
        path, _, identity = choice
        shutil.copyfile(path, embedded)
        entitlement_file = staging / f"{bundle.name}.entitlements"
        entitlement_file.write_bytes(plistlib.dumps(granted))
        run("codesign", "--force", "--sign", identity, "--generate-entitlement-der",
            "--entitlements", str(entitlement_file), str(bundle), capture=True)
        resigned = True
        print(f"Signed {bundle.name} with {path.name}", flush=True)
    run("codesign", "--verify", "--deep", "--strict", str(target), capture=True)
    return target


def devicectl_copy_to(udid, source, destination):
    run("xcrun", "devicectl", "device", "copy", "to", "--device", udid, "--domain-type", "appGroupDataContainer",
        "--domain-identifier", GROUP, "--source", str(source), "--destination", destination, "--quiet",
        capture=True, timeout=900)


def devicectl_copy_from(udid, source, destination):
    result = run("xcrun", "devicectl", "device", "copy", "from", "--device", udid, "--domain-type", "appGroupDataContainer",
                 "--domain-identifier", GROUP, "--source", source, "--destination", str(destination), "--quiet",
                 "--timeout", "20", check=False, capture=True, timeout=60)
    return result.returncode == 0 and destination.exists()


def launch_host(udid, wait_for_unlock=1800):
    """Launches the bench host, waiting (up to `wait_for_unlock` seconds) while the iPhone is locked:
    iOS won't launch an app on a locked iPhone, and the host keeps the screen awake once it runs."""
    deadline = time.monotonic() + wait_for_unlock
    told = False
    while True:
        result = run("xcrun", "devicectl", "device", "process", "launch", "--device", udid, "--terminate-existing",
                     "--environment-variables", json.dumps({"AFTERWORD_BENCH_HOST": "1"}), "--timeout", "45", BUNDLE,
                     check=False, capture=True, timeout=90)
        if result.returncode == 0:
            if told:
                print("The iPhone is unlocked; the bench is running.", flush=True)
            return
        text = (result.stderr or result.stdout).lower()
        if "locked" not in text:
            raise SystemExit(f"Couldn't launch Afterword's bench host:\n{(result.stderr or result.stdout)[-1500:]}")
        if time.monotonic() > deadline:
            raise SystemExit("The iPhone stayed locked; the bench didn't start.")
        if not told:
            print("The iPhone is locked: waiting for it to be unlocked (the bench keeps it awake after that).", flush=True)
            told = True
        time.sleep(15)


def maintain(args):
    """Pushes a maintenance command to the installed bench build and waits for its report."""
    udid = device_udid(args.device)
    run_id = "maintenance-" + time.strftime("%Y%m%d-%H%M%S")
    with tempfile.TemporaryDirectory(prefix="afterword-bench-push-") as push_name:
        command_file = Path(push_name) / "command.json"
        command_file.write_text(json.dumps({"run": run_id, "engines": [], "fixtures": [],
                                            "maintenance": json.loads(args.maintenance)}))
        devicectl_copy_to(udid, command_file, f"{BENCH}/command.json")
        launch_host(udid)
        report = Path(push_name) / "report.json"
        for _ in range(60):
            time.sleep(3)
            if devicectl_copy_from(udid, f"Library/Application Support/bench-maintenance-{run_id}.json", report):
                print(report.read_text())
                return
    raise SystemExit("The bench host didn't report back.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--device", default="duo", help="duo, 17, or a UDID")
    parser.add_argument("--engines", default="apple-speech,parakeet-tdt-v2,fluid-speech-pro")
    parser.add_argument("--fixtures", type=Path, default=CACHE / "fixtures-v1")
    parser.add_argument("--sets", help="only these fixture sets (comma-separated)")
    parser.add_argument("--limit", type=int, help="at most this many fixtures per set")
    parser.add_argument("--passes", type=int, default=1)
    parser.add_argument("--skip-build", action="store_true", help="reuse the last bench build")
    parser.add_argument("--skip-install", action="store_true")
    parser.add_argument("--timeout", type=int, default=3600, help="seconds for the whole run")
    parser.add_argument("--stall", type=int, default=300, help="seconds without progress before relaunching")
    parser.add_argument("--install-plain", action="store_true",
                        help="build and install the everyday app (no bench code) and stop")
    parser.add_argument("--maintenance", help="instead of a bench, a JSON object for the bench host: "
                        '{"removeModels": [...], "removeBench": true, "warmEngine": "cohereNano", "parakeetVariant": "..."}')
    args = parser.parse_args()
    if args.maintenance:
        return maintain(args)
    if args.install_plain:
        udid = device_udid(args.device)
        staging = Path(tempfile.mkdtemp(prefix="afterword-plain-install-"))
        app = build(CACHE / "DerivedData-plain", bench=False)
        signed = sign_for_device(app, udid, staging)
        print("Installing the everyday build", flush=True)
        run("xcrun", "devicectl", "device", "install", "app", "--device", udid, str(signed), "--timeout", "300",
            "--quiet", capture=True, timeout=600)
        shutil.rmtree(staging, ignore_errors=True)
        return print("Installed.")

    udid = device_udid(args.device)
    run_id = time.strftime("%Y%m%d-%H%M%S") + "-" + uuid.uuid4().hex[:6]
    out = CACHE / "runs" / run_id
    out.mkdir(parents=True)
    print(f"Run {run_id} on {udid}; results in {out}", flush=True)

    index = json.loads((args.fixtures / "index.json").read_text())
    if args.sets:
        wanted = set(args.sets.split(","))
        index = [item for item in index if item["set"] in wanted]
    if args.limit:
        counts, kept = {}, []
        for item in index:
            counts[item["set"]] = counts.get(item["set"], 0) + 1
            if counts[item["set"]] <= args.limit:
                kept.append(item)
        index = kept
    (out / "index.json").write_text(json.dumps(index, indent=1))

    derived = CACHE / "DerivedData"
    app = derived / "Build/Products/Release-iphoneos/Afterword-iPhone.app"
    if not args.skip_build:
        app = build(derived)
    if not args.skip_install:
        signed = sign_for_device(app, udid, out)
        print("Installing", flush=True)
        run("xcrun", "devicectl", "device", "install", "app", "--device", udid, str(signed), "--timeout", "300",
            "--quiet", capture=True, timeout=600)

    with tempfile.TemporaryDirectory(prefix="afterword-bench-push-") as push_name:
        push = Path(push_name) / "fixtures"
        push.mkdir()
        for item in index:
            shutil.copyfile(args.fixtures / item["file"], push / item["file"])
        print(f"Pushing {len(index)} fixtures", flush=True)
        devicectl_copy_to(udid, push, f"{BENCH}/fixtures")
        command = {"run": run_id, "engines": args.engines.split(","), "passes": args.passes,
                   "fixtures": [{"id": i["id"], "file": i["file"], "seconds": i["seconds"]} for i in index]}
        command_file = Path(push_name) / "command.json"
        command_file.write_text(json.dumps(command))
        devicectl_copy_to(udid, command_file, f"{BENCH}/command.json")

    launch_host(udid)
    expected = len(index) * len(command["engines"]) * args.passes
    results = out / "results.jsonl"
    started = last_progress = time.monotonic()
    last_count, relaunches = -1, 0
    while True:
        time.sleep(5)
        done = devicectl_copy_from(udid, f"{BENCH}/done-{run_id}", out / "done")
        if devicectl_copy_from(udid, f"{BENCH}/results-{run_id}.jsonl", out / "results.partial"):
            (out / "results.partial").replace(results)
        count = sum(1 for line in results.read_text().splitlines() if '"fixture"' in line) if results.exists() else 0
        if count != last_count:
            print(f"  {count}/{expected} fixtures", flush=True)
            last_count, last_progress = count, time.monotonic()
        if done:
            break
        if time.monotonic() - started > args.timeout:
            print("The run timed out.", flush=True)
            break
        if time.monotonic() - last_progress > args.stall:
            host = out / "host.json"
            if not results.exists() and devicectl_copy_from(udid, f"{BENCH}/host-{run_id}.json", host):
                print("Afterword's bench host is ready, but the keyboard hasn't started: is Afterword the current "
                      "keyboard? (Its log is in diagnostics/keyboard.log.)", flush=True)
            if relaunches >= 3:
                print("No progress after 3 relaunches; stopping.", flush=True)
                break
            relaunches += 1
            print(f"No progress for {args.stall} s: relaunching the bench host ({relaunches}/3)", flush=True)
            launch_host(udid)
            last_progress = time.monotonic()

    devicectl_copy_from(udid, f"{BENCH}/host-{run_id}.json", out / "host.json")
    devicectl_copy_from(udid, "Library/Application Support/diagnostics/keyboard.log", out / "keyboard.log")
    if not results.exists():
        raise SystemExit("No results came back.")
    subprocess.run([sys.executable, "-I", str(Path(__file__).with_name("score.py")), str(results), str(out / "index.json")],
                   check=True)


if __name__ == "__main__":
    main()
