"""Astra's main voice: OpenAI text-to-speech (gpt-4o-mini-tts, voice "Marin"),
streamed to the phone as it's made.

OpenAI starts sending audio within about a second, so instead of waiting
for the whole reply to be spoken we forward it in small WAV pieces: a short
first piece so the phone can start playing right away, then about a second
at a time. The phone plays them back to back, so it sounds continuous.

The local Kokoro voice (tts.py) is the backup when this isn't configured or
fails, and is still used for instant cached phrases.
"""

import io
import logging
import wave
from collections.abc import AsyncIterator

from . import config

log = logging.getLogger("astra.cloud_voice")

RATE = 24000                      # OpenAI "pcm" output: 24 kHz, 16-bit, mono
FIRST_PIECE_BYTES = RATE * 2 * 3 // 10   # 0.3 s: start playing as soon as possible
PIECE_BYTES = RATE * 2           # then 1 s pieces


def pcm_to_wav(pcm: bytes) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(pcm)
    return buf.getvalue()


class CloudVoiceError(Exception):
    pass


class CloudVoice:
    def __init__(self) -> None:
        self._client = None

    @property
    def ready(self) -> bool:
        return bool(config.OPENAI_API_KEY and config.OPENAI_TTS_VOICE)

    @property
    def name(self) -> str:
        return f"openai:{config.OPENAI_TTS_MODEL}:{config.OPENAI_TTS_VOICE}"

    def _get_client(self):
        if self._client is None:
            import openai
            self._client = openai.AsyncOpenAI(api_key=config.OPENAI_API_KEY, timeout=20, max_retries=0)
        return self._client

    async def stream(self, text: str) -> AsyncIterator[bytes]:
        """Yields the spoken reply as a series of WAV pieces."""
        import openai
        try:
            async with self._get_client().audio.speech.with_streaming_response.create(
                model=config.OPENAI_TTS_MODEL, voice=config.OPENAI_TTS_VOICE, input=text,
                instructions=config.OPENAI_TTS_INSTRUCTIONS, response_format="pcm",
            ) as response:
                buf = b""
                need = FIRST_PIECE_BYTES
                async for chunk in response.iter_bytes(4800):
                    buf += chunk
                    if len(buf) >= need:
                        cut = len(buf) - len(buf) % 2
                        yield pcm_to_wav(buf[:cut])
                        buf, need = buf[cut:], PIECE_BYTES
                if len(buf) >= 2:
                    yield pcm_to_wav(buf[:len(buf) - len(buf) % 2])
        except openai.OpenAIError as e:
            log.warning("openai voice failed: %s", str(e)[:200])
            raise CloudVoiceError(str(e)) from e

    async def speak(self, text: str) -> bytes | None:
        """The whole phrase as one WAV (for reminders and short fixed lines)."""
        pcm = b""
        try:
            async for piece in self.stream(text):
                pcm += piece[44:]   # strip each piece's WAV header
        except CloudVoiceError:
            return None
        return pcm_to_wav(pcm) if pcm else None
