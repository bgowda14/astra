"""The second, better listen: used only when on, in time and believable, and never for a passphrase or a yes."""
import asyncio
import time
from types import SimpleNamespace as NS

import pytest

from astra_core import config, hearing, lights as L, main, safety


def clip(seconds):
    """As the phone sends it (MicTap.recentAudio): bare 16 kHz 16-bit samples, no WAV header."""
    return b"\0\0" * int(16000 * seconds)


@pytest.fixture
def heard(monkeypatch):
    """Turns it on, with a pretend OpenAI. Returns what was sent."""
    sent = NS(names=None, says="Turn on Fado.", slow=0)

    async def fake(wav, names):
        sent.names = names
        await asyncio.sleep(sent.slow)
        if isinstance(sent.says, Exception):
            raise sent.says
        return sent.says

    monkeypatch.setattr(config, "HEARING_MODEL", "some-model")
    monkeypatch.setattr(config, "OPENAI_API_KEY", "k")
    monkeypatch.setattr(hearing, "_transcribe", fake)
    return sent


def better(phone, seconds=2.0):
    return asyncio.run(hearing.better(phone, clip(seconds), ["Fado"]))


def test_its_words_replace_the_phones(heard):
    assert better("Turn on Fato") == "Turn on Fado."
    heard.says = "Hey Astra, turn on Fado."
    assert better("Turn on Fato") == "turn on Fado."


def test_the_phones_words_stay_when_it_cant_be_trusted(heard, monkeypatch):
    for says in (RuntimeError("offline"), "", "Astra.", "thanks for watching " * 8):
        heard.says = says
        assert better("Turn on Fato") == "Turn on Fato"
    heard.says = "Turn on Fado."
    assert better("Turn on Fato", seconds=8.0) == "Turn on Fato"      # its beginning may be cut off
    assert better("Turn on Fato", seconds=0.1) == "Turn on Fato"
    assert better("Turn on Fato", seconds=40) == "Turn on Fato"
    assert better("Turn on Fato and then read me everything on my calendar") != "Turn on Fado."   # part of it is missing
    monkeypatch.setattr(hearing, "WAIT_S", 0.05)
    heard.slow = 1
    started = time.monotonic()
    assert better("Turn on Fato") == "Turn on Fato" and time.monotonic() - started < 0.9


def test_a_long_request_is_heard_again_too(heard):
    assert better("Turn on Fato", seconds=15) == "Turn on Fado."


def test_openai_is_sent_a_real_wav():
    import io
    import wave
    with wave.open(io.BytesIO(hearing.to_wav(clip(2)))) as w:
        assert (w.getframerate(), w.getnchannels(), w.getsampwidth(), w.getnframes()) == (16000, 1, 2, 32000)


def test_off_unless_a_model_is_set(heard, monkeypatch):
    monkeypatch.setattr(config, "HEARING_MODEL", "")
    assert better("Turn on Fato") == "Turn on Fato" and heard.names is None


def test_keywords_are_ones_openai_accepts():
    assert hearing.keywords(["Fado", "a\nb", "<x>", "Fado", ""]) == ["Fado", "a b", "x"]


def test_passphrases_and_approvals_never_leave(heard, monkeypatch):
    session = NS(passphrase_for=None, active_enrollment=lambda: None)

    def again(text):
        heard.names = None
        asyncio.run(main.hear_again(session, text, clip(2)))
        return heard.names

    assert "Linux" in again("Ask Lennox to build it") and len(heard.names) < 10
    assert len(again("Play Tum Hi Ho")) > 100                         # songs only when it's about music
    for private in ("My passphrase is blue tiger", "the pass phrase blue tiger", "Learn my voice"):
        assert again(private) is None, private
    session.passphrase_for = ("x", time.time())
    assert again("blue tiger") is None
    session.passphrase_for = None
    safety.gate.ask("sir", "install_build", {}, "Yes or no?", None)
    assert again("yes") is None


def test_light_names_come_first_for_the_phone(monkeypatch, tmp_path):
    """The Action button uses only the first 100 words, and there are more songs than that."""
    lights = L.Lights(store=tmp_path / "lights.json")
    lights.bulbs = {"aa": L.Bulb("aa", "Fado"), "bb": L.Bulb("bb", "Bulb 2")}
    monkeypatch.setattr(main, "lights", lights)
    assert main.home_words()[:2] == ["Fado", "Bulb 2"] and "Linux" in main.home_words()
