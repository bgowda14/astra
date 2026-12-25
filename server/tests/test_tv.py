import asyncio
import json

import httpx
import pytest
from fastapi.testclient import TestClient

from astra_core import commands, config, main, spotify as sp, tv as tvmod, youtube_cast

VIDEO = "dQw4w9WgXcQ"


class FakeBridge:
    """Just enough of the Couch TV bridge and of YouTube's search."""

    def __init__(self):
        self.calls = []          # (method, path, body)
        self.power = "on"
        self.muted = False
        self.playing = None
        self.down = False
        self.wakes = True
        self.youtube_status = 200
        self.searches = []       # (params, key header)
        self.launch_failures = 0
        self.cast = []           # (video id, TV address)
        self.casts = True
        self.skips = []
        self.youtube_loaded = False
        self.results = [
            self.item("AAAAAAAAAAA", "Tum Hi Ho (Cover) &amp; more", "Some Singer"),
            self.item(VIDEO, "Tum Hi Ho", "Arijit Singh - Topic"),
        ]

    @staticmethod
    def item(vid, title, channel):
        return {"id": {"videoId": vid}, "snippet": {"title": title, "channelTitle": channel}}

    def now(self):
        return {"ok": True, "tv_connected": self.power == "on", "power": self.power, "app": None,
                "volume": {"level": 15, "max": 100, "muted": self.muted, "known": True}, "playing": self.playing}

    def __call__(self, request: httpx.Request) -> httpx.Response:
        if request.url.host == "www.googleapis.com":
            assert "key" not in request.url.params   # never in the address
            self.searches.append((dict(request.url.params), request.headers.get("X-Goog-Api-Key")))
            return httpx.Response(self.youtube_status, json={"items": self.results})
        if self.down:
            raise httpx.ConnectError("refused", request=request)
        assert "origin" not in request.headers
        path = request.url.path
        body = json.loads(request.content) if request.content else None
        if request.method == "POST":
            assert request.headers["content-type"] == "application/json"
        self.calls.append((request.method, path, body))
        if path == "/api/now":
            return httpx.Response(200, json=self.now())
        if path == "/api/power":
            if body["state"] == "on" and not self.wakes:
                return httpx.Response(503, json={"ok": False, "error_key": "err_tv_did_not_wake",
                                                  "error": "the TV did not wake over the network"})
            self.power = "on" if body["state"] == "on" else "standby"
            return httpx.Response(200, json={"ok": True, "power": "on" if self.power == "on" else "off"})
        if path == "/api/volume":
            if body.get("action") == "mute":
                self.muted = not self.muted
            return httpx.Response(200, json={"ok": True, "volume": self.now()["volume"]})
        if path == "/api/launch" and self.launch_failures:
            self.launch_failures -= 1
            return httpx.Response(500, json={"ok": False, "error": "bridge error: DIAL YouTube said 503"})
        if path == "/api/play":
            return httpx.Response(200, json={"ok": True, "title": body["title"], "service": "netflix", "note": None})
        return httpx.Response(200, json={"ok": True})

    def posts(self, path):
        return [b for m, p, b in self.calls if m == "POST" and p == path]


@pytest.fixture
def bridge():
    return FakeBridge()


@pytest.fixture
def tv(bridge, monkeypatch):
    monkeypatch.delenv("COUCH_TV_URL", raising=False)
    monkeypatch.setenv("YOUTUBE_API_KEY", "test-key")

    async def no_fallback(query):
        raise AssertionError("yt-dlp shouldn't be needed")

    async def cast(video_id, address):
        bridge.cast.append((video_id, address))
        if not bridge.casts:
            raise youtube_cast.CastError("no")

    monkeypatch.setenv("ASTRA_TV_ADDRESS", "192.0.2.5")
    async def skip(direction, address):
        bridge.skips.append(direction)
        return bridge.youtube_loaded

    made = tvmod.TV(transport=httpx.MockTransport(bridge), search_fallback=no_fallback, cast=cast, skip=skip)
    monkeypatch.setattr(main, "tv", made)
    return made


# ---------- YouTube ----------

@pytest.mark.asyncio
async def test_youtube_search_then_play_picks_the_topic_upload(tv, bridge):
    result = await tv.play_youtube("Tum Hi Ho")
    params, key = bridge.searches[0]
    assert key == "test-key" and params["videoCategoryId"] == "10" and params["type"] == "video"
    assert bridge.posts("/api/launch") == [{"app": "youtube"}]
    assert bridge.cast == [(VIDEO, "192.0.2.5")]
    assert result["playing"] == "Tum Hi Ho" and result["channel"] == "Arijit Singh"
    assert not bridge.posts("/api/power")   # it was already on


@pytest.mark.asyncio
async def test_youtube_wakes_a_sleeping_tv_and_retries_once(tv, bridge, monkeypatch):
    async def no_wait(_):
        pass
    monkeypatch.setattr(tvmod.asyncio, "sleep", no_wait)
    bridge.power, bridge.launch_failures = "standby", 1
    await tv.play_youtube("pasta recipe", music=False)
    assert "videoCategoryId" not in bridge.searches[0][0]
    assert bridge.posts("/api/power") == [{"state": "on"}] and len(bridge.posts("/api/launch")) == 2


@pytest.mark.asyncio
@pytest.mark.parametrize("key,status", [("", 200), ("test-key", 403)])
async def test_youtube_falls_back_to_yt_dlp(bridge, monkeypatch, key, status):
    monkeypatch.setenv("YOUTUBE_API_KEY", key)
    bridge.youtube_status = status

    async def fallback(query):
        return [{"id": "BBBBBBBBBBB", "title": "Tum Hi Ho (Official Video)", "channel": "T-Series"}]

    async def cast(video_id, address):
        bridge.cast.append((video_id, address))

    made = tvmod.TV(transport=httpx.MockTransport(bridge), search_fallback=fallback, cast=cast)
    await made.play_youtube("Tum Hi Ho")
    assert bridge.cast[0][0] == "BBBBBBBBBBB"


@pytest.mark.asyncio
async def test_nothing_found_never_wakes_the_tv(bridge, monkeypatch):
    monkeypatch.setenv("YOUTUBE_API_KEY", "")
    bridge.power = "off"

    async def nothing(query):
        return []

    made = tvmod.TV(transport=httpx.MockTransport(bridge), search_fallback=nothing)
    with pytest.raises(tvmod.TVError, match="couldn't find"):
        await made.play_youtube("zzzz")
    assert [c[1] for c in bridge.calls] == ["/api/now"]      # looked, touched nothing


@pytest.mark.asyncio
async def test_search_and_getting_youtube_ready_overlap_when_the_tv_is_on(bridge, monkeypatch):
    monkeypatch.setenv("YOUTUBE_API_KEY", "")
    order = []

    async def slow_search(query):
        order.append("search starts")
        await asyncio.sleep(0.05)
        order.append("search ends")
        return [{"id": VIDEO, "title": "Tum Hi Ho", "channel": "Arijit Singh"}]

    async def cast(video_id, address):
        order.append("cast")

    real_open = tvmod.TV.open_app

    async def open_app(self, app):
        order.append("open youtube")
        return await real_open(self, app)

    monkeypatch.setattr(tvmod.TV, "open_app", open_app)
    made = tvmod.TV(transport=httpx.MockTransport(bridge), search_fallback=slow_search, cast=cast)
    await made.play_youtube("Tum Hi Ho")
    assert order.index("open youtube") < order.index("search ends") < order.index("cast")


@pytest.mark.asyncio
async def test_answers_before_the_tv_confirms_and_reports_a_late_failure(bridge, monkeypatch):
    monkeypatch.setenv("YOUTUBE_API_KEY", "")
    monkeypatch.setattr(tvmod, "CONFIRM_WAIT_S", 0.01)
    said = []

    async def search(query):
        return [{"id": VIDEO, "title": "Tum Hi Ho", "channel": "Arijit Singh"}]

    async def never_starts(video_id, address):
        await asyncio.sleep(0.05)
        raise youtube_cast.CastError("the TV never reported the video")

    async def say(text):
        said.append(text)

    made = tvmod.TV(transport=httpx.MockTransport(bridge), search_fallback=search, cast=never_starts)
    made.on_failure = say
    result = await made.play_youtube("Tum Hi Ho")
    assert result["playing"] == "Tum Hi Ho" and said == []
    await asyncio.sleep(0.1)
    assert said and "couldn't start the video" in said[0]


def test_a_cover_is_fine_when_asked_for():
    found = [{"id": "1", "title": "Song (Official Video)", "channel": "Band"},
             {"id": "2", "title": "Song cover", "channel": "Fan"}]
    assert tvmod.pick_video(found, "song")["id"] == "1"
    assert tvmod.pick_video(found[::-1], "song")["id"] == "1"


# ---------- the bridge ----------

@pytest.mark.asyncio
async def test_bridge_down_says_so(tv, bridge):
    bridge.down = True
    with pytest.raises(tvmod.TVError, match="I can't reach the TV right now"):
        await tv.volume("up")
    assert "can't be reached" in tv.summary()


@pytest.mark.asyncio
async def test_a_tv_that_will_not_wake(tv, bridge):
    bridge.power, bridge.wakes = "standby", False
    with pytest.raises(tvmod.TVError, match="didn't wake up"):
        await tv.power("on")


@pytest.mark.asyncio
async def test_mute_never_unmutes(tv, bridge):
    bridge.muted = True
    await tv.mute(True)
    assert bridge.muted and not bridge.posts("/api/volume")
    await tv.mute(False)
    assert not bridge.muted


@pytest.mark.asyncio
async def test_a_set_volume_reports_the_new_number(tv, bridge):
    assert (await tv.volume(level=40))["level"] == 40   # the bridge still answers with the old one


@pytest.mark.asyncio
async def test_off_when_already_off_presses_nothing(tv, bridge):
    bridge.power = "standby"
    assert await tv.power("off") == "off"
    assert not bridge.posts("/api/power")


@pytest.mark.asyncio
async def test_power_cannot_be_pressed_as_a_plain_key(tv, bridge):
    with pytest.raises(tvmod.TVError):
        await tv.key("power")
    assert not bridge.calls


@pytest.mark.asyncio
async def test_play_a_show(tv, bridge):
    result = await tv.play_show("Suits", "Netflix")
    assert bridge.posts("/api/play") == [{"title": "Suits", "service": "netflix"}] and result["service"] == "netflix"


# ---------- fast commands (no AI) ----------

@pytest.mark.parametrize("said,expected", [
    ("TV on", ("power", "on", None)),
    ("Astra, turn off the TV", ("power", "off", None)),
    ("turn the television on please", ("power", "on", None)),
    ("Astra, turn the TV volume up", ("volume", "up", None)),
    ("turn up the TV", ("volume", "up", None)),
    ("TV louder", ("volume", "up", None)),
    ("make the TV quieter", ("volume", "down", None)),
    ("turn the volume down on the TV", ("volume", "down", None)),
    ("set the TV volume to 20", ("volume", "level", 20)),
    ("Astra, mute the TV", ("volume", "mute", None)),
    ("unmute the T.V.", ("volume", "unmute", None)),
    ("pause the TV", ("key", "pause", None)),
    ("resume the TV", ("key", "play", None)),
    ("TV home", ("key", "home", None)),
])
def test_tv_commands(said, expected):
    assert commands.tv_command(said) == expected


@pytest.mark.parametrize("said", [
    "is the TV on?", "play Suits on the TV", "play Blinding Lights on Spotify on the TV", "louder", "pause",
    "volume up", "turn the lights off", "remind me to turn off the TV at 9", "what's on TV tonight",
])
def test_everything_else_goes_on_as_before(said):
    assert commands.tv_command(said) is None


def test_bare_words_need_the_tv_to_be_what_is_playing():
    playing = {"power": "on", "playing": {"state": "playing"}}
    assert commands.bare_tv_command("pause", playing, False) == ("key", "pause", None)
    assert commands.bare_tv_command("louder", playing, False) == ("volume", "up", None)
    assert commands.bare_tv_command("pause", playing, True) is None            # phone music wins
    assert commands.bare_tv_command("pause", {"power": "on", "playing": None}, False) is None
    assert commands.bare_tv_command("pause", {"power": "standby", "playing": {"state": "playing"}}, False) is None
    paused = {"power": "on", "playing": {"state": "paused"}}
    assert commands.bare_tv_command("resume", paused, False) == ("key", "play", None)


@pytest.mark.asyncio
async def test_fast_path_acts_and_answers(tv, bridge):
    assert await main.tv_fast("mute the TV") == "TV muted." and bridge.muted
    assert await main.tv_fast("TV volume up") == "TV volume up."
    assert bridge.posts("/api/volume")[-1] == {"action": "up", "steps": tvmod.VOLUME_STEPS}
    assert await main.tv_fast("pause") is None          # the TV isn't playing anything
    assert await main.tv_fast("what time is it") is None
    bridge.down = True
    assert await main.tv_fast("TV off") == tvmod.UNREACHABLE


@pytest.mark.asyncio
async def test_a_slow_wake_answers_first_and_reports_failure_later(tv, monkeypatch):
    said = []

    async def slow(state):
        await asyncio.sleep(0.05)
        raise tvmod.TVError("The TV didn't wake up.")

    async def announce(text):
        said.append(text)

    monkeypatch.setattr(main, "TV_PATIENCE_S", 0.01)
    monkeypatch.setattr(main, "announce", announce)
    monkeypatch.setattr(tv, "power", slow)
    assert await main.tv_fast("TV on") == "Turning the TV on."
    await asyncio.sleep(0.1)
    assert said == ["The TV didn't wake up."]


@pytest.mark.asyncio
async def test_the_brains_tool(tv, bridge):
    assert (await main.tool_tv({"action": "play_youtube", "query": "Tum Hi Ho"}))["playing"] == "Tum Hi Ho"
    assert (await main.tool_tv({"action": "key", "keys": ["down", "ok"]}))["ok"]
    assert (await main.tool_tv({"action": "dance"}))["ok"] is False


@pytest.mark.asyncio
async def test_a_video_that_wont_start_is_admitted(tv, bridge):
    bridge.casts = False
    result = await main.tool_tv({"action": "play_youtube", "query": "Tum Hi Ho"})
    assert result["ok"] is False and "couldn't start the video" in result["error"]


class FakeLounge:
    """The TV's YouTube page and the cast service. The app ignores the first `deaf` requests."""

    def __init__(self, deaf=0):
        self.deaf, self.sent = deaf, []

    def __call__(self, request):
        path = request.url.path
        if path == "/ws/apps/YouTube":
            return httpx.Response(200, text="<service><screenId>abc123</screenId></service>")
        if path.endswith("get_lounge_token_batch"):
            return httpx.Response(200, json={"screens": [{"loungeToken": "tok"}]})
        body = request.content.decode()
        if request.method == "GET":
            video = "AAAAAAAAAAA" if len(self.sent) <= self.deaf else VIDEO
            return httpx.Response(200, text='99\n[[5,["nowPlaying",{"videoId":"%s","state":"1"}]]\n]\n' % video)
        if "req0__sc" in body:
            self.sent.append(body)
        return httpx.Response(200, text='50\n[[0,["c","SID1","",8]],[1,["S","GS1"]]]\n')


@pytest.mark.asyncio
async def test_cast_asks_again_until_the_tv_plays_it():
    lounge = FakeLounge(deaf=1)
    await youtube_cast.play(VIDEO, "192.0.2.5", transport=httpx.MockTransport(lounge), pause=0)
    assert len(lounge.sent) == 2 and f"req0_videoId={VIDEO}" in lounge.sent[0]


@pytest.mark.asyncio
async def test_cast_gives_up():
    lounge = FakeLounge(deaf=10**9)
    with pytest.raises(youtube_cast.CastError):
        await youtube_cast.play(VIDEO, "192.0.2.5", transport=httpx.MockTransport(lounge),
                                patience=0.2, pause=0.05)


@pytest.mark.asyncio
async def test_next_skips_in_youtube_and_otherwise_presses_the_tv(tv, bridge):
    await tv.key("next")
    assert bridge.posts("/api/key") == [{"key": "next"}]
    bridge.youtube_loaded = True
    await tv.key("previous")
    assert bridge.skips == ["next", "previous"] and len(bridge.posts("/api/key")) == 1


@pytest.mark.asyncio
@pytest.mark.parametrize("visible,expected", [(None, True), ("3201606009684", False)])
async def test_skip_only_when_youtube_is_what_is_open(visible, expected):
    lounge = FakeLounge()

    def tv_and_lounge(request):
        if request.url.port == 8001:
            return httpx.Response(200, json={"running": True, "visible": request.url.path.endswith(str(visible))})
        return lounge(request)

    done = await youtube_cast.skip("next", "192.0.2.5", transport=httpx.MockTransport(tv_and_lounge))
    assert done is expected
    assert any("req0__sc=next" in body for body in lounge.sent) is expected


# ---------- Spotify on the TV ----------

class FakeConnect:
    def __init__(self, appears_after):
        self.appears_after, self.asked, self.played = appears_after, 0, []

    def __call__(self, request):
        path = request.url.path
        if path == "/v1/me/player/devices":
            self.asked += 1
            devices = [{"id": "d-phone", "name": "Display iPhone", "type": "Smartphone"}]
            if self.appears_after is not None and self.asked > self.appears_after:
                devices.append({"id": "d-tv", "name": "Astra tv", "type": "TV"})
            return httpx.Response(200, json={"devices": devices})
        if path == "/v1/search":
            return httpx.Response(200, json={"tracks": {"items": [
                {"uri": "spotify:track:t1", "name": "Blinding Lights", "artists": [{"name": "The Weeknd"}]}]}})
        if path == "/v1/me/player/play":
            self.played.append(dict(request.url.params))
        return httpx.Response(204)


def signed_in_spotify(monkeypatch, tmp_path, fake):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.delenv("ASTRA_SPOTIFY_TV_DEVICE", raising=False)
    (tmp_path / "spotify.json").write_text(json.dumps(
        {"client_id": "a" * 32, "refresh_token": "rt", "access_token": "at", "expires_at": 9e12}))

    async def no_refresh(self):
        return {}
    monkeypatch.setattr(sp.Spotify, "_after_change", no_refresh)
    music = sp.Spotify(transport=httpx.MockTransport(fake))
    monkeypatch.setattr(main, "spotify", music)
    return music


@pytest.mark.asyncio
async def test_waits_for_the_tv_to_appear_then_plays_there(tv, bridge, monkeypatch, tmp_path):
    fake = FakeConnect(appears_after=2)
    music = signed_in_spotify(monkeypatch, tmp_path, fake)
    real = music.tv_device
    monkeypatch.setattr(music, "tv_device", lambda: real(wait=1, every=0.01))
    result = await main.tool_music({"action": "play", "query": "Blinding Lights", "where": "tv"})
    assert result["ok"] and result["playing"] == "Blinding Lights by The Weeknd"
    assert bridge.posts("/api/launch") == [{"app": "spotify"}]
    assert fake.asked == 3 and fake.played == [{"device_id": "d-tv"}]


@pytest.mark.asyncio
async def test_the_tv_never_appears(tv, monkeypatch, tmp_path):
    fake = FakeConnect(appears_after=None)
    music = signed_in_spotify(monkeypatch, tmp_path, fake)
    with pytest.raises(sp.SpotifyError, match="didn't show up"):
        await music.tv_device(wait=0.03, every=0.01)
    assert not fake.played


@pytest.mark.asyncio
async def test_not_signed_in_still_opens_spotify_on_the_tv(tv, bridge, monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "spotify", sp.Spotify())
    result = await main.tool_music({"action": "play", "query": "Blinding Lights", "where": "tv"})
    assert not result["ok"] and "pick the song on the TV" in result["error"]
    assert bridge.posts("/api/launch") == [{"app": "spotify"}]
    assert (await main.tool_music({"action": "pause", "where": "tv"}))["ok"]
    assert bridge.posts("/api/key") == [{"key": "pause"}]


# ---------- the app's buttons ----------

def test_remote_buttons_go_through_astra(tv, bridge):
    client = TestClient(main.app)
    assert client.post("/tv/volume", json={"action": "down"}).json()["ok"]
    assert client.post("/tv/key", json={"key": "play"}).json()["ok"]
    assert client.post("/tv/power", json={"state": "off"}).json() == {"ok": True, "power": "off"}
    assert client.get("/tv/status").json()["on"] is False
    assert client.post("/tv/key", content='{"key":"ok"}', headers={"content-type": "text/plain"}).status_code == 415
    assert client.post("/tv/key", json={"key": "power"}).status_code == 502
    bridge.down = True
    assert client.post("/tv/key", json={"key": "ok"}).json() == {"ok": False, "error": tvmod.UNREACHABLE}


# ---------- TizenTube ----------

TIZENTUBE = youtube_cast.TIZENTUBE_ID


def tizentube_in_front(bridge, monkeypatch, tmp_path, visible=True):
    """A TV with TizenTube installed; `visible` says whether it is on screen."""
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.delenv("ASTRA_TIZENTUBE_ID", raising=False)
    monkeypatch.setenv("ASTRA_TV_ADDRESS", "192.0.2.5")
    state = {"visible": visible}

    def handle(request):
        if request.url.port == 8001:
            return httpx.Response(200, json={"running": True, "visible": state["visible"]})
        if request.url.path == "/api/launch":
            state["visible"] = True
        return bridge(request)

    return handle


def link(tmp_path, screen="screen-1"):
    (tmp_path / "tv_screen.json").write_text(json.dumps({"screen_id": screen}))


def make_tv(handle, bridge, seen, casts=True):
    async def cast(video_id, address, screen_id=""):
        seen.append((video_id, screen_id))
        if not casts:
            raise youtube_cast.CastError("no")

    async def no_fallback(query):
        raise AssertionError("yt-dlp shouldn't be needed")

    return tvmod.TV(transport=httpx.MockTransport(handle), search_fallback=no_fallback, cast=cast)


@pytest.mark.asyncio
@pytest.mark.parametrize("visible", [True, False])
async def test_linked_tizentube_gets_the_song(bridge, monkeypatch, tmp_path, visible):
    monkeypatch.setenv("YOUTUBE_API_KEY", "test-key")
    handle = tizentube_in_front(bridge, monkeypatch, tmp_path, visible)
    link(tmp_path)
    seen = []
    result = await make_tv(handle, bridge, seen).play_youtube("Tum Hi Ho")
    assert result["on"] == "TizenTube on the TV" and seen == [(VIDEO, "screen-1")]
    # Opened by its own id (the bridge's "tizentube" means TizenBrew), and only when it wasn't showing.
    assert bridge.posts("/api/launch") == ([] if visible else [{"app": TIZENTUBE}])


@pytest.mark.asyncio
async def test_unlinked_tizentube_is_admitted_at_once(bridge, monkeypatch, tmp_path):
    monkeypatch.setenv("YOUTUBE_API_KEY", "test-key")
    handle = tizentube_in_front(bridge, monkeypatch, tmp_path)
    seen = []
    with pytest.raises(tvmod.TVError, match="not linked"):
        await make_tv(handle, bridge, seen).play_youtube("Tum Hi Ho")
    assert not seen and not bridge.posts("/api/launch")


@pytest.mark.asyncio
async def test_a_stale_link_says_how_to_fix_it(bridge, monkeypatch, tmp_path):
    monkeypatch.setenv("YOUTUBE_API_KEY", "test-key")
    handle = tizentube_in_front(bridge, monkeypatch, tmp_path)
    link(tmp_path)
    with pytest.raises(tvmod.TVError, match="link it again"):
        await make_tv(handle, bridge, [], casts=False).play_youtube("Tum Hi Ho")


@pytest.mark.asyncio
async def test_open_tizentube_uses_its_own_id(tv, bridge, monkeypatch):
    monkeypatch.delenv("ASTRA_TIZENTUBE_ID", raising=False)
    assert await tv.open_app("tizentube") == "TizenTube"
    assert bridge.posts("/api/launch") == [{"app": TIZENTUBE}]


@pytest.mark.asyncio
async def test_youtube_means_tizentube_when_the_tv_has_it(tv, bridge, monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.delenv("ASTRA_TIZENTUBE_ID", raising=False)
    link(tmp_path)
    assert await tv.open_app("YouTube") == "TizenTube"
    assert await tv.open_app("youtube app") == "YouTube"
    assert bridge.posts("/api/launch") == [{"app": TIZENTUBE}, {"app": "youtube"}]


@pytest.mark.asyncio
async def test_cast_and_skip_use_the_linked_screen():
    lounge, asked = FakeLounge(), []

    def handle(request):
        asked.append(request.url.path)
        if request.url.port == 8001:
            return httpx.Response(200, json={"running": True, "visible": request.url.path.endswith(TIZENTUBE)})
        if request.url.path.endswith("get_lounge_token_batch"):
            assert b"screen_ids=screen-1" in request.content
        return lounge(request)

    transport = httpx.MockTransport(handle)
    await youtube_cast.play(VIDEO, "192.0.2.5", transport=transport, pause=0, screen_id="screen-1")
    assert await youtube_cast.skip("next", "192.0.2.5", transport=transport, screen_id="screen-1")
    assert "/ws/apps/YouTube" not in asked
    # Not linked: the YouTube app hidden behind TizenTube must not be skipped.
    assert not await youtube_cast.skip("next", "192.0.2.5", transport=transport)


@pytest.mark.asyncio
async def test_linking_saves_the_screen_privately(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    sent = []

    def lounge(request):
        sent.append(request.content)
        if b"111111111111" in request.content:
            return httpx.Response(404, text="Not Found")
        return httpx.Response(200, json={"screen": {"screenId": "screen-9", "loungeToken": "t"}})

    transport = httpx.MockTransport(lounge)
    await youtube_cast.pair("123 456 789 012", transport=transport)
    assert sent == [b"pairing_code=123456789012"] and youtube_cast.linked_screen() == "screen-9"
    assert (tmp_path / "tv_screen.json").stat().st_mode & 0o777 == 0o600
    for bad in ("111111111111", "hello", ""):
        with pytest.raises(youtube_cast.CastError):
            await youtube_cast.pair(bad, transport=transport)
    assert youtube_cast.linked_screen() == "screen-9"   # a bad code doesn't undo a good link


def test_the_link_page(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)

    async def pair(code):
        if code != "123":
            raise youtube_cast.CastError("nope")

    monkeypatch.setattr(youtube_cast, "pair", pair)
    client = TestClient(main.app)
    assert "Not linked yet" in client.get("/tv/link").text
    assert client.post("/tv/link", json={"code": "123"}).json() == {"ok": True}
    assert client.post("/tv/link", json={"code": "9"}).json() == {"ok": False, "error": "nope"}
    assert client.post("/tv/link", content='{"code":"123"}', headers={"content-type": "text/plain"}).status_code == 415
    link(tmp_path)
    assert "is linked" in client.get("/tv/link").text


@pytest.mark.asyncio
async def test_without_spotify_music_goes_to_the_tv(tv, bridge, monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "spotify", sp.Spotify())
    assert (await main.tool_music({"action": "pause"}))["ok"]
    assert bridge.posts("/api/key") == [{"key": "pause"}]
    assert (await main.tool_music({"action": "play", "query": "Tum Hi Ho"}))["playing"] == "Tum Hi Ho"
