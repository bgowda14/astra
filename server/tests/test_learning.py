import pytest

from astra_core import agent as agent_mod, config, extract, main, songs
from astra_core.memory import Brain

from .test_agent import FakeEmbedder


@pytest.fixture
def home(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    brain = Brain(tmp_path, FakeEmbedder())
    monkeypatch.setattr(main, "brain", brain)
    main._last_song.clear()
    return brain


# --- songs ---------------------------------------------------------------------

def test_a_learned_mishearing_plays_the_right_song_next_time(home, tmp_path):
    assert songs.correct("play Bella Geethu") == "play Bella Geethu" or True   # whatever it did before
    assert songs.learn("play the song Bella Geethu on YouTube", "Belageddu Kirik Party")
    assert songs.correct("Bella Geethu song") == "Belageddu Kirik Party"
    assert songs.correct("bela geethu") == "Belageddu Kirik Party"
    text = (tmp_path / "songs.txt").read_text()
    assert "> Bella Geethu => Belageddu Kirik Party" in text and "Belageddu Kirik Party\n" in text
    assert not songs.learn("Bella Geethu", "Belageddu Kirik Party")          # not twice
    assert "Belageddu Kirik Party" in songs.phrases()                         # the phone expects it now


def test_correction_right_after_a_song_is_learned_but_a_new_request_is_not(home, tmp_path):
    main.current_speaker.set("sir")
    main.current_text.set("play Ondra Renda on YouTube")
    main.learn_song_fix("Ondra Renda")
    main.current_text.set("no I meant Oorellam Kekkudhe from Thalapathy")
    main.learn_song_fix("Oorellam Kekkudhe Thalapathy")
    assert "> Ondra Renda => Oorellam Kekkudhe Thalapathy" in (tmp_path / "songs.txt").read_text()
    main.current_text.set("now play Saku Saku")
    main.learn_song_fix("Saku Saku")
    assert "Saku" not in (tmp_path / "songs.txt").read_text().split("=>")[0]
    main.current_speaker.set(None)          # strangers teach nothing
    main.current_text.set("no I meant Kaavaalaa")
    main.learn_song_fix("Kaavaalaa")
    assert "Kaavaalaa" not in (tmp_path / "songs.txt").read_text()


# --- lessons ---------------------------------------------------------------------

def test_feedback_words_trigger_the_lesson_check_only_when_it_sounds_like_one():
    for said in ("no, I meant the Kannada one", "too bright", "from now on call me B", "don't turn on the TV",
                 "next time ask first", "I prefer it at 40"):
        assert extract.sounds_like_feedback(said), said
    for said in ("what's the weather", "play Saku Saku", "turn the lights orange"):
        assert not extract.sounds_like_feedback(said), said


@pytest.mark.asyncio
async def test_a_correction_becomes_a_lesson(home, monkeypatch):
    seen = {}

    async def fake_lessons(agent, title, prev_user, prev_reply, prev_actions, user, reply, actions, existing):
        seen.update(prev_actions=prev_actions, user=user)
        return [{"owner": "sir", "text": "Set the lights to 40% brightness when Alex asks for cozy", "replaces": None}]

    async def no_facts(*a, **k):
        return []

    monkeypatch.setattr(extract, "lessons", fake_lessons)
    monkeypatch.setattr(extract, "facts", no_facts)
    before = ("make it cozy", "Cozy it is.", 'set_lights {"mood": "cozy"}')
    await main.learn("sir", "too bright, I like it at 40", "Dimmed to 40.", before, "set_lights {...}")
    assert seen["prev_actions"].startswith("set_lights") and home.all_lessons(["sir"])[0].text.startswith("Set the lights")


@pytest.mark.asyncio
async def test_no_lesson_check_for_ordinary_requests(home, monkeypatch):
    async def boom(*a, **k):
        raise AssertionError("shouldn't be asked")

    async def no_facts(*a, **k):
        return []

    monkeypatch.setattr(extract, "lessons", boom)
    monkeypatch.setattr(extract, "facts", no_facts)
    await main.learn("sir", "what's the weather like tomorrow", "Sunny.")


def test_lessons_reach_the_instructions_but_not_for_strangers():
    prompt = agent_mod.system_prompt(title="sir", notes="", lessons="- Play the original film version")
    assert "Play the original film version" in prompt
    guest = agent_mod.system_prompt(title=None, notes="", lessons="- Play the original film version")
    assert "original film version" not in guest
