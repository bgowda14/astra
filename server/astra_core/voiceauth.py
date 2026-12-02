"""Passphrases: proof of who's speaking when the voice alone isn't sure.

    ~/astra-data/passphrases.json      {"sir": {"salt", "hash", "set"}, "ma'am": {...}}  (chmod 600)

Set on the laptop, typed into a hidden prompt (never said out loud to set it):
    ~/astra/server/deploy/set-passphrase.sh sir        (or: ma'am)

Only a scrambled form (scrypt) is stored, so the file doesn't reveal the
phrases. What's said is compared word by word after tidying ("my passphrase is
mango river seven blue" and "Mango river 7 blue" both count). A passphrase is
never sent to an AI, never saved in the conversation log or the vault: main.py
checks it before anything else sees the words.
"""

from __future__ import annotations

import getpass
import hashlib
import hmac
import json
import os
import re
import secrets
import sys
from datetime import datetime

from . import config

TITLES = ("sir", "ma'am")
MIN_WORDS = 3
_LEAD = re.compile(r"^(?:(?:ok|okay|so|um|uh|astra|hey|yes|yeah)\s+)*(?:(?:my|the|our)\s+)?"
                   r"(?:pass\s*phrase|password|passcode|pass\s*word)\s*(?:is|it's|its)?\s*", re.I)
_DIGITS = {"0": "zero", "1": "one", "2": "two", "3": "three", "4": "four", "5": "five", "6": "six",
           "7": "seven", "8": "eight", "9": "nine"}


def _store():
    return config.DATA_DIR / "passphrases.json"


def normalize(text: str) -> str:
    """'My passphrase is Mango river, 7 blue.' -> 'mango river seven blue'."""
    text = _LEAD.sub("", text.strip())
    text = re.sub(r"^(?:it's|it is|its)\s+", "", text, flags=re.I)
    text = re.sub(r"\d", lambda m: f" {_DIGITS[m.group()]} ", text.lower())
    return " ".join(re.findall(r"[a-z]+", text))


def said_outright(text: str) -> bool:
    """'My passphrase is …' (with some words after it), unprompted."""
    m = _LEAD.match(text.strip())
    return bool(m and m.group(0).strip() and len(text[m.end():].split()) >= 1 and re.search(
        r"pass\s*phrase|password|passcode|pass\s*word", m.group(0), re.I))


def _hash(phrase: str, salt: bytes) -> str:
    return hashlib.scrypt(phrase.encode(), salt=salt, n=2 ** 14, r=8, p=1, dklen=32).hex()


def _load() -> dict:
    try:
        return json.loads(_store().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def is_set(title: str | None = None) -> bool:
    data = _load()
    return bool(data.get(title)) if title else bool(data)


def set_phrase(title: str, phrase: str) -> None:
    if title not in TITLES:
        raise ValueError(f"title must be one of {TITLES}")
    clean = normalize(phrase)
    if len(clean.split()) < MIN_WORDS:
        raise ValueError(f"use at least {MIN_WORDS} words")
    for other, entry in _load().items():
        if other != title and hmac.compare_digest(_hash(clean, bytes.fromhex(entry["salt"])), entry["hash"]):
            raise ValueError("that's the other person's passphrase; pick a different one")
    salt = secrets.token_bytes(16)
    data = _load()
    data[title] = {"salt": salt.hex(), "hash": _hash(clean, salt),
                   "set": datetime.now().astimezone().isoformat(timespec="seconds")}
    path = _store()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f)
    tmp.replace(path)


def match(said: str, only: str | None = None) -> str | None:
    """Whose passphrase this is (or None). `only` limits it to one person."""
    clean = normalize(said)
    if not clean:
        return None
    for title, entry in _load().items():
        if only and title != only:
            continue
        if hmac.compare_digest(_hash(clean, bytes.fromhex(entry["salt"])), entry["hash"]):
            return title
    return None


def _main(argv: list[str]) -> int:
    names = {"sir": "sir", "bharath": "sir", "owner": "sir",
             "ma'am": "ma'am", "maam": "ma'am", "mam": "ma'am", "partner": "ma'am"}
    if len(argv) != 3 or argv[1] != "set" or argv[2].lower() not in names:
        print("Usage: python -m astra_core.voiceauth set sir|ma'am")
        return 2
    title = names[argv[2].lower()]
    print(f"Passphrase for {title}: {MIN_WORDS}-5 ordinary words the phone hears easily, e.g. "
          "'mango river seven blue'. Avoid names. Nothing shows while you type.")
    first = getpass.getpass("Passphrase: ")
    if getpass.getpass("Again: ") != first:
        print("They didn't match; nothing changed.")
        return 1
    try:
        set_phrase(title, first)
    except ValueError as e:
        print(f"Not saved: {e}.")
        return 1
    print(f"Saved for {title}. Astra will ask for it when it isn't sure who's speaking.")
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv))
