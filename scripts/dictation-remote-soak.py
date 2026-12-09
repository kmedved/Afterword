#!/usr/bin/env python3
"""Remote-viewer paste soak for Mac push-to-talk (Darko Viewer, Screen Sharing, or a local sink).

Dictates the fixture N times (default 50) into a disposable NSTextView sink
(`scripts/remote-text-sink.swift`) and checks every insertion: exactly the dictated text, exactly
once, with the user's multi-type clipboard restored afterwards. By default the sink runs on the
remote Mac over SSH and Afterword types into the viewer window that shows it; `--local` runs the
sink on this Mac instead.

Like `dictation-matrix-run.py` it uses no AppleScript/osascript: the viewer is focused with `open`
and Afterword's own `#if DEBUG` hooks (click, ⌘A, Delete, hotkey hold), so only Afterword needs
Accessibility. Launch a signed Debug Afterword with a fixture microphone first:

    open -n --env AFTERWORD_DICTATION_FIXTURE=/path/to/fixture.wav <signed Debug>/Afterword-Mac.app

Options:
  --count N            Iterations (default 50).
  --ssh-target HOST    Remote Mac that runs the sink (default m5-max); --local runs it here.
  --viewer-bundle-id   Viewer app to focus (default com.kmedved.darko-display.viewer).
  --cpu-load N|all     Busy-loop N local CPU cores during the soak (default 0).
  --check-selection    Also select the sink's text and dictate over it: with Edit Mode off, the
                       selection must be replaced by the dictated text, literally.
  --json-out PATH      Write per-iteration results as JSON.

Safety: refuses to start unless the Mac has been idle --min-idle seconds (or --force), always
restores the clipboard, never presses Return, and removes every file it creates (locally and on
the remote Mac).
"""
import argparse
import json
import os
import plistlib
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER_SOURCE = os.path.join(REPO, "scripts", "dictation-matrix.swift")
SINK_SOURCE = os.path.join(REPO, "scripts", "remote-text-sink.swift")
DEFAULT_HISTORY = os.path.expanduser("~/Library/Application Support/Afterword/Dictation/History.json")
PREFS_DOMAIN = "com.kmedved.afterword.mac"
PREFS_KEY = "afterword.mac.dictation.preferences"


def run(cmd, check=True, timeout=60, input_text=None):
    return subprocess.run(cmd, check=check, capture_output=True, text=True, timeout=timeout, input=input_text)


class Helper:
    """`dictation-matrix.swift`, compiled once so each call is milliseconds instead of a recompile."""

    def __init__(self, workdir):
        binary = os.path.join(workdir, "dictation-matrix")
        result = subprocess.run(["swiftc", "-O", "-o", binary, HELPER_SOURCE], capture_output=True, text=True)
        self.cmd = [binary] if result.returncode == 0 else ["swift", HELPER_SOURCE]
        if result.returncode != 0:
            print("[Soak] swiftc failed; falling back to the swift interpreter (slower)", flush=True)

    def call(self, *args, check=True):
        return run(self.cmd + list(args), check=check)

    def debug(self, name, **kv):
        return self.call("command", name, *[f"{k}={v}" for k, v in kv.items()])


class Sink:
    """The NSTextView sink, on the remote Mac (over SSH) or on this Mac."""

    def __init__(self, ssh_target, workdir, seconds):
        self.ssh_target = ssh_target
        self.seconds = seconds
        self.proc = None
        if ssh_target:
            self.dir = run(["ssh", ssh_target, "mktemp -d"]).stdout.strip()
            if not self.dir:
                raise RuntimeError("could not create a temporary directory on the remote Mac")
            with open(SINK_SOURCE) as f:
                run(["ssh", ssh_target, f"cat > {shlex.quote(self.dir)}/remote-text-sink.swift"], input_text=f.read())
            self.script = f"{self.dir}/remote-text-sink.swift"
        else:
            self.dir = workdir
            self.script = SINK_SOURCE
        self.out = f"{self.dir}/sink.txt"

    def start(self):
        sink_cmd = ["swift", self.script, self.out, str(int(self.seconds))]
        if self.ssh_target:
            sink_cmd = ["ssh", self.ssh_target, " ".join(shlex.quote(c) for c in sink_cmd)]
        self.proc = subprocess.Popen(sink_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 60
        while time.time() < deadline:
            line = self.proc.stdout.readline()
            if "READY" in line:
                return
            if self.proc.poll() is not None:
                break
        raise RuntimeError("the NSTextView sink did not become READY: " + (self.proc.stderr.read() or "").strip())

    def read(self):
        if self.ssh_target:
            return run(["ssh", self.ssh_target, f"cat {shlex.quote(self.out)} 2>/dev/null || true"], check=False).stdout
        try:
            with open(self.out, encoding="utf-8", errors="replace") as f:
                return f.read()
        except FileNotFoundError:
            return ""

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self.ssh_target:
            quoted = shlex.quote(self.dir)
            run(["ssh", self.ssh_target, f"pkill -f {quoted}/remote-text-sink.swift 2>/dev/null; rm -rf {quoted}"], check=False)


def load_history(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return []
    if isinstance(data, dict):
        return data.get("entries", [])
    return data if isinstance(data, list) else []


def read_preferences():
    """Afterword's Mac dictation preferences (a JSON blob in its defaults), or {} if unreadable."""
    result = run(["defaults", "export", PREFS_DOMAIN, "-"], check=False)
    if result.returncode != 0:
        return {}
    try:
        blob = plistlib.loads(result.stdout.encode()).get(PREFS_KEY)
        return json.loads(blob) if isinstance(blob, (bytes, str)) else {}
    except Exception:
        return {}


def release_to_insert_ms(entry):
    timings = entry.get("timings") or {}
    key_up, insert_end = timings.get("keyUp"), timings.get("insertEnd")
    if isinstance(key_up, (int, float)) and isinstance(insert_end, (int, float)):
        return int(round((insert_end - key_up) * 1000.0))
    return entry.get("releaseToInsertMs")


def words(text):
    return re.findall(r"[a-z0-9']+", text.lower())


def percentile(values, p):
    ordered = sorted(values)
    return ordered[max(0, min(len(ordered) - 1, int(round(p * len(ordered) + 0.5)) - 1))]


class Soak:
    def __init__(self, args, helper, sink):
        self.args = args
        self.helper = helper
        self.sink = sink

    def focus(self):
        if self.args.local:
            return  # The sink window takes focus itself when it starts.
        self.helper.debug("click-window-center", bundleID=self.args.viewer_bundle_id, xRatio="0.50", yRatio="0.50")
        time.sleep(0.7)

    def wait_for_sink(self, predicate, timeout):
        deadline = time.time() + timeout
        text = self.sink.read()
        while not predicate(text) and time.time() < deadline:
            time.sleep(0.15)
            text = self.sink.read()
        return text

    def clear(self):
        for _ in range(3):
            self.helper.debug("clear-all")  # ⌘A then Delete, never Return
            if self.wait_for_sink(lambda t: t.strip() == "", 3.0).strip() == "":
                return True
        return False

    def set_probe(self):
        out = self.helper.call("clipboard-set").stdout
        match = re.search(r"changeCount=(\d+)", out)
        return int(match.group(1)) if match else 0

    def check_probe(self, entry, change_count):
        args = ["clipboard-check"]
        if entry.get("insertion") == "paste":
            args.append(str(change_count + 2))  # the paste and the restore each advance it
        result = self.helper.call(*args, check=False)
        return result.returncode == 0, (result.stdout or result.stderr).strip()

    def dictate(self):
        before = len(load_history(self.args.history))
        change_count = self.set_probe()
        self.helper.call("trigger", str(self.args.hold_ms))
        deadline = time.time() + 15
        while time.time() < deadline:
            entries = load_history(self.args.history)
            if len(entries) > before:
                time.sleep(0.9)  # clipboard restore delay (400 ms) plus margin
                return load_history(self.args.history)[0], change_count  # newest first
            time.sleep(0.15)
        return None, change_count

    def iteration(self, index):
        self.focus()
        if not self.clear():
            return {"iteration": index, "status": "FAIL", "reason": "could not clear the sink"}
        entry, change_count = self.dictate()
        if entry is None:
            return {"iteration": index, "status": "FAIL", "reason": "no dictation history entry"}
        expected = (entry.get("text") or "").strip()
        actual = self.wait_for_sink(lambda t: t.strip() == expected, 4.0).strip()
        exact = bool(expected) and actual == expected
        clipboard_ok, clipboard_detail = self.check_probe(entry, change_count)
        return {
            "iteration": index,
            "status": "PASS" if exact and clipboard_ok else "FAIL",
            "method": entry.get("insertion"),
            "releaseToInsertMs": release_to_insert_ms(entry),
            "exactOnce": exact,
            "copies": actual.count(expected) if expected else 0,
            "actual": None if exact else actual,
            "expected": None if exact else expected,
            "clipboardRestored": clipboard_ok,
            "clipboardDetail": None if clipboard_ok else clipboard_detail,
        }

    def selection_row(self):
        prefs = read_preferences()
        edit_mode = bool(prefs.get("editModeEnabled", True)) and prefs.get("cleanupTier", "rulesOnly") != "rulesOnly"
        row = {"row": "selection replaced literally (Edit Mode off)", "editModeEnabled": prefs.get("editModeEnabled"),
               "cleanupTier": prefs.get("cleanupTier")}
        if edit_mode and not self.args.force:
            row.update(status="SKIP", reason="Edit Mode is on with a cleanup engine; turn Edit Mode off "
                       "(Settings → Dictation) or pass --force")
            return row
        self.focus()
        if not self.clear():
            row.update(status="FAIL", reason="could not clear the sink")
            return row
        seed, _ = self.dictate()
        if seed is None:
            row.update(status="FAIL", reason="no history entry for the seed dictation")
            return row
        seed_text = (seed.get("text") or "").strip()
        self.wait_for_sink(lambda t: t.strip() == seed_text, 4.0)
        self.helper.debug("key", code="0", cmd="1")  # ⌘A selects the seed text in the sink
        time.sleep(0.5)
        entry, change_count = self.dictate()
        if entry is None:
            row.update(status="FAIL", reason="no history entry for the dictation over the selection")
            return row
        text = (entry.get("text") or "").strip()
        actual = self.wait_for_sink(lambda t: t.strip() == text, 4.0).strip()
        clipboard_ok, clipboard_detail = self.check_probe(entry, change_count)
        # Same fixture audio both times: a literal insertion repeats the seed's words, a rewrite of
        # the selection would not, and replacing the selection leaves exactly one copy.
        literal = words(text) == words(seed_text)
        replaced = actual == text and actual.count(text) == 1
        row.update(
            status="PASS" if literal and replaced and clipboard_ok else "FAIL",
            method=entry.get("insertion"),
            literal=literal,
            selectionReplaced=replaced,
            clipboardRestored=clipboard_ok,
            detail=None if (literal and replaced and clipboard_ok) else
            {"seed": seed_text, "dictated": text, "sink": actual, "clipboard": clipboard_detail},
        )
        return row


def start_cpu_load(spec):
    count = (os.cpu_count() or 1) if spec == "all" else int(spec)
    return [subprocess.Popen([sys.executable, "-c", "while True: pass"]) for _ in range(max(0, count))]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--count", type=int, default=50)
    parser.add_argument("--hold-ms", type=int, default=2900, help="hotkey hold per dictation (fixture length + ~400 ms)")
    parser.add_argument("--ssh-target", default="m5-max")
    parser.add_argument("--local", action="store_true", help="run the sink on this Mac instead of over SSH")
    parser.add_argument("--viewer-bundle-id", default="com.kmedved.darko-display.viewer")
    parser.add_argument("--cpu-load", default="0", help="busy-loop N local cores (or 'all') during the soak")
    parser.add_argument("--check-selection", action="store_true")
    parser.add_argument("--history", default=DEFAULT_HISTORY)
    parser.add_argument("--min-idle", type=float, default=15.0)
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--json-out")
    args = parser.parse_args()
    if args.cpu_load != "all" and not args.cpu_load.isdigit():
        parser.error("--cpu-load takes a number or 'all'")

    workdir = tempfile.mkdtemp(prefix="afterword-soak-")
    sink = None
    load = []
    clipboard_backup = os.path.join(workdir, "user-clipboard.plist")
    helper = None
    try:
        helper = Helper(workdir)
        idle = float(helper.call("idle-seconds").stdout.strip())
        if idle < args.min_idle and not args.force:
            print(f"ABORT: Mac idle {idle:.1f}s < {args.min_idle:.1f}s (pass --force to override)", file=sys.stderr)
            return 2

        status_path = os.path.join(workdir, "status.json")
        helper.debug("status", out=status_path)
        deadline = time.time() + 3
        while not os.path.exists(status_path) and time.time() < deadline:
            time.sleep(0.1)
        if not os.path.exists(status_path):
            print("ABORT: Afterword's DEBUG hooks aren't armed; launch a signed Debug build with "
                  "AFTERWORD_DICTATION_FIXTURE=<wav> (see --help)", file=sys.stderr)
            return 2
        with open(status_path) as f:
            status = json.load(f)
        print(f"[Soak] Afterword engine={status.get('engine')} owner={status.get('owner')} "
              f"accessibility={status.get('accessibility')}; idle {idle:.1f}s", flush=True)

        helper.call("clipboard-save", clipboard_backup)
        sink = Sink(None if args.local else args.ssh_target, workdir,
                    seconds=args.count * 15 + (60 if args.check_selection else 0) + 60)
        sink.start()
        if not args.local:
            run(["open", "-b", args.viewer_bundle_id])
            time.sleep(1.0)
        load = start_cpu_load(args.cpu_load)
        if load:
            print(f"[Soak] CPU load: {len(load)} busy-loop process(es)", flush=True)

        soak = Soak(args, helper, sink)
        results = []
        for index in range(1, args.count + 1):
            result = soak.iteration(index)
            results.append(result)
            ms = result.get("releaseToInsertMs")
            print(f"[{index:3d}/{args.count}] {result['status']} method={result.get('method')} "
                  f"release→insert={ms if ms is not None else '–'} ms"
                  + ("" if result["status"] == "PASS" else f" {json.dumps({k: v for k, v in result.items() if v is not None})}"),
                  flush=True)

        selection = soak.selection_row() if args.check_selection else None
        if selection:
            print(f"[Selection] {json.dumps(selection)}", flush=True)
    finally:
        for proc in load:
            proc.kill()
        if sink:
            sink.stop()
        if helper and os.path.exists(clipboard_backup):
            helper.call("clipboard-restore", clipboard_backup, check=False)
            print("[Soak] Restored the user's clipboard", flush=True)
        shutil.rmtree(workdir, ignore_errors=True)

    passed = sum(1 for r in results if r["status"] == "PASS")
    latencies = [r["releaseToInsertMs"] for r in results if isinstance(r.get("releaseToInsertMs"), int)]
    methods = {}
    for r in results:
        methods[r.get("method")] = methods.get(r.get("method"), 0) + 1
    latency = (f"p50 {statistics.median(latencies):.0f} ms, p95 {percentile(latencies, 0.95)} ms, max {max(latencies)} ms"
               if latencies else "no timings")
    print(f"\n[Soak SUMMARY] {passed}/{len(results)} exact single insertions with clipboard restored; "
          f"methods {methods}; release→insert {latency}; cpu load {len(load)}", flush=True)
    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump({"iterations": results, "selection": selection}, f, indent=2)
    failed = passed != len(results) or (selection is not None and selection["status"] == "FAIL")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
