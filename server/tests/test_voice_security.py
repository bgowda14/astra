import json

import pytest

from astra_core import main, voiceauth
from astra_core.speakers import PHRASES

from .test_agent import FakeAgent, FakeSpeakers, FakeVoice, b64, collect, client  # noqa: F401


# --- the passphrase store ----------------------------------------------------------

def test_passphrases_are_stored_scrambled_and_matched_loosely(tmp_path, monkeypatch):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    voiceauth.set_phrase("sir", "mango river 7 blue")
    stored = (tmp_path / "passphrases.json").read_text()
    assert "mango" not in stored and (tmp_path / "passphrases.json").stat().st_mode & 0o077 == 0
    for said in ("mango river seven blue", "My passphrase is Mango, river 7 blue.", "it's mango river seven blue"):
        assert voiceauth.match(said) == "sir", said
    assert voiceauth.match("mango river seven green") is None
    assert voiceauth.match("mango river seven blue", only="ma'am") is None
    with pytest.raises(ValueError):
        voiceauth.set_phrase("ma'am", "too short")
    with pytest.raises(ValueError):
        voiceauth.set_phrase("ma'am", "mango river seven blue")     # the other person's
    assert voiceauth.said_outright("my passphrase is mango river seven blue")
    assert not voiceauth.said_outright("what's a good passphrase")


# --- talking to Astra ---------------------------------------------------------------

@pytest.fixture
def home(client, monkeypatch):  # noqa: F811
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=["sir", "ma'am"]))
    voiceauth.set_phrase("sir", "mango river seven blue")
    voiceauth.set_phrase("ma'am", "purple kite four sunny")
    told = []
    monkeypatch.setattr("astra_core.watchdog._notify", told.append)
    client.fake, client.told = fake, told
    return client


def talk(ws, text, clip):
    ws.send_json({"type": "utterance", "id": text[:10], "text": text, "audio": b64(clip)})
    return collect(ws)[-1]


def test_a_sure_voice_is_never_asked(home):
    with home.websocket_connect("/ws") as ws:
        assert talk(ws, "remember that my car is a blue civic", "sir-voice")["text"].startswith("Noted")


def test_an_unsure_voice_gives_the_passphrase_and_carries_on(home):
    with home.websocket_connect("/ws") as ws:
        asked = talk(ws, "remember that my car is a blue civic", "sir-voice@0.6")
        assert "passphrase" in asked["text"] and asked["title"] is None
        done = talk(ws, "mango river seven blue", "sir-voice@0.6")
        assert done["text"].startswith("Noted") and done["title"] == "sir"
        # Trusted for a while: the same unsure voice is now known...
        talk(ws, "hello there", "sir-voice@0.6")
        assert home.fake.seen[-1][2] == "sir"
        # ...but not someone who sounds like nobody enrolled.
        talk(ws, "hello there", "guest")
        assert home.fake.seen[-1][2] is None
    said = [t["user"] for t in main.brain.recent_turns(50)]
    assert not any("mango" in s for s in said)
    assert any("blue civic" in m.text.lower() for m in main.brain.all_for(["sir"]))


def test_passphrase_said_outright_works_and_is_not_kept_anywhere(home):
    with home.websocket_connect("/ws") as ws:
        reply = talk(ws, "my passphrase is purple kite four sunny", "guest")
        assert "Go ahead" in reply["text"] and reply["title"] == "ma'am"
    assert not any("kite" in t["user"] for t in main.brain.recent_turns(50))


def test_three_wrong_tries_lock_the_phone_and_send_a_pop_up(home):
    with home.websocket_connect("/ws") as ws:
        talk(ws, "remember that my car is a blue civic", "guest")
        assert "Try once more" in talk(ws, "banana", "guest")["text"]
        assert "Try once more" in talk(ws, "apple", "guest")["text"]
        assert "locked" in talk(ws, "cherry", "guest")["text"]
        assert home.told and "3 times" in home.told[0]
        assert "locked" in talk(ws, "my passphrase is mango river seven blue", "guest")["text"]
        assert "locked" in talk(ws, "learn my voice", "guest")["text"]


def test_never_mind_stops_waiting_for_a_passphrase(home):
    with home.websocket_connect("/ws") as ws:
        talk(ws, "remember that my car is a blue civic", "guest")
        assert talk(ws, "never mind", "guest")["text"] == "Okay."
        talk(ws, "what's the weather", "guest")
        assert home.fake.seen[-1][1] == "what's the weather"


def test_each_person_has_their_own_recent_conversation(home):
    with home.websocket_connect("/ws") as ws:
        talk(ws, "read me my email", "sir-voice")
        talk(ws, "what were we just talking about", "guest")
    guest_history = home.fake.seen[-1][0]
    assert guest_history == []


# --- learning a voice ------------------------------------------------------------------

def relearn(ws, title_words, passphrase=None):
    talk(ws, "learn my voice", "guest")
    reply = talk(ws, title_words, "guest")
    if passphrase is not None:
        reply = talk(ws, passphrase, "guest")
    return reply


def test_replacing_a_saved_voice_needs_that_persons_passphrase(home):
    speakers = main.speakers
    before = dict(speakers.prints)
    with home.websocket_connect("/ws") as ws:
        assert "passphrase" in relearn(ws, f"I'm {main.config.OWNER_NAME}")["text"]
        wrong = talk(ws, "purple kite four sunny", "guest")          # Pooja's, not his
        assert "left the saved voice" in wrong["text"]
    assert speakers.prints == before
    with home.websocket_connect("/ws") as ws:
        ok = relearn(ws, f"I'm {main.config.OWNER_NAME}", "mango river seven blue")
        assert f"these {len(PHRASES)} short sentences" in ok["text"] and len(PHRASES) == 10


def test_no_passphrase_set_means_no_relearning(home, tmp_path):
    (tmp_path / "passphrases.json").write_text(json.dumps({}))
    with home.websocket_connect("/ws") as ws:
        name = main.config.OWNER_NAME
        assert f"set {name}'s passphrase on the laptop first" in relearn(ws, f"it's {name}")["text"]


@pytest.mark.asyncio
async def test_without_voiceprints_nobody_is_the_owner_once_a_passphrase_exists(tmp_path, monkeypatch):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    session = main.Session(None)
    assert await main.who_is_speaking(session, "anyone") == "sir"       # a fresh install
    voiceauth.set_phrase("sir", "mango river seven blue")
    assert await main.who_is_speaking(session, "anyone") is None


# --- the owner's Mac ------------------------------------------------------------------

def test_the_owners_mac_is_the_owner_with_the_right_key_from_a_personal_device(home, monkeypatch):
    monkeypatch.setattr(main.config, "PERSONAL_DEVICES", {"testclient"})
    key = main.mcp_server.token()
    with home.websocket_connect("/ws") as ws:
        ws.send_json({"type": "hello", "client": "astra-mac", "owner_key": key})
        assert ws.receive_json()["owner_device"] is True
        # No voiceprint match at all, and still the owner: no passphrase question.
        assert talk(ws, "remember that my car is a blue civic", "guest")["text"].startswith("Noted")
    assert any("blue civic" in m.text.lower() for m in main.brain.all_for(["sir"]))


def test_a_wrong_key_or_a_strange_device_gets_no_owner_trust(home, monkeypatch):
    monkeypatch.setattr(main.config, "PERSONAL_DEVICES", {"testclient"})
    with home.websocket_connect("/ws") as ws:
        ws.send_json({"type": "hello", "client": "astra-mac", "owner_key": "not-the-key"})
        assert ws.receive_json()["owner_device"] is False
        assert "passphrase" in talk(ws, "remember that my car is a blue civic", "guest")["text"]
    monkeypatch.setattr(main.config, "PERSONAL_DEVICES", set())
    with home.websocket_connect("/ws") as ws:
        ws.send_json({"type": "hello", "client": "astra-mac", "owner_key": main.mcp_server.token()})
        assert ws.receive_json()["owner_device"] is False


def test_with_no_passphrase_set_astra_asks_you_to_say_it_again(home, tmp_path):
    """Asking for one that doesn't exist left the owner stuck, and three tries locked the phone."""
    (tmp_path / "passphrases.json").unlink()
    with home.websocket_connect("/ws") as ws:
        for _ in range(4):
            reply = talk(ws, "remember that my car is a blue civic", "sir-voice@0.6")["text"]
            assert "say it again" in reply and "passphrase" not in reply      # still not trusted
        assert talk(ws, "remember that my car is a blue civic", "sir-voice")["text"].startswith("Noted")
        assert "No passphrase" in talk(ws, "my passphrase is purple kite four", "guest")["text"]
    main.current_speaker.set(None)
    main.passphrase_wanted.set(False)
    assert "passphrase" not in main.needs_passphrase("do that")["error"] and not main.passphrase_wanted.get()
    from astra_core import agent
    assert "What's your passphrase" not in agent.system_prompt(title=None)
    voiceauth.set_phrase("sir", "mango river seven blue")
    assert "What's your passphrase" in agent.system_prompt(title=None)
