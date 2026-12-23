"""The blind labeling page: a standard-library HTTP server on 127.0.0.1 with a random per-session token.

- Span excerpts show the draft: agreement text you can edit, and at each disagreement span the anonymized,
  shuffled alternatives plus "type it" and "can't tell". No engine name, count or order reaches the page.
- Audit excerpts show no engine text at all: you type the transcript from the audio alone.
- Saving writes the reference into the vault (vault.py's save_* methods own the provenance).

Requests need the token (query `t=` for the page and audio, header `X-Afterword-Token` for the API) and a Host of
127.0.0.1 or localhost on this port, so other sites in the browser can't read or write anything. Nothing is
logged: request lines carry the token and excerpt ids.
"""

import hmac
import json
import os
import re
import secrets
import threading
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from .suite import UNSURE_TOKEN
from .vault import UNSURE_MARK, VaultError

ID = r"x[0-9a-f]{12}"


class LabelApp:
    """The page's logic, separate from HTTP so tests can call it directly."""

    def __init__(self, vault, reviewer="owner", prune=True):
        self.vault = vault
        self.reviewer = reviewer
        self.prune_each_time = prune
        self.lock = threading.Lock()

    def refresh(self):
        """Retention first (a recording deleted mid-session leaves the queue), then audit assignment. Callers hold
        the vault lock."""
        if self.prune_each_time:
            self.vault.prune()
        self.vault.assign_audit()

    def queue(self):
        with self.lock, self.vault.locked():
            self.refresh()
            out = []
            for meta in self.vault.excerpts():
                if meta.get("visibility") != "visible":
                    continue
                excerpt_id = meta["excerpt_id"]
                labeled = self.vault.has(excerpt_id, "reference.json")
                audit = bool(meta.get("audit"))
                out.append({"id": excerpt_id, "mode": "scratch" if audit else "spans", "labeled": labeled,
                            "ready": audit or labeled or self.vault.has(excerpt_id, "draft.json"),
                            "dur_s": meta.get("dur_s")})
            out.sort(key=lambda q: (q["labeled"], not q["ready"], q["id"]))
            return out

    def excerpt(self, excerpt_id):
        with self.lock, self.vault.locked():
            if self.prune_each_time:
                self.vault.prune()
            meta = self.vault.read(excerpt_id, "excerpt.json")
            if not meta or meta.get("visibility") != "visible":
                raise VaultError("no such excerpt")
            reference = self.vault.read(excerpt_id, "reference.json")
            base = {"id": excerpt_id, "dur_s": meta.get("dur_s")}
            if reference:
                return dict(base, mode="revise", scratch=reference.get("label_method") == "from-scratch",
                            text=_show(reference.get("text", "")))
            if meta.get("audit"):
                return dict(base, mode="scratch")
            draft = self.vault.read(excerpt_id, "draft.json")
            if not draft:
                raise VaultError("this excerpt has no draft yet (run vault.py draft)")
            self.vault.mark_seen(excerpt_id)
            items = [{"type": "text", "text": i["text"], "start_s": i["start_s"], "end_s": i["end_s"]}
                     if i["type"] == "text" else
                     {"type": "span", "n": i["n"], "options": i["options"], "start_s": i["start_s"], "end_s": i["end_s"]}
                     for i in draft["items"]]
            return dict(base, mode="spans", items=items)

    def audio_path(self, excerpt_id):
        """The excerpt's WAV, after retention: a deleted or hidden excerpt is never served."""
        with self.lock, self.vault.locked():
            if self.prune_each_time:
                self.vault.prune()
            meta = self.vault.read(excerpt_id, "excerpt.json")
            if not meta or meta.get("visibility") != "visible":
                raise VaultError("no such excerpt")
            return self.vault.excerpt_dir(excerpt_id) / "audio.wav"

    def save(self, excerpt_id, body):
        with self.lock, self.vault.locked():
            if self.prune_each_time:
                self.vault.prune()
            mode, spent = body.get("mode"), body.get("time_spent_s") or 0
            if mode == "spans":
                self.vault.save_span_reference(excerpt_id, body.get("items"), self.reviewer, spent)
            elif mode == "scratch":
                self.vault.save_scratch_reference(excerpt_id, str(body.get("text") or ""), self.reviewer, spent)
            elif mode == "revise":
                self.vault.revise_reference(excerpt_id, str(body.get("text") or ""), self.reviewer, spent)
            else:
                raise VaultError("unknown mode")
            return {"ok": True}


def _show(text):
    return " ".join(UNSURE_MARK if w == UNSURE_TOKEN else w for w in text.split())


def make_handler(app, token, port_box):
    class Handler(BaseHTTPRequestHandler):
        server_version = "AfterwordVault"
        sys_version = ""

        def log_message(self, *args):  # never log: request lines carry the token
            pass

        def _host_ok(self):
            host = self.headers.get("Host", "")
            return host in (f"127.0.0.1:{port_box[0]}", f"localhost:{port_box[0]}")

        def _token_ok(self, query):
            given = self.headers.get("X-Afterword-Token") or (query.get("t") or [""])[0]
            return hmac.compare_digest(given.encode(), token.encode())

        def _send(self, status, body, content_type="application/json", extra=None):
            data = body if isinstance(body, bytes) else body.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Frame-Options", "DENY")
            for key, value in (extra or {}).items():
                self.send_header(key, value)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

        def _json(self, status, value):
            self._send(status, json.dumps(value, ensure_ascii=False))

        def _guard(self):
            url = urlparse(self.path)
            query = parse_qs(url.query)
            if not self._host_ok() or not self._token_ok(query):
                self._send(HTTPStatus.FORBIDDEN, b"forbidden", "text/plain")
                return None
            return url

        def do_GET(self):
            url = self._guard()
            if url is None:
                return
            try:
                if url.path == "/":
                    nonce = secrets.token_urlsafe(16)
                    csp = (f"default-src 'none'; script-src 'nonce-{nonce}'; style-src 'nonce-{nonce}'; "
                           "media-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; "
                           "form-action 'none'; frame-ancestors 'none'")
                    self._send(HTTPStatus.OK, render_page(token, nonce), "text/html; charset=utf-8",
                               {"Content-Security-Policy": csp})
                elif url.path == "/api/queue":
                    self._json(HTTPStatus.OK, {"queue": app.queue()})
                elif re.fullmatch(f"/api/excerpt/{ID}", url.path):
                    self._json(HTTPStatus.OK, app.excerpt(url.path.rsplit("/", 1)[1]))
                elif re.fullmatch(f"/audio/{ID}", url.path):
                    self._audio(url.path.rsplit("/", 1)[1])
                else:
                    self._send(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
            except VaultError as error:
                self._json(HTTPStatus.BAD_REQUEST, {"error": str(error)})
            except OSError:  # e.g. retention deleted the excerpt mid-request
                self._send(HTTPStatus.NOT_FOUND, b"not found", "text/plain")

        def do_POST(self):
            url = self._guard()
            if url is None:
                return
            match = re.fullmatch(f"/api/save/({ID})", url.path)
            if not match:
                self._send(HTTPStatus.NOT_FOUND, b"not found", "text/plain")
                return
            if self.headers.get("Content-Type", "").split(";")[0] != "application/json":
                self._send(HTTPStatus.UNSUPPORTED_MEDIA_TYPE, b"json only", "text/plain")
                return
            length = int(self.headers.get("Content-Length") or 0)
            if length > 2_000_000:
                self._send(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, b"too large", "text/plain")
                return
            try:
                body = json.loads(self.rfile.read(length) or b"{}")
                self._json(HTTPStatus.OK, app.save(match.group(1), body if isinstance(body, dict) else {}))
            except (VaultError, ValueError) as error:
                self._json(HTTPStatus.BAD_REQUEST, {"error": str(error)})

        def _audio(self, excerpt_id):
            path = app.audio_path(excerpt_id)
            size = os.path.getsize(path)
            start, end = 0, size - 1
            ranged = re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("Range", "").strip())
            if ranged and (ranged.group(1) or ranged.group(2)):
                if ranged.group(1):
                    start = int(ranged.group(1))
                    end = min(int(ranged.group(2)), size - 1) if ranged.group(2) else size - 1
                else:
                    start = max(0, size - int(ranged.group(2)))
                if start > end or start >= size:
                    self._send(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE, b"", "text/plain",
                               {"Content-Range": f"bytes */{size}"})
                    return
            with open(path, "rb") as handle:
                handle.seek(start)
                data = handle.read(end - start + 1)
            extra = {"Accept-Ranges": "bytes"}
            if ranged and (ranged.group(1) or ranged.group(2)):
                extra["Content-Range"] = f"bytes {start}-{end}/{size}"
                self._send(HTTPStatus.PARTIAL_CONTENT, data, "audio/wav", extra)
            else:
                self._send(HTTPStatus.OK, data, "audio/wav", extra)

        do_HEAD = do_GET

    return Handler


def create_server(app, port=0):
    """(server, url) listening on 127.0.0.1 with a fresh token; the URL carries the token."""
    token = secrets.token_urlsafe(24)
    port_box = [port]
    server = ThreadingHTTPServer(("127.0.0.1", port), make_handler(app, token, port_box))
    server.daemon_threads = True
    port_box[0] = server.server_address[1]
    return server, f"http://127.0.0.1:{port_box[0]}/?t={token}"


def serve(app, port=0, ready=None):
    """Serves until interrupted. `ready(url)` is called once listening."""
    server, url = create_server(app, port)
    if ready:
        ready(url)
    try:
        server.serve_forever()
    finally:
        server.server_close()


def render_page(token, nonce):
    return PAGE.replace("__NONCE__", nonce).replace("__TOKEN__", json.dumps(token))


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Gold set labeling</title>
<style nonce="__NONCE__">
:root{--bg:#fbfaf8;--fg:#1d1d1f;--muted:#6e6e73;--line:#d8d6d1;--card:#fff;--accent:#2f5bd3;--accent-bg:#e8eefc;
--ok:#1d7a46;--warn:#a5520b;--span-bg:#fff4dc;--span-line:#e6c178;--chosen:#dff3e6;--unsure:#eee}
@media (prefers-color-scheme:dark){:root{--bg:#161618;--fg:#ececee;--muted:#9c9ca3;--line:#38383d;--card:#1f1f22;
--accent:#7aa2ff;--accent-bg:#26314d;--ok:#5fcf8f;--warn:#f0a35e;--span-bg:#3a3020;--span-line:#7d6634;--chosen:#1f3a2a;--unsure:#2c2c30}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif}
header{position:sticky;top:0;z-index:2;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 16px;display:flex;gap:12px;align-items:center;flex-wrap:wrap}
header h1{font-size:15px;margin:0;font-weight:600}header .grow{flex:1}
select,button,input,textarea{font:inherit;color:inherit}
button{background:var(--card);border:1px solid var(--line);border-radius:7px;padding:4px 10px;cursor:pointer}
button:hover{border-color:var(--accent)}button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
kbd{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;border:1px solid var(--line);border-bottom-width:2px;border-radius:4px;padding:0 4px;margin-right:4px;color:var(--muted)}
main{max-width:980px;margin:0 auto;padding:16px}
.bar{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-bottom:12px}
audio{width:100%;margin:6px 0 10px}
.mode{padding:10px 12px;border-radius:8px;background:var(--accent-bg);margin-bottom:12px}
#draft{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:16px;line-height:2.25;font-size:16px}
.agree{padding:1px 2px;border-radius:3px;outline:none}.agree:focus{background:var(--accent-bg)}
.span{display:inline-flex;flex-wrap:wrap;gap:4px;align-items:center;background:var(--span-bg);border:1px solid var(--span-line);border-radius:8px;padding:2px 6px;margin:0 3px;line-height:1.6;vertical-align:middle}
.span.current{outline:2px solid var(--accent);outline-offset:1px}
.span .num{font-size:11px;color:var(--muted);margin-right:2px}
.span button{padding:0 7px;font-size:14px}.span button.chosen{background:var(--chosen);border-color:var(--ok)}
.span.resolved button:not(.chosen){opacity:.45}.span input{width:14em;border:1px solid var(--line);border-radius:6px;padding:0 6px;background:var(--card)}
.span .empty{color:var(--muted);font-style:italic}
textarea{width:100%;min-height:340px;border:1px solid var(--line);border-radius:10px;padding:14px;background:var(--card);font-size:16px;line-height:1.6}
.status{color:var(--muted);min-height:1.5em}.status.err{color:var(--warn)}.status.ok{color:var(--ok)}
details{margin-top:18px;color:var(--muted)}details table{border-collapse:collapse}details td{padding:2px 10px 2px 0}
@media (max-width:600px){main{padding:12px}header{padding:8px 12px}}
</style></head><body>
<header><h1>Gold set labeling</h1><span id="progress" class="status"></span><span class="grow"></span>
<select id="picker" aria-label="Excerpt"></select></header>
<main>
<audio id="audio" controls preload="auto"></audio>
<div class="bar"><button id="play"><kbd>Space</kbd>Play / pause</button><button id="back"><kbd>←</kbd>−2 s</button>
<button id="fwd"><kbd>→</kbd>+2 s</button><button id="replay"><kbd>R</kbd>Replay span</button>
<label>Speed <select id="speed"><option value="1">1×</option><option value="0.85">0.85×</option><option value="0.7">0.7×</option></select></label>
<span class="grow"></span><button id="save" class="primary"><kbd>⌘S</kbd>Save</button></div>
<div id="mode" class="mode"></div>
<div id="work"></div>
<p id="status" class="status"></p>
<details><summary>Shortcuts</summary><table>
<tr><td><kbd>Space</kbd> / <kbd>⌥K</kbd></td><td>play / pause</td></tr>
<tr><td><kbd>R</kbd> / <kbd>⌥R</kbd></td><td>replay the current span (1 s either side), or the last 5 s</td></tr>
<tr><td><kbd>N</kbd> <kbd>Tab</kbd> / <kbd>⌥N</kbd></td><td>next span</td></tr>
<tr><td><kbd>P</kbd> <kbd>⇧Tab</kbd> / <kbd>⌥P</kbd></td><td>previous span</td></tr>
<tr><td><kbd>1</kbd>–<kbd>9</kbd></td><td>pick that alternative</td></tr>
<tr><td><kbd>T</kbd></td><td>type it yourself (<kbd>Enter</kbd> keeps it and moves on)</td></tr>
<tr><td><kbd>?</kbd> <kbd>0</kbd> <kbd>U</kbd></td><td>can't tell (left out of scoring, never guessed)</td></tr>
<tr><td><kbd>←</kbd> <kbd>→</kbd> / <kbd>⌥J</kbd> <kbd>⌥L</kbd></td><td>back / forward 2 s</td></tr>
<tr><td><kbd>⌥/</kbd></td><td>insert [?] while typing</td></tr>
<tr><td><kbd>⌘S</kbd></td><td>save and go to the next excerpt</td></tr>
</table><p>Plain text is what every engine agreed on; click into it to fix anything wrong. Type <b>[?]</b> anywhere you can't make out the words.</p></details>
</main>
<script nonce="__NONCE__">
"use strict";
const TOKEN = __TOKEN__;
const $ = id => document.getElementById(id);
const audio = $("audio");
let queue = [], current = null, spanEls = [], cur = 0, stopAt = null, spent = 0, since = performance.now();
function tick(){ if (!document.hidden) spent += (performance.now() - since) / 1000; since = performance.now(); }
document.addEventListener("visibilitychange", tick);
async function api(path, body){
  const res = await fetch(path, {method: body ? "POST" : "GET", headers: Object.assign({"X-Afterword-Token": TOKEN},
    body ? {"Content-Type": "application/json"} : {}), body: body ? JSON.stringify(body) : undefined});
  const data = await res.json().catch(() => ({error: "bad response"}));
  if (!res.ok) throw new Error(data.error || res.statusText);
  return data;
}
function status(text, kind){ const el = $("status"); el.textContent = text; el.className = "status" + (kind ? " " + kind : ""); }
function fmt(s){ s = Math.max(0, s || 0); return Math.floor(s / 60) + ":" + String(Math.floor(s % 60)).padStart(2, "0"); }
async function loadQueue(selectId){
  queue = (await api("/api/queue")).queue;
  const left = queue.filter(q => !q.labeled && q.ready).length, done = queue.filter(q => q.labeled).length;
  const waiting = queue.filter(q => !q.ready).length;
  $("progress").textContent = left + " to label · " + done + " done" + (waiting ? " · " + waiting + " waiting for drafts" : "");
  const picker = $("picker"); picker.textContent = "";
  queue.forEach((q, i) => { const o = document.createElement("option"); o.value = q.id; o.disabled = !q.ready;
    o.textContent = (i + 1) + ". " + (q.labeled ? "✓ " : "") + (q.mode === "scratch" ? "from scratch" : "spans") + " · " + fmt(q.dur_s) + (q.ready ? "" : " (no draft yet)");
    picker.appendChild(o); });
  const next = selectId || (queue.find(q => !q.labeled && q.ready) || queue.find(q => q.ready) || {}).id;
  if (next) { picker.value = next; await open(next); } else { $("work").textContent = ""; $("mode").textContent = "Nothing to label. Mark recordings Use for testing, then run vault.py sample and draft."; }
}
async function open(id){
  current = await api("/api/excerpt/" + id);
  audio.src = "/audio/" + id + "?t=" + encodeURIComponent(TOKEN);
  audio.playbackRate = Number($("speed").value);
  spent = 0; since = performance.now(); cur = 0; spanEls = []; stopAt = null;
  const work = $("work"); work.textContent = "";
  if (current.mode === "spans") {
    $("mode").textContent = "Where the engines disagreed, pick what was actually said (or type it, or mark can't tell). Plain text is where they all agreed: fix it if it's wrong.";
    const box = document.createElement("div"); box.id = "draft";
    current.items.forEach((item, i) => {
      if (item.type === "text") {
        const t = document.createElement("span"); t.className = "agree"; t.contentEditable = "plaintext-only";
        t.textContent = item.text; t.dataset.i = i; t.dataset.start = item.start_s; box.appendChild(t);
        box.appendChild(document.createTextNode(" "));
        return;
      }
      const s = document.createElement("span"); s.className = "span"; s.dataset.i = i; s.dataset.start = item.start_s; s.dataset.end = item.end_s;
      const num = document.createElement("span"); num.className = "num"; num.textContent = "#" + (item.n + 1); s.appendChild(num);
      item.options.forEach((opt, k) => { const b = document.createElement("button"); b.type = "button"; b.dataset.k = k;
        const kb = document.createElement("kbd"); kb.textContent = k + 1; b.appendChild(kb);
        if (opt) b.appendChild(document.createTextNode(opt)); else { const e = document.createElement("span"); e.className = "empty"; e.textContent = "(nothing)"; b.appendChild(e); }
        b.addEventListener("click", () => { focusSpan(spanEls.indexOf(s)); choose(s, {choice: "option", option: k}); });
        s.appendChild(b); });
      const typeBtn = document.createElement("button"); typeBtn.type = "button"; typeBtn.className = "typeit";
      typeBtn.innerHTML = "<kbd>T</kbd>type"; typeBtn.addEventListener("click", () => { focusSpan(spanEls.indexOf(s)); startTyping(s); });
      const input = document.createElement("input"); input.hidden = true; input.placeholder = "what was said";
      const type = () => choose(s, {choice: "typed", typed: input.value});
      input.addEventListener("input", type);  // typing over a picked option replaces it, saved with or without Enter
      input.addEventListener("keydown", e => { if (e.key === "Enter") { e.preventDefault(); type(); input.blur(); move(1); } });
      const unsure = document.createElement("button"); unsure.type = "button"; unsure.className = "unsure";
      unsure.innerHTML = "<kbd>?</kbd>can't tell"; unsure.addEventListener("click", () => { focusSpan(spanEls.indexOf(s)); choose(s, {choice: "unsure"}); });
      s.append(typeBtn, input, unsure); s.addEventListener("click", e => { if (e.target === s || e.target === num) { focusSpan(spanEls.indexOf(s)); replaySpan(); } });
      box.appendChild(s); box.appendChild(document.createTextNode(" ")); spanEls.push(s);
    });
    work.appendChild(box);
    if (spanEls.length) focusSpan(0); else status("No disagreements in this excerpt: check the text, then save.");
  } else {
    const area = document.createElement("textarea"); area.id = "text"; area.spellcheck = true;
    if (current.mode === "revise") {
      $("mode").textContent = (current.scratch ? "Saved from-scratch transcript. " : "Saved reference. ") + "Fix anything wrong and save again ([?] = can't tell).";
      area.value = current.text || "";
    } else {
      $("mode").textContent = "From scratch: type exactly what you hear. No engine text is shown for this excerpt. Type [?] where you can't make it out.";
    }
    work.appendChild(area); area.focus();
  }
  status("");
}
function focusSpan(k){ if (!spanEls.length) return; cur = Math.max(0, Math.min(spanEls.length - 1, k));
  spanEls.forEach((s, i) => s.classList.toggle("current", i === cur)); spanEls[cur].scrollIntoView({block: "center", behavior: "smooth"}); }
function move(d){ focusSpan(cur + d); replaySpan(); }
function choose(s, answer){ s.answer = answer; s.classList.add("resolved");
  s.querySelectorAll("button").forEach(b => b.classList.remove("chosen"));
  const input = s.querySelector("input");
  if (answer.choice === "option") s.querySelector('button[data-k="' + answer.option + '"]').classList.add("chosen");
  if (answer.choice === "unsure") s.querySelector("button.unsure").classList.add("chosen");
  if (answer.choice === "typed") s.querySelector("button.typeit").classList.add("chosen"); else { input.hidden = true; }
  const left = spanEls.filter(x => !x.answer).length; status(left ? left + " spans left" : "All spans resolved: ⌘S to save.", left ? "" : "ok"); }
function startTyping(s){ const input = s.querySelector("input"); input.hidden = false; input.focus(); input.select(); }
function replaySpan(){ const s = spanEls[cur];
  if (!s) { audio.currentTime = Math.max(0, audio.currentTime - 5); audio.play(); return; }
  audio.currentTime = Math.max(0, Number(s.dataset.start) - 1); stopAt = Number(s.dataset.end) + 1; audio.play(); }
audio.addEventListener("timeupdate", () => { if (stopAt !== null && audio.currentTime >= stopAt) { audio.pause(); stopAt = null; } });
function toggle(){ stopAt = null; if (audio.paused) audio.play(); else audio.pause(); }
function seek(d){ audio.currentTime = Math.max(0, audio.currentTime + d); }
async function save(){
  if (!current) return; tick();
  const body = {mode: current.mode, time_spent_s: Math.round(spent)};
  if (current.mode === "spans") {
    body.items = current.items.map((item, i) => {
      if (item.type === "text") return {text: document.querySelector('.agree[data-i="' + i + '"]').textContent};
      const s = document.querySelector('.span[data-i="' + i + '"]');
      return s.answer || {};
    });
  } else body.text = $("text").value;
  try { await api("/api/save/" + current.id, body); status("Saved.", "ok"); await loadQueue(); }
  catch (e) { status(e.message, "err"); }
}
function editing(el){ return el && (el.isContentEditable || el.tagName === "INPUT" || el.tagName === "TEXTAREA"); }
document.addEventListener("keydown", e => {
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") { e.preventDefault(); save(); return; }
  const typing = editing(document.activeElement);
  if (e.altKey) {
    const map = {KeyK: toggle, Space: toggle, KeyR: replaySpan, KeyN: () => move(1), KeyP: () => move(-1), KeyJ: () => seek(-2), KeyL: () => seek(2)};
    if (e.code === "Slash" && typing) { e.preventDefault(); document.execCommand("insertText", false, " [?] "); return; }
    if (map[e.code]) { e.preventDefault(); map[e.code](); return; }
    const digit = /^Digit([1-9])$/.exec(e.code);
    if (digit && spanEls[cur]) { e.preventDefault(); const b = spanEls[cur].querySelector('button[data-k="' + (digit[1] - 1) + '"]'); if (b) b.click(); }
    return;
  }
  if (typing) { if (e.key === "Escape") document.activeElement.blur(); return; }
  if (e.metaKey || e.ctrlKey) return;
  const s = spanEls[cur];
  if (e.key === " ") { e.preventDefault(); toggle(); }
  else if (e.key === "r") replaySpan();
  else if (e.key === "n" || (e.key === "Tab" && !e.shiftKey)) { e.preventDefault(); move(1); }
  else if (e.key === "p" || (e.key === "Tab" && e.shiftKey)) { e.preventDefault(); move(-1); }
  else if (e.key === "ArrowLeft") seek(-2);
  else if (e.key === "ArrowRight") seek(2);
  else if (/^[1-9]$/.test(e.key) && s) { const b = s.querySelector('button[data-k="' + (Number(e.key) - 1) + '"]'); if (b) { b.click(); move(1); } }
  else if (e.key === "t" && s) { e.preventDefault(); startTyping(s); }
  else if ((e.key === "?" || e.key === "0" || e.key === "u") && s) { choose(s, {choice: "unsure"}); move(1); }
});
$("play").addEventListener("click", toggle); $("back").addEventListener("click", () => seek(-2)); $("fwd").addEventListener("click", () => seek(2));
$("replay").addEventListener("click", replaySpan); $("save").addEventListener("click", save);
$("speed").addEventListener("change", () => { audio.playbackRate = Number($("speed").value); });
$("picker").addEventListener("change", () => open($("picker").value).catch(e => status(e.message, "err")));
loadQueue().catch(e => status(e.message, "err"));
</script></body></html>
"""
