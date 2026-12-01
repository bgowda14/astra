import json
import os
import stat
import time
from urllib.parse import parse_qs, urlparse

import httpx
import pytest

from astra_core import config, spotify as sp

CID = "a" * 32


class FakeSpotify:
    """Just enough of accounts.spotify.com and api.spotify.com."""

    def __init__(self):
        self.calls = []
        self.context = "spotify:playlist:p1"
        self.playing = True
        self.devices = [{"id": "d-phone", "name": "Display iPhone", "type": "Smartphone",
                         "is_active": False, "supports_volume": False}]
        self.play_offset_fails = False
        self.tokens = 0

    def track(self, n):
        return {"uri": f"spotify:track:t{n}", "name": f"Song {n}", "duration_ms": 200000,
                "artists": [{"name": f"Artist {n}"}],
                "album": {"name": "Album", "images": [{"url": f"https://i/{n}.jpg", "width": 300}]}}

    def __call__(self, request: httpx.Request) -> httpx.Response:
        path, q = request.url.path, dict(request.url.params)
        self.calls.append((request.method, path, q, request.content.decode() if request.content else ""))
        if path == "/api/token":
            self.tokens += 1
            form = parse_qs(request.content.decode())
            assert form["client_id"] == [CID]
            if form["grant_type"] == ["authorization_code"]:
                assert form["code_verifier"][0]
            return httpx.Response(200, json={"access_token": f"at{self.tokens}", "expires_in": 3600,
                                              "refresh_token": "rt"})
        assert request.headers["Authorization"].startswith("Bearer at")
        if path == "/v1/me/player" and request.method == "GET":
            return httpx.Response(200, json={"is_playing": self.playing, "progress_ms": 1000, "item": self.track(1),
                                              "device": {"name": "Display iPhone", "supports_volume": False},
                                              "context": {"uri": self.context}, "shuffle_state": False})
        if path == "/v1/me/player/queue":
            return httpx.Response(200, json={"queue": [self.track(n) for n in (2, 3, 4)]})
        if path == "/v1/me/player/devices":
            return httpx.Response(200, json={"devices": self.devices})
        if path == "/v1/me/player/play" and self.play_offset_fails and "offset" in self.calls[-1][3]:
            return httpx.Response(400, json={"error": {"status": 400, "message": "Not in context"}})
        if path == "/v1/search":
            kind = q["type"]
            item = self.track(9) if kind == "track" else {"uri": f"spotify:{kind}:x", "name": "Arijit Singh"}
            return httpx.Response(200, json={kind + "s": {"items": [item]}})
        return httpx.Response(204)


@pytest.fixture
def fake():
    return FakeSpotify()


@pytest.fixture
def music(tmp_path, monkeypatch, fake):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.delenv("ASTRA_SPOTIFY_CLIENT_ID", raising=False)
    monkeypatch.delenv("ASTRA_SPOTIFY_DEVICE", raising=False)
    monkeypatch.setattr(sp.Spotify, "_after_change", lambda self: self.refresh())
    return sp.Spotify(transport=httpx.MockTransport(fake))


async def sign_in(music):
    music.set_client_id(CID)
    url = urlparse(music.login_url())
    q = parse_qs(url.query)
    assert q["code_challenge_method"] == ["S256"] and q["redirect_uri"] == [sp.REDIRECT_URI]
    await music.finish_from_url(f"{sp.REDIRECT_URI}?code=abc&state={q['state'][0]}")


@pytest.mark.asyncio
async def test_sign_in_is_saved_privately(music, tmp_path):
    assert not music.signed_in
    await sign_in(music)
    assert music.signed_in
    saved = tmp_path / "spotify.json"
    assert stat.S_IMODE(os.stat(saved).st_mode) == 0o600
    assert json.loads(saved.read_text())["refresh_token"] == "rt"


@pytest.mark.asyncio
async def test_old_sign_in_link_is_refused(music):
    music.set_client_id(CID)
    music.login_url()
    with pytest.raises(sp.SpotifyError):
        await music.finish_login("abc", "not-the-state")


def test_client_id_is_checked(music):
    with pytest.raises(sp.SpotifyError):
        music.set_client_id("my password")


@pytest.mark.asyncio
async def test_now_playing_and_up_next(music):
    await sign_in(music)
    s = await music.refresh()
    assert s["playing"] and s["track"]["title"] == "Song 1" and s["track"]["art"] == "https://i/1.jpg"
    assert [t["title"] for t in s["queue"]] == ["Song 2", "Song 3", "Song 4"]
    assert 'playing "Song 1" by Artist 1' in music.summary() and "Up next" in music.summary()


@pytest.mark.asyncio
async def test_expired_sign_in_renews_itself(music, tmp_path, fake):
    await sign_in(music)
    data = json.loads((tmp_path / "spotify.json").read_text())
    data["expires_at"] = time.time() - 1
    (tmp_path / "spotify.json").write_text(json.dumps(data))
    before = fake.tokens
    await music.refresh()
    assert fake.tokens == before + 1


@pytest.mark.asyncio
async def test_tap_in_up_next_restarts_the_playlist_there(music, fake):
    await sign_in(music)
    await music.refresh()
    await music.control("play_queued", index=1)
    play = [c for c in fake.calls if c[1] == "/v1/me/player/play"][-1]
    body = json.loads(play[3])
    assert body == {"context_uri": "spotify:playlist:p1", "offset": {"uri": "spotify:track:t3"}}
    assert not any(c[1] == "/v1/me/player/next" for c in fake.calls)


@pytest.mark.asyncio
async def test_tap_on_hand_queued_song_skips_to_it(music, fake):
    await sign_in(music)
    fake.play_offset_fails = True
    await music.refresh()
    await music.control("play_queued", index=2)
    assert sum(c[1] == "/v1/me/player/next" for c in fake.calls) == 3


@pytest.mark.asyncio
async def test_play_by_name_targets_the_display_phone(music, fake):
    await sign_in(music)
    out = await music.play_search("Arijit Singh", "artist")
    play = [c for c in fake.calls if c[1] == "/v1/me/player/play"][-1]
    assert play[2]["device_id"] == "d-phone" and json.loads(play[3]) == {"context_uri": "spotify:artist:x"}
    assert out["playing"] == "Arijit Singh"


@pytest.mark.asyncio
async def test_no_spotify_open_is_said_plainly(music, fake):
    await sign_in(music)
    fake.devices = []
    with pytest.raises(sp.SpotifyError, match="isn't open"):
        await music.control("play")


@pytest.mark.asyncio
async def test_iphone_volume_goes_to_the_phone(monkeypatch):
    from astra_core import main
    sent = []

    async def broadcast(msg):
        sent.append(msg)
        return 1

    monkeypatch.setattr(main.hub, "broadcast", broadcast)
    main.spotify.state = {**main.spotify.state, "volume_ok": False}
    out = await main.tool_music({"action": "volume", "level_change": -15})
    assert out["ok"] and sent == [{"type": "music_volume", "change": -15}]
