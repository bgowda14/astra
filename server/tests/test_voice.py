import numpy as np
import pytest

from astra_core.speakers import Enrollment, PHRASES, SpeakerID, pick_title, wants_enrollment
from astra_core.tts import split_sentences, to_wav, with_title


# --- speech splitting and titles -------------------------------------------

def test_split_sentences_streaming():
    assert split_sentences("Hello there. How ar") == (["Hello there."], "How ar")
    assert split_sentences("No end yet") == ([], "No end yet")
    assert split_sentences("Last bit", final=True) == (["Last bit"], "")


def test_split_strips_markdown_and_keeps_commas_within_sentences():
    done, _ = split_sentences("**Bold** move. ", final=False)
    assert done == ["Bold move."]
    long = "This is a deliberately long sentence that keeps going, " * 4 + "and ends here."
    assert split_sentences(long, final=True) == ([long], "")


@pytest.mark.asyncio
async def test_short_streamed_reply_is_synthesized_as_one_clip(monkeypatch):
    import asyncio
    from types import SimpleNamespace
    from unittest.mock import AsyncMock

    from astra_core import main

    voice = SimpleNamespace(ready=True, speak=AsyncMock(return_value=b"wav"))
    session = SimpleNamespace(send=AsyncMock())
    monkeypatch.setattr(main, "voice", voice)
    speech = main.Speech(session, "reply")
    first = "Sir, I've set a reminder for you to stretch at seven."
    speech.add(first)
    await asyncio.sleep(0)
    voice.speak.assert_not_awaited()
    speech.add("I'll let you know when it's time.")

    assert await speech.finish() == 1
    voice.speak.assert_awaited_once_with(f"{first} I'll let you know when it's time.")
    session.send.assert_awaited_once()


def test_with_title():
    assert with_title("The lights are off.", "sir") == "The lights are off, sir."
    assert with_title("Lights set to blue!", "ma'am") == "Lights set to blue, ma'am!"
    assert with_title("It's 9:05 PM.", None) == "It's 9:05 PM."
    assert with_title("Right away, sir.", "sir") == "Right away, sir."


def test_to_wav_header():
    wav = to_wav(np.zeros(2400, dtype=np.float32), 24000)
    assert wav[:4] == b"RIFF" and len(wav) == 44 + 4800


# --- recognising voices -----------------------------------------------------

def unit(v):
    v = np.asarray(v, dtype=np.float32)
    return v / np.linalg.norm(v)


@pytest.fixture
def ids(tmp_path):
    return SpeakerID(model_path=tmp_path / "none.onnx", store=tmp_path / "voiceprints.json", threshold=0.6)


def test_identify_picks_closest_voice_above_threshold(ids):
    ids.enroll("sir", [unit([1, 0, 0]), unit([0.9, 0.1, 0])])
    ids.enroll("ma'am", [unit([0, 1, 0])])
    assert ids.identify(unit([0.95, 0.05, 0]))[0] == "sir"
    assert ids.identify(unit([0.1, 1, 0]))[0] == "ma'am"
    assert ids.identify(unit([0, 0, 1]))[0] is None   # a stranger


def test_voiceprints_survive_restart(ids, tmp_path):
    ids.enroll("ma'am", [unit([0, 1, 0])])
    again = SpeakerID(model_path=tmp_path / "none.onnx", store=tmp_path / "voiceprints.json")
    assert again.enrolled == ["ma'am"]
    assert again.forget("ma'am") and again.enrolled == []


def test_no_model_means_no_embedding(ids):
    ids.load()
    assert not ids.ready and ids.embed(b"\x00\x00" * 32000) is None


# --- the enrollment conversation ---------------------------------------------

def test_enrollment_phrases(ids):
    assert wants_enrollment("Hey Astra, learn my voice please")
    assert not wants_enrollment("what's the weather")
    assert pick_title("Sir.") == "sir" and pick_title("ma'am") == "ma'am" and pick_title("madam") == "ma'am"
    assert pick_title("It's Sam") == "ma'am" and pick_title("Alex") == "sir"
    assert pick_title("blue") is None

    e = Enrollment()
    assert "Alex, or Sam" in e.start()
    assert "Sorry" in e.next("pineapple", None, ids)
    assert PHRASES[0] in e.next("sir", None, ids)
    assert "didn't quite catch" in e.next(PHRASES[0], None, ids)   # clip too short
    for i in range(len(PHRASES) - 1):
        assert PHRASES[i + 1] in e.next("...", unit([1, 0.01 * i, 0]), ids)
    assert "recognise your voice" in e.next("...", unit([1, 0, 0]), ids)
    assert e.done and ids.enrolled == ["sir"]


@pytest.mark.asyncio
async def test_complete_reply_opens_with_a_gapless_first_part(monkeypatch):
    from types import SimpleNamespace
    from unittest.mock import AsyncMock

    from astra_core import main

    voice = SimpleNamespace(ready=True, speak=AsyncMock(return_value=b"wav"))
    monkeypatch.setattr(main, "voice", voice)
    speech = main.Speech(SimpleNamespace(send=AsyncMock()), "r")
    first = "Try keeping the same wake-up time every day, even after a rough night or a late weekend."
    second = "It helps your body clock settle, so falling asleep gets easier."
    speech.add(first)
    speech.add(second)
    assert await speech.finish() == 2
    assert [c.args[0] for c in voice.speak.await_args_list] == [first, second]


@pytest.mark.asyncio
async def test_short_opening_is_not_split_off(monkeypatch):
    from types import SimpleNamespace
    from unittest.mock import AsyncMock

    from astra_core import main

    voice = SimpleNamespace(ready=True, speak=AsyncMock(return_value=b"wav"))
    monkeypatch.setattr(main, "voice", voice)
    speech = main.Speech(SimpleNamespace(send=AsyncMock()), "r")
    speech.add("Tokyo.")
    speech.add("It has been the capital since eighteen sixty-eight, when the emperor moved there.")
    assert await speech.finish() == 1      # "Tokyo." alone would leave a gap


def test_long_single_sentence_split_near_middle():
    from astra_core.main import split_long_opening
    long = ("The library opens early on weekdays and stays busy through the whole of the afternoon, "
            "building up to a long queue at the front desk before it closes.")
    head, tail = split_long_opening(long, min_words=18)
    assert head.endswith("afternoon,") and tail.startswith("building")
    assert split_long_opening("Short one, really.", min_words=18) == ("Short one, really.", "")
