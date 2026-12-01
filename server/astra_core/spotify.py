"""Spotify for Astra: what's playing, what's next, and the controls.

Uses Spotify's Web API (needs Premium to control playback) with the PKCE
sign-in, so only the app's Client ID is needed, no secret:
  1. Create an app at developer.spotify.com/dashboard (Web API) with the
     redirect URI  http://127.0.0.1:8000/spotify/callback
  2. Open  http://<laptop>:8000/spotify  , paste the Client ID, sign in.
The sign-in is kept in ~/astra-data/spotify.json (chmod 600) and renewed by
itself. Music plays on a Spotify Connect device: the display phone's Spotify
app (ASTRA_SPOTIFY_DEVICE picks one by name; otherwise the active one).
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import logging
import os
import secrets
import time
from urllib.parse import urlencode, urlparse, parse_qs

import httpx

from . import config

log = logging.getLogger("astra.spotify")

API = "https://api.spotify.com/v1"
ACCOUNTS = "https://accounts.spotify.com"
REDIRECT_URI = f"http://127.0.0.1:{config.PORT}/spotify/callback"
SCOPES = "user-read-playback-state user-modify-playback-state user-read-currently-playing"
UP_NEXT = 20   # how many queued songs the phones get


class SpotifyError(Exception):
    """Something to tell the person, in plain words."""


def _track(t: dict | None) -> dict | None:
    if not t:
        return None
    album = t.get("album") or {}
    images = album.get("images") or t.get("images") or []
    art = min(images, key=lambda i: abs((i.get("width") or 300) - 300))["url"] if images else ""
    artists = t.get("artists") or ([{"name": t["show"]["name"]}] if t.get("show") else [])
    return {"uri": t.get("uri", ""), "title": t.get("name", ""),
            "artist": ", ".join(a.get("name", "") for a in artists),
            "album": album.get("name", ""), "art": art, "duration_ms": t.get("duration_ms") or 0}


class Spotify:
    POLL_PLAYING_S = 5
    POLL_IDLE_S = 30

    def __init__(self, on_change=None, transport: httpx.AsyncBaseTransport | None = None) -> None:
        self.on_change = on_change
        self.file = config.DATA_DIR / "spotify.json"
        self._transport = transport
        self._pending: dict[str, str] = {}   # sign-in state -> PKCE verifier
        self._lock = asyncio.Lock()
        self.state: dict = {"connected": False, "playing": False, "track": None, "queue": [],
                            "device": "", "progress_ms": 0, "at": 0.0, "error": ""}
        self._last_sent = ""
        self._devices_seen = ""
        self._wake = asyncio.Event()

    # ---------- saved sign-in ----------

    def _load(self) -> dict:
        try:
            return json.loads(self.file.read_text())
        except (OSError, ValueError):
            return {}

    def _save(self, data: dict) -> None:
        self.file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.file.with_suffix(".tmp")
        tmp.write_text(json.dumps(data))
        os.chmod(tmp, 0o600)
        tmp.replace(self.file)

    @property
    def client_id(self) -> str:
        return os.getenv("ASTRA_SPOTIFY_CLIENT_ID") or self._load().get("client_id", "")

    @property
    def signed_in(self) -> bool:
        return bool(self._load().get("refresh_token"))

    def set_client_id(self, client_id: str) -> None:
        client_id = client_id.strip()
        if not (len(client_id) == 32 and client_id.isalnum()):
            raise SpotifyError("That doesn't look like a Spotify Client ID (32 letters and numbers).")
        data = self._load()
        if data.get("client_id") != client_id:
            data = {"client_id": client_id}   # a different app: sign in again
        self._save(data)

    # ---------- sign-in (PKCE) ----------

    def login_url(self) -> str:
        if not self.client_id:
            raise SpotifyError("Add the Client ID first.")
        verifier = secrets.token_urlsafe(64)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state = secrets.token_urlsafe(16)
        self._pending = {state: verifier}   # only the newest sign-in counts
        return f"{ACCOUNTS}/authorize?" + urlencode({
            "response_type": "code", "client_id": self.client_id, "scope": SCOPES,
            "redirect_uri": REDIRECT_URI, "code_challenge_method": "S256",
            "code_challenge": challenge, "state": state})

    async def finish_login(self, code: str, state: str) -> None:
        verifier = self._pending.pop(state, None)
        if not verifier:
            raise SpotifyError("That sign-in link is old. Start again from the Spotify page.")
        token = await self._token({"grant_type": "authorization_code", "code": code,
                                   "redirect_uri": REDIRECT_URI, "code_verifier": verifier})
        data = {"client_id": self.client_id, **token}
        self._save(data)
        log.info("spotify: signed in")
        self._wake.set()

    async def finish_from_url(self, pasted: str) -> None:
        """The browser landed on 127.0.0.1 on another computer: take the code from that address."""
        q = parse_qs(urlparse(pasted.strip()).query)
        if q.get("error"):
            raise SpotifyError(f"Spotify said: {q['error'][0]}")
        if not q.get("code") or not q.get("state"):
            raise SpotifyError("Paste the whole address from the browser's address bar (it has ?code= in it).")
        await self.finish_login(q["code"][0], q["state"][0])

    async def _token(self, form: dict) -> dict:
        async with self._http() as http:
            r = await http.post(f"{ACCOUNTS}/api/token", data={"client_id": self.client_id, **form})
        if r.status_code != 200:
            raise SpotifyError(f"Spotify refused the sign-in ({r.status_code}: {r.text[:120]})")
        j = r.json()
        out = {"access_token": j["access_token"], "expires_at": time.time() + int(j.get("expires_in", 3600)) - 60}
        if j.get("refresh_token"):
            out["refresh_token"] = j["refresh_token"]
        return out

    async def _access_token(self) -> str:
        data = self._load()
        if not data.get("refresh_token"):
            raise SpotifyError("Spotify isn't connected yet.")
        if data.get("access_token") and data.get("expires_at", 0) > time.time():
            return data["access_token"]
        fresh = await self._token({"grant_type": "refresh_token", "refresh_token": data["refresh_token"]})
        data.update(fresh)
        self._save(data)
        return data["access_token"]

    def _http(self) -> httpx.AsyncClient:
        return httpx.AsyncClient(timeout=10, transport=self._transport)

    async def _api(self, method: str, path: str, **kw) -> dict | None:
        token = await self._access_token()
        async with self._http() as http:
            r = await http.request(method, API + path, headers={"Authorization": f"Bearer {token}"}, **kw)
        if r.status_code == 204 or not r.content:
            return None
        if r.status_code >= 400:
            try:
                err = r.json().get("error", {})
                reason, msg = err.get("reason", ""), err.get("message", "")
            except ValueError:
                reason, msg = "", r.text[:100]
            if reason == "NO_ACTIVE_DEVICE" or r.status_code == 404:
                raise SpotifyError("Spotify isn't open on the display phone. Open the Spotify app there once.")
            if reason == "PREMIUM_REQUIRED":
                raise SpotifyError("Spotify needs Premium to control playback.")
            if reason == "VOLUME_CONTROL_DISALLOW":
                raise SpotifyError("That device doesn't let Spotify change its volume.")
            raise SpotifyError(f"Spotify: {msg or r.status_code}")
        return r.json()

    # ---------- what's playing ----------

    async def refresh(self) -> dict:
        async with self._lock:
            try:
                player = await self._api("GET", "/me/player") or {}
                queue = await self._api("GET", "/me/player/queue") or {}
                device = player.get("device") or {}
                self.state = {
                    "connected": True,
                    "playing": bool(player.get("is_playing")),
                    "track": _track(player.get("item")),
                    "queue": [q for q in (_track(t) for t in (queue.get("queue") or [])[:UP_NEXT]) if q],
                    "device": device.get("name", ""),
                    "volume_ok": bool(device.get("supports_volume")),
                    "volume": device.get("volume_percent"),
                    "shuffle": bool(player.get("shuffle_state")),
                    "context": (player.get("context") or {}).get("uri", ""),
                    "progress_ms": player.get("progress_ms") or 0,
                    "at": time.time(),
                    "error": "",
                }
            except SpotifyError as e:
                self.state = {**self.state, "connected": self.signed_in, "playing": False, "error": str(e)}
            except (httpx.HTTPError, KeyError, ValueError) as e:
                self.state = {**self.state, "error": f"Couldn't reach Spotify ({type(e).__name__})."}
        await self._tell()
        return self.state

    async def _tell(self) -> None:
        # Phones get a new state when something visible changed (they move the
        # progress bar themselves between updates).
        key = json.dumps({k: v for k, v in self.state.items() if k not in ("at", "progress_ms")}, sort_keys=True)
        drift = abs((self.state.get("progress_ms") or 0) - self._expected_progress()) > 3000
        if key != self._last_sent or drift:
            self._last_sent = key
            self._sent_at, self._sent_progress = self.state.get("at", 0.0), self.state.get("progress_ms", 0)
            self._sent_playing = self.state.get("playing", False)
            if self.on_change:
                await self.on_change(self.public())

    def _expected_progress(self) -> float:
        at = getattr(self, "_sent_at", 0.0)
        base = getattr(self, "_sent_progress", 0)
        return base + ((self.state.get("at", 0.0) - at) * 1000 if getattr(self, "_sent_playing", False) else 0)

    def public(self) -> dict:
        s = dict(self.state)
        s["signed_in"] = self.signed_in
        return s

    def summary(self) -> str:
        s = self.state
        if not self.signed_in:
            return "Music: Spotify isn't connected yet."
        t = s.get("track")
        if not t:
            return "Music: nothing playing on Spotify."
        nxt = s.get("queue") or []
        return (f"Music: {'playing' if s.get('playing') else 'paused'} \"{t['title']}\" by {t['artist']}"
                + (f" on {s['device']}" if s.get("device") else "")
                + (f". Up next: \"{nxt[0]['title']}\" by {nxt[0]['artist']}" if nxt else "") + ".")

    async def run(self) -> None:
        while True:
            if self.signed_in:
                try:
                    await self.refresh()
                except asyncio.CancelledError:
                    raise
                except Exception as e:   # never let the loop die
                    log.warning("spotify: %s", e)
            wait = self.POLL_PLAYING_S if self.state.get("playing") else self.POLL_IDLE_S
            self._wake.clear()
            try:
                await asyncio.wait_for(self._wake.wait(), wait)
            except asyncio.TimeoutError:
                pass

    async def _after_change(self) -> dict:
        await asyncio.sleep(0.4)   # Spotify takes a moment to show the change
        return await self.refresh()

    # ---------- controls ----------

    async def _device_id(self) -> str | None:
        """The device to play on: the one already playing, else the display phone."""
        devices = (await self._api("GET", "/me/player/devices") or {}).get("devices", [])
        want = os.getenv("ASTRA_SPOTIFY_DEVICE", "").lower()
        for d in devices:
            if d.get("is_active") and (not want or want in d.get("name", "").lower()):
                return d["id"]
        for d in devices:
            if want and want in d.get("name", "").lower():
                return d["id"]
        phones = [d for d in devices if d.get("type") == "Smartphone"]
        if phones:
            return phones[0]["id"]
        if devices:
            return devices[0]["id"]
        raise SpotifyError("Spotify isn't open on the display phone. Open the Spotify app there once.")

    async def tv_device(self, wait: float = 12.0, every: float = 1.0) -> str:
        """The TV's Spotify Connect id. It only appears while the TV's own Spotify
        app is open and signed in to this account, so give it a few seconds."""
        want = os.getenv("ASTRA_SPOTIFY_TV_DEVICE", "Astra tv").strip().lower()
        deadline = time.monotonic() + wait
        while True:
            devices = (await self._api("GET", "/me/player/devices") or {}).get("devices", [])
            listed = ", ".join(f"{d.get('name')} ({d.get('type')})" for d in devices) or "none"
            if listed != self._devices_seen:
                self._devices_seen = listed
                log.info("spotify devices: %s", listed)
            named = [d for d in devices if want and want in d.get("name", "").lower()]
            tvs = [d for d in devices if d.get("type") == "TV"]
            for d in named + tvs:
                if d.get("id"):
                    return d["id"]
            if time.monotonic() >= deadline:
                raise SpotifyError("The TV didn't show up in Spotify. Check that Spotify is open on the TV and "
                                   "signed in to the same Premium account.")
            await asyncio.sleep(every)

    async def control(self, action: str, **kw) -> dict:
        """play / pause / toggle / next / previous / seek / play_queued / volume / shuffle."""
        if action == "toggle":
            action = "pause" if self.state.get("playing") else "play"
        if action == "play":
            device = await self._device_id()
            await self._api("PUT", "/me/player/play", params={"device_id": device})
        elif action == "pause":
            await self._api("PUT", "/me/player/pause")
        elif action == "next":
            await self._api("POST", "/me/player/next")
        elif action == "previous":
            await self._api("POST", "/me/player/previous")
        elif action == "seek":
            await self._api("PUT", "/me/player/seek", params={"position_ms": max(0, int(kw.get("position_ms", 0)))})
        elif action == "shuffle":
            await self._api("PUT", "/me/player/shuffle", params={"state": str(bool(kw.get("on"))).lower()})
        elif action == "volume":
            level = max(0, min(100, int(kw.get("level", 50))))
            await self._api("PUT", "/me/player/volume", params={"volume_percent": level})
        elif action == "play_queued":
            await self.play_queued(int(kw.get("index", 0)))
        else:
            raise SpotifyError(f"I don't know how to '{action}' the music.")
        return await self._after_change()

    async def play_queued(self, index: int) -> None:
        """Jump to song #index of Up next. Spotify has no 'jump' command, so:
        restart the playlist/album at that song, or else skip forward to it."""
        queue = self.state.get("queue") or []
        if not 0 <= index < len(queue):
            raise SpotifyError("That song isn't in the queue anymore.")
        uri, context = queue[index]["uri"], self.state.get("context", "")
        if context.split(":")[1:2] in (["playlist"], ["album"]):
            try:
                await self._api("PUT", "/me/player/play", json={"context_uri": context, "offset": {"uri": uri}})
                return
            except SpotifyError:
                pass   # not part of that playlist (added to the queue by hand): skip to it
        for _ in range(index + 1):
            await self._api("POST", "/me/player/next")
            await asyncio.sleep(0.15)

    async def play_search(self, query: str, kind: str = "track", device_id: str | None = None) -> dict:
        """'play Arijit Singh' -> finds it and plays it (the display phone unless device_id)."""
        kind = kind if kind in ("track", "artist", "album", "playlist") else "track"
        found = await self._api("GET", "/search", params={"q": query, "type": kind, "limit": 1}) or {}
        items = [i for i in (found.get(kind + "s") or {}).get("items") or [] if i]
        if not items:
            raise SpotifyError(f"I couldn't find {query!r} on Spotify.")
        item = items[0]
        device = device_id or await self._device_id()
        body = {"uris": [item["uri"]]} if kind == "track" else {"context_uri": item["uri"]}
        await self._api("PUT", "/me/player/play", params={"device_id": device}, json=body)
        await self._after_change()
        what = item.get("name", query)
        if kind == "track":
            what += " by " + ", ".join(a["name"] for a in item.get("artists", []))
        return {"playing": what, "kind": kind}

    async def add_to_queue(self, query: str) -> dict:
        found = await self._api("GET", "/search", params={"q": query, "type": "track", "limit": 1}) or {}
        items = (found.get("tracks") or {}).get("items") or []
        if not items:
            raise SpotifyError(f"I couldn't find {query!r} on Spotify.")
        await self._api("POST", "/me/player/queue", params={"uri": items[0]["uri"]})
        await self._after_change()
        return {"queued": items[0]["name"] + " by " + ", ".join(a["name"] for a in items[0]["artists"])}


MUSIC_TOOL = {"type": "function", "function": {
    "name": "music",
    "description": ("Control Spotify, which plays on the display phone, or on the TV with where='tv'. Actions: "
                    "play (with query: find and play a song/artist/album/playlist; without: resume), pause, next, "
                    "previous, queue (add query to Up next), volume (level 0-100, or up/down via level_change), "
                    "status (what's playing and what's next). Use it for any music request, except YouTube. If it "
                    "says Spotify isn't connected, use the tv tool instead: play_youtube to play something, "
                    "key pause or play to pause or resume."),
    "parameters": {"type": "object", "properties": {
        "action": {"type": "string", "enum": ["play", "pause", "next", "previous", "queue", "volume", "status"]},
        "query": {"type": "string", "description": "What to play or queue, e.g. 'Tum Hi Ho', 'Arijit Singh'."},
        "kind": {"type": "string", "enum": ["track", "artist", "album", "playlist"],
                 "description": "What the query is. A singer or band → artist; a named playlist → playlist."},
        "level": {"type": "integer", "description": "Volume 0-100."},
        "level_change": {"type": "integer", "description": "Volume change, e.g. 15 or -15."},
        "where": {"type": "string", "enum": ["phone", "tv"],
                  "description": "'tv' only when they say on the TV / television; otherwise 'phone'."},
    }, "required": ["action"]},
}}
