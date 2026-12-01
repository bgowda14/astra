import json
import os
import time

import pytest

pytestmark = pytest.mark.filterwarnings("ignore")

from astra_core import camera as camera_mod, config, storage


def test_prune_removes_oldest_until_under_cap(tmp_path):
    for i in range(5):
        f = tmp_path / "2026" / f"day{i}" / "Cats" / f"{i}.mp4"
        f.parent.mkdir(parents=True)
        f.write_bytes(b"x" * 1000)
        os.utime(f, (1000 + i, 1000 + i))
    removed = storage.prune(tmp_path, cap_gb=2500 / 1e9)   # room for 2 files
    assert removed == 3
    left = sorted(p.name for p in tmp_path.rglob("*.mp4"))
    assert left == ["3.mp4", "4.mp4"]
    assert not (tmp_path / "2026" / "day0").exists()       # empty folders go too


class FakeMQTT:
    def __init__(self):
        self.sent = []

    async def publish(self, topic, payload):
        self.sent.append((topic, payload))


@pytest.fixture
def cam(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(config, "RECORDINGS_DIR", tmp_path / "Recordings")
    monkeypatch.setattr(config, "NTFY_TOPIC", "")
    c = camera_mod.Camera()
    c._client = FakeMQTT()
    return c


@pytest.mark.asyncio
async def test_modes_switch_frigate_and_persist(cam, tmp_path):
    assert cam.mode == "home"
    await cam.set_mode("away")
    assert ("frigate/room/detect/set", "ON") in cam._client.sent
    assert ("frigate/room/recordings/set", "ON") in cam._client.sent
    await cam.set_mode("HOME")
    assert cam._client.sent[-1] == ("frigate/room/snapshots/set", "OFF")
    assert json.loads((tmp_path / "camera.json").read_text())["mode"] == "home"
    with pytest.raises(ValueError):
        await cam.set_mode("party")


@pytest.mark.asyncio
async def test_topic_is_random_and_kept(cam, tmp_path):
    assert cam.topic.startswith("astra-") and len(cam.topic) > 20
    assert camera_mod.Camera().topic == cam.topic


def event(kind, label="person", fp=False, eid="e1"):
    return {"type": kind, "after": {"id": eid, "camera": "room", "label": label,
                                    "false_positive": fp, "has_clip": True, "start_time": time.time()}}


@pytest.mark.asyncio
async def test_person_alerts_only_when_away(cam, monkeypatch):
    alerts, clips = [], []

    async def fake_alert(eid):
        alerts.append(eid)

    async def fake_clip(eid, label, started):
        clips.append((eid, label))

    monkeypatch.setattr(cam, "_alert", fake_alert)
    monkeypatch.setattr(cam, "_save_clip", fake_clip)

    await cam._on_event(event("new"))                 # HOME: ignored
    await cam.set_mode("away")
    await cam._on_event(event("new", fp=True))        # not sure yet: ignored
    await cam._on_event(event("update"))              # sure: one alert
    await cam._on_event(event("update"))              # same person: no second push
    await cam._on_event(event("end"))
    await cam._on_event(event("new", eid="e2"))       # within a minute: no push
    import asyncio
    await asyncio.sleep(0)
    assert alerts == ["e1"]
    assert clips == [("e1", "person")]
    assert cam.last_person is not None


@pytest.mark.asyncio
async def test_cat_clips_are_spaced_out(cam, monkeypatch):
    clips = []

    async def fake_clip(eid, label, started):
        clips.append(eid)

    monkeypatch.setattr(cam, "_save_clip", fake_clip)
    await cam.set_mode("away")
    await cam._on_event(event("end", label="cat", eid="c1"))
    await cam._on_event(event("end", label="cat", eid="c2"))   # 10-minute gap not over
    import asyncio
    await asyncio.sleep(0)
    assert clips == ["c1"]


def test_summary_mentions_mode(cam):
    cam.frigate_online = True
    assert "HOME mode" in cam.summary()


@pytest.mark.asyncio
async def test_cat_clips_go_to_the_shared_drive(cam, tmp_path, monkeypatch):
    from datetime import datetime
    monkeypatch.setattr(config, "CAT_RECORDINGS_DIR", tmp_path / "AstraDrive" / "Cat Recordings")
    monkeypatch.setattr(camera_mod.Camera, "CLIP_READY_S", 0)

    async def fake_fetch(path, timeout=10):
        return b"v" * 20_000

    monkeypatch.setattr(cam, "fetch", fake_fetch)
    started = datetime(2026, 11, 17, 14, 5, 33).timestamp()
    await cam._save_clip("c1", "cat", started)
    clip = tmp_path / "AstraDrive" / "Cat Recordings" / "2026" / "2026-11 November" / "2026-11-17 (Tue)" / "14-05-33.mp4"
    assert clip.exists()
    await cam._save_clip("p1", "person", started)
    assert (tmp_path / "Recordings" / "2026" / "2026-11 November" / "2026-11-17 (Tue)" / "Alerts" / "14-05-33.mp4").exists()


def test_building_network_is_refused(monkeypatch):
    from astra_core import main
    from astra_core.main import arrived_from_home
    monkeypatch.setattr(main, "TRUSTED_LOCAL", main.TRUSTED_LOCAL | {"100.64.0.10"})
    assert arrived_from_home({"server": ("100.64.0.10", 8000)})      # Tailscale
    assert arrived_from_home({"server": ("10.42.0.1", 8000)})          # Astra Home
    assert arrived_from_home({"server": ("127.0.0.1", 8000)})
    assert not arrived_from_home({"server": ("100.64.9.197", 8000)})   # building network


class FakeLens:
    """Stands in for the Tapo camera's privacy switch."""

    def __init__(self, fail=False):
        self.privacy = False
        self.fail = fail
        self.calls = []

    def __call__(self, enabled):
        if self.fail:
            raise RuntimeError("Invalid authentication data")
        self.calls.append(enabled)
        self.privacy = enabled
        return enabled


@pytest.mark.asyncio
async def test_home_turns_privacy_on_and_away_turns_it_off(cam, monkeypatch):
    lens = FakeLens()
    monkeypatch.setattr(cam, "_set_privacy_blocking", lens)
    await cam.set_mode("home")
    assert lens.privacy is True and cam.privacy is True
    await cam.set_mode("away")
    assert lens.privacy is False and cam.state()["privacy"] is False


@pytest.mark.asyncio
async def test_away_lifts_privacy_before_frigate_watches(cam, monkeypatch):
    order = []
    monkeypatch.setattr(cam, "_set_privacy_blocking", lambda on: order.append(("privacy", on)) or on)
    orig = cam._client.publish

    async def publish(topic, payload):
        order.append(("frigate", payload))
        await orig(topic, payload)

    cam._client.publish = publish
    await cam.set_mode("away")
    assert order[0] == ("privacy", False) and order[1] == ("frigate", "ON")
    order.clear()
    await cam.set_mode("home")
    assert order[0] == ("frigate", "OFF") and order[-1] == ("privacy", True)


@pytest.mark.asyncio
async def test_live_view_lifts_privacy_then_restores_it(cam, monkeypatch):
    lens = FakeLens()
    monkeypatch.setattr(cam, "_set_privacy_blocking", lens)
    await cam.set_mode("home")
    state = await cam.start_live()
    assert state["live"] and lens.privacy is False
    await cam.stop_live()
    assert lens.privacy is True and not cam.live


@pytest.mark.asyncio
async def test_failed_login_is_reported_not_hidden(cam, monkeypatch):
    monkeypatch.setattr(cam, "_set_privacy_blocking", FakeLens(fail=True))
    await cam.set_mode("home")
    assert cam.privacy is None and cam.privacy_error
    state = await cam.start_live()
    assert state["privacy"] is None and state["privacy_error"]   # unknown lens is reported, not faked


def test_live_relay_only_when_privacy_is_off(monkeypatch):
    from astra_core import main
    monkeypatch.setattr(main, "TRUSTED_LOCAL", main.TRUSTED_LOCAL | {"100.64.0.10"})

    class Scope:
        scope = {"server": ("100.64.0.10", 8000)}

    c = camera_mod.Camera()
    monkeypatch.setattr(main, "camera", c)
    c.privacy = True
    assert not main.live_allowed(Scope())
    c.privacy = False
    assert main.live_allowed(Scope())
    Scope.scope = {"server": ("100.64.9.197", 8000)}     # building network
    assert not main.live_allowed(Scope())



def test_cutoff_order_and_tapo_is_only_a_bonus(cam, monkeypatch):
    calls = []
    net = {"state": "open"}

    def fake_net(action):
        calls.append(("net", action))
        if action == "block":
            net["state"] = "blocked"
        elif action == "unblock":
            net["state"] = "open"
        return net["state"]

    def fake_tapo(enabled):
        calls.append(("tapo", enabled))
        raise Exception("Invalid authentication data")      # Tapo login broken

    monkeypatch.setattr(cam, "_net", fake_net)
    monkeypatch.setattr(cam, "_set_tapo", fake_tapo)
    monkeypatch.setattr(cam, "_tapo_login", lambda: "pw")

    assert cam._set_privacy_blocking(True) is True             # private despite Tapo failing
    assert calls == [("net", "status"), ("tapo", True), ("net", "block")]
    calls.clear()
    assert cam._set_privacy_blocking(False) is False
    assert calls == [("net", "unblock")]                       # rejected login isn't retried at once
    calls.clear()
    assert cam._set_privacy_blocking(True) is True
    assert ("tapo", True) not in calls                         # still backing off


def test_no_cutoff_installed_is_reported(cam, monkeypatch):
    def broken(action):
        raise RuntimeError("the camera cutoff isn't set up yet")
    monkeypatch.setattr(cam, "_net", broken)
    import asyncio
    asyncio.run(cam._sync_privacy())
    assert cam.privacy is None and "isn't set up" in cam.privacy_error


@pytest.mark.asyncio
async def test_a_missing_clip_while_away_restarts_the_recorder_once(cam, monkeypatch):
    restarts, pushes = [], []

    async def nothing(path, timeout=10):
        return None

    async def restart():
        restarts.append(1)
        return True

    async def push(title, message, image=None):
        pushes.append(message)

    async def no_wait(seconds):
        pass

    monkeypatch.setattr(cam, "fetch", nothing)
    monkeypatch.setattr(cam, "restart_recorder", restart)
    monkeypatch.setattr(cam, "push", push)
    monkeypatch.setattr(camera_mod.asyncio, "sleep", no_wait)
    cam.mode = "home"                       # came home: the missing clip is expected
    await cam._save_clip("e1", "person", time.time())
    assert not restarts and not pushes
    cam.mode = "away"
    await cam._save_clip("e2", "person", time.time())
    await cam._save_clip("e3", "cat", time.time())
    assert len(restarts) == 1 and len(pushes) == 1 and "restarting" in pushes[0]
