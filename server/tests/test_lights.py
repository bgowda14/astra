import asyncio

import pytest
from fastapi.testclient import TestClient

from astra_core import lights as L
from astra_core import main

from .conftest import next_of
from .test_agent import FakeSpeakers, FakeVoice


class FakeWiz:
    sent = []

    def __init__(self, ip):
        self.ip = ip

    async def turn_on(self, pilot):
        FakeWiz.sent.append((self.ip, "on", pilot.pilot_params))

    async def turn_off(self):
        FakeWiz.sent.append((self.ip, "off", None))


@pytest.fixture
def lights(tmp_path, monkeypatch):
    monkeypatch.setattr("pywizlight.wizlight", FakeWiz)
    FakeWiz.sent = []
    l = L.Lights(store=tmp_path / "lights.json")
    l.bulbs = {"aa": L.Bulb("aa", "Bulb 1", ip="10.0.0.10"), "bb": L.Bulb("bb", "Bulb 2", ip="10.0.0.11")}
    return l


def test_colour_and_white(lights):
    asyncio.run(lights.apply(None, hue=0.62, saturation=1.0, brightness=0.5))
    on = [s for s in FakeWiz.sent if s[1] == "on"]
    assert len(on) == 2 and on[0][2]["b"] == 255 and on[0][2]["dimming"] == 50
    FakeWiz.sent.clear()
    asyncio.run(lights.apply(["aa"], saturation=0.05))            # wheel centre = white
    assert FakeWiz.sent[0][2]["temp"] in (2700, 5000)
    assert all(b["on"] for b in lights.state())


def test_off_and_unreachable(lights):
    lights.bulbs["bb"].ip = None
    state = asyncio.run(lights.apply(None, on=False))
    assert FakeWiz.sent == [("10.0.0.10", "off", None)]
    assert [b["reachable"] for b in state] == [True, False]


def test_bulbs_and_ips_are_remembered(tmp_path, lights):
    lights._save()
    again = L.Lights(store=tmp_path / "lights.json")
    assert again.bulbs["aa"].ip == "10.0.0.10" and again.bulbs["bb"].name == "Bulb 2"


def test_phone_sets_lights_and_every_phone_hears(monkeypatch, tmp_path, lights):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    monkeypatch.setattr(main, "lights", lights)
    async def no_watch():
        return None
    monkeypatch.setattr(main, "lights_watch", no_watch)
    with TestClient(main.app) as client, client.websocket_connect("/ws") as a, client.websocket_connect("/ws") as b:
        a.send_json({"type": "lights", "on": False})
        for ws in (a, b):
            msg = next_of(ws, "lights_state")
            assert not any(x["on"] for x in msg["bulbs"])


def test_bulbs_found_by_mac_in_address_table(tmp_path, lights):
    arp = tmp_path / "arp"
    arp.write_text("IP address  HW type  Flags  HW address  Mask  Device\n"
                   "10.0.0.248 0x1 0x2 aa:bb:cc:dd:ee:01 * wlo1\n"
                   "10.0.0.9   0x1 0x0 00:00:00:00:00:00 * wlo1\n")
    lights.bulbs = {"aabbccddee01": L.Bulb("aabbccddee01", "Bulb 1")}
    assert lights._from_neighbours(str(arp)) is True
    assert lights.bulbs["aabbccddee01"].ip == "10.0.0.248"


def test_brain_lights_tool(monkeypatch, lights):
    monkeypatch.setattr(main, "lights", lights)
    sent = []
    async def fake_broadcast(msg):
        sent.append(msg)
        return 1
    monkeypatch.setattr(main.hub, "broadcast", fake_broadcast)
    out = asyncio.run(main.tool_set_lights({"color": "red"}))
    assert out["ok"] and "red" in out["now"] and "applied" in out["result"]
    out = asyncio.run(main.tool_set_lights({"mood": "cozy"}))      # "back to cozy"
    assert lights.bulbs["aa"].brightness == 0.45 and sent[-1]["type"] == "lights_state"
    out = asyncio.run(main.tool_set_lights({"bulbs": "Bulb 2", "on": False}))
    assert "Bulb 2: off" in out["now"] and "Bulb 1: on" in out["now"]
    assert not asyncio.run(main.tool_set_lights({"bulbs": "Kitchen"}))["ok"]


def test_openai_tool_round_trip(monkeypatch):
    """The model calls set_lights, gets the result, then speaks."""
    import json
    from types import SimpleNamespace as NS
    from astra_core import agent as A, config
    monkeypatch.setattr(config, "OPENAI_API_KEY", "k")
    monkeypatch.setattr(config, "OPENAI_MODEL", "m")
    def chunk(content=None, tool=None):
        return NS(choices=[NS(delta=NS(content=content, tool_calls=[tool] if tool else None))])
    rounds = [
        [chunk(tool=NS(index=0, id="c1", function=NS(name="set_lights", arguments='{"mood":')),),
         chunk(tool=NS(index=0, id=None, function=NS(name=None, arguments=' "cozy"}')))],
        [chunk("Back to cozy.")],
    ]
    seen = []
    class Stream:
        def __init__(self, items): self.items = iter(items)
        def __aiter__(self): return self
        async def __anext__(self):
            try: return next(self.items)
            except StopIteration: raise StopAsyncIteration
    async def create(**kw):
        seen.append(kw["messages"])
        return Stream(rounds.pop(0))
    a = A.Agent(api_key="")
    a._openai = NS(chat=NS(completions=NS(create=create)))
    calls = []
    async def handler(args):
        calls.append(args)
        return {"ok": True}
    a.tools["set_lights"] = ({"type": "function"}, handler)
    out = asyncio.run(_collect(a._stream_openai([("make the lights red", "Red it is.")], "back to cozy", "sys")))
    assert out == ["Back to cozy."] and calls == [{"mood": "cozy"}]
    assert seen[1][-1]["role"] == "tool" and json.loads(seen[1][-1]["content"]) == {"ok": True}


async def _collect(gen):
    return [x async for x in gen]


def test_siri_shortcut_switches_every_light(monkeypatch, lights):
    monkeypatch.setattr(main, "lights", lights)
    phone = TestClient(main.app)
    assert phone.post("/lights", json={"on": False}).json() == {"ok": True}
    assert [s[1] for s in FakeWiz.sent] == ["off", "off"]
    assert phone.post("/lights", json={"on": "yes"}).status_code == 400
    assert phone.post("/lights", content='{"on": true}', headers={"content-type": "text/plain"}).status_code == 415
    lights.bulbs["bb"].ip = None
    assert phone.post("/lights", json={"on": True}).status_code == 502


def test_island_report_is_logged(caplog):
    phone = TestClient(main.app)
    with caplog.at_level("INFO", logger="astra"):
        assert phone.post("/debug/island", json={"steps": ["mic: started", "x" * 999]}).json() == {"ok": True}
    assert "island test: mic: started" in caplog.text and "x" * 241 not in caplog.text
    assert phone.post("/debug/island", content="{}", headers={"content-type": "text/plain"}).status_code == 415


def test_brief_visitors_are_not_given_reminders():
    class Visitor:
        def __init__(self, brief):
            self.brief, self.got = brief, []

        async def send(self, message):
            self.got.append(message["type"])

    hub, island, phone = main.Hub(), Visitor(True), Visitor(False)
    hub.sessions.update({island, phone})
    assert asyncio.run(hub.broadcast({"type": "reminder"})) == 1
    assert asyncio.run(hub.broadcast({"type": "lights_state"})) == 2
    assert island.got == ["lights_state"] and phone.got == ["reminder", "lights_state"]


def test_a_renamed_bulb_answers_only_to_its_new_name(lights):
    assert lights.rename("aa", "Fado") == "Bulb 1"
    assert lights.find("fado") == "aa" and lights.find("Bulb 1") is None
    assert lights.find("fato") == "aa"          # a close hearing still finds it
    assert lights.find("lamp") is None           # nothing close: no guessing
    for bad in ("both", "", "x" * 30, "Fado!"):
        with pytest.raises(ValueError):
            lights.rename("bb", bad)
    lights.rename("bb", "Lamp")
    with pytest.raises(ValueError):
        lights.rename("bb", "fado")              # already taken
    lights._save()
    assert L.Lights(store=lights.store).bulbs["aa"].name == "Fado"


@pytest.mark.asyncio
async def test_turn_on_fado_changes_only_fado(monkeypatch, lights):
    async def nothing(*a, **k):
        return []

    monkeypatch.setattr(main, "lights", lights)
    monkeypatch.setattr(main, "light_sync", None)
    monkeypatch.setattr(main.hub, "broadcast", nothing)
    main.current_speaker.set("sir")
    out = await main.tool_rename_light({"bulb": "Bulb 1", "new_name": "Fado"})
    assert out["ok"] and out["now"] == "Fado"
    await main.tool_rename_light({"bulb": "Bulb 2", "new_name": "Lamp"})
    FakeWiz.sent.clear()
    out = await main.tool_set_lights({"bulbs": "fado", "on": True})
    assert [s[0] for s in FakeWiz.sent] == ["10.0.0.10"]        # only Fado's address
    assert not (await main.tool_set_lights({"bulbs": "Bulb 1", "on": True}))["ok"]
    assert (await main.tool_rename_light({"bulb": "Fado", "new_name": "Lamp"}))["ok"] is False
    FakeWiz.sent.clear()
    assert (await main.tool_find_light({"bulb": "Lamp"}))["blinked"] == "Lamp"
    assert {s[0] for s in FakeWiz.sent} == {"10.0.0.11"} and len(FakeWiz.sent) == 7   # 3 x (off, on) + put back
    main.current_speaker.set(None)
    assert not (await main.tool_rename_light({"bulb": "Fado", "new_name": "Hall"}))["ok"]


def test_spoken_forms_of_a_bulbs_name(lights):
    for said in ("bulb one", "Bulb 1.", "bulb number one", "bulb1", "the bulb 1 light"):
        assert lights.find(said) == "aa", said
    assert lights.find("bulb to") == lights.find("bulb two") == "bb"
    assert lights.find("bulb three") is None and lights.find("bulb") is None
    lights.rename("aa", "Fado")
    lights.rename("bb", "Reading Light")
    assert lights.find("the Fado light") == lights.find("fado lamp") == "aa"
    assert lights.find("reading lamp") == "bb"
    assert lights.find("bulb one") is None


def test_one_bulb_request_touches_and_reports_only_that_bulb(monkeypatch, lights):
    async def nothing(*a, **k):
        return 0

    monkeypatch.setattr(main, "lights", lights)
    monkeypatch.setattr(main, "light_sync", None)
    monkeypatch.setattr(main.hub, "broadcast", nothing)
    lights.bulbs["aa"].ip = None                                    # the other one is unplugged
    out = asyncio.run(main.tool_set_lights({"bulbs": "bulb two", "on": True}))
    assert out["ok"] and [s[0] for s in FakeWiz.sent] == ["10.0.0.11"]


def test_phone_is_told_bulb_names_before_songs(monkeypatch, lights):
    monkeypatch.setattr(main, "lights", lights)
    assert main.light_names() == ["Bulb 1", "Bulb 2"]
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    with TestClient(main.app).websocket_connect("/ws") as ws:
        ws.send_json({"type": "hello", "client": "phone"})
        assert next_of(ws, "welcome")["words"][:2] == ["Bulb 1", "Bulb 2"]
