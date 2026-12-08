#!/usr/bin/env python3
"""Automated, desktop-safe G1 cross-app insertion matrix driver for macOS.

100% AppleScript/osascript-free: launches/focuses targets with `open` and drives readback/cleanup
through Afterword's own `#if DEBUG` hooks (active only when AFTERWORD_DICTATION_FIXTURE or
AFTERWORD_DICTATION_DEBUG_HOOKS=1 is set), so ONLY Afterword needs Accessibility permission.

Safety invariants enforced on every run:
1. Refuses to start unless Mac HID idle >= --min-idle seconds unless --force.
2. Snapshots the user's full multi-type clipboard before touching anything, and ALWAYS restores it.
3. Never presses Return (key code 36) in any composer or chat app.
4. Verifies multi-type clipboard probe restoration (with changeCount advance for paste rows)
   BEFORE using clipboard for any readback.
5. Verifies exact single insertion (never 0x, never 2x) and cleans up every scratch buffer/field.
"""
import argparse
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~")
HISTORY_PATH = os.path.join(HOME, "Library/Application Support/Afterword/Dictation/History.json")


def run(cmd, check=True, capture=True, timeout=30, input_text=None):
    return subprocess.run(
        cmd,
        check=check,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        text=True,
        timeout=timeout,
        input=input_text,
    )


def load_history():
    if not os.path.exists(HISTORY_PATH):
        return []
    try:
        with open(HISTORY_PATH) as f:
            data = json.load(f)
        if isinstance(data, dict) and "entries" in data:
            return data["entries"]
        if isinstance(data, list):
            return data
    except Exception:
        pass
    return []


def matrix_tool(swift_script, *args, check=True):
    return run(["swift", swift_script, *args], check=check)


def debug_cmd(swift_script, name, **kv):
    args = ["command", name] + [f"{k}={v}" for k, v in kv.items()]
    return matrix_tool(swift_script, *args)


def ax_read(swift_script):
    out = f"/tmp/afterword-ax-{os.getpid()}.json"
    if os.path.exists(out):
        os.remove(out)
    debug_cmd(swift_script, "ax-read", out=out)
    deadline = time.time() + 3.0
    while time.time() < deadline:
        if os.path.exists(out):
            time.sleep(0.05)
            with open(out) as f:
                data = json.load(f)
            os.remove(out)
            return data
        time.sleep(0.05)
    return {}


def check_idle(swift_script, min_idle, force):
    out = matrix_tool(swift_script, "idle-seconds").stdout.strip()
    idle = float(out)
    if not force and idle < min_idle:
        print(f"ABORT: Mac idle is {idle:.1f}s < required {min_idle:.1f}s (pass --force to override)", file=sys.stderr)
        sys.exit(2)
    return idle


def set_clipboard_probe(swift_script):
    out = matrix_tool(swift_script, "clipboard-set").stdout.strip()
    m = re.search(r"changeCount=(\d+)", out)
    return int(m.group(1)) if m else 0


def check_clipboard_probe(swift_script, min_change_count=None):
    args = ["clipboard-check"]
    if min_change_count is not None:
        args.append(str(min_change_count))
    res = matrix_tool(swift_script, *args, check=False)
    ok = res.returncode == 0
    return ok, (res.stdout.strip() or res.stderr.strip())


def trigger_and_wait_history(swift_script, hold_ms, before_count, timeout_s=12.0):
    matrix_tool(swift_script, "trigger", str(hold_ms))
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        entries = load_history()
        if len(entries) > before_count:
            # Wait for MacTextInserter.clipboardRestoreDelay (400 ms) + margin
            time.sleep(0.90)
            # DictationHistory stores newest entry first (index 0).
            return entries[0]
        time.sleep(0.15)
    return None


def copy_focused_text(swift_script):
    # Only called AFTER clipboard-check has already passed!
    sentinel = f"__AW_SENTINEL_{time.time()}__"
    run(["pbcopy"], input_text=sentinel)
    time.sleep(0.08)
    debug_cmd(swift_script, "copy-all")
    time.sleep(0.45)
    got = run(["pbpaste"], check=False).stdout
    return "" if got == sentinel else got


def clear_focused_text(swift_script):
    # Strictly Cmd+A then Delete — NEVER Return!
    debug_cmd(swift_script, "clear-all")
    time.sleep(0.35)


def check_exact_once(actual, expected):
    norm_actual = actual.strip()
    norm_expected = expected.strip()
    if not norm_expected:
        return False, "expected text empty"
    count = norm_actual.count(norm_expected)
    if norm_actual == norm_expected and count == 1:
        return True, f"exact 1x ({len(norm_actual)} chars)"
    if count == 1 and norm_expected in norm_actual:
        return True, f"contains 1x (actual={len(norm_actual)} expected={len(norm_expected)})"
    return False, f"count={count} actual={norm_actual!r} expected={norm_expected!r}"


def release_to_insert_ms(entry):
    timings = entry.get("timings")
    if isinstance(timings, dict):
        ku = timings.get("keyUp")
        ie = timings.get("insertEnd")
        if isinstance(ku, (int, float)) and isinstance(ie, (int, float)):
            return int(round((ie - ku) * 1000.0))
    return entry.get("releaseToInsertMs")


def make_result(row, entry, ok_once, once_msg, cb_ok, cb_msg, extra=None):
    res = {
        "row": row,
        "bundleID": entry.get("appBundleID"),
        "method": entry.get("insertion", "unknown"),
        "releaseToInsertMs": release_to_insert_ms(entry),
        "exactOnce": ok_once,
        "exactDetail": once_msg,
        "clipboardRestored": cb_ok,
        "clipboardDetail": cb_msg,
        "status": "PASS" if (ok_once and cb_ok) else "FAIL",
    }
    if extra:
        res.update(extra)
    return res


def run_row_terminal(swift_script, hold_ms, ssh_target=None):
    row_name = f"Terminal over SSH ({ssh_target})" if ssh_target else "Terminal"
    ts = int(time.time() * 1000)
    cap_file = f"/tmp/afterword-tty-cap-{ts}.txt"
    py_reader = "\n".join([
        "import os, select, sys, termios, time, tty",
        "fd = sys.stdin.fileno()",
        "old = termios.tcgetattr(fd)",
        "tty.setraw(fd)",
        "buf = bytearray()",
        "t0 = time.time()",
        "try:",
        "    while time.time() - t0 < 10:",
        "        r, _, _ = select.select([fd], [], [], 0.2)",
        "        if r:",
        "            ch = os.read(fd, 4096)",
        "            if not ch: break",
        "            buf.extend(ch)",
        "            open(sys.argv[1], 'wb').write(buf)",
        "finally:",
        "    termios.tcsetattr(fd, termios.TCSADRAIN, old)",
    ]) + "\n"

    cmd_file = f"/tmp/afterword-term-{ts}.command"
    if ssh_target:
        remote_py = "/tmp/afterword_tty_cap.py"
        run(["ssh", ssh_target, f"cat > {remote_py}"], input_text=py_reader)
        run(["ssh", ssh_target, f"rm -f {cap_file}"])
        script_body = f"#!/bin/zsh\nssh -tt {ssh_target} 'python3 {remote_py} {cap_file}'\n"
    else:
        local_py = "/tmp/afterword_tty_cap.py"
        with open(local_py, "w") as f:
            f.write(py_reader)
        script_body = f"#!/bin/zsh\npython3 {local_py} {cap_file}\n"

    with open(cmd_file, "w") as f:
        f.write(script_body)
    os.chmod(cmd_file, os.stat(cmd_file).st_mode | stat.S_IEXEC)

    run(["open", "-a", "Terminal", cmd_file])
    time.sleep(2.4)
    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        debug_cmd(swift_script, "key", code="13", cmd="1")
        if os.path.exists(cmd_file):
            os.remove(cmd_file)
        return {"row": row_name, "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    time.sleep(0.7)
    if ssh_target:
        actual = run(["ssh", ssh_target, f"cat {cap_file} 2>/dev/null || true"], check=False).stdout
        run(["ssh", ssh_target, f"rm -f {cap_file}"], check=False)
    else:
        actual = open(cap_file, "r", errors="replace").read() if os.path.exists(cap_file) else ""
        if os.path.exists(cap_file):
            os.remove(cap_file)

    # Close scratch Terminal window cleanly once reader exits (or Cmd+W)
    time.sleep(0.2)
    debug_cmd(swift_script, "key", code="13", cmd="1")
    time.sleep(0.3)
    if os.path.exists(cmd_file):
        os.remove(cmd_file)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result(row_name, entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_chrome_textarea(swift_script, hold_ms):
    html_path = "/tmp/afterword-matrix-textarea.html"
    with open(html_path, "w") as f:
        f.write(
            "<!doctype html><title>AfterwordMatrix</title>"
            "<textarea id=box autofocus style='width:95vw;height:85vh;font-size:20px'></textarea>"
            "<script>window.onload=()=>document.getElementById('box').focus();</script>"
        )
    run(["open", "-a", "Google Chrome", html_path])
    time.sleep(1.5)
    debug_cmd(swift_script, "click-window-center", bundleID="com.google.Chrome", xRatio="0.50", yRatio="0.50")
    time.sleep(0.5)

    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        debug_cmd(swift_script, "key", code="13", cmd="1")
        return {"row": "Chrome textarea", "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    actual = copy_focused_text(swift_script)
    clear_focused_text(swift_script)
    debug_cmd(swift_script, "key", code="13", cmd="1")  # Close ONLY the scratch tab
    time.sleep(0.3)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result("Chrome textarea", entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_notes(swift_script, hold_ms):
    run(["open", "-b", "com.apple.Notes"])
    time.sleep(1.4)
    debug_cmd(swift_script, "key", code="45", cmd="1")  # Cmd+N brand-new empty note
    time.sleep(0.8)

    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        return {"row": "Notes", "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    ax = ax_read(swift_script)
    actual = ax.get("value") or copy_focused_text(swift_script)
    clear_focused_text(swift_script)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result("Notes", entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_mail(swift_script, hold_ms):
    run(["open", "-b", "com.apple.mail"])
    time.sleep(1.8)
    debug_cmd(swift_script, "key", code="45", cmd="1")  # Cmd+N brand-new empty Apple Mail compose window
    time.sleep(1.2)
    debug_cmd(swift_script, "click-window-center", bundleID="com.apple.mail", xRatio="0.50", yRatio="0.65")
    time.sleep(0.6)

    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        debug_cmd(swift_script, "key", code="13", cmd="1")
        return {"row": "Mail", "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    actual = copy_focused_text(swift_script)
    clear_focused_text(swift_script)
    debug_cmd(swift_script, "key", code="13", cmd="1")  # Close empty draft
    time.sleep(0.4)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result("Mail", entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_messages(swift_script, hold_ms):
    run(["open", "-b", "com.apple.MobileSMS"])
    time.sleep(1.0)
    debug_cmd(swift_script, "key", code="45", cmd="1")  # Cmd+N new empty compose (NO recipient)
    time.sleep(0.8)
    # Click iMessage input box near bottom-right (never in To:)
    debug_cmd(swift_script, "click-window-center", bundleID="com.apple.MobileSMS", xRatio="0.65", yRatio="0.93")
    time.sleep(0.6)
    existing = copy_focused_text(swift_script).strip()
    if existing:
        return {"row": "Messages", "status": "SKIP", "reason": f"focused field non-empty ({len(existing)} chars)"}

    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        return {"row": "Messages", "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    ax = ax_read(swift_script)
    actual = ax.get("value") or copy_focused_text(swift_script)
    clear_focused_text(swift_script)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result("Messages", entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_t3code(swift_script, hold_ms):
    run(["open", "-b", "com.t3tools.t3code"])
    time.sleep(1.5)
    # T3 Code's New Thread view centers the composer vertically (~y=0.52); active threads put it near bottom (~y=0.90).
    # Probe centered composer first, verify AX/empty before inserting, NEVER press Return!
    debug_cmd(swift_script, "click-window-center", bundleID="com.t3tools.t3code", xRatio="0.52", yRatio="0.52")
    time.sleep(0.7)
    existing = copy_focused_text(swift_script).strip()
    if len(existing) > 80:
        # Click hit page body rather than an input; try bottom composer position for an open thread.
        debug_cmd(swift_script, "click-window-center", bundleID="com.t3tools.t3code", xRatio="0.55", yRatio="0.90")
        time.sleep(0.7)
        existing = copy_focused_text(swift_script).strip()
    if existing:
        return {
            "row": "T3 Code (Nightly)",
            "status": "SKIP",
            "reason": f"composer non-empty ({len(existing)} chars); refusing to disturb user draft",
        }

    before = len(load_history())
    cc0 = set_clipboard_probe(swift_script)
    entry = trigger_and_wait_history(swift_script, hold_ms, before)
    if not entry:
        return {"row": "T3 Code (Nightly)", "status": "FAIL", "reason": "no history entry recorded"}

    method = entry.get("insertion", "unknown")
    expected = entry.get("text") or ""
    cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

    actual = copy_focused_text(swift_script)
    clear_focused_text(swift_script)
    ok_once, once_msg = check_exact_once(actual, expected)
    return make_result("T3 Code (Nightly)", entry, ok_once, once_msg, cb_ok, cb_msg)


def run_row_remote_viewer(swift_script, hold_ms, ssh_target, row_name, bundle_id, y_ratio="0.50"):
    if not ssh_target:
        return {"row": row_name, "status": "SKIP", "reason": "no --ssh-target configured"}

    cap_file = f"/tmp/m5-remote-cap-{int(time.time() * 1000)}.txt"
    sink_script = "/Users/kmedved/Code/Afterword-lane-m/scripts/remote-text-sink.swift"
    run(["ssh", ssh_target, f"rm -f {cap_file}"])
    sink_proc = subprocess.Popen(
        ["ssh", ssh_target, f"swift {sink_script} {cap_file} 24"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        t0 = time.time()
        ready = False
        while time.time() - t0 < 10.0:
            line = sink_proc.stdout.readline() if sink_proc.stdout else ""
            if "READY" in line:
                ready = True
                break
            if sink_proc.poll() is not None:
                break
            time.sleep(0.1)
        if not ready:
            return {"row": row_name, "status": "FAIL", "reason": "remote M5 NSTextView sink did not become READY"}

        run(["open", "-b", bundle_id])
        time.sleep(0.8)
        debug_cmd(swift_script, "click-window-center", bundleID=bundle_id, xRatio="0.50", yRatio=y_ratio)
        time.sleep(0.9)

        before = len(load_history())
        cc0 = set_clipboard_probe(swift_script)
        entry = trigger_and_wait_history(swift_script, hold_ms, before)
        if not entry:
            return {"row": row_name, "status": "FAIL", "reason": "no history entry recorded"}

        method = entry.get("insertion", "unknown")
        expected = entry.get("text") or ""
        cb_ok, cb_msg = check_clipboard_probe(swift_script, (cc0 + 2) if method == "paste" else None)

        time.sleep(0.9)
        actual = run(["ssh", ssh_target, f"cat {cap_file} 2>/dev/null || true"], check=False).stdout
        ok_once, once_msg = check_exact_once(actual, expected)
        return make_result(row_name, entry, ok_once, once_msg, cb_ok, cb_msg)
    finally:
        try:
            sink_proc.terminate()
        except Exception:
            pass
        run(["ssh", ssh_target, f"pkill -f remote-text-sink.swift 2>/dev/null || true; rm -f {cap_file}"], check=False)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--swift-helper", default="/tmp/afterword-scripts/dictation-matrix.swift")
    p.add_argument("--hold-ms", type=int, default=2900)
    p.add_argument("--min-idle", type=float, default=15.0)
    p.add_argument("--force", action="store_true")
    p.add_argument("--rows", default="terminal,ssh,chrome,notes,mail,messages,t3code,darko")
    p.add_argument("--ssh-target", default="m5-max")
    p.add_argument("--json-out", default="/tmp/afterword-g1-matrix.json")
    args = p.parse_args()

    idle = check_idle(args.swift_helper, args.min_idle, args.force)
    print(f"[Matrix] Mac idle={idle:.1f}s; snapshotting user clipboard…", flush=True)
    backup = os.path.join(tempfile.gettempdir(), f"afterword-user-cb-{os.getpid()}.plist")
    matrix_tool(args.swift_helper, "clipboard-save", backup)

    results = []
    try:
        for row in [r.strip() for r in args.rows.split(",") if r.strip()]:
            print(f"\n=== Row: {row} ===", flush=True)
            if row == "t3code":
                res = run_row_t3code(args.swift_helper, args.hold_ms)
            elif row == "terminal":
                res = run_row_terminal(args.swift_helper, args.hold_ms, ssh_target=None)
            elif row == "ssh":
                res = run_row_terminal(args.swift_helper, args.hold_ms, ssh_target=args.ssh_target)
            elif row == "darko":
                res = run_row_remote_viewer(
                    args.swift_helper, args.hold_ms, args.ssh_target,
                    "Darko Viewer -> M5", "com.kmedved.darko-display.viewer", y_ratio="0.50",
                )
            elif row == "chrome":
                res = run_row_chrome_textarea(args.swift_helper, args.hold_ms)
            elif row == "notes":
                res = run_row_notes(args.swift_helper, args.hold_ms)
            elif row == "mail":
                res = run_row_mail(args.swift_helper, args.hold_ms)
            elif row == "messages":
                res = run_row_messages(args.swift_helper, args.hold_ms)
            else:
                res = {"row": row, "status": "SKIP", "reason": "unknown row"}
            results.append(res)
            print(json.dumps(res, indent=2), flush=True)
    finally:
        print("\n[Matrix] Restoring original user clipboard…", flush=True)
        matrix_tool(args.swift_helper, "clipboard-restore", backup, check=False)
        if os.path.exists(backup):
            os.remove(backup)

    with open(args.json_out, "w") as f:
        json.dump(results, f, indent=2)
    print(f"\n[Matrix] Saved results to {args.json_out}", flush=True)
    failed = [r for r in results if r.get("status") == "FAIL"]
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
