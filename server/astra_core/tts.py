"""Astra's voice: Kokoro neural text-to-speech, running on this server's CPU.

Short replies are synthesized together. Longer replies can be streamed
in groups of complete sentences. Short, common phrases are cached.
"""

import asyncio
import io
import logging
import re
import threading
import wave
from collections import OrderedDict
from pathlib import Path

import numpy as np

from . import config
from .pronounce import NAMES, Lexicon, normalize

log = logging.getLogger("astra.tts")

CACHE_MAX_ITEMS = 300
CACHE_MAX_CHARS = 90


class Voice:
    def __init__(self, model_dir: Path | None = None, speaker: int | None = None,
                 threads: int | None = None, speed: float | None = None) -> None:
        self.model_dir = Path(model_dir or config.TTS_MODEL_DIR)
        self.speaker = config.TTS_VOICE if speaker is None else speaker
        self.threads = threads or config.TTS_THREADS
        self.speed = speed or config.TTS_SPEED
        self._tts = None
        self._lock = threading.Lock()
        self._cache: OrderedDict[str, bytes] = OrderedDict()
        self.lexicon: Lexicon | None = None

    @property
    def ready(self) -> bool:
        return self._tts is not None

    def _build(self):
        import sherpa_onnx
        d = self.model_dir
        cfg = sherpa_onnx.OfflineTtsConfig(model=sherpa_onnx.OfflineTtsModelConfig(
            kokoro=sherpa_onnx.OfflineTtsKokoroModelConfig(
                model=str(d / "model.onnx"), voices=str(d / "voices.bin"), tokens=str(d / "tokens.txt"),
                data_dir=str(d / "espeak-ng-data"), lexicon=self.lexicon.files),
            num_threads=self.threads))
        tts = sherpa_onnx.OfflineTts(cfg)
        tts.generate("Ready.", sid=self.speaker, speed=self.speed)  # warm up
        return tts

    def load(self, preload_text: str = "") -> None:
        if not (self.model_dir / "model.onnx").exists():
            log.warning("voice model missing at %s; phones will use their own voice", self.model_dir)
            return
        d = self.model_dir
        self.lexicon = Lexicon(d / "lexicon-us-en.txt", config.MODELS_DIR / "astra-lexicon.txt", d / "tokens.txt")
        # Learn the household's names and words up front, so the first reply
        # that mentions them doesn't wait for a dictionary update.
        self.lexicon.learn(self.lexicon.unknown(" ".join(NAMES) + " " + normalize(preload_text)))
        self._tts = self._build()
        log.info("voice ready (Kokoro speaker %d, %d threads)", self.speaker, self.threads)
        for phrase in ("Right away, sir.", "Right away, ma'am.", "Of course, sir.", "Of course, ma'am."):
            self.synthesize(phrase)

    def synthesize(self, text: str) -> bytes | None:
        """WAV bytes for `text` (blocking). None if the voice isn't loaded."""
        key = text.strip()
        if not key or not self.ready:
            return None
        if key in self._cache:
            self._cache.move_to_end(key)
            return self._cache[key]
        spoken = normalize(key)
        with self._lock:
            # A word the voice doesn't know would be silently skipped: teach
            # it first (reloading the voice takes a couple of seconds, once
            # per new word).
            if self.lexicon and self.lexicon.learn(self.lexicon.unknown(spoken)):
                self._tts = self._build()
            audio = self._tts.generate(spoken, sid=self.speaker, speed=self.speed)
        wav = to_wav(np.asarray(audio.samples, dtype=np.float32), audio.sample_rate)
        if len(key) <= CACHE_MAX_CHARS:
            self._cache[key] = wav
            while len(self._cache) > CACHE_MAX_ITEMS:
                self._cache.popitem(last=False)
        return wav

    async def speak(self, text: str) -> bytes | None:
        return await asyncio.to_thread(self.synthesize, text)


def to_wav(samples: np.ndarray, rate: int) -> bytes:
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype("<i2")
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm.tobytes())
    return buf.getvalue()


_SENTENCE_END = re.compile(r"(?<=[.!?])\s+")


def split_sentences(text: str, final: bool = False) -> tuple[list[str], str]:
    """Splits finished sentences off streaming text.
    "Hi there. How ar" -> (["Hi there."], "How ar"). With final=True the
    remainder is returned as a sentence too."""
    parts = _SENTENCE_END.split(text)
    done, rest = parts[:-1], parts[-1]
    if final and rest.strip():
        done, rest = [*done, rest], ""
    out = []
    for s in done:
        s = clean_for_speech(s)
        if s:
            out.append(s)
    return out, rest


def clean_for_speech(text: str) -> str:
    return re.sub(r"[*#_`>]", "", text).strip()


def with_title(text: str, title: str | None) -> str:
    """'The lights are off.' + 'sir' -> 'The lights are off, sir.'"""
    text = text.strip()
    if not title or title in text.lower():
        return text
    end = text[-1] if text and text[-1] in ".!?" else "."
    return f"{text.rstrip('.!?')}, {title}{end}"
