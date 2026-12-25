"""TV light sync: the WiZ lamps follow the colours of the YouTube video on the TV.

Nothing on the TV can share its picture, so Astra works out the colours itself:

1. YouTube's remote-control ("lounge") link, the one Astra already uses to start
   videos, reports which video is on and where it is (every play, pause and seek).
2. The laptop reads a tiny copy of the same video (144p, about 0.1 Mbps) with
   yt-dlp and ffmpeg, starting at the TV's position and running ahead of it, and
   turns each tenth of a second into one colour for the left half of the picture
   and one for the right.
3. Ten times a second the lamps are sent the colour for "now + a little", so the
   lamps' own delay (40-150 ms measured) is covered.

The TV's own playback is untouched. Only YouTube (TizenTube or the YouTube app)
works: Netflix, live TV, HDMI and games give no video id to follow.
"""

from __future__ import annotations

import asyncio
import colorsys
import json
import logging
import os
import socket
import sys
import time
from dataclasses import dataclass, field

log = logging.getLogger("astra.tvlights")

FPS = 10                       # colours per second of video, and updates per second to the lamps
GRID_W, GRID_H = 16, 9         # the picture is shrunk to this before colours are taken
FRAME = GRID_W * GRID_H * 3
LEAD_S = 0.15                  # look this far ahead to cover the lamps' delay
SMOOTH = 0.5                   # share of the way to the new colour each tenth of a second
KEEPALIVE_S = 1.0              # resend the same colour this often (UDP can drop one)
KEEP_BEHIND_S = 30             # colours kept for seeking back a little
MIN_DIM, MAX_DIM = 10, 100     # WiZ dimming range used
WIZ_PORT = 38899
PLAYING, PAUSED, BUFFERING, AD = "1", "2", "3", "1081"
# 144p, then the next smallest plain file. Not YouTube's 144p "playlist" stream: it can't be seeked.
FORMATS = "160/278/bv*[height<=240][protocol^=http]/worst[protocol^=http]"


# --- picture -> colour ------------------------------------------------------

def zone_colour(frame: bytes, x0: int, x1: int) -> tuple[int, int, int, int]:
    """(r, g, b, dimming) for columns x0..x1 of a GRID_W x GRID_H rgb frame.

    A plain average turns every busy scene grey-brown, so vivid pixels count far
    more than dull ones; the brightness comes from the plain average, so a dark
    scene dims the lamp."""
    tr = tg = tb = weight = luma = 0.0
    n = 0
    for y in range(GRID_H):
        row = y * GRID_W * 3
        for x in range(x0, x1):
            i = row + x * 3
            r, g, b = frame[i] / 255, frame[i + 1] / 255, frame[i + 2] / 255
            hi, lo = max(r, g, b), min(r, g, b)
            sat = (hi - lo) / hi if hi > 0 else 0.0
            w = 0.05 + (sat * hi) ** 2 * 4
            tr, tg, tb, weight = tr + r * w, tg + g * w, tb + b * w, weight + w
            luma += 0.2126 * r + 0.7152 * g + 0.0722 * b
            n += 1
    if not n:
        return (0, 0, 0, MIN_DIM)
    r, g, b = tr / weight, tg / weight, tb / weight
    h, s, v = colorsys.rgb_to_hsv(r, g, b)
    s = min(1.0, s * 1.35)              # lamps wash colours out; push them a bit
    r, g, b = colorsys.hsv_to_rgb(h, s, 1.0)
    level = min(1.0, (luma / n) * 1.8) ** 0.8
    dimming = round(MIN_DIM + (MAX_DIM - MIN_DIM) * level)
    return (round(r * 255), round(g * 255), round(b * 255), dimming)


def frame_zones(frame: bytes) -> dict[str, tuple[int, int, int, int]]:
    half = GRID_W // 2
    return {"left": zone_colour(frame, 0, half), "right": zone_colour(frame, half, GRID_W),
            "all": zone_colour(frame, 0, GRID_W)}


# --- the colours of one video -------------------------------------------------

async def stream_url(video_id: str) -> str:
    """The address of the video's smallest seekable file (nothing is downloaded here)."""
    proc = await asyncio.create_subprocess_exec(
        sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-warnings", "-q", "-f", FORMATS, "-g",
        f"https://www.youtube.com/watch?v={video_id}",
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    try:
        out, err = await asyncio.wait_for(proc.communicate(), 30)
    except TimeoutError:
        proc.kill()
        raise RuntimeError("yt-dlp took too long")
    url = out.decode().strip().splitlines()[0] if out.strip() else ""
    if not url:
        raise RuntimeError("yt-dlp: " + err.decode(errors="replace")[-200:])
    return url


class Track:
    """Colours for one video, read ahead of the TV's position by ffmpeg."""

    def __init__(self, video_id: str, url_for=stream_url, ffmpeg: str = "ffmpeg") -> None:
        self.video_id, self.url_for, self.ffmpeg = video_id, url_for, ffmpeg
        self.colours: dict[int, dict] = {}
        self.url = ""
        self.start = self.head = -1          # frames: where the reader began and how far it got
        self._reader: asyncio.Task | None = None
        self._proc = None
        self.failed = False

    def at(self, seconds: float) -> dict | None:
        return self.colours.get(int(seconds * FPS))

    def covers(self, seconds: float) -> bool:
        """The reader is on its way to this moment (or past it)."""
        f = int(seconds * FPS)
        running = self._reader is not None and not self._reader.done()
        return f in self.colours or (running and self.start <= f <= self.head + 5 * FPS)

    async def follow(self, seconds: float) -> None:
        """Makes sure colours are being made from `seconds` on (after a start or a seek)."""
        if self.failed or self.covers(seconds):
            return
        await self.close()
        self.start = self.head = int(max(0.0, seconds) * FPS)
        self._reader = asyncio.create_task(self._read(max(0.0, seconds)))

    async def _read(self, seconds: float) -> None:
        began = time.monotonic()
        try:
            if not self.url:
                self.url = await self.url_for(self.video_id)
            self._proc = await asyncio.create_subprocess_exec(
                self.ffmpeg, "-nostdin", "-v", "error", "-ss", f"{seconds:.2f}", "-i", self.url,
                "-an", "-vf", f"fps={FPS},scale={GRID_W}:{GRID_H}", "-f", "rawvideo", "-pix_fmt", "rgb24", "-",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
            first = True
            while True:
                try:
                    frame = await self._proc.stdout.readexactly(FRAME)
                except asyncio.IncompleteReadError:
                    break
                self.colours[self.head] = frame_zones(frame)
                self.head += 1
                if first:
                    log.info("tv lights: first colours %.1fs after asking", time.monotonic() - began)
                    first = False
            if first:
                log.warning("tv lights: no picture for this video")
                self.url = ""                # maybe the address ran out; fetch a new one next time
        except asyncio.CancelledError:
            raise
        except Exception as e:
            log.warning("tv lights: can't read the video (%s)", str(e)[:200])
            self.failed = True
        finally:
            await self._kill()

    def forget_before(self, seconds: float) -> None:
        cut = int((seconds - KEEP_BEHIND_S) * FPS)
        for f in [f for f in self.colours if f < cut]:
            del self.colours[f]

    async def _kill(self) -> None:
        proc, self._proc = self._proc, None
        if proc and proc.returncode is None:
            proc.kill()
            try:
                await proc.wait()
            except Exception:
                pass

    async def close(self) -> None:
        reader, self._reader = self._reader, None
        if reader and not reader.done():
            reader.cancel()
            try:
                await reader
            except (asyncio.CancelledError, Exception):
                pass
        await self._kill()


# --- where the TV is ---------------------------------------------------------------

@dataclass
class Playback:
    video_id: str = ""
    seconds: float = 0.0
    state: str = ""
    tv: bool | None = None        # is the TV's YouTube connected to Astra (None: not known yet)
    at: float = field(default_factory=time.monotonic)

    def position(self, now: float | None = None) -> float:
        now = time.monotonic() if now is None else now
        return self.seconds + (now - self.at if self.state == PLAYING else 0.0)

    def update(self, event: dict, now: float | None = None) -> None:
        """A nowPlaying or onStateChange message from the lounge link."""
        now = time.monotonic() if now is None else now
        if "tv" in event:
            self.tv = event["tv"]
            return
        if "videoId" in event:
            self.video_id = str(event.get("videoId") or "")
        if event.get("state") is not None:
            self.state = str(event["state"])
        try:
            self.seconds = float(event["currentTime"])
            self.at = now
        except (KeyError, TypeError, ValueError):
            pass


# --- sending to the lamps -------------------------------------------------------------

class Lamps:
    """Fire-and-forget colours straight to the bulbs (no waiting for answers)."""

    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setblocking(False)
        self.now: dict[str, list[float]] = {}     # ip -> the colour last sent [r, g, b, dimming]
        self.sent_at: dict[str, float] = {}

    def show(self, ip: str, target: tuple[int, int, int, int], smooth: float = SMOOTH) -> bool:
        cur = self.now.get(ip)
        new = list(map(float, target)) if cur is None else [c + (t - c) * smooth for c, t in zip(cur, target)]
        rounded = [round(v) for v in new]
        old = [round(v) for v in cur] if cur else None
        self.now[ip] = new
        changed = old is None or max(abs(a - b) for a, b in zip(rounded, old)) >= 2
        if not changed and time.monotonic() - self.sent_at.get(ip, 0) < KEEPALIVE_S:
            return False
        r, g, b, dim = rounded
        params = {"state": True, "r": r, "g": g, "b": b, "dimming": max(MIN_DIM, min(MAX_DIM, dim))}
        try:
            self.sock.sendto(json.dumps({"method": "setPilot", "params": params}).encode(), (ip, WIZ_PORT))
        except OSError:
            return False
        self.sent_at[ip] = time.monotonic()
        try:   # throw away the bulbs' answers
            while self.sock.recv(2048):
                pass
        except (BlockingIOError, OSError):
            pass
        return True

    def close(self) -> None:
        self.sock.close()


def zones_for(names: list[str]) -> dict[str, str]:
    """Which half of the picture each lamp follows. .env ASTRA_TV_SYNC_ZONES,
    e.g. "Bulb 1=left,Bulb 2=right" (or =all). Default: first lamp left, second right."""
    wanted = {}
    for part in os.getenv("ASTRA_TV_SYNC_ZONES", "").split(","):
        name, _, zone = part.partition("=")
        if zone.strip().lower() in ("left", "right", "all"):
            wanted[name.strip().lower()] = zone.strip().lower()
    names = sorted(names)
    default = {n: ("left", "right")[i] if len(names) == 2 else "all" for i, n in enumerate(names)}
    return {n: wanted.get(n.lower(), default[n]) for n in names}


# --- the whole thing ---------------------------------------------------------------------

class TVLightSync:
    """Started and stopped by voice ("sync my lights with the TV" / "stop syncing my lights")."""

    def __init__(self, lights, address: str, watch=None, track=Track) -> None:
        self.lights, self.address = lights, address
        self.watch = watch                     # async (address, on_event) -> runs until cancelled
        self.track_class = track
        self.macs: set[str] = set()            # the lamps that follow; the others are left alone
        self.on_change = None                  # called when status() changes
        self.playback = Playback()
        self.track: Track | None = None
        self._tasks: list[asyncio.Task] = []
        self.started_at = 0.0

    @property
    def running(self) -> bool:
        return any(not t.done() for t in self._tasks)

    def follows(self, mac: str) -> bool:
        return self.running and mac in self.macs

    def status(self) -> str:
        """For the app: "off", "following", "no tv" (YouTube isn't connected) or "waiting"."""
        if not self.running:
            return "off"
        p = self.playback
        if p.video_id and p.state in (PLAYING, PAUSED, BUFFERING):
            return "following"
        return "no tv" if p.tv is False else "waiting"

    def summary(self) -> str:
        if not self.running:
            return "TV light sync: off."
        if self.playback.state == PLAYING:
            what = "following the video"
        elif self.playback.tv is False:
            what = "but the TV's YouTube isn't connected to you, so there is no video to follow"
        else:
            what = "waiting for a YouTube video"
        names = ", ".join(b.name for m, b in self.lights.bulbs.items() if m in self.macs)
        return f"TV light sync: on{f' for {names}' if names else ''}, {what}."

    async def sees(self, wait: float = 5.0) -> str:
        """What it found just after starting: "video", "no tv" or "no video"."""
        until = time.monotonic() + wait
        while time.monotonic() < until:
            if self.playback.video_id:
                return "video"
            await asyncio.sleep(0.1)
        return "no tv" if self.playback.tv is False else "no video"

    def start(self, macs: list[str] | None = None) -> bool:
        """Adds these lamps (None = all of them). False if they were all following already."""
        wanted = {m for m in self.lights.bulbs if macs is None or m in macs}
        if self.running:
            new = wanted - self.macs
            self.macs |= new
            return bool(new)
        self.macs = wanted
        self.playback = Playback()
        self.started_at = time.monotonic()
        self._tasks = [asyncio.create_task(self._watch()), asyncio.create_task(self._show())]
        log.info("tv lights: on")
        return True

    async def release(self, macs: list[str] | None = None) -> list[str]:
        """Lets go of these lamps (None = all) and says which had been following.
        The rest carry on; with none left it stops."""
        if not self.running:
            await self.stop()
            return []
        gone = [m for m in self.macs if macs is None or m in macs]
        self.macs = self.macs - set(gone)
        if not self.macs:
            await self.stop()
        return gone

    async def stop(self) -> bool:
        """False if it wasn't on. The caller puts the lamps back."""
        if not self._tasks:
            return False
        tasks, self._tasks = self._tasks, []
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        if self.track:
            await self.track.close()
            self.track = None
        log.info("tv lights: off")
        return True

    async def _watch(self) -> None:
        def heard(event: dict) -> None:
            before = self.status()
            self.playback.update(event)
            if self.on_change and self.status() != before:
                self.on_change()
        await self.watch(self.address, heard)

    def _bulbs(self) -> list:
        return [b for m, b in self.lights.bulbs.items() if b.ip and m in self.macs]

    async def _show(self) -> None:
        lamps = Lamps()
        try:
            while True:
                await asyncio.sleep(1 / FPS)
                try:
                    await self._tick(lamps)
                except Exception:
                    log.exception("tv lights")
                    await asyncio.sleep(1)
        finally:
            lamps.close()

    async def _tick(self, lamps: Lamps) -> None:
        p = self.playback
        if not p.video_id or p.state not in (PLAYING, PAUSED, BUFFERING):
            return                                  # nothing to follow: lamps stay as they are
        if self.track is None or self.track.video_id != p.video_id:
            if self.track:
                await self.track.close()
            self.track = self.track_class(p.video_id)
        pos = p.position()
        await self.track.follow(pos)
        self.track.forget_before(pos)
        colours = self.track.at(pos + LEAD_S)
        if colours is None:
            return
        bulbs = self._bulbs()
        # A lamp on its own takes the whole picture, not one half of it.
        zones = zones_for([b.name for b in bulbs]) if len(bulbs) > 1 else {b.name: "all" for b in bulbs}
        for b in bulbs:
            lamps.show(b.ip, colours[zones[b.name]])
