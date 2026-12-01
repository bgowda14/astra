import json

import pytest

from astra_core import config, main, mcp_server, selfknow, vault

from .test_brain_link import client, rpc, tool  # noqa: F401  (fixture and helpers)


@pytest.fixture
def data(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    vault.ensure()
    return tmp_path


def test_every_section_has_a_heading_and_text():
    parts = selfknow.sections()
    assert len(parts) >= 10 and all(h and len(b) > 40 for h, b in parts)
    assert any("Voice fingerprint" in h for h, _ in parts)


def test_voice_fingerprint_question_finds_the_right_section(data):
    out = selfknow.about("how does your voice fingerprint recognition work")
    assert out["about_astra"][0].startswith("## Voice fingerprint")
    assert "256-number" in out["about_astra"][0]
    assert selfknow.about("blah")["about_astra"][0].startswith("## Overview")


def test_questions_are_queued_once_answered_and_used_next_time(data):
    q = selfknow.ask("How long are camera clips kept before deletion?", "question", "sir")
    assert selfknow.ask("how long are camera clips kept before deletion", "question", "sir")["id"] == q["id"]
    selfknow.ask("I want you to recognise faces on the display phone", "feature", "sir")
    inbox = (vault.root() / "00-Inbox" / "Questions-for-Claude.md").read_text()
    assert "#1" in inbox and "recognise faces" in inbox
    selfknow.answer(q["id"], "Clips are kept until the folder passes its size cap, then the oldest go first.")
    assert [i["kind"] for i in selfknow.open_items()] == ["feature"]
    later = selfknow.about("how long do you keep camera clips")
    assert "size cap" in later["earlier_answers"][0]
    assert "size cap" in (vault.root() / "06-System" / "Astra-Answers.md").read_text()
    with pytest.raises(LookupError):
        selfknow.answer(99, "No such question here at all.")


def test_publish_copies_the_description_into_the_vault(data):
    selfknow.publish()
    copy = (vault.root() / "06-System" / "Astra-Capabilities.md").read_text()
    assert "edits here are overwritten" in copy and "## Voice fingerprint" in copy


@pytest.mark.asyncio
async def test_astra_tools_only_take_requests_from_known_voices(data):
    main.current_speaker.set(None)
    assert not (await main.tool_ask_claude({"text": "how do you hear me", "kind": "question"}))["ok"]
    assert (await main.tool_about_yourself({"question": "voice fingerprint"}))["ok"]
    main.current_speaker.set("sir")
    out = await main.tool_ask_claude({"text": "Can you learn to read my Garmin watch?", "kind": "feature"})
    assert out["ok"] and "Claude Code" in out["what_happens"]


def test_claude_answers_through_mcp(client, monkeypatch):  # noqa: F811
    told = []
    monkeypatch.setattr("astra_core.watchdog._notify", told.append)
    selfknow.ask("What sample rate does the speaker model use?", "question", "sir")
    listed = json.loads(tool(client, "open_questions")["content"][0]["text"])
    assert listed[0]["text"].startswith("What sample rate")
    assert tool(client, "answer_question", id=listed[0]["id"], answer="ok")["isError"]   # too short
    tool(client, "answer_question", id=listed[0]["id"], answer="It listens at 16,000 samples a second.")
    assert selfknow.open_items() == [] and told and "#1" in told[0]
