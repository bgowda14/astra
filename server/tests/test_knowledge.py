import pytest
from fastapi.testclient import TestClient

from astra_core import agent as agent_mod
from astra_core import knowledge, main
from astra_core.agent import system_prompt

from astra_core.memory import Brain

from .test_agent import FakeAgent, FakeEmbedder, FakeSpeakers, FakeVoice, b64, collect


@pytest.fixture
def data(tmp_path, monkeypatch):
    monkeypatch.setattr(knowledge.config, "DATA_DIR", tmp_path)
    return tmp_path


def test_parse_remember():
    assert knowledge.parse_remember("Remember that my sister is called Priya.") == "my sister is called Priya"
    assert knowledge.parse_remember("hey astra please remember I like oat milk") == "I like oat milk"
    assert knowledge.parse_remember("Don't forget the bins go out on Tuesday") == "the bins go out on Tuesday"
    assert knowledge.parse_remember("do you remember") is None
    assert knowledge.parse_remember("what's the weather") is None


def test_profile_reaches_the_prompt(data):
    folder = data / "knowledge"
    folder.mkdir()
    (folder / "profile.md").write_text("# Household\nSir's partner is called Maya.")
    assert "Maya" in system_prompt(title="sir")
    assert "Maya" not in system_prompt(title=None)              # strangers get nothing


def test_remember_by_voice(data, monkeypatch):
    monkeypatch.setattr(main.config, "DATA_DIR", data)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=["sir"]))
    monkeypatch.setattr(main, "agent", FakeAgent())
    monkeypatch.setattr(main, "brain", Brain(data, FakeEmbedder()))
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "Remember that my car is a blue Civic",
                      "audio": b64("sir-voice")})
        assert collect(ws)[-1]["text"] == "Noted. I'll remember that, sir."
        ws.send_json({"type": "utterance", "id": "2", "text": "Remember that the code is 1234",
                      "audio": b64("stranger")})
        assert "only remember things for voices I recognise" in collect(ws)[-1]["text"]
    texts = [m.text for m in main.brain.all_for(["sir", "household"])]
    assert any("blue Civic" in t for t in texts) and not any("1234" in t for t in texts)
