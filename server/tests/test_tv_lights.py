import asyncio
import json
import stat

import pytest

from astra_core import commands, lights as L, main, youtube_cast
from astra_core import tv_lights as T


def frame(left=(0, 0, 0), right=None):
    right = left if right is None else right
    out = bytearray()
    for _ in range(T.GRID_H):
        for x in range(T.GRID_W):
            out += bytes(left if x < T.GRID_W // 2 else right)
    return bytes(out)


def test_colours_follow_each_half():
    z = T.frame_zones(frame((220, 20, 20), (20, 20, 220)))
    r, g, b, dim = z["left"]
    assert r > 200 and g < 60 and b < 60
    r, g, b, dim = z["right"]
    assert b > 200 and r < 60
    assert T.MIN_DIM < dim <= T.MAX_DIM


def test_dark_scene_dims_and_vivid_beats_grey():
    assert T.frame_zones(frame((0, 0, 0)))["all"][3] == T.MIN_DIM
    # A grey picture with a small bright-green patch still reads as green.
    f = bytearray(frame((90, 90, 90)))
    for x in range(3):
        f[x * 3:x * 3 + 3] = bytes((0, 230, 0))
    r, g, b, _ = T.zone_colour(bytes(f), 0, T.GRID_W // 2)
    assert g > r + 40 and g > b + 40


def test_playback_position_moves_only_while_playing():
    p = T.Playback()
    p.update({"videoId": "abc", "currentTime": "12.5", "state": "1"}, now=100.0)
    assert p.position(now=102.0) == pytest.approx(14.5)
    p.update({"currentTime": "30", "state": "2"}, now=103.0)     # paused after a seek
    assert p.video_id == "abc" and p.position(now=110.0) == 30.0


def test_lounge_events_are_read_once_even_when_split():
    msg = '[[7,["onStateChange",{"currentTime":"61.2","state":"1","duration":"200"}]]]'
    assert youtube_cast.events(msg) == [(7, {"currentTime": "61.2", "state": "1", "duration": "200"})]
    assert youtube_cast.events(msg[:30]) == []          # half a message: nothing yet
    assert youtube_cast.events('[[3,["loungeStatus",{"devices":"[]"}]]]') == []


@pytest.mark.parametrize("said, wanted", [
    ("Astra, sync my lights with the TV", True),
    ("sync the lights to the TV please", True),
    ("make the lamps match the TV", True),
    ("turn on light sync", True),
    ("Astra stop syncing my lights", False),
    ("stop syncing the lights with the TV", False),
    ("turn off the light sync", False),
    ("stop TV sync", False),
    ("stop the lights syncing", False),
    ("turn the lights on", None),
    ("stop the lights", None),
    ("is the TV on", None),
])
def test_voice_commands(said, wanted):
    assert commands.light_sync_command(said) is wanted


@pytest.fixture
def fake_ffmpeg(tmp_path):
    """Prints 50 red frames (5 s of video), like ffmpeg would."""
    data = tmp_path / "frames.raw"
    data.write_bytes(frame((200, 0, 0)) * 50)
    script = tmp_path / "ffmpeg"
    script.write_text(f"#!/bin/sh\ncat '{data}'\n")
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return str(script)


def test_track_reads_ahead_and_restarts_on_a_seek(fake_ffmpeg):
    async def url(_):
        return "https://example.invalid/v"

    async def run():
        t = T.Track("vid", url_for=url, ffmpeg=fake_ffmpeg)
        await t.follow(10.0)
        await asyncio.wait_for(t._reader, 5)
        assert t.at(10.0)["left"][0] > 150 and t.at(14.9) and t.at(15.1) is None
        assert t.covers(12.0)
        await t.follow(100.0)                      # a seek far ahead starts over there
        await asyncio.wait_for(t._reader, 5)
        assert t.at(100.0) and t.at(104.9)
        t.forget_before(200.0)
        assert not t.colours
        await t.close()
    asyncio.run(run())


def test_sync_sends_the_videos_colours_to_each_lamp(monkeypatch):
    shown = []
    monkeypatch.setattr(T.Lamps, "show", lambda self, ip, colour, smooth=T.SMOOTH: shown.append((ip, colour)))

    class FakeTrack:
        def __init__(self, video_id):
            self.video_id = video_id

        async def follow(self, seconds):
            pass

        def forget_before(self, seconds):
            pass

        def at(self, seconds):
            return {"left": (255, 0, 0, 50), "right": (0, 0, 255, 50), "all": (128, 0, 128, 50)}

        async def close(self):
            pass

    async def watch(address, heard):
        heard({"videoId": "vid", "currentTime": "3", "state": "1"})
        await asyncio.Event().wait()

    lights = L.Lights.__new__(L.Lights)
    lights.bulbs = {"aa": L.Bulb("aa", "Bulb 1", ip="10.0.0.10"), "bb": L.Bulb("bb", "Bulb 2", ip="10.0.0.11")}

    async def run():
        sync = T.TVLightSync(lights, "tv", watch=watch, track=FakeTrack)
        assert sync.start() and not sync.start()
        await asyncio.sleep(0.35)
        assert sync.running and "following" in sync.summary()
        assert await sync.stop() and not await sync.stop()
        assert not sync.running
    asyncio.run(run())
    assert ("10.0.0.10", (255, 0, 0, 50)) in shown and ("10.0.0.11", (0, 0, 255, 50)) in shown


def test_zones_can_be_set_by_name(monkeypatch):
    assert T.zones_for(["Bulb 2", "Bulb 1"]) == {"Bulb 1": "left", "Bulb 2": "right"}
    monkeypatch.setenv("ASTRA_TV_SYNC_ZONES", "bulb 1=right, Bulb 2=left")
    assert T.zones_for(["Bulb 1", "Bulb 2"]) == {"Bulb 1": "right", "Bulb 2": "left"}
    assert T.zones_for(["Only"]) == {"Only": "all"}


def test_voice_start_and_stop_put_the_lamps_back(monkeypatch):
    calls = []

    class FakeSync:
        running = False
        found = "video"

        def start(self, macs=None):
            calls.append("start")
            self.running = True
            return True

        async def sees(self):
            return self.found

        async def release(self, macs=None):
            was, self.running = self.running, False
            calls.append("stop")
            return ["aa"] if was else []

        def follows(self, mac):
            return self.running

        def status(self):
            return "following" if self.running else "off"

    class FakeLights:
        bulbs = {"aa": object()}

        def state(self):
            return []

        async def resend(self, macs=None):
            calls.append("resend")
            return []

    async def nothing(_):
        return 0

    monkeypatch.setattr(main, "light_sync", FakeSync())
    monkeypatch.setattr(main, "lights", FakeLights())
    monkeypatch.setattr(main.hub, "broadcast", nothing)
    monkeypatch.setenv("ASTRA_TV_ADDRESS", "192.0.2.5")

    async def run():
        assert "following the TV" in await main.light_sync_fast("sync my lights with the TV")
        assert "back to how they were" in await main.light_sync_fast("stop syncing my lights")
        assert "weren't syncing" in await main.light_sync_fast("stop syncing my lights")
        assert await main.light_sync_fast("lights on") is None
        FakeSync.found = "no tv"        # never "Done" when it can't see the video
        assert "Link it again" in await main.light_sync_fast("sync my lights with the TV")
    asyncio.run(run())
    assert calls[:3] == ["start", "stop", "resend"]


def test_it_notices_when_the_tv_isnt_connected():
    from astra_core.youtube_cast import tv_in_lounge

    def status(*kinds):
        devices = json.dumps([{"type": k, "name": "x", "capabilities": "{}"} for k in kinds])
        return "123\n" + json.dumps([[2, ["loungeStatus", {"devices": devices, "queueId": "q"}]]])

    assert tv_in_lounge(status("REMOTE_CONTROL")) is False             # only Astra is there: an old link
    assert tv_in_lounge(status("REMOTE_CONTROL", "LOUNGE_SCREEN")) is True
    assert tv_in_lounge(status("LOUNGE_SCREEN") + status("REMOTE_CONTROL")) is False   # the newest counts
    assert tv_in_lounge(status("LOUNGE_SCREEN")[:60]) is None and tv_in_lounge("") is None

    async def look(*events):
        async def watch(address, heard):
            for e in events:
                heard(e)
            await asyncio.Event().wait()
        lights = L.Lights.__new__(L.Lights)
        lights.bulbs = {}
        sync = T.TVLightSync(lights, "tv", watch=watch)
        sync._show = lambda: asyncio.sleep(60)
        sync.start()
        found, said = await sync.sees(0.3), sync.summary()
        await sync.stop()
        return found, said

    found, said = asyncio.run(look({"tv": False}))
    assert found == "no tv" and "isn't connected" in said
    assert asyncio.run(look({"tv": True}))[0] == "no video"
    assert asyncio.run(look({"tv": True}, {"videoId": "v", "state": "1", "currentTime": "3"}))[0] == "video"


def test_one_lamp_can_follow_on_its_own(monkeypatch):
    shown, sent, told = [], [], []
    monkeypatch.setattr(T.Lamps, "show", lambda self, ip, colour, smooth=T.SMOOTH: shown.append((ip, colour)))

    class FakeTrack:
        def __init__(self, video_id):
            self.video_id = video_id

        async def follow(self, seconds):
            pass

        def forget_before(self, seconds):
            pass

        def at(self, seconds):
            return {"left": (255, 0, 0, 50), "right": (0, 0, 255, 50), "all": (9, 9, 9, 50)}

        async def close(self):
            pass

    async def watch(address, heard):
        heard({"tv": True})
        heard({"videoId": "vid", "currentTime": "3", "state": "1"})
        await asyncio.Event().wait()

    async def send(self, b):
        sent.append((b.name, b.on))
        b.reachable = True

    async def broadcast(msg):
        told.append(msg)
        return 1

    lights = L.Lights.__new__(L.Lights)
    lights._lock = asyncio.Lock()
    lights.bulbs = {"aa": L.Bulb("aa", "Fado", ip="10.0.0.10", on=True), "bb": L.Bulb("bb", "Lamp", ip="10.0.0.11")}
    monkeypatch.setattr(L.Lights, "_send", send)
    monkeypatch.setattr(main, "lights", lights)
    monkeypatch.setattr(main.hub, "broadcast", broadcast)
    monkeypatch.setenv("ASTRA_TV_ADDRESS", "192.0.2.5")

    def syncing():
        return [b["name"] for b in main.lights_message()["bulbs"] if b["sync"]]

    async def run():
        sync = T.TVLightSync(lights, "tv", watch=watch, track=FakeTrack)
        monkeypatch.setattr(main, "light_sync", sync)
        await main.switch_light_sync({"on": True, "bulbs": ["aa"]})
        await asyncio.sleep(0.25)
        assert syncing() == ["Fado"] and told[-1]["sync"] in ("waiting", "following")
        assert main.lights_message()["sync"] == "following"
        assert set(shown) == {("10.0.0.10", (9, 9, 9, 50))}      # alone: the whole picture, and only Fado
        # Changing the other lamp leaves the sync alone.
        await main.set_lights({"bulbs": ["bb"], "hue": 0.5})
        assert syncing() == ["Fado"] and sent == [("Lamp", True)]
        # Both, then one is taken off and goes back to how it was; the other carries on.
        assert "Lamp" in (await main.tool_tv_light_sync({"on": True, "bulb": "Lamp"}))["result"]
        shown.clear()
        await asyncio.sleep(0.25)
        assert {("10.0.0.10", (255, 0, 0, 50)), ("10.0.0.11", (0, 0, 255, 50))} <= set(shown)
        sent.clear()
        await main.switch_light_sync({"on": False, "bulbs": ["aa"]})
        assert syncing() == ["Lamp"] and sent == [("Fado", True)]
        # Turning the last one off ends the sync.
        await main.set_lights({"bulbs": ["bb"], "on": False})
        assert not sync.running and main.lights_message()["sync"] == "off"
        # An unknown lamp never means "all of them".
        await main.switch_light_sync({"on": True, "bulbs": ["zz"]})
        await main.switch_light_sync({"on": True, "bulbs": []})
        assert not sync.running
        assert not (await main.tool_tv_light_sync({"on": True, "bulb": "kitchen"}))["ok"]
    asyncio.run(run())
