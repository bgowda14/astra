"""A second, better listen to what was said.

The phone turns speech into words by itself, which is quick but gets unusual
names wrong ("Fado" became "Fato", "Linux build" became "Lennox bill"). It also
sends a short recording, so the laptop can recognise the voice. With
ASTRA_HEARING_MODEL set, that recording goes to OpenAI as well, together with
the names to listen for, and its words replace the phone's.

It is off unless that is set, because the recording then leaves the house.
Anything that goes wrong, or takes too long, leaves the phone's words as they were.
"""

import asyncio
import io
import logging
import re
import time
import wave

from . import config

log = logging.getLogger("astra.hearing")

WAIT_S = 2.5            # longer than this and the phone's words will do
SHORTEST_S = 0.4
LONGEST_S = 7.8         # the phone sends at most 8 s, so a full clip may have lost its beginning
_WAKE = re.compile(r"^(?:(?:hey|ok|okay|hi)[\s,]+)?(?:astra|astro|estra|esther)\b[\s,.!?]*", re.I)
_client = None


def on() -> bool:
    return bool(config.HEARING_MODEL and config.OPENAI_API_KEY)


def length_s(wav: bytes) -> float:
    try:
        with wave.open(io.BytesIO(wav)) as w:
            return w.getnframes() / w.getframerate()
    except (wave.Error, EOFError, ZeroDivisionError):
        return 0.0


def _get_client():
    global _client
    if _client is None:
        import openai
        _client = openai.AsyncOpenAI(api_key=config.OPENAI_API_KEY, timeout=WAIT_S, max_retries=0)
    return _client


def keywords(names: list[str]) -> list[str]:
    """One term per line and no angle brackets, or OpenAI refuses the whole request."""
    clean = (" ".join(re.sub(r"[<>]", " ", n).split()) for n in names)
    return list(dict.fromkeys(n for n in clean if n))[:100]


async def _transcribe(wav: bytes, names: list[str]) -> str:
    done = await _get_client().audio.transcriptions.create(
        model=config.HEARING_MODEL, file=("said.wav", wav, "audio/wav"),
        prompt="A short spoken request to Astra, a home voice assistant.",
        extra_body={"keywords": keywords(names), "languages": ["en"]})
    return str(done.text or "").strip()


async def better(phone: str, wav: bytes, names: list[str]) -> str:
    """What was said: OpenAI's version if it is on, in time and believable, else the phone's."""
    seconds = length_s(wav) if wav else 0.0
    if not on() or not SHORTEST_S <= seconds <= LONGEST_S:
        return phone
    started = time.monotonic()
    try:
        heard = await asyncio.wait_for(_transcribe(wav, names), WAIT_S)
    except Exception as e:   # the phone's words are always good enough to go on with
        log.warning("second listen failed: %s", type(e).__name__)
        return phone
    heard = _WAKE.sub("", heard, count=1).strip()
    log.info("second listen: %.1fs of sound in %.2fs, %s", seconds, time.monotonic() - started,
             "same" if heard.lower().strip(".?! ") == phone.lower().strip(".?! ") else "changed")
    # Nothing, or far more than was said: it heard the room, or made something up.
    if not heard or len(heard.split()) > 2 * len(phone.split()) + 6:
        return phone
    return heard
