"""The living-room TV, through the Couch TV bridge.

Couch TV (github.com/Seagey/couch-tv) is a separate project running on the
same laptop; it is already paired with the TV. Astra only calls its HTTP API
(.env COUCH_TV_URL, default http://127.0.0.1:5400) and never changes it.

"Play <something> on YouTube" is turned into one video id (YouTube Data API
with .env YOUTUBE_API_KEY, otherwise yt-dlp). The bridge opens the TV's own
YouTube app, then youtube_cast.py starts that video in it.
"""

from __future__ import annotations

import asyncio
import html
import logging
import os
import re
import sys
import time

import httpx

from . import songs, youtube_cast

log = logging.getLogger("astra.tv")

UNREACHABLE = "I can't reach the TV right now."
YOUTUBE_SEARCH = "https://www.googleapis.com/youtube/v3/search"
APPS = ("youtube", "youtube-app", "netflix", "prime-video", "spotify", "tizentube", "home")
APP_NAMES = {"youtube": "YouTube", "youtube-app": "YouTube", "netflix": "Netflix", "prime-video": "Prime Video",
             "spotify": "Spotify", "tizentube": "TizenTube", "home": "the TV home screen"}
# One press each. Power is left out on purpose: it toggles, so it goes through power().
KEYS = ("up", "down", "left", "right", "ok", "back", "exit", "home", "smart_hub", "play", "pause", "stop",
        "next", "previous", "rewind", "fast_forward", "volume_up", "volume_down", "mute", "settings", "menu",
        "info", "guide", "input", "captions", "channel_up", "channel_down",
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9")
VOLUME_STEPS = 5          # what "TV volume up" means (the TV counts 0-100)
QUICK_S = 8.0
POWER_ON_S = 42.0         # the bridge itself gives up after 32 s
LAUNCH_S = 30.0
# How long to wait for the TV to report the video playing before answering anyway
# (the rest of the check carries on in the background).
CONFIRM_WAIT_S = 1.5
SAME_SONG = 0.2           # how far behind the best match a result may be and still count
# Uploads nobody means by "play <song>", unless they ask for one.
_NOT_THE_SONG = ("cover", "karaoke", "reaction", "slowed", "reverb", "remix", "lofi", "lo-fi", "8d",
                 "live", "instrumental", "teaser", "trailer", "shorts", "status")


class TVError(Exception):
    """Something to tell the person, in plain words."""


def _sentence(text: str) -> str:
    text = " ".join(str(text).split())
    if not text:
        return UNREACHABLE
    text = text[0].upper() + text[1:]
    return text if text[-1] in ".!?" else text + "."


def pick_video(found: list[dict], query: str) -> dict:
    """The official music video or the "Topic" (official audio) upload if there is one,
    otherwise the search's own first answer. Only uploads that sound like what was
    asked for compete: an official video of another song is still the wrong song."""
    asked = query.lower()
    heard = [songs.found_in(asked, f"{v['title']} {v.get('channel', '')}") for v in found]
    close = [(place, video) for place, video in enumerate(found) if heard[place] >= max(heard) - SAME_SONG]

    def score(item: tuple[int, dict]) -> tuple[int, int]:
        place, video = item
        title, channel = video["title"].lower(), video.get("channel", "").lower()
        points = 0
        if channel.endswith("- topic"):
            points += 4
        if re.search(r"official\s+(music\s+)?(video|audio|song|lyric)", title):
            points += 4
        elif "official" in title:
            points += 2
        if "vevo" in channel or "official" in channel:
            points += 2
        for word in _NOT_THE_SONG:
            if re.search(rf"\b{re.escape(word)}\b", title) and not re.search(rf"\b{re.escape(word)}\b", asked):
                points -= 5
        return points, -place

    return max(close, key=score)[1]


async def _yt_dlp(query: str) -> list[dict]:
    """Five results from yt-dlp, without downloading anything."""
    proc = await asyncio.create_subprocess_exec(
        sys.executable, "-m", "yt_dlp", "--ignore-config", "--flat-playlist", "--no-warnings",
        "--print", "%(id)s\t%(title)s\t%(channel)s", f"ytsearch5:{query}",
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    try:
        out, err = await asyncio.wait_for(proc.communicate(), 20)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        raise TVError("YouTube search took too long.")
    if proc.returncode:
        log.warning("yt-dlp: %s", err.decode(errors="replace")[-300:])
        raise TVError("YouTube search didn't work just now.")
    found = []
    for line in out.decode(errors="replace").splitlines():
        parts = line.split("\t")
        if len(parts) == 3:
            found.append({"id": parts[0], "title": parts[1], "channel": "" if parts[2] == "NA" else parts[2]})
    return found


class TV:
    POLL_S = 30

    def __init__(self, transport: httpx.AsyncBaseTransport | None = None, search_fallback=_yt_dlp,
                 cast=youtube_cast.play, skip=youtube_cast.skip) -> None:
        self._transport = transport
        self._search_fallback = search_fallback
        self._cast = cast
        self._skip = skip
        self.now: dict | None = None      # the bridge's last /api/now (None = unreachable)
        self.on_failure = None            # async (text) -> None: says a late problem out loud (main.py)

    @property
    def url(self) -> str:
        return os.getenv("COUCH_TV_URL", "http://127.0.0.1:5400").rstrip("/")

    @property
    def address(self) -> str:
        """The TV itself (only YouTube needs to reach it directly)."""
        return os.getenv("ASTRA_TV_ADDRESS", "").strip()

    def _http(self, timeout: float) -> httpx.AsyncClient:
        return httpx.AsyncClient(timeout=httpx.Timeout(timeout, connect=3), transport=self._transport,
                                 trust_env=False)

    async def _call(self, method: str, path: str, body: dict | None = None, timeout: float = QUICK_S) -> dict:
        try:
            async with self._http(timeout) as http:
                # No Origin header: the bridge refuses ones it doesn't know.
                r = await http.request(method, self.url + path, json=body)
            data = r.json()
            assert isinstance(data, dict)
        except (httpx.HTTPError, ValueError, AssertionError) as e:
            log.warning("tv bridge %s: %s", path, type(e).__name__)
            raise TVError(UNREACHABLE) from e
        if not data.get("ok"):
            log.warning("tv bridge %s said %s: %s", path, r.status_code, data.get("error"))
            if data.get("error_key") == "err_tv_did_not_wake" or "did not wake" in str(data.get("error")):
                raise TVError("The TV didn't wake up over the network. Turn it on with its remote.")
            if r.status_code == 503:
                raise TVError("The TV isn't responding. It may be off.")
            raise TVError(_sentence(data.get("error", "")))
        return data

    # ---------- what the TV is doing ----------

    async def status(self) -> dict:
        try:
            self.now = await self._call("GET", "/api/now")
        except TVError:
            self.now = None
            raise
        return self.now

    @staticmethod
    def is_on(now: dict | None) -> bool:
        return bool(now and now.get("tv_connected") and now.get("power") == "on")

    def describe(self) -> dict:
        now = self.now or {}
        volume = now.get("volume") or {}
        return {"on": self.is_on(now), "app": (now.get("app") or {}).get("name"),
                "volume": volume.get("level"), "muted": volume.get("muted"),
                "playing": (now.get("playing") or {}).get("title")}

    def summary(self) -> str:
        """For the brain's instructions."""
        if self.now is None:
            return "TV: can't be reached at the moment."
        d = self.describe()
        if not d["on"]:
            return "TV: off or in standby."
        return ("TV: on" + (f", showing {d['app']}" if d["app"] else "")
                + (f", \"{d['playing']}\"" if d["playing"] else "")
                + (f", volume {d['volume']}" if d["volume"] is not None else "")
                + (", muted" if d["muted"] else "") + ".")

    async def run(self) -> None:
        while True:
            try:
                await self.status()
            except TVError:
                pass
            except asyncio.CancelledError:
                raise
            except Exception as e:   # never let the loop die
                log.warning("tv: %s", e)
            await asyncio.sleep(self.POLL_S)

    async def app_state(self, app_id: str) -> dict:
        """What the TV itself says about an app ({} if it can't be asked)."""
        if not self.address:
            return {}
        try:
            async with self._http(3) as http:
                data = (await http.get(f"http://{self.address}:8001/api/v2/applications/{app_id}")).json()
            return data if isinstance(data, dict) else {}
        except (httpx.HTTPError, ValueError):
            return {}

    # ---------- controls ----------

    async def power(self, state: str) -> str:
        if state not in ("on", "off", "toggle"):
            raise TVError("I can only turn the TV on or off.")
        if state == "off" and not self.is_on(await self.status()):
            return "off"   # already off: nothing to press
        data = await self._call("POST", "/api/power", {"state": state},
                                timeout=POWER_ON_S if state != "off" else 15)
        result = data.get("power", "unknown")
        if state == "on" and result != "on":
            raise TVError("I tried, but the TV didn't confirm it's on.")
        if state == "off" and result == "on":
            raise TVError("The TV didn't turn off.")
        if self.now:
            self.now = {**self.now, "power": result if result != "unknown" else self.now.get("power")}
        return result

    async def ensure_on(self) -> bool:
        """Turns the TV on if it isn't. True if it had to."""
        if self.is_on(await self.status()):
            return False
        await self.power("on")
        return True

    async def key(self, *keys: str) -> None:
        names = [str(k).strip().lower() for k in keys]
        if not names or len(names) > 10 or any(k not in KEYS for k in names):
            raise TVError("That isn't a button I can press on the TV.")
        for i, name in enumerate(names):
            if i:
                await asyncio.sleep(0.35)
            # This TV's remote has no skip buttons (the bridge sends fast forward and
            # rewind), so YouTube is asked for the next video itself.
            if name in ("next", "previous") and await self._skip(name, self.address, **self._linked()):
                continue
            await self._call("POST", "/api/key", {"key": name})

    async def volume(self, action: str | None = None, steps: int | None = None, level: int | None = None) -> dict:
        if level is not None:
            body = {"level": max(0, min(100, int(level)))}
        elif action in ("up", "down"):
            body = {"action": action, "steps": max(1, min(20, int(steps or VOLUME_STEPS)))}
        elif action in ("mute", "unmute"):
            return await self.mute(action == "mute")
        else:
            raise TVError("Tell me up, down, mute or a volume number.")
        volume = (await self._call("POST", "/api/volume", body, timeout=15)).get("volume") or {}
        if action in ("up", "down") and level is None:
            # The TV reports the new level a moment later; this one is the old number.
            volume = {k: v for k, v in volume.items() if k != "level"} | {"changed": action}
        elif level is not None:
            volume = volume | {"level": body["level"]}
        return volume

    async def mute(self, on: bool) -> dict:
        """The bridge's mute only toggles, so look first: "mute" must never unmute."""
        volume = (await self.status()).get("volume") or {}
        if volume.get("known") and bool(volume.get("muted")) == on:
            return {**volume, "unchanged": True}
        return (await self._call("POST", "/api/volume", {"action": "mute"})).get("volume") or {}

    async def open_app(self, app: str) -> str:
        app = str(app).strip().lower().replace(" ", "-")
        app = {"prime": "prime-video", "tizen-tube": "tizentube", "tizenbrew": "tizentube"}.get(app, app)
        if app not in APPS:
            raise TVError("I can open YouTube, Netflix, Prime Video, Spotify, TizenTube or home on the TV.")
        if app == "youtube" and await self._has_tizentube():
            app = "tizentube"              # YouTube means TizenTube here, when the TV has it
        if app == "tizentube":
            await self._open_tizentube()   # the bridge's own "tizentube" opens TizenBrew instead
        else:
            await self._call("POST", "/api/launch", {"app": app.removesuffix("-app")}, timeout=LAUNCH_S)
        return APP_NAMES[app]

    async def _has_tizentube(self) -> bool:
        return bool(youtube_cast.linked_screen()
                    or (await self.app_state(youtube_cast.tizentube_id())).get("id"))

    async def _open_tizentube(self) -> None:
        app_id = youtube_cast.tizentube_id()
        try:
            await self._call("POST", "/api/launch", {"app": app_id}, timeout=LAUNCH_S)
        except TVError:
            # The bridge may not recognise it on screen even when it opened.
            if not (await self.app_state(app_id)).get("visible"):
                raise

    @staticmethod
    def _linked() -> dict:
        screen = youtube_cast.linked_screen()
        return {"screen_id": screen} if screen else {}

    async def play_show(self, title: str, service: str | None = None) -> dict:
        body = {"title": title}
        if service:
            body["service"] = {"prime": "prime-video", "prime video": "prime-video"}.get(
                service.strip().lower(), service.strip().lower())
        await self.ensure_on()
        data = await self._call("POST", "/api/play", body, timeout=45)
        return {"title": data.get("title", title), "service": data.get("service"), "note": data.get("note")}

    # ---------- YouTube ----------

    async def find_video(self, query: str, music: bool = True) -> dict:
        if music:
            repaired = songs.correct(query)
            if repaired != query:
                log.info("song name: %r heard as %r", repaired, query)
                query = repaired
        key = os.getenv("YOUTUBE_API_KEY", "").strip()
        if key:
            params = {"part": "snippet", "type": "video", "maxResults": 5, "q": query}
            if music:
                params["videoCategoryId"] = "10"
            try:
                async with self._http(QUICK_S) as http:
                    # The key goes in a header so it never shows up in logged addresses.
                    r = await http.get(YOUTUBE_SEARCH, params=params, headers={"X-Goog-Api-Key": key})
                r.raise_for_status()
                found = [{"id": i["id"]["videoId"], "title": html.unescape(i["snippet"]["title"]),
                          "channel": html.unescape(i["snippet"].get("channelTitle", ""))}
                         for i in r.json().get("items", [])]
                if found:
                    return pick_video(found, query)
            except (httpx.HTTPError, KeyError, ValueError) as e:
                log.warning("youtube search failed (%s), trying yt-dlp", type(e).__name__)
        found = [v for v in await self._search_fallback(query) if re.fullmatch(r"[A-Za-z0-9_-]{11}", v["id"])]
        if not found:
            raise TVError(f"I couldn't find {query} on YouTube.")
        return pick_video(found, query)

    async def play_youtube(self, query: str, music: bool = True) -> dict:
        """Finds the video while the TV gets ready (both take seconds, so they overlap),
        starts it, and answers once the TV has taken it, without waiting for the picture.
        If it then never starts, on_failure says so out loud."""
        started = time.monotonic()
        if self.is_on(await self.status()):
            # Already on: get YouTube in front while the search runs.
            search = asyncio.create_task(self.find_video(query, music))
            try:
                ready = await self._get_ready()
            except BaseException:
                search.cancel()
                raise
            video = await search
        else:
            # Off: search first, so a song that can't be found never wakes the TV.
            video = await self.find_video(query, music)
            ready = await self._get_ready()
        log.info("youtube: search + TV ready in %.1fs", time.monotonic() - started)
        channel = video.get("channel", "").removesuffix(" - Topic")
        linked = ready["linked"]
        cast = asyncio.create_task(self._cast(video["id"], self.address, **linked))
        done, _ = await asyncio.wait({cast}, timeout=CONFIRM_WAIT_S)
        if done:
            try:
                cast.result()
            except youtube_cast.CastError as e:
                raise TVError(self._cast_failed(video, bool(linked))) from e
            log.info("youtube: playing after %.1fs", time.monotonic() - started)
        else:
            cast.add_done_callback(lambda task: self._late_failure(task, video, bool(linked), started))
        return {"playing": video["title"], "channel": channel,
                "on": "TizenTube on the TV" if linked else "YouTube on the TV"}

    async def _get_ready(self) -> dict:
        """TV on, and TizenTube (or YouTube) in front."""
        linked = self._linked()
        tizentube = youtube_cast.tizentube_id()
        if linked:
            woke = await self.ensure_on()
            if not (await self.app_state(tizentube)).get("visible"):
                await self._open_tizentube()
            return {"linked": linked, "woke": woke}
        if (await self.app_state(tizentube)).get("visible"):
            raise TVError("TizenTube is on the TV and I'm not linked to it yet, so I haven't played anything. "
                          "Link it once on Astra's TV link page, then ask again.")
        woke = await self.ensure_on()
        started = time.monotonic()
        try:
            await self.open_app("youtube-app")   # TizenTube can't be given a video until it is linked
        except TVError:
            if not woke or time.monotonic() - started > 10:
                raise
            await asyncio.sleep(3)   # just woken: its apps take a moment
            await self.open_app("youtube-app")
        return {"linked": {}, "woke": woke}

    @staticmethod
    def _cast_failed(video: dict, linked: bool) -> str:
        if linked:
            return (f"I couldn't start {video['title']} in TizenTube. If TizenTube was reinstalled, "
                    f"link it again on Astra's TV link page.")
        return f"I opened YouTube on the TV, but couldn't start the video. Look for {video['title']} there."

    def _late_failure(self, task: asyncio.Task, video: dict, linked: bool, started: float) -> None:
        if task.cancelled():
            return
        error = task.exception()
        if error is None:
            log.info("youtube: playing after %.1fs", time.monotonic() - started)
            return
        log.warning("youtube: never started (%s)", type(error).__name__)
        if self.on_failure:
            asyncio.get_running_loop().create_task(self.on_failure(self._cast_failed(video, linked)))


TV_TOOL = {"type": "function", "function": {
    "name": "tv",
    "description": ("Control the living-room TV. Actions: power (state on/off), volume (direction up/down/mute/"
                    "unmute, or level 0-100), key (press remote buttons in order), open_app, play_youtube (query: "
                    "a video or song, opens that exact video, in TizenTube once it is linked), play_show (title of a series or film, optional "
                    "service), status. For Spotify songs on the TV use the music tool with where='tv'. "
                    "Song names are often Tamil or Kannada, written by an English speech recognizer: if you "
                    "can tell by sound which song is meant ('Ranjit Tame' is 'Ranjithame', 'Khuda Mele Khuda "
                    "Ve Chi' is 'Koodamela Koodavechi'), search for its real name; if not, search the words "
                    "exactly as heard, never a different song. Afterwards, name the video from the result."),
    "parameters": {"type": "object", "properties": {
        "action": {"type": "string", "enum": ["power", "volume", "key", "open_app", "play_youtube",
                                              "play_show", "status"]},
        "state": {"type": "string", "enum": ["on", "off"]},
        "direction": {"type": "string", "enum": ["up", "down", "mute", "unmute"]},
        "steps": {"type": "integer", "description": "How many volume steps (1-20). Leave out for a normal change."},
        "level": {"type": "integer", "description": "Volume 0-100."},
        "keys": {"type": "array", "items": {"type": "string", "enum": list(KEYS)}, "maxItems": 10},
        "app": {"type": "string", "enum": list(APPS),
                "description": "youtube opens TizenTube, the ad-free YouTube they use. youtube-app is the "
                               "original YouTube app: only if they ask for that one."},
        "query": {"type": "string", "description": "What to find on YouTube, e.g. 'Tum Hi Ho Arijit Singh'."},
        "music": {"type": "boolean", "description": "false if it isn't a song (a trailer, a recipe, a channel)."},
        "title": {"type": "string", "description": "Series or film name for play_show."},
        "service": {"type": "string", "description": "netflix, prime-video, ... only if they named one."},
    }, "required": ["action"]},
}}
