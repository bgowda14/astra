"""Starts a chosen video in the TV's YouTube app, the way a phone's cast button does.

Opening a YouTube link through the Couch TV bridge only opens the app on this
TV: the video is dropped. So Astra reads the TV's YouTube screen id (DIAL, port
8080 on the TV) and hands the video to YouTube's remote-control ("lounge")
service, which also reports what the TV is playing. YouTube is sent the screen
id and the video id, nothing else. The service is unofficial, so it may change.

TizenTube (ad-free YouTube) is a separate app that gives no screen id that way.
It is linked once with the "Link with TV code" number from its settings; the
screen id that code stands for is kept in Astra's data folder.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import time
import uuid

import httpx

from . import config

log = logging.getLogger("astra.tv")

LOUNGE = "https://www.youtube.com/api/lounge"
PLAYING = {"1", "3", "1081"}    # playing, loading, an ad before it
TRY_S = 7.0                     # how long one attempt listens before sending again
_NOW = re.compile(r'\["nowPlaying",\s*(\{[^{}]*\})')
# The TV's own ids, to see which app is open (YouTube itself never reports "visible").
TIZEN_APPS = {"youtube": "111299001912", "netflix": "3201907018807", "prime-video": "3201910019365",
              "spotify": "3201606009684"}
TIZENTUBE_ID = "xvvl3S1TT1.TizenTubeStandalone"
# The session's addresses carry its token, so keep them out of the request log.
logging.getLogger("httpx").addFilter(lambda record: "/api/lounge/" not in record.getMessage())


class CastError(Exception):
    """The video couldn't be confirmed on the TV."""


def tizentube_id() -> str:
    return os.getenv("ASTRA_TIZENTUBE_ID", "").strip() or TIZENTUBE_ID


def _screen_file():
    return config.DATA_DIR / "tv_screen.json"


def linked_screen() -> str:
    """TizenTube's screen id, or "" if it was never linked."""
    try:
        return str(json.loads(_screen_file().read_text())["screen_id"])
    except (OSError, ValueError, KeyError, TypeError):
        return ""


def unlink() -> None:
    _screen_file().unlink(missing_ok=True)


async def pair(code: str, transport: httpx.AsyncBaseTransport | None = None) -> None:
    """Links TizenTube using the number shown under "Link with TV code"."""
    digits = re.sub(r"[\s-]", "", str(code))
    if not re.fullmatch(r"\d{9,15}", digits):
        raise CastError("That isn't a TV code. It's the long number under Link with TV code.")
    try:
        async with _client(transport) as http:
            r = await http.post(f"{LOUNGE}/pairing/get_screen", data={"pairing_code": digits})
            r.raise_for_status()
            screen = str(r.json()["screen"]["screenId"])
    except _FAILURES as e:
        log.warning("tv link: %s", type(e).__name__)
        raise CastError("YouTube didn't accept that code. Codes run out quickly, so get a new one "
                        "on the TV and try again.") from e
    path = _screen_file()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch(mode=0o600, exist_ok=True)
    path.chmod(0o600)
    path.write_text(json.dumps({"screen_id": screen, "linked": int(time.time())}))
    log.info("tv link: TizenTube linked")


def _now_playing(heard: str):
    for body in _NOW.findall(heard.replace("\n", "")):
        try:
            yield json.loads(body)
        except ValueError:
            continue


class _Remote:
    """One short visit to the TV's YouTube app, as a phone's remote would make it."""

    def __init__(self, http: httpx.AsyncClient, session: dict) -> None:
        self.http, self.session, self.rid, self.sent = http, session, 1, 0
        self.greeting = ""   # what the lounge said on joining: who else is there

    @classmethod
    async def join(cls, http: httpx.AsyncClient, address: str, screen_id: str = "") -> _Remote | None:
        """Joins the linked screen if there is one, else the TV's own YouTube app."""
        if not screen_id:
            page = await http.get(f"http://{address}:8080/ws/apps/YouTube",
                                  headers={"Origin": "https://www.youtube.com"})
            screen = re.search(r"<screenId>([^<]+)</screenId>", page.text)
            if not screen:
                return None            # the app isn't ready yet
            screen_id = screen[1]
        r = await http.post(f"{LOUNGE}/pairing/get_lounge_token_batch", data={"screen_ids": screen_id})
        r.raise_for_status()
        token = r.json()["screens"][0]["loungeToken"]
        who = {"app": "youtube-desktop", "device": "REMOTE_CONTROL", "id": str(uuid.uuid4()), "name": "Astra"}
        r = await http.post(f"{LOUNGE}/bc/bind", params={"CVER": "1", "VER": "8", "RID": "1"},
                            data={**who, "mdx-version": "3", "loungeIdToken": token})
        r.raise_for_status()
        sid, gsid = re.search(r'\["c","([^"]+)"', r.text), re.search(r'\["S","([^"]+)"', r.text)
        if not sid or not gsid:
            return None
        remote = cls(http, {**who, "CVER": "1", "VER": "8", "SID": sid[1], "gsessionid": gsid[1],
                            "loungeIdToken": token})
        remote.greeting = r.text
        return remote

    async def send(self, command: str, **values: str) -> None:
        self.rid += 1
        body = {"count": "1", "ofs": str(self.sent), "req0__sc": command,
                **{f"req0_{name}": value for name, value in values.items()}}
        self.sent += 1
        r = await self.http.post(f"{LOUNGE}/bc/bind", params={**self.session, "RID": str(self.rid)}, data=body)
        r.raise_for_status()

    async def hear(self, wanted, seconds: float) -> bool:
        """Listens until `wanted` accepts what the TV says it is playing."""
        heard = ""
        try:
            async with asyncio.timeout(seconds):
                async with self.http.stream("GET", f"{LOUNGE}/bc/bind", params={
                        **self.session, "RID": "rpc", "AID": "0", "CI": "0", "TYPE": "xmlhttp"}) as stream:
                    async for chunk in stream.aiter_text():
                        heard += chunk
                        if any(wanted(now) for now in _now_playing(heard)):
                            return True
        except TimeoutError:
            pass
        return False

    async def leave(self) -> None:
        """The video carries on."""
        try:
            await self.http.post(f"{LOUNGE}/bc/bind", params={**self.session, "RID": str(self.rid + 1)},
                                 data={"TYPE": "terminate"}, timeout=3)
        except httpx.HTTPError:
            pass


def _client(transport: httpx.AsyncBaseTransport | None) -> httpx.AsyncClient:
    return httpx.AsyncClient(timeout=httpx.Timeout(10, connect=4), transport=transport, trust_env=False)


_FAILURES = (httpx.HTTPError, KeyError, IndexError, TypeError, ValueError)


async def play(video_id: str, address: str, transport: httpx.AsyncBaseTransport | None = None,
               patience: float = 24.0, pause: float = 2.0, screen_id: str = "") -> None:
    """Returns once the TV says it is playing the video; raises CastError if it never does.
    A YouTube app that has only just opened ignores the first request, so it asks again."""
    deadline = time.monotonic() + patience
    async with _client(transport) as http:
        while True:
            try:
                remote = await _Remote.join(http, address, screen_id)
                if remote:
                    await remote.send("setPlaylist", videoId=video_id, videoIds=video_id,
                                      currentTime="0", currentIndex="0")
                    started = await remote.hear(
                        lambda now: now.get("videoId") == video_id and str(now.get("state")) in PLAYING,
                        min(TRY_S, max(1.0, deadline - time.monotonic())))
                    await remote.leave()
                    if started:
                        return
            except _FAILURES as e:
                # Only the kind of error: its text can hold the session's address and token.
                log.warning("youtube cast: %s", type(e).__name__)
            if time.monotonic() + pause >= deadline:
                raise CastError("the TV never reported the video")
            await asyncio.sleep(pause)


_EVENT = re.compile(r'\[(\d+),\["(nowPlaying|onStateChange)",\s*(\{[^{}]*\})')
_EVENT_ID = re.compile(r'\[(\d+),\[')
ASK_EVERY_S = 15.0   # ask where the video is this often, to correct drift


def tv_in_lounge(heard: str) -> bool | None:
    """Whether the TV itself is connected, from the newest list of who is there; None if
    there is no (whole) list. An old link still works for Astra, only the TV is missing."""
    start = heard.rfind('"loungeStatus"')
    if start < 0 or (start := heard.find("{", start)) < 0:
        return None
    try:
        devices = json.loads(json.JSONDecoder().raw_decode(heard, start)[0]["devices"])
        return any(d.get("type") == "LOUNGE_SCREEN" for d in devices)
    except (ValueError, KeyError, TypeError, AttributeError):
        return None


def events(heard: str) -> list[tuple[int, dict]]:
    """(event number, body) for each playback message in what the lounge sent."""
    found = []
    for m in _EVENT.finditer(heard.replace("\n", "")):
        try:
            found.append((int(m[1]), json.loads(m[3])))
        except ValueError:
            continue
    return found


async def follow(address: str, on_event, screen_id: str = "",
                 transport: httpx.AsyncBaseTransport | None = None) -> None:
    """Stays connected to the TV's YouTube (the linked TizenTube when there is one)
    and passes every playback message (video, position, state) to `on_event`, and
    {"tv": True or False} for whether the TV itself is there.
    Runs until cancelled; reconnects by itself."""
    async with httpx.AsyncClient(timeout=httpx.Timeout(10, read=60, connect=4), transport=transport,
                                 trust_env=False) as http:
        while True:
            remote = None
            asking = None
            try:
                remote = await _Remote.join(http, address, screen_id or linked_screen())
                if not remote:
                    await asyncio.sleep(5)     # YouTube isn't open yet
                    continue
                if (there := tv_in_lounge(remote.greeting)) is not None:
                    on_event({"tv": there})

                async def ask() -> None:
                    while True:
                        await remote.send("getNowPlaying")
                        await asyncio.sleep(ASK_EVERY_S)

                asking = asyncio.create_task(ask())
                last, handled = 0, set()
                while not asking.done():
                    heard = ""
                    async with http.stream("GET", f"{LOUNGE}/bc/bind", params={
                            **remote.session, "RID": "rpc", "AID": str(last), "CI": "0", "TYPE": "xmlhttp"}) as stream:
                        stream.raise_for_status()
                        async for chunk in stream.aiter_text():
                            heard += chunk
                            for number, body in events(heard):
                                if number not in handled:
                                    handled.add(number)
                                    on_event(body)
                            if (now_there := tv_in_lounge(heard)) not in (None, there):
                                there = now_there
                                on_event({"tv": there})
                            last = max([last, *(int(i) for i in _EVENT_ID.findall(heard))])
                            heard = heard[-20000:]
                if asking.done() and asking.exception():
                    raise asking.exception()
            except asyncio.CancelledError:
                raise
            except _FAILURES as e:
                log.info("youtube follow: reconnecting (%s)", type(e).__name__)
                await asyncio.sleep(2)
            finally:
                if asking:
                    asking.cancel()
                if remote:
                    await asyncio.shield(remote.leave())


async def skip(direction: str, address: str, transport: httpx.AsyncBaseTransport | None = None,
               listen: float = 2.5, screen_id: str = "") -> bool:
    """Moves YouTube (or the linked TizenTube) to the next or previous video. False if neither is playing,
    so the caller can press the TV's own button instead."""
    async with _client(transport) as http:
        try:
            front = {}
            for name, app_id in {**TIZEN_APPS, "tizentube": tizentube_id()}.items():
                r = await http.get(f"http://{address}:8001/api/v2/applications/{app_id}", timeout=3)
                front[name] = r.json()
            youtube = front.pop("youtube")
            if screen_id and front["tizentube"].get("visible"):
                screen = screen_id
            elif not youtube.get("running") or any(app.get("visible") for app in front.values()):
                return False
            else:
                screen = ""
            remote = await _Remote.join(http, address, screen)
            if not remote:
                return False
            await remote.send("getNowPlaying")
            loaded = await remote.hear(
                lambda now: bool(now.get("videoId")) and str(now.get("state")) in PLAYING | {"2"}, listen)
            if loaded:
                await remote.send(direction)
            await remote.leave()
            return loaded
        except _FAILURES as e:
            log.warning("youtube skip: %s", type(e).__name__)
            return False
