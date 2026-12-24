#!/usr/bin/env python3
"""Merge upstream Hex keyboard changes into Afterword's adapted copy (Packages/AfterwordKeyboardKit).

Afterword's FullKeyboard/ folder is MIT-licensed anomalyco/hex's ios/HEXShared/FullKeyboard with
systematic renames (Hex -> Afterword/Dictate, App Group storage, no default main-actor isolation).
This script three-way merges each upstream file between BASE (the Hex commit Afterword last synced,
recorded in Packages/AfterwordKeyboardKit/UPSTREAM.md) and HEAD, applying the same renames to both
sides so Afterword's renames never conflict. New upstream files are added renamed; conflicts are
left with <<<<<<< afterword / >>>>>>> hex-dev markers for hand resolution, except where Hex changed
code Afterword deleted: that stays deleted and is printed as "still dropped", to read for anything
new. Files Afterword dropped whole are skipped (SKIP); Hex's changes to OWN are printed.

Usage: scripts/sync-hex-keyboard.py <path-to-hex-clone> <base-commit> [<head-ref>=dev]
Afterwards: follow "After it runs" in UPSTREAM.md.
"""
import difflib, os, re, subprocess, sys, tempfile

if len(sys.argv) < 3:
    sys.exit(__doc__)
REPO, BASE = sys.argv[1], sys.argv[2]
HEAD = sys.argv[3] if len(sys.argv) > 3 else "dev"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AW = os.path.join(ROOT, "Packages/AfterwordKeyboardKit/Sources/AfterwordKeyboardKit/FullKeyboard")
UP = "ios/HEXShared/FullKeyboard"
# Upstream paths of files Afterword leaves out (UPSTREAM.md, "Left out on purpose").
SKIP = {
    "Autocorrect/AutocorrectEngine+Accents.swift", "ClipboardCardCell.swift", "ClipboardHistoryModels.swift",
    "ClipboardHistoryReader.swift", "ClipboardHistoryStore.swift", "ClipboardPanelView.swift",
    "CompactValidWords.swift", "CzechTyping.swift", "Emoji/EmojiShortcode.swift",
    "Engine/FullKeyboardEngine+Flicks.swift", "Engine/FullKeyboardEngine+Hangul.swift",
    "Engine/FullKeyboardEngine+LogFeatures.swift", "Engine/FullKeyboardEngine+Selection.swift",
    "GermanCapitals.swift", "GreekTyping.swift", "HangulComposer.swift", "KeyboardBackdropView.swift",
    "KeyboardFlicks.swift", "KeyboardLaunchWork.swift", "KeyboardLayout+NumberRow.swift", "KeyboardPadRows.swift",
    "KeyboardTheme.swift", "LanguageLearning.swift", "TrackpadSelection.swift", "TrackpadSelectionStrip.swift",
    "View/FullKeyboardView+Clipboard.swift", "View/FullKeyboardView+Debug.swift",
    "View/FullKeyboardView+Selection.swift",
}
# Afterword's own short versions. Hex's changes are printed, so a new switch or English table is noticed.
OWN = {"BundledWordList.swift", "HexWordList.swift", "FullKeyboardSettings.swift", "KeyboardLanguage.swift"}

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
    # English only: the language arguments and checks Afterword dropped everywhere.
    (r", language: (?:autocorrect\.|unit\.|change\.)?language(?:\??\.rawValue)?(?=[),])", "", 0),
    (r",\n? *model\.language == (?:\"en\"|(?:autocorrect\.)?language\.rawValue)(?=,| else| \{)", "", 0),
    (r"Parameters\.tuned\(for: model\.language\)", "Parameters()", 0),
    (r'BundledWordList\.bundled\((?:"en"|language\.rawValue), "names"\)', "BundledWordList.names", 0),
]


def transform(text):
    for pattern, replacement, flags in RULES:
        text = re.sub(pattern, replacement, text, flags=flags)
    return text


CONFLICT = re.compile(r"^<<<<<<< afterword\n(.*?)^=======\n(.*?)^>>>>>>> hex-dev\n", re.M | re.S)


def keep_deletions(path):
    """Resolves the conflicts where Afterword's side is empty (Hex edited code it deleted) to the
    deletion. Returns Hex's side of each, and how many conflicts are left."""
    dropped = []

    def resolve(match):
        if match[1].strip():
            return match[0]
        dropped.append(match[2])
        return match[1]

    with open(path) as f:
        text = CONFLICT.sub(resolve, f.read())
    with open(path, "w") as f:
        f.write(text)
    return dropped, text.count("<<<<<<< afterword\n")


def git(*args):
    result = subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def swift_files(rev):
    listing = git("ls-tree", "-r", "--name-only", rev, UP) or ""
    return {p[len(UP) + 1:] for p in listing.split() if p.endswith(".swift")}


base_files, head_files = swift_files(BASE), swift_files(HEAD)
report = {"merged": [], "conflicts": [], "new": [], "deleted upstream": [], "missing here": [],
          "left out here, changed upstream": []}
scratch = tempfile.mkdtemp()
for rel in sorted(base_files | head_files):
    base = git("show", f"{BASE}:{UP}/{rel}") if rel in base_files else None
    head = git("show", f"{HEAD}:{UP}/{rel}") if rel in head_files else None
    if base == head:
        continue
    if rel in SKIP:
        report["left out here, changed upstream"].append(rel)
        continue
    if rel in OWN:
        sides = [transform(side or "").splitlines(keepends=True) for side in (base, head)]
        print(f"--- {rel} is Afterword's own; Hex changed:")
        sys.stdout.writelines(list(difflib.unified_diff(*sides, n=0))[2:])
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
    if not 0 <= merged.returncode < 128:
        sys.exit(f"{rel}: {merged.stderr}")
    dropped, left = keep_deletions(dst)
    for text in dropped:
        print(f"--- still dropped from {rel}; Hex now has:\n{text}", end="")
    if left:
        report["conflicts"].append(f"{rel} ({left} regions)")
    else:
        report["merged"].append(rel)
for kind, files in report.items():
    print(f"{kind}: {len(files)}")
    for name in files:
        print("   ", name)
