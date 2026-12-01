from datetime import datetime, timedelta

import pytest

from astra_core import actions, main
from astra_core.memory import Brain

from .test_agent import FakeEmbedder


@pytest.fixture
def mem(tmp_path, monkeypatch):
    brain = Brain(tmp_path, FakeEmbedder())
    monkeypatch.setattr(main, "brain", brain)
    return brain


def chat(brain, at: datetime, speaker: str, user: str, astra: str) -> None:
    brain.db.execute("INSERT INTO conversations (t, client, speaker, user, astra, model) VALUES (?,?,?,?,?,?)",
                     (at.isoformat(timespec="seconds"), "test", speaker, user, astra, "x"))
    brain.db.commit()


def local(day: str, hour: int = 12) -> datetime:
    return datetime.strptime(day, "%Y-%m-%d").replace(hour=hour).astimezone()


@pytest.mark.asyncio
async def test_finds_an_old_conversation_by_topic(mem):
    chat(mem, local("2026-11-20"), "sir", "my dentist appointment is on friday at 3", "Got it.")
    chat(mem, local("2026-11-21"), "sir", "play some music", "Playing.")
    main.current_speaker.set("sir")
    out = await main.tool_search_memory({"query": "dentist appointment"})
    assert out["ok"]
    assert "dentist appointment is on friday" in out["found"][0]
    assert out["found"][0].startswith("2026-11-20 12:00 conversation")


@pytest.mark.asyncio
async def test_each_voice_searches_only_its_own_and_strangers_nothing(mem):
    chat(mem, local("2026-11-20"), "ma'am", "my secret surprise party plan is at the lake", "Lovely.")
    mem.add("household", "The wifi router is in the hall cupboard")
    main.current_speaker.set("sir")
    out = await main.tool_search_memory({"query": "surprise party lake"})
    assert not any("surprise" in line for line in out["found"])
    assert any("router" in line for line in (await main.tool_search_memory({"query": "wifi router"}))["found"])
    main.current_speaker.set("ma'am")
    assert "surprise" in (await main.tool_search_memory({"query": "surprise party lake"}))["found"][0]
    main.current_speaker.set(None)
    assert not (await main.tool_search_memory({"query": "wifi router"}))["ok"]


@pytest.mark.asyncio
async def test_what_did_we_talk_about_on_a_day(mem):
    chat(mem, local("2026-11-29", 9), "sir", "turn on the lights", "Done.")
    chat(mem, local("2026-11-30", 9), "sir", "what's the weather", "Sunny.")
    chat(mem, local("2026-11-30", 18), "sir", "remind me about the car service", "Okay.")
    chat(mem, local("2026-12-01", 9), "sir", "good morning", "Morning!")
    main.current_speaker.set("sir")
    out = await main.tool_search_memory({"from_date": "2026-11-30", "to_date": "2026-11-30"})
    assert len(out["found"]) == 2
    assert "weather" in out["found"][0] and "car service" in out["found"][1]


@pytest.mark.asyncio
async def test_topic_within_dates(mem):
    chat(mem, local("2026-11-10"), "sir", "the plumber is coming on monday", "Noted.")
    chat(mem, local("2026-11-28"), "sir", "the plumber fixed the sink", "Great.")
    main.current_speaker.set("sir")
    out = await main.tool_search_memory({"query": "plumber", "from_date": "2026-11-25"})
    assert len(out["found"]) == 1 and "fixed the sink" in out["found"][0]


@pytest.mark.asyncio
async def test_notes_and_facts_are_found_and_bad_input_is_refused(mem):
    mem.add_note("sir", "Passport renewal form is in the blue folder")
    mem.add("sir", "Alex's blood group is O positive")
    main.current_speaker.set("sir")
    notes = (await main.tool_search_memory({"query": "passport renewal"}))["found"]
    assert notes[0].split(" ", 2)[2].startswith("note: Passport renewal")
    facts = (await main.tool_search_memory({"query": "blood group"}))["found"]
    assert "fact you learned" in facts[0]
    assert not (await main.tool_search_memory({}))["ok"]
    assert not (await main.tool_search_memory({"query": "x", "from_date": "yesterday"}))["ok"]
    assert (await main.tool_search_memory({"query": "zebra crossing"}))["found"] == []


def test_results_are_short_and_capped():
    items = [{"kind": "chat", "at": "2026-11-30T10:00:00-07:00", "text": "x" * 1000, "reply": "y"}] * 30
    lines = actions.memory_results(items)
    assert len(lines) == actions.MEMORY_RESULTS
    assert len(lines[0]) < 2 * actions.MEMORY_TEXT_CHARS
    assert actions.day_range("2026-11-30", "2026-11-30")[1] - actions.day_range("2026-11-30", "")[0] == timedelta(days=1)


def test_the_brain_is_given_the_tool():
    assert actions.SEARCH_MEMORY_TOOL["function"]["name"] == "search_memory"
    assert "search_memory" in main.agent.tools


@pytest.mark.asyncio
async def test_the_owner_also_searches_the_vault_and_claude_code_days(mem):
    from astra_core import vault
    vault.ensure()
    vault.write("02-Projects/Radiant Hospital.md", "# Radiant Hospital\n\nPatient records web app for a clinic.")
    vault.write("04-Claude-Code/2026/2026-11/2026-11-30.md",
                "# Claude Code, Monday 30 November 2026\n\n## [[ASTRA]]\n\n### Astra app development (14:00–16:00)\n"
                "\n**You** (14:00): fix the lights\n")
    main.current_speaker.set("sir")
    out = (await main.tool_search_memory({"query": "patient records app"}))["found"]
    assert any(line.startswith("vault file 02-Projects/Radiant Hospital.md") for line in out)
    day = (await main.tool_search_memory({"from_date": "2026-11-30", "to_date": "2026-11-30"}))["found"]
    assert "2026-11-30 Claude Code, ASTRA: Astra app development (14:00–16:00)" in day
    main.current_speaker.set("ma'am")      # the vault is the owner's
    assert not any("vault file" in line for line in
                   (await main.tool_search_memory({"query": "patient records app"}))["found"])
