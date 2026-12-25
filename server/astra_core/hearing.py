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

WAIT_S = 2.5            # longer than this and the phone's words will do (plus a little for a long request)
SHORTEST_S = 0.4
LONGEST_S = 28.0
CUT_S = 8.0             # apps that keep only the last 8 s send exactly this much of anything longer
RATE = 16000            # the phone sends bare 16 kHz, 16-bit, mono samples, with no WAV header
_WAKE = re.compile(r"^(?:(?:hey|ok|okay|hi)[\s,]+)?(?:astra|astro|estra|esther)\b[\s,.!?]*", re.I)
_client = None


def on() -> bool:
    return bool(config.HEARING_MODEL and config.OPENAI_API_KEY)


def length_s(pcm: bytes) -> float:
    return len(pcm) / 2 / RATE


def to_wav(pcm: bytes) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(pcm[:len(pcm) // 2 * 2])
    return buf.getvalue()


def _get_client():
    global _client
    if _client is None:
        import httpx
        import openai
        # Kept open between requests: connecting again takes longer than listening does.
        _client = openai.AsyncOpenAI(
            api_key=config.OPENAI_API_KEY, timeout=WAIT_S + 2, max_retries=0,
            http_client=openai.DefaultAsyncHttpxClient(limits=httpx.Limits(keepalive_expiry=120)))
    return _client


async def warm() -> None:
    """Connects to OpenAI while you're still speaking, so the first request isn't slow. Free."""
    if on():
        try:
            await _get_client().models.retrieve(config.HEARING_MODEL)
        except Exception as e:
            log.info("couldn't connect ahead: %s", type(e).__name__)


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


async def better(phone: str, pcm: bytes, names: list[str]) -> str:
    """What was said: OpenAI's version if it is on, in time and believable, else the phone's.
    `pcm` is the recording just as the phone sends it."""
    if not on():
        return phone
    seconds = length_s(pcm)
    if not SHORTEST_S <= seconds <= LONGEST_S or seconds == CUT_S:
        log.info("second listen: skipped, %.1fs of sound", seconds)
        return phone
    started = time.monotonic()
    try:
        heard = await asyncio.wait_for(_transcribe(to_wav(pcm), names), WAIT_S + seconds / 20)
    except Exception as e:   # the phone's words are always good enough to go on with
        log.warning("second listen failed: %s", type(e).__name__)
        return phone
    heard = _WAKE.sub("", heard, count=1).strip()
    log.info("second listen: %.1fs of sound in %.2fs, %s", seconds, time.monotonic() - started,
             "same" if heard.lower().strip(".?! ") == phone.lower().strip(".?! ") else "changed")
    # Nothing, or far more than was said: it heard the room, or made something up.
    # Far less: part of the recording is missing.
    said, now = len(phone.split()), len(heard.split())
    if not heard or now > 2 * said + 6 or now < said / 2:
        return phone
    return heard
