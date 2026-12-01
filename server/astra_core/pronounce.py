"""Making sure every word gets spoken.

The Kokoro voice looks each word up in a pronunciation dictionary and
silently skips any word it doesn't know: names ("Astra"), tech
words ("FastAPI", "n8n") and digits ("1:45"). Before speaking we therefore

  1. turn numbers, times and symbols into words ("1:45 AM" -> "one forty-five AM"),
  2. make sure every remaining word has a pronunciation: hand-set ones (the
     household's own are in pronunciations.json in Astra's data folder), and espeak-ng (an open-source speech engine) for
     anything else, saved in Astra's own dictionary file so each new word is
     worked out once.
"""

import json
import logging
import re
import threading
from pathlib import Path

from . import config

log = logging.getLogger("astra.pronounce")



def _household() -> dict[str, str]:
    """{"name": "its sounds"} from pronunciations.json in Astra's data folder."""
    try:
        saved = json.loads((config.DATA_DIR / "pronunciations.json").read_text(encoding="utf-8"))
        return {str(word).lower(): str(sounds) for word, sounds in saved.items()}
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, AttributeError) as e:
        log.warning("couldn't read pronunciations.json (%s)", type(e).__name__)
        return {}


# Hand-set pronunciations (Kokoro's sound symbols, space-separated).
NAMES = {
    "astra": "ˈ æ s t ɹ ə",
    "bengaluru": "b ˈ ɛ ŋ ɡ ə l ˌ u ɹ u",
    "kannada": "k ˈ ɑ n ə d ə",
} | _household()

# espeak's IPA -> Kokoro's symbols (diphthongs are single letters in Kokoro).
_IPA_MAP = [("eɪ", "A"), ("aɪ", "I"), ("oʊ", "O"), ("aʊ", "W"), ("ɔɪ", "Y"),
            ("dʒ", "ʤ"), ("tʃ", "ʧ"), ("ɝ", "ɜɹ"), ("ɐ", "ə"), ("r", "ɹ"),
            ("g", "ɡ"), ("ː", "")]

_WORD = re.compile(r"[a-z][a-z']*")


def words_in(text: str) -> list[str]:
    return [w.strip("'") for w in _WORD.findall(text.lower()) if w.strip("'")]


# --- numbers and symbols -------------------------------------------------------

def _num(n: str, ordinal: bool = False) -> str:
    from num2words import num2words
    try:
        value = float(n.replace(",", "")) if "." in n else int(n.replace(",", ""))
        return num2words(value, to="ordinal" if ordinal else "cardinal")
    except (ValueError, OverflowError):
        return n


def _time(m: re.Match) -> str:
    hour, minute, ampm = int(m.group(1)), int(m.group(2)), (m.group(3) or "")
    h = _num(str(hour))
    if minute == 0:
        spoken = f"{h} o'clock" if not ampm else h
    elif minute < 10:
        spoken = f"{h} oh {_num(str(minute))}"
    else:
        spoken = f"{h} {_num(str(minute))}"
    end = "." if ampm.endswith(".") else ""   # "1:45 AM." keeps its full stop
    return f"{spoken} {ampm.upper().replace('.', '')}".strip() + end


def normalize(text: str) -> str:
    """Spell out what a voice would otherwise skip."""
    t = text
    t = re.sub(r"\b(\d{1,2}):(\d{2})\s*([AaPp]\.?[Mm]\.?)?", _time, t)
    t = re.sub(r"\$(\d[\d,]*(?:\.\d+)?)", lambda m: f"{_num(m.group(1))} dollars", t)
    t = re.sub(r"(\d[\d,]*(?:\.\d+)?)\s?%", lambda m: f"{_num(m.group(1))} percent", t)
    t = re.sub(r"\b(\d+)(st|nd|rd|th)\b", lambda m: _num(m.group(1), ordinal=True), t)
    t = re.sub(r"\b(\d{4})s\b", lambda m: _num(m.group(1)) + "s", t)
    t = re.sub(r"\d[\d,]*(?:\.\d+)?", lambda m: _num(m.group(0)), t)
    t = t.replace("&", " and ").replace("°F", " degrees").replace("°", " degrees").replace("+", " plus ")
    # "forty-five", "real-time": speak the parts.
    t = re.sub(r"(?<=[A-Za-z])-(?=[A-Za-z])", " ", t)
    return re.sub(r"\s{2,}", " ", t).strip()


# --- the dictionary --------------------------------------------------------------

class Lexicon:
    """Kokoro's own dictionary plus Astra's additions (a file next to it)."""

    def __init__(self, main: Path, custom: Path, tokens: Path) -> None:
        self.main, self.custom = main, custom
        self.valid = {line.split(" ")[0] for line in tokens.read_text(encoding="utf-8").splitlines() if line}
        self.known: set[str] = set()
        for path in (main, custom):
            if path.exists():
                with open(path, encoding="utf-8") as f:
                    self.known.update(line.split(" ", 1)[0] for line in f if line.strip())
        self._espeak = None
        self._lock = threading.Lock()

    @property
    def files(self) -> str:
        """For sherpa-onnx: ours first, then Kokoro's."""
        self.custom.touch(exist_ok=True)
        return f"{self.custom},{self.main}"

    def unknown(self, text: str) -> list[str]:
        return sorted({w for w in words_in(text) if w not in self.known})

    def learn(self, words: list[str]) -> list[str]:
        """Adds pronunciations for new words. Returns the ones added."""
        added = []
        with self._lock, open(self.custom, "a", encoding="utf-8") as f:
            for word in words:
                if word in self.known:
                    continue
                tokens = self._pronounce(word)
                if tokens:
                    f.write(f"{word} {tokens}\n")
                    self.known.add(word)
                    added.append(word)
        if added:
            log.info("learned to say: %s", ", ".join(added))
        return added

    def learn_many(self, words: list[str], batch: int = 2000) -> int:
        """Bulk version of learn() for big word lists: asks espeak for
        pronunciations in batches. Returns how many words were added."""
        todo = sorted({w for w in words if w not in self.known and _WORD.fullmatch(w)})
        added = 0
        self._ipa("warm")   # load espeak
        with self._lock, open(self.custom, "a", encoding="utf-8") as f:
            for i in range(0, len(todo), batch):
                chunk = todo[i:i + batch]
                try:
                    ipas = self._espeak.phonemize(chunk)
                except Exception as e:
                    log.warning("bulk pronunciation batch failed: %s", e)
                    continue
                for word, ipa in zip(chunk, ipas):
                    base = word[:-2] if word.endswith("'s") else word
                    if base in NAMES:
                        tokens = self._pronounce(word)
                    else:
                        for a, b in _IPA_MAP:
                            ipa = ipa.replace(a, b)
                        tokens = " ".join(c for c in ipa if c in self.valid and not c.isspace()) or None
                    if tokens:
                        f.write(f"{word} {tokens}\n")
                        self.known.add(word)
                        added += 1
        log.info("learned %d words in bulk", added)
        return added

    def _pronounce(self, word: str) -> str | None:
        base, possessive = (word[:-2], True) if word.endswith("'s") else (word, False)
        if base in NAMES:
            tokens = NAMES[base].split()
            if possessive:
                tokens.append("s" if tokens[-1] in ("p", "t", "k", "f", "θ") else "z")
            return " ".join(tokens)
        ipa = self._ipa(word)
        if not ipa:
            return None
        for a, b in _IPA_MAP:
            ipa = ipa.replace(a, b)
        tokens = [c for c in ipa if c in self.valid and not c.isspace()]
        return " ".join(tokens) or None

    def _ipa(self, word: str) -> str:
        try:
            if self._espeak is None:
                import os

                import espeakng_loader
                from phonemizer.backend import EspeakBackend
                from phonemizer.backend.espeak.wrapper import EspeakWrapper
                EspeakWrapper.set_library(espeakng_loader.get_library_path())
                os.environ["ESPEAK_DATA_PATH"] = espeakng_loader.get_data_path()
                self._espeak = EspeakBackend("en-us", preserve_punctuation=False, with_stress=True)
            return self._espeak.phonemize([word])[0].strip()
        except Exception as e:  # espeak missing or failed: the word just won't be spoken
            log.warning("couldn't work out how to say %r: %s", word, e)
            return ""


def main() -> None:
    """One-off: teach Astra's voice every word in the given word lists.
    Usage: python -m astra_core.pronounce /usr/share/dict/american-english ..."""
    import sys

    d = config.TTS_MODEL_DIR
    lex = Lexicon(d / "lexicon-us-en.txt", config.MODELS_DIR / "astra-lexicon.txt", d / "tokens.txt")
    words: list[str] = []
    for path in sys.argv[1:]:
        with open(path, encoding="utf-8", errors="ignore") as f:
            words += [w.strip().lower() for w in f if w.strip()]
    print(f"{len(set(words))} words read, {len(lex.known)} already known")
    print(f"added {lex.learn_many(words)} new pronunciations to {lex.custom}")


if __name__ == "__main__":
    main()
