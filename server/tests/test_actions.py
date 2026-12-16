import json
import time
from datetime import datetime, timedelta

import pytest

from astra_core import actions, config, main, safety


def test_timers_count_down_and_ring(tmp_path):
    t = actions.Timers(tmp_path / "t.json")
    pasta = t.add(600, "pasta")
    t.add(1, "egg")
    assert t.json()[0]["label"] == "egg"               # soonest first
    assert 595 <= pasta.left() <= 600
    time.sleep(1.1)
    assert [x.label for x in t.due()] == ["egg"] and len(t.items) == 1
    assert len(actions.Timers(tmp_path / "t.json").items) == 1   # survives a restart


def test_cancel_by_label_or_only_one(tmp_path):
    t = actions.Timers(tmp_path / "t.json")
    t.add(60, "pasta")
    t.add(90, "laundry")
    assert t.cancel("laundry").label == "laundry"
    assert t.cancel("").label == "pasta"               # only one left
    assert t.cancel("") is None


def test_say_duration():
    assert actions.say_duration(600) == "10 minutes"
    assert actions.say_duration(3660) == "1 hour 1 minute"
    assert actions.say_duration(45) == "45 seconds"


class Cal:
    def __init__(self, name, comps):
        self.name, self._c = name, comps

    def get_supported_components(self):
        return self._c


def test_new_events_go_to_a_real_event_calendar():
    cals = [Cal("Reminders", ["VTODO"]), Cal("Birthdays", ["VEVENT"]), Cal("Home", ["VEVENT"]), Cal("Work", ["VEVENT"])]
    assert actions.pick_calendar(cals).name == "Home"
    assert actions.pick_calendar(cals, "work").name == "Work"


@pytest.fixture
def mem(tmp_path, monkeypatch):
    from astra_core.memory import Brain

    class E:
        def documents(self, texts):
            import numpy as np
            return np.array([[1.0, 0.0] for _ in texts])

        def query(self, text):
            import numpy as np
            return np.array([1.0, 0.0])

    monkeypatch.setattr(main, "brain", Brain(tmp_path, embedder=E()))
    return main.brain


def future(hours=2):
    return (datetime.now().astimezone() + timedelta(hours=hours)).isoformat(timespec="seconds")


@pytest.mark.asyncio
async def test_reminder_needs_a_known_voice_and_a_future_time(mem):
    main.current_speaker.set(None)
    assert not (await main.tool_add_reminder({"task": "call mum", "when": future()}))["ok"]
    main.current_speaker.set("sir")
    past = (datetime.now().astimezone() - timedelta(hours=1)).isoformat(timespec="seconds")
    assert not (await main.tool_add_reminder({"task": "call mum", "when": past}))["ok"]
    out = await main.tool_add_reminder({"task": "call mum", "when": future()})
    assert out["ok"]
    listed = await main.tool_list_reminders({})
    assert "call mum" in listed["reminders"][0]
    asked = await main.tool_cancel_reminder({"about": "call mum"})
    assert asked["waiting_for_yes"] and "call mum" in (await main.tool_list_reminders({}))["reminders"][0]
    assert "Cancelled" in await safety.gate.take("sir").run()
    assert (await main.tool_list_reminders({}))["reminders"] == ["None."]


@pytest.mark.asyncio
async def test_timer_tool_tells_phones(tmp_path, monkeypatch):
    sent = []

    async def broadcast(msg):
        sent.append(msg)
        return 1

    monkeypatch.setattr(main.hub, "broadcast", broadcast)
    monkeypatch.setattr(main, "timers", actions.Timers(tmp_path / "t.json"))
    out = await main.tool_set_timer({"seconds": 600, "label": "pasta"})
    assert out["ok"] and out["length"] == "10 minutes"
    assert sent[-1]["type"] == "timers" and sent[-1]["items"][0]["label"] == "pasta"
    assert "pasta: 10 minutes left" in (await main.tool_list_timers({}))["timers"][0]


@pytest.mark.asyncio
async def test_only_kath_changes_his_calendar(monkeypatch):
    main.current_speaker.set("ma'am")
    out = await main.tool_add_calendar_event({"title": "Dentist", "start": future()})
    assert not out["ok"]
    main.current_speaker.set("sir")
    seen = {}
    monkeypatch.setattr(actions, "add_event", lambda *a: seen.update(args=a) or "Home")
    monkeypatch.setattr(main, "day_watcher", None)
    out = await main.tool_add_calendar_event({"title": "Dentist", "start": future(30), "minutes": 30})
    assert out["waiting_for_yes"] and not seen          # nothing is written before the yes
    assert "Home" in await safety.gate.take("sir").run()
    assert seen["args"][0] == "Dentist" and seen["args"][2] == 30


@pytest.mark.asyncio
async def test_web_search_failure_is_said_plainly(monkeypatch):
    async def boom(q):
        raise RuntimeError("no network")

    monkeypatch.setattr(actions, "web_search", boom)
    assert not (await main.tool_web_search({"query": "score"}))["ok"]
    async def ok(q):
        return "It's 3 to 1."
    monkeypatch.setattr(actions, "web_search", ok)
    assert (await main.tool_web_search({"query": "score"}))["answer"] == "It's 3 to 1."
