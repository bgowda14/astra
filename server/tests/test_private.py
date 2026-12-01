"""Private notes and search: saved here, found again, never sent anywhere."""

from datetime import timedelta

import pytest
from fastapi.testclient import TestClient

from astra_core import agent as agent_mod, config, main, private
from astra_core.memory import Brain, now

from .test_agent import FakeEmbedder

PHONE = "testclient"


@pytest.fixture
def brain(tmp_path):
    return Brain(tmp_path, FakeEmbedder())


@pytest.fixture
def phone(brain, monkeypatch):
    monkeypatch.setattr(config, "PERSONAL_DEVICES", {PHONE})
    monkeypatch.setattr(private, "brain_source", lambda: brain)
    return TestClient(main.app)   # no "with": the server's background jobs stay off


def save(phone, text, **more):
    return phone.post("/me/notes", json={"text": text, **more}).json()


def search(phone, query):
    return phone.post("/me/search", json={"query": query}).json()["results"]


def test_save_list_and_find(phone):
    assert save(phone, "Did 12 pull-ups and ate clean today")["ok"]
    save(phone, "Buy a new bicycle chain")
    assert [n["text"] for n in phone.get("/me/notes").json()["notes"]][0] == "Buy a new bicycle chain"
    assert search(phone, "pull-ups")[0]["text"] == "Did 12 pull-ups and ate clean today"
    assert search(phone, "submarine volcano") == []


def test_resending_does_not_duplicate_and_keeps_the_phones_time(phone, brain):
    earlier = (now() - timedelta(hours=3)).isoformat(timespec="seconds")
    first = save(phone, "Water the plants", id="abc", at=earlier)
    again = save(phone, "Water the plants", id="abc", at=earlier)
    assert first["note"]["id"] == again["note"]["id"] and len(brain.recent_notes(["sir"])) == 1
    assert first["note"]["at"] == earlier


def test_search_covers_memories_and_my_conversations_only(phone, brain):
    brain.log_turn("phone", "sir", "plan the Boston trip", "Pencilled in for May.", "m")
    brain.log_turn("phone", "ma'am", "plan the Boston surprise", "Secret kept.", "m")
    brain.add("sir", "Alex wants to visit Boston")
    brain.add("ma'am", "Sam is planning a Boston gift")
    brain.add_note("ma'am", "Boston present idea")
    found = search(phone, "Boston")
    assert sorted(r["kind"] for r in found) == ["chat", "memory"]
    assert all("surprise" not in r["text"] and "gift" not in r["text"] for r in found)


def test_delete_removes_it_everywhere(phone, brain):
    note_id = save(phone, "Locker is on the second floor")["note"]["id"]
    assert search(phone, "locker floor")
    assert phone.delete(f"/me/notes/{note_id}").json() == {"ok": True}
    assert search(phone, "locker floor") == []
    assert "Locker" not in (brain.vault / "Notes.md").read_text()
    # A new note may reuse the old number; it must not inherit the old search entry.
    save(phone, "Completely different bicycle")
    assert search(phone, "locker floor") == []
    assert phone.delete("/me/notes/999").status_code == 404


def test_other_devices_are_refused(phone, monkeypatch):
    monkeypatch.setattr(config, "PERSONAL_DEVICES", {"100.64.0.1"})
    assert phone.get("/me/notes").status_code == 403
    assert phone.post("/me/notes", json={"text": "hi"}).status_code == 403
    assert phone.post("/me/search", json={"query": "hi"}).status_code == 403
    assert phone.delete("/me/notes/1").status_code == 403


def test_web_pages_cannot_reach_notes(phone):
    assert phone.get("/me/notes", headers={"host": "evil.example.com"}).status_code == 403
    assert phone.get("/me/notes", headers={"host": "home-server.tail0000.ts.net:8000"}).status_code == 200
    plain = phone.post("/me/notes", content='{"text": "x"}', headers={"content-type": "text/plain"})
    assert plain.status_code == 415


def test_empty_or_huge_notes_are_refused(phone):
    assert phone.post("/me/notes", json={"text": "  "}).status_code == 400
    assert phone.post("/me/notes", json={"text": "x" * 5000}).status_code == 400


def test_notes_never_reach_the_ai_prompt(brain):
    brain.add_note("sir", "zebra-secret-note")
    memories = "\n".join(m.text for m in brain.recall("zebra secret", ["sir"], min_score=0.0))
    assert "zebra" not in agent_mod.system_prompt(title="sir", notes="", memories=memories)
