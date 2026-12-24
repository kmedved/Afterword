"""The keyboard bench's text normalizer: the speech bench's `keyboard-bench` normalizer (asr-bench/asrbench/textnorm.py).

Its version is a hash of these functions and constants, so an edit here makes earlier ledger runs incomparable.
"""

import re

ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()
ORDINALS = {"one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth", "nine": "ninth", "twelve": "twelfth"}


def number_words(n):
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + ("" if n % 10 == 0 else " " + ONES[n % 10])
    if n < 1000:
        rest = n % 100
        return ONES[n // 100] + " hundred" + ("" if rest == 0 else " " + number_words(rest))
    for size, name in ((10**9, "billion"), (10**6, "million"), (1000, "thousand")):
        if n >= size:
            rest = n % size
            return number_words(n // size) + " " + name + ("" if rest == 0 else " " + number_words(rest))
    return str(n)


def ordinal_words(n):
    words = number_words(n).split()
    last = words[-1]
    if last in ORDINALS:
        words[-1] = ORDINALS[last]
    elif last.endswith("y"):
        words[-1] = last[:-1] + "ieth"
    else:
        words[-1] = last + "th"
    return " ".join(words)


def spell_number(match):
    text = match.group(0)
    if re.fullmatch(r"\d[\d,]*(st|nd|rd|th)", text):
        return " " + ordinal_words(int(re.sub(r"\D", "", text))) + " "
    if ":" in text:
        hours, minutes = text.split(":")
        return " " + number_words(int(hours)) + ("" if int(minutes) == 0 else " " + number_words(int(minutes))) + " "
    if "." in text:
        # The whole part can have thousands commas and the fraction an ordinal suffix ("2,000.0", "3.5th").
        whole, fraction = text.split(".", 1)
        digits = re.sub(r"\D", "", fraction)
        return " " + number_words(int(whole.replace(",", ""))) + " point " + " ".join(ONES[int(d)] for d in digits) + " "
    return " " + number_words(int(text.replace(",", ""))) + " "


FILLERS = {"um", "uh", "erm", "hmm", "mm", "ah"}


def normalize(text):
    """Lowercase words with numbers, currency and percentages spelled out and punctuation removed,
    applied identically to references and outputs. Filler sounds are dropped on both sides, so an
    engine (or cleanup) that removes them isn't charged for it."""
    text = text.lower().replace("’", "'").replace("‘", "'")
    text = re.sub(r"\$(\d[\d,]*(?:\.\d+)?)", r"\1 dollars", text)
    text = re.sub(r"(\d)%", r"\1 percent", text).replace("%", " percent")
    text = text.replace("&", " and ")
    # A clock time comes first: the number pattern matches its hour too.
    text = re.sub(r"\d{1,2}:\d{2}(?!\.?\d)|\d[\d,]*(?:\.\d+)?(?:st|nd|rd|th)?", spell_number, text)
    text = re.sub(r"[-–—/]", " ", text)
    text = re.sub(r"[^a-z0-9' ]", " ", text)
    words = [word.strip("'") for word in text.split()]
    words = [word for word in words if word and word not in FILLERS]
    # "one hundred and twenty five" and "125" (spelled "one hundred twenty five") match.
    numbers = set(ONES) | set(TENS) | {"hundred", "thousand", "million", "billion"}
    return [word for i, word in enumerate(words)
            if not (word == "and" and 0 < i < len(words) - 1 and words[i - 1] in {"hundred", "thousand", "million", "billion"}
                    and words[i + 1] in numbers)]
