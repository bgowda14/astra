import asyncio
import json
from datetime import timedelta

import pytest
from fastapi.testclient import TestClient

from astra_core import commands, extract, main
from astra_core.memory import Brain, now

from .conftest import next_of
from .test_agent import FakeAgent, FakeEmbedder, FakeSpeakers, FakeVoice, b64, collect


@pytest.fixture
def brain(tmp_path):
    return Brain(tmp_path, FakeEmbedder())


# --- the memory store ----------------------------------------------------------

def test_remember_and_recall_per_person(brain):
    brain.add("ma'am", "Sam's favourite tea is mint")
    brain.add("sir", "Alex drives a blue hatchback")
    brain.add("household", "The cats are called Biscuit and Pepper")
    hits = brain.recall("what tea does Sam like", ["ma'am", "household"], min_score=0.1)
    assert hits[0].text == "Sam's favourite tea is mint."
    # Sir can't see ma'am's personal memories; strangers see nothing.
    assert all(m.owner != "ma'am" for m in brain.recall("tea mint", ["sir", "household"], min_score=0.0))
    assert brain.recall("anything", []) == []


def test_new_fact_replaces_old_one(brain):
    old = brain.add("sir", "Alex's favourite colour is blue")
    brain.add("sir", "Alex's favourite colour is green", replaces=old)
    texts = [m.text for m in brain.all_for(["sir"])]
    assert texts == ["Alex's favourite colour is green."]


def test_forget(brain):
    brain.add("sir", "Alex likes oat milk in coffee")
    assert brain.forget("oat milk coffee", ["sir", "household"]) is not None
    assert brain.all_for(["sir"]) == []
    assert brain.forget("something never said", ["sir"]) is None


def test_memory_survives_restart(tmp_path):
    Brain(tmp_path, FakeEmbedder()).add("sir", "Alex's dentist is Dr Lee")
    again = Brain(tmp_path, FakeEmbedder())
    assert [m.text for m in again.recall("who is my dentist", ["sir"], min_score=0.1)] == ["Alex's dentist is Dr Lee."]


def test_reminders_come_due_and_can_be_cancelled(brain):
    brain.add_reminder("sir", "call the dentist", now() - timedelta(seconds=5))
    brain.add_reminder("sir", "water the plants", now() + timedelta(hours=2))
    assert [r.text for r in brain.due_reminders()] == ["call the dentist"]
    brain.mark_delivered(brain.due_reminders()[0].id)
    assert brain.due_reminders() == []
    assert brain.cancel_reminder("the plants", ["sir"]).text == "water the plants"
    assert brain.upcoming(["sir"]) == []


def test_vault_files(brain, tmp_path):
    brain.add("household", "The wifi router is in the hall cupboard")
    brain.add_note("sir", "buy cat food")
    brain.add_reminder("ma'am", "book flights", now() + timedelta(days=1))
    brain.log_turn("phone", "sir", "hello", "Good evening.", "test")
    vault = tmp_path / "vault"
    assert "hall cupboard" in (vault / "Memories" / "Household.md").read_text()
    assert "buy cat food" in (vault / "Notes.md").read_text()
    assert "book flights" in (vault / "Reminders.md").read_text()
    day = next((vault / "Conversations").rglob("*.md")).read_text()
    assert "**Sir**" in day and "Good evening." in day


def test_old_conversation_logs_are_imported(tmp_path):
    old = tmp_path / "conversations"
    old.mkdir()
    (old / "2026-11-16.jsonl").write_text(json.dumps(
        {"t": "2026-11-16T01:00:00-07:00", "client": "x", "speaker": "sir", "user": "hi", "astra": "Hello."}) + "\n")
    b = Brain(tmp_path, FakeEmbedder())
    assert b.stats()["conversations"] == 1
    assert Brain(tmp_path, FakeEmbedder()).stats()["conversations"] == 1   # only once


# --- voice commands -------------------------------------------------------------

def test_when_wording():
    t = now().replace(hour=18, minute=0, second=0, microsecond=0)
    assert commands.when(t) == "at 6:00 PM"
    assert commands.when(t + timedelta(days=1)) == "tomorrow at 6:00 PM"


def run_utterances(monkeypatch, tmp_path, lines, enrolled=("sir",), reminder=None):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=list(enrolled)))
    monkeypatch.setattr(main, "agent", FakeAgent())
    monkeypatch.setattr(main, "brain", Brain(tmp_path, FakeEmbedder()))
    if reminder:
        async def fake_reminder(agent, text):
            return reminder(text)
        monkeypatch.setattr(extract, "reminder", fake_reminder)
    replies = []
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        for i, (text, clip) in enumerate(lines):
            ws.send_json({"type": "utterance", "id": str(i), "text": text, "audio": b64(clip)})
            replies.append(collect(ws)[-1]["text"])
    return replies


def test_note_and_forget_commands(monkeypatch, tmp_path):
    replies = run_utterances(monkeypatch, tmp_path, [
        ("Take a note: buy cat food", "sir-voice"),
        ("Remember that I like oat milk", "sir-voice"),
        ("Forget that I like oat milk", "sir-voice"),
        ("Yes", "sir-voice"),
    ])
    assert replies[:2] == ["Noted, sir.", "Noted. I'll remember that."]
    assert replies[2].startswith("Forget this:") and replies[3] == "Done, I've forgotten that."
    assert main.brain.stats() == {"conversations": 4, "memories": 0, "notes": 1, "reminders_upcoming": 0}


def test_reminder_with_and_without_a_time(monkeypatch, tmp_path):
    due = now() + timedelta(hours=3)

    def parse(text):
        return ("call the dentist", due if "at" in text.split() else None)

    replies = run_utterances(monkeypatch, tmp_path, [
        ("Remind me to call the dentist", "sir-voice"),
        ("at nine", "sir-voice"),
    ], reminder=parse)
    assert replies[0] == "When should I remind you, sir?"
    assert replies[1].startswith("Done. I'll remind you to call the dentist")
    assert [r.text for r in main.brain.upcoming(["sir"])] == ["call the dentist"]


def test_strangers_cant_set_reminders(monkeypatch, tmp_path):
    replies = run_utterances(monkeypatch, tmp_path, [("Remind me to unlock the door at 3", "guest")])
    assert "say it again" in replies[0]


def test_recalled_memories_reach_the_brain(monkeypatch, tmp_path):
    fake = FakeAgent()
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=["sir"]))
    monkeypatch.setattr(main, "agent", fake)
    b = Brain(tmp_path, FakeEmbedder())
    b.add("household", "The cats are called Biscuit and Pepper")
    monkeypatch.setattr(main, "brain", b)
    monkeypatch.setattr("astra_core.memory.RECALL_MIN_SCORE", 0.1)
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "what are the cats called", "audio": b64("sir-voice")})
        collect(ws)
    assert "Biscuit and Pepper" in fake.memories_seen[-1]


def test_learning_from_conversation(monkeypatch, tmp_path):
    b = Brain(tmp_path, FakeEmbedder())
    monkeypatch.setattr(main, "brain", b)

    async def fake_facts(agent, title, user, reply, existing):
        return [{"owner": "ma'am", "text": "Sam's birthday is on March 3", "replaces": None}]

    monkeypatch.setattr(extract, "facts", fake_facts)
    asyncio.run(main.learn("sir", "Sam's birthday is March third, don't let me forget", "Noted."))
    assert [m.text for m in b.all_for(["ma'am"])] == ["Sam's birthday is on March 3."]


def test_due_reminders_are_spoken_on_phones(monkeypatch, tmp_path):
    b = Brain(tmp_path, FakeEmbedder())
    b.add_reminder("sir", "take the bins out", now() - timedelta(seconds=1))
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "brain", b)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "ping", "t": 1})
        next_of(ws, "pong")
        client.portal.call(main.deliver_due_reminders)
        msg = next_of(ws, "reminder")
    assert msg["type"] == "reminder" and msg["text"] == "Reminder, sir: Take the bins out."
    assert b.due_reminders() == []
