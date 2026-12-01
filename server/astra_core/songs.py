"""Tamil and Kannada song names.

An English speech recognizer writes these names the way they sound to it
("Khuda Mele Khuda Ve Chi" for Koodamela Koodavechi). Two things help:

* the phones are given the names, so the recognizer expects them, and
* whatever still comes out wrong is compared by sound with the same list.

The list is songs.txt next to this file, plus songs.txt in Astra's data folder
for names added at home. Everything here runs on the server.
"""

from __future__ import annotations

import logging
import re
from difflib import SequenceMatcher
from functools import lru_cache
from pathlib import Path

from . import config

log = logging.getLogger("astra.songs")

BUILT_IN = Path(__file__).with_name("songs.txt")
# How alike two names must sound before one is taken to mean the other.
SAME_NAME = 0.8
# Shorter than this, too many different names sound alike.
MIN_KEY = 6
# Said around a name, never part of it.
_FILLER = re.compile(r"\b(play|put|on|the|a|song|songs|video|music|from|movie|film|tamil|kannada|please|"
                     r"youtube|tv|television|my|can|you|me|some)\b")
# Spellings that stand for much the same sound in Tamil and Kannada names
# written in English letters. Applied in this order.
_SOUNDS = (("zh", "l"), ("ph", "p"), ("th", "t"), ("dh", "d"), ("kh", "k"), ("gh", "g"), ("bh", "b"),
           ("jh", "j"), ("sh", "s"), ("ch", "s"), ("w", "v"), ("q", "k"), ("x", "ks"), ("c", "k"),
           ("ee", "i"), ("oo", "u"), ("ou", "u"), ("aa", "a"), ("ae", "e"), ("ai", "e"), ("ay", "e"),
           ("ei", "e"), ("ey", "e"), ("y", "i"), ("g", "k"), ("d", "t"), ("b", "p"), ("j", "s"), ("h", ""))


def sound(text: str) -> str:
    """A name reduced to roughly how it sounds, spaces and all gone."""
    key = re.sub(r"[^a-z]", "", text.lower())
    for spelled, said in _SOUNDS:
        key = key.replace(spelled, said)
    return re.sub(r"(.)\1+", r"\1", key)


def _bones(key: str) -> str:
    """The consonants only: vowels are what a recognizer gets wrong most."""
    return re.sub(r"[aeiou]", "", key)


def likeness(a: str, b: str) -> float:
    """0-1: how alike two sound keys are."""
    if not a or not b:
        return 0.0
    whole = SequenceMatcher(None, a, b, autojunk=False).ratio()
    bones = SequenceMatcher(None, _bones(a), _bones(b), autojunk=False).ratio()
    return (whole + bones) / 2


def found_in(asked: str, text: str) -> float:
    """0-1: how much of what was asked for can be heard somewhere in `text`.
    Only runs of three sounds or more count."""
    asked, text = sound(_FILLER.sub(" ", asked.lower())), sound(text)
    if not asked:
        return 0.0
    blocks = SequenceMatcher(None, asked, text, autojunk=False).get_matching_blocks()
    return sum(b.size for b in blocks if b.size >= 3) / len(asked)


def _read(path: Path) -> list[str]:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return []
    except (OSError, UnicodeDecodeError) as e:
        log.warning("couldn't read %s (%s)", path.name, type(e).__name__)
        return []
    return [line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")]


def _lines() -> list[str]:
    # Names added at home come first, so they win over the built-in ones.
    return _read(config.DATA_DIR / "songs.txt") + _read(BUILT_IN)


def catalog() -> list[tuple[str, str]]:
    """(title, extra search words) for every song."""
    songs = []
    for line in _lines():
        if line[0] in "@=":
            continue
        title, _, extra = line.partition("|")
        if title.strip():
            songs.append((title.strip(), extra.strip()))
    return songs


def phrases() -> list[str]:
    """What a phone's recognizer should expect: song titles first, then people
    and films, then everyday words."""
    lines = _lines()
    titles = [title for title, _ in catalog()]
    names = [line[1:].strip() for line in lines if line[0] == "@"]
    words = [line[1:].strip() for line in lines if line[0] == "="]
    return list(dict.fromkeys(p for p in titles + names + words if p))


def _people() -> list[str]:
    return [line[1:].strip() for line in _lines() if line.startswith("@")]


@lru_cache(maxsize=4096)
def _title_sound(title: str) -> str:
    return sound(title)


def correct(query: str) -> str:
    """The query with a misheard song name put right ("Ranjit Tame" →
    "Ranjithame Varisu"). Anything not close to a known name comes back as is."""
    heard = sound(_FILLER.sub(" ", query.lower()))
    if len(heard) < MIN_KEY:
        return query
    best, score = None, 0.0
    for title, extra in catalog():
        key = _title_sound(title)
        if len(key) < MIN_KEY:
            continue
        alike = likeness(heard, key)
        if extra:   # "Aeroplane Paal Dabba": the film or singer was said too
            alike = max(alike, likeness(heard, key + _title_sound(extra)))
        if alike > score:
            best, score = (title, extra), alike
    if best is None or score < SAME_NAME:
        return query
    # "Rajkumar songs" asks for the singer, not for a song that sounds like him.
    if any(likeness(heard, _title_sound(name)) >= score for name in _people()):
        return query
    return " ".join(part for part in best if part)
