#!/usr/bin/env python3
"""Merge upstream Hex keyboard changes into Afterword's adapted copy (Packages/AfterwordKeyboardKit).

Afterword's FullKeyboard/ folder is MIT-licensed anomalyco/hex's ios/HEXShared/FullKeyboard with
systematic renames (Hex -> Afterword/Dictate, App Group storage, no default main-actor isolation).
This script three-way merges each upstream file between BASE (the Hex commit Afterword last synced,
recorded in Packages/AfterwordKeyboardKit/UPSTREAM.md) and HEAD, applying the same renames to both
sides so Afterword's renames never conflict. New upstream files are added renamed; conflicts are
left with <<<<<<< afterword / >>>>>>> hex-dev markers for hand resolution.

Usage: scripts/sync-hex-keyboard.py <path-to-hex-clone> <base-commit> [<head-ref>=dev]
Afterwards: add `import AfterwordCore` to new files, build and test the package, update UPSTREAM.md.
"""
import os, re, subprocess, sys, tempfile

if len(sys.argv) < 3:
    sys.exit(__doc__)
REPO, BASE = sys.argv[1], sys.argv[2]
HEAD = sys.argv[3] if len(sys.argv) > 3 else "dev"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AW = os.path.join(ROOT, "Packages/AfterwordKeyboardKit/Sources/AfterwordKeyboardKit/FullKeyboard")
UP = "ios/HEXShared/FullKeyboard"
# Hex's typing-log research features stay out (TypingLogStub.swift keeps their call sites compiling).
SKIP = {"FullKeyboardEngine+LogFeatures.swift"}

RULES = [
    (r"^(\s*)nonisolated (struct|enum|extension|final class|class|protocol|init|actor)\b", r"\1\2", re.M),
    (r"UserDefaults\(suiteName: KeyboardBridge\.appGroup\)", "KeyboardKitStorage.defaults", 0),
    (r"FileManager\.default\s*\.containerURL\(\s*forSecurityApplicationGroupIdentifier: KeyboardBridge\.appGroup\s*\)",
     "KeyboardKitStorage.containerURL", 0),
    (r"KeyboardBridge\.sharedDefaults", "KeyboardKitStorage.defaults", 0),
    (r"CustomVocabularySettings\(\)\.terms", "KeyboardKitPreferences.current.vocabulary.cleanedTerms", 0),
    (r"\bTypingLogTouchSample\b", "KeyTouchSample", 0),
    (r"\bHexWordList\b", "BundledWordList", 0),
    (r"\bKeyboardViewModel\b", "KeyboardDictationModel", 0),
    (r"\bonOpenHex(\w*)\b", r"onOpenApp\1", 0),
    (r"\bHexKeyRecordingPanel\b", "DictateRecordingPanel", 0),
    (r"\bdictatingFromHexKey\b", "dictatingFromDictateKey", 0),
    (r"\b(\w+)FillHex\b", r"\1FillCode", 0),
    (r"HexKey", "DictateKey", 0),
    (r"\bhexKey", "dictateKey", 0),
    (r"\bhexPlacement\b", "dictatePlacement", 0),
    (r"\bsyncHexPlacement\b", "syncDictatePlacement", 0),
    (r"\bhexOnLeading\b", "dictateOnLeading", 0),
    (r"\bhexWidth\b", "dictateWidth", 0),
    (r"\bcase hex\b", "case dictate", 0),
    (r"\.hex\b", ".dictate", 0),
    (r'(, |label: )"hex"', r'\1"dictate"', 0),
    (r'"hex": alpha', '"dictate": alpha', 0),
    (r"\bHex key\b", "Dictate key", 0),
    (r"\bHex Keyboard\b", "Afterword Keyboard", 0),
    (r"\bHex\b(?!\w)", "Afterword", 0),
]


def transform(text):
    for pattern, replacement, flags in RULES:
        text = re.sub(pattern, replacement, text, flags=flags)
    return text


def git(*args):
    result = subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def swift_files(rev):
    listing = git("ls-tree", "-r", "--name-only", rev, UP) or ""
    return {p[len(UP) + 1:] for p in listing.split() if p.endswith(".swift")}


base_files, head_files = swift_files(BASE), swift_files(HEAD)
report = {"merged": [], "conflicts": [], "new": [], "deleted upstream": [], "missing here": []}
scratch = tempfile.mkdtemp()
for rel in sorted(base_files | head_files):
    if os.path.basename(rel) in SKIP:
        continue
    base = git("show", f"{BASE}:{UP}/{rel}") if rel in base_files else None
    head = git("show", f"{HEAD}:{UP}/{rel}") if rel in head_files else None
    if base is not None and base == head:
        continue
    dst = os.path.join(AW, rel.replace("HexKey", "DictateKey"))
    if base is None:
        if os.path.exists(dst):
            report["conflicts"].append(rel + " (new upstream, exists here)")
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "w") as f:
            f.write(transform(head))
        report["new"].append(rel)
        continue
    if head is None:
        report["deleted upstream"].append(rel)
        continue
    if not os.path.exists(dst):
        report["missing here"].append(rel)
        continue
    base_path, head_path = os.path.join(scratch, "base"), os.path.join(scratch, "head")
    with open(base_path, "w") as f:
        f.write(transform(base))
    with open(head_path, "w") as f:
        f.write(transform(head))
    merged = subprocess.run(["git", "merge-file", "-L", "afterword", "-L", "hex-base", "-L", "hex-dev",
                             dst, base_path, head_path], capture_output=True, text=True)
    if merged.returncode == 0:
        report["merged"].append(rel)
    else:
        report["conflicts"].append(f"{rel} ({merged.returncode} regions)")
for kind, files in report.items():
    print(f"{kind}: {len(files)}")
    for name in files:
        print("   ", name)
