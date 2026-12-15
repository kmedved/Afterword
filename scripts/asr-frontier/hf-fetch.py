#!/usr/bin/env python3
"""Download one folder of a public Hugging Face model repo into DEST, verifying LFS SHA-256.

    python3 -I hf_fetch.py REPO REVISION SUBFOLDER DEST [--files a,b,c]

SUBFOLDER "" means the repo root. Prints the resolved commit SHA. No auth, public files only.
"""
import hashlib
import json
import os
import sys
import urllib.parse
import urllib.request

UA = {"User-Agent": "frontier-bench/1.0"}


def get_json(url):
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=60) as r:
        return json.load(r)


def main():
    repo, rev, sub, dest = sys.argv[1:5]
    only = None
    if len(sys.argv) > 6 and sys.argv[5] == "--files":
        only = set(sys.argv[6].split(","))
    info = get_json(f"https://huggingface.co/api/models/{repo}/revision/{urllib.parse.quote(rev, safe='')}")
    sha = info["sha"]
    path = f"https://huggingface.co/api/models/{repo}/tree/{sha}"
    if sub:
        path += "/" + urllib.parse.quote(sub)
    entries = get_json(path + "?recursive=true")
    files = [e for e in entries if e.get("type") == "file"]
    if only is not None:
        files = [e for e in files if os.path.basename(e["path"]) in only]
    total = 0
    for e in files:
        rel = e["path"][len(sub) + 1:] if sub else e["path"]
        if ".." in rel.split("/") or rel.startswith("/"):
            raise SystemExit(f"unsafe path {rel}")
        out = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        expect = (e.get("lfs") or {}).get("oid")
        if os.path.exists(out) and os.path.getsize(out) == e.get("size"):
            continue
        url = f"https://huggingface.co/{repo}/resolve/{sha}/{urllib.parse.quote(e['path'])}"
        h = hashlib.sha256()
        tmp = out + ".part"
        with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=300) as r, open(tmp, "wb") as f:
            while True:
                chunk = r.read(1 << 20)
                if not chunk:
                    break
                f.write(chunk)
                h.update(chunk)
        if expect and h.hexdigest() != expect:
            os.remove(tmp)
            raise SystemExit(f"sha256 mismatch for {rel}")
        os.replace(tmp, out)
        total += e.get("size") or 0
    print(json.dumps({"repo": repo, "sha": sha, "sub": sub, "files": len(files), "bytes": total}))


if __name__ == "__main__":
    main()
