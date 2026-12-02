"""Who is speaking: voiceprints and speaker recognition, all on this server.

Each enrolled person has a voiceprint: the average of a few speaker
embeddings (a 256-number fingerprint of how a voice sounds, not a recording).
For each command, the phone sends a few seconds of audio; we compute its
embedding and pick the closest voiceprint above a confidence threshold.

Voiceprints are stored by title ("sir", "ma'am"), so no names are needed.
"""

import json
import logging
import threading
from datetime import datetime
from pathlib import Path

import numpy as np

from . import config, voiceauth

log = logging.getLogger("astra.speakers")

SAMPLE_RATE = 16000
MIN_SECONDS = 1.0        # shorter clips aren't reliable enough to judge
TITLES = ("sir", "ma'am")


def pcm16_to_float(pcm: bytes) -> np.ndarray:
    return np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0


class SpeakerID:
    def __init__(self, model_path: Path | None = None, store: Path | None = None,
                 threshold: float | None = None) -> None:
        self.model_path = Path(model_path or config.SPEAKER_MODEL)
        self.store = Path(store or config.VOICES_DIR / "voiceprints.json")
        self.threshold = threshold if threshold is not None else config.SPEAKER_THRESHOLD
        self.prints: dict[str, np.ndarray] = {}
        self._extractor = None
        self._lock = threading.Lock()
        self._load_prints()

    # --- model -----------------------------------------------------------

    @property
    def ready(self) -> bool:
        return self._extractor is not None

    def load(self) -> None:
        if not self.model_path.exists():
            log.warning("speaker model missing at %s; speaker recognition off", self.model_path)
            return
        import sherpa_onnx
        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(self.model_path), num_threads=2)
        self._extractor = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
        log.info("speaker recognition ready (%d voiceprints: %s)", len(self.prints), ", ".join(self.prints) or "none")

    def embed(self, pcm16: bytes, rate: int = SAMPLE_RATE) -> np.ndarray | None:
        """Voice fingerprint of a clip, or None if it's too short or the model is off."""
        if not self.ready or not pcm16:
            return None
        samples = pcm16_to_float(pcm16)
        if len(samples) < MIN_SECONDS * rate:
            return None
        with self._lock:
            stream = self._extractor.create_stream()
            stream.accept_waveform(rate, samples)
            stream.input_finished()
            if not self._extractor.is_ready(stream):
                return None
            vector = np.array(self._extractor.compute(stream), dtype=np.float32)
        return _unit(vector)

    # --- voiceprints -------------------------------------------------------

    @property
    def enrolled(self) -> list[str]:
        return list(self.prints)

    def identify(self, embedding: np.ndarray | None) -> tuple[str | None, float]:
        """(title, score) of the best match, or (None, score) if nobody is
        close enough."""
        if embedding is None or not self.prints:
            return None, 0.0
        scores = {title: float(np.dot(embedding, vp)) for title, vp in self.prints.items()}
        title, score = max(scores.items(), key=lambda kv: kv[1])
        log.info("speaker scores: %s", ", ".join(f"{t}={s:.2f}" for t, s in scores.items()))
        return (title if score >= self.threshold else None), score

    def best(self, embedding: np.ndarray | None) -> tuple[str | None, float]:
        """The closest voiceprint and its score, however low."""
        if embedding is None or not self.prints:
            return None, 0.0
        self.identify(embedding)   # logs the scores
        scores = {title: float(np.dot(embedding, vp)) for title, vp in self.prints.items()}
        return max(scores.items(), key=lambda kv: kv[1])

    def enroll(self, title: str, embeddings: list[np.ndarray]) -> None:
        if title not in TITLES:
            raise ValueError(f"unknown title {title!r}")
        self.prints[title] = _unit(np.mean(embeddings, axis=0))
        self._save_prints(samples={title: len(embeddings)})
        log.info("enrolled voiceprint for %s from %d samples", title, len(embeddings))

    def forget(self, title: str) -> bool:
        if self.prints.pop(title, None) is None:
            return False
        self._save_prints()
        return True

    def _load_prints(self) -> None:
        try:
            data = json.loads(self.store.read_text())
        except (OSError, ValueError):
            return
        self.prints = {t: _unit(np.array(v["voiceprint"], dtype=np.float32)) for t, v in data.items()}

    def _save_prints(self, samples: dict[str, int] | None = None) -> None:
        self.store.parent.mkdir(parents=True, exist_ok=True)
        try:
            old = json.loads(self.store.read_text())
        except (OSError, ValueError):
            old = {}
        data = {}
        for title, vp in self.prints.items():
            entry = old.get(title, {})
            if samples and title in samples:
                entry = {"samples": samples[title], "enrolled": datetime.now().astimezone().isoformat(timespec="seconds")}
            data[title] = {**entry, "voiceprint": [round(float(x), 6) for x in vp]}
        tmp = self.store.with_suffix(".tmp")
        tmp.write_text(json.dumps(data))
        tmp.replace(self.store)


def _unit(v: np.ndarray) -> np.ndarray:
    n = float(np.linalg.norm(v))
    return v / n if n > 0 else v


# --- enrollment conversation ---------------------------------------------

PHRASES = [   # ten, in different sounds and rhythms: more of a voice gives a steadier voiceprint
    "The quick brown fox jumps over the lazy dog.",
    "I'd like a cup of coffee and a quiet morning.",
    "The cats are asleep on the warm windowsill.",
    "Every voice is a little different, and that's the point.",
    "Tomorrow will be a good day, with sunshine in the afternoon.",
    "Please turn the lights down and play something calm.",
    "Seven green bottles stood on the kitchen shelf.",
    "What time is my first meeting on Thursday?",
    "We walked along the river until the sun went down.",
    "Remind me to call home before dinner tonight.",
]
_LEARN = ("learn my voice", "remember my voice", "recognise my voice", "recognize my voice",
          "know my voice", "enroll my voice", "enrol my voice", "register my voice", "save my voice")
_SIR = ("sir",)
_MAAM = ("ma'am", "maam", "mam", "madam", "ma am")


def wants_enrollment(text: str) -> bool:
    t = text.lower()
    return any(p in t for p in _LEARN)


def pick_title(text: str) -> str | None:
    words = text.lower().replace(",", " ").replace(".", " ").replace("?", " ").split()
    joined = " ".join(words)
    if any(m in joined for m in _MAAM) or config.PARTNER_NAME.lower() in words:
        return "ma'am"
    if any(w in _SIR for w in words) or {config.OWNER_NAME.lower(), *config.OWNER_ALIASES} & set(words):
        return "sir"
    return None


class Enrollment:
    """A short spoken back-and-forth that learns one person's voice."""

    MAX_TITLE_TRIES = 2

    def __init__(self) -> None:
        self.title: str | None = None
        self.samples: list[np.ndarray] = []
        self.title_tries = 0
        self.done = False
        self.checking = False          # waiting for the passphrase to replace a voiceprint
        self.wrong_passphrase = False

    def start(self) -> str:
        return f"Of course. Is this {config.OWNER_NAME}, or {config.PARTNER_NAME}?"

    def next(self, text: str, embedding: np.ndarray | None, speakers: SpeakerID) -> str:
        """Takes what was just said; returns what Astra says next."""
        if self.title is None:
            self.title = pick_title(text)
            if self.title is None:
                self.title_tries += 1
                if self.title_tries >= self.MAX_TITLE_TRIES:
                    self.done = True
                    return "Let's try that another time. Just say, learn my voice, when you're ready."
                return f"Sorry, was that {config.OWNER_NAME}, or {config.PARTNER_NAME}?"
            name = config.OWNER_NAME if self.title == "sir" else config.PARTNER_NAME
            if self.title in speakers.enrolled:
                # Replacing someone's voiceprint needs their passphrase: otherwise anyone
                # could say "I'm Bharath", read the sentences and become him.
                if not voiceauth.is_set(self.title):
                    self.done = True
                    return (f"{name}'s voice is already saved. To protect it, set {name}'s passphrase on the "
                            "laptop first, then ask me again.")
                self.checking = True
                return f"{name}'s voice is already saved. To replace it, what's {name}'s passphrase?"
            return self._begin(name)

        if self.checking:
            self.checking = False
            if not voiceauth.match(text, only=self.title):
                self.done, self.wrong_passphrase = True, True
                return "That's not right, so I've left the saved voice as it is."
            return self._begin(config.OWNER_NAME if self.title == "sir" else config.PARTNER_NAME)

        if embedding is None:
            return f"I didn't quite catch that. Once more, please: {PHRASES[len(self.samples)]}"
        self.samples.append(embedding)
        if len(self.samples) < len(PHRASES):
            return f"Thank you. Next: {PHRASES[len(self.samples)]}"

        speakers.enroll(self.title, self.samples)
        self.done = True
        return "Perfect, thanks. I'll recognise your voice from now on."

    @staticmethod
    def _begin(name: str) -> str:
        return (f"Great, hi {name}. Read these {len(PHRASES)} short sentences after me. "
                f"First one: {PHRASES[0]}")
