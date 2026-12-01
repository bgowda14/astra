"""The Tapo camera, through Frigate (M7).

Frigate does the watching (person/cat detection on the laptop's Intel GPU) and
keeps its own short motion recordings. astra-core decides what it should do:

    HOME   detection, recording and snapshots off. Nobody is watched.
    AWAY   all on. A person → push to your phone with a snapshot right away,
           and the clip saved under Alerts. A cat → clip saved under Cats
           (at most one every CAT_GAP_S).

Frigate is switched over MQTT (a local Mosquitto); events come back the same
way. Clips and snapshots are fetched from Frigate's API on 127.0.0.1:5000 and
filed by `storage` in the dated Recordings folders, which are capped in size.
"""

from __future__ import annotations

import asyncio
import json
import logging
import secrets
import time
from collections.abc import Awaitable, Callable
from datetime import datetime
from pathlib import Path

import httpx

from . import config, storage

log = logging.getLogger("astra.camera")

MODES = ("home", "away")


class Camera:
    CAT_GAP_S = 10 * 60          # at most one cat clip per 10 minutes
    CLIP_READY_S = 12            # Frigate needs a moment to finish a clip's last segment
    ALERT_GAP_S = 60             # one push per minute is plenty, even with several people
    RESTART_GAP_S = 15 * 60      # restart a recorder that isn't recording at most this often

    def __init__(self,
                 on_state: Callable[[dict], Awaitable[None]] | None = None,
                 on_alert: Callable[[str, bytes | None], Awaitable[None]] | None = None) -> None:
        self.name = config.CAMERA_NAME
        self.state_file = config.DATA_DIR / "camera.json"
        saved = self._load()
        self.mode: str = saved.get("mode", "home")
        self.frigate_online = False
        self.last_person: float | None = saved.get("last_person")
        self.last_cat: float | None = saved.get("last_cat")
        self.on_state = on_state
        self.on_alert = on_alert
        self._client = None              # aiomqtt client while connected
        self._alerted: set[str] = set()  # Frigate event ids we've already pushed
        self._last_push = 0.0
        self._last_cat_clip = 0.0
        self._last_restart = 0.0
        self.topic = self._ntfy_topic()
        # Tapo privacy mode: the camera itself stops seeing/streaming. On in HOME.
        self.privacy: bool | None = None     # what the camera last told us (None = unknown)
        self.privacy_error = ""
        self.live_until = 0.0                # live view open (privacy lifted) until then
        self._privacy_lock = asyncio.Lock()
        # After a rejected login, wait (repeated failures can lock the camera's login).
        self._login_rejected: tuple[float, float] | None = None   # (when, camera.env mtime)
        self.lens_off: bool | None = None   # Tapo's own privacy mode (bonus), if its login works
        self.tapo_error = ""

    # ---------- state ----------

    def _load(self) -> dict:
        try:
            return json.loads(self.state_file.read_text())
        except (OSError, ValueError):
            return {}

    def _save(self) -> None:
        self.state_file.write_text(json.dumps({
            "mode": self.mode, "last_person": self.last_person, "last_cat": self.last_cat}))

    def _ntfy_topic(self) -> str:
        """A long random topic name: only phones that know it get the alerts."""
        if config.NTFY_TOPIC:
            return config.NTFY_TOPIC
        path = config.DATA_DIR / "ntfy-topic.txt"
        try:
            return path.read_text().strip()
        except OSError:
            topic = "astra-" + secrets.token_urlsafe(18).replace("_", "x").replace("-", "x")
            path.write_text(topic + "\n")
            return topic

    def state(self) -> dict:
        return {
            "mode": self.mode,
            "online": self.frigate_online,
            "last_person": self.last_person,
            "last_cat": self.last_cat,
            "privacy": self.privacy,
            "privacy_error": self.privacy_error,
            "lens_off": self.lens_off,
            "live": self.live,
        }

    @property
    def live(self) -> bool:
        return self.live_until > time.time()

    @property
    def wants_privacy(self) -> bool:
        """Privacy mode should be on: at HOME, unless you opened the live view."""
        return self.mode == "home" and not self.live

    def summary(self) -> str:
        """One line for the brain's system prompt."""
        if not self.frigate_online:
            return f"Camera: {self.mode.upper()} mode, but the camera system is offline."
        def ago(t):
            if not t:
                return "never"
            mins = int((time.time() - t) / 60)
            return "just now" if mins < 1 else f"{mins} min ago" if mins < 120 else f"{mins // 60} h ago"
        lens = {True: "PRIVATE (cut off from the network: nothing it sees can go anywhere)",
                False: "not private", None: "privacy unknown"}[self.privacy]
        return (f"Camera: {self.mode.upper()} mode, {lens} "
                f"({'watching for people and cats' if self.mode == 'away' else 'not watching or recording'}). "
                f"Last person seen while away: {ago(self.last_person)}. Last cat: {ago(self.last_cat)}.")

    async def set_mode(self, mode: str) -> dict:
        mode = mode.lower().strip()
        if mode not in MODES:
            raise ValueError(f"mode must be one of {MODES}")
        changed = mode != self.mode
        self.mode = mode
        self._save()
        if mode == "away":
            self.live_until = 0.0
            await self._sync_privacy(force=True)   # lens on first, then Frigate starts watching
            await self._apply_mode()
        else:
            await self._apply_mode()     # Frigate stops first, then the lens goes dark
            await self._sync_privacy(force=True)
        if changed:
            log.info("camera mode → %s", mode.upper())
        await self._tell_phones()
        return self.state()

    async def _apply_mode(self) -> None:
        """Tells Frigate what to do in this mode (again after it restarts)."""
        if self._client is None:
            return
        value = "ON" if self.mode == "away" else "OFF"
        for what in ("detect", "recordings", "snapshots"):
            await self._client.publish(f"frigate/{self.name}/{what}/set", value)

    # ---------- privacy mode (Tapo) ----------

    def _tapo_login(self) -> str:
        try:
            env = dict(l.rstrip("\n").split("=", 1) for l in
                       (config.DATA_DIR / "camera.env").read_text().splitlines() if "=" in l)
        except OSError:
            return ""
        return env.get("TAPO_CLOUD_PASSWORD", "")

    def _net(self, action: str) -> str:
        """The network cutoff helper: block / unblock / status → "blocked" or "open"."""
        import subprocess
        r = subprocess.run(["sudo", "-n", config.CAMERA_NET_HELPER, action],
                           capture_output=True, text=True, timeout=10)
        if r.returncode != 0:
            raise RuntimeError("the camera cutoff isn't set up yet (run sudo "
                               "~/astra/server/deploy/setup-camera-cutoff.sh)")
        return r.stdout.strip()

    def _set_tapo(self, enabled: bool) -> bool:
        """Tapo's own privacy mode (lens off), when its login works."""
        from pytapo import Tapo
        password = self._tapo_login()
        tapo = Tapo(config.CAMERA_HOST, "admin", password, password, printWarnInformation=False)
        if tapo.getPrivacyMode().get("enabled") != ("on" if enabled else "off"):
            tapo.setPrivacyMode(enabled)
        return tapo.getPrivacyMode().get("enabled") == "on"

    def _try_tapo(self, enabled: bool) -> None:
        """Best effort: never blocks privacy, never hammers a rejected login."""
        if not self._tapo_login():
            return
        if self._login_rejected:
            when, mtime = self._login_rejected
            if self._login_mtime() == mtime and time.time() - when < 30 * 60:
                return
        try:
            self.lens_off = self._set_tapo(enabled)
            self._login_rejected = None
            self.tapo_error = ""
        except Exception as e:
            self.tapo_error = _short_tapo_error(e)
            if "rejected" in self.tapo_error:
                self._login_rejected = (time.time(), self._login_mtime())
            log.info("camera: Tapo privacy mode unavailable: %s", self.tapo_error)

    def _set_privacy_blocking(self, enabled: bool) -> bool:
        """Private = the camera is cut off from the network (the laptop drops all
        its traffic). Tapo's lens-off mode is added on top when its login works.
        The camera is only reachable while it isn't cut off, hence the order."""
        if enabled:
            if self._net("status") == "open":
                self._try_tapo(True)          # lens off while we can still reach it
            return self._net("block") == "blocked"
        opened = self._net("unblock") == "open"
        self._try_tapo(False)                 # lens back on
        return not opened

    def _login_mtime(self) -> float:
        try:
            return (config.DATA_DIR / "camera.env").stat().st_mtime
        except OSError:
            return 0.0

    async def _sync_privacy(self, force: bool = False) -> None:
        """Puts the camera where it should be right now (private at HOME)."""
        want = self.wants_privacy
        async with self._privacy_lock:
            try:
                now = await asyncio.wait_for(asyncio.to_thread(self._set_privacy_blocking, want), 40)
                if now != self.privacy:
                    log.info("camera: %s", "PRIVATE (cut off)" if now else "open")
                self.privacy, self.privacy_error = now, ""
            except Exception as e:
                self.privacy_error = str(e)[:200]
                log.warning("camera: couldn't set privacy: %s", self.privacy_error)
        await self._tell_phones()

    async def start_live(self, minutes: float = 15) -> dict:
        """You asked to watch live (and agreed to lift privacy mode)."""
        self.live_until = time.time() + minutes * 60
        log.info("camera: live view opened%s", " (privacy lifted)" if self.mode == "home" else "")
        await self._sync_privacy(force=True)
        if self.privacy:   # couldn't lift it: no live view
            self.live_until = 0.0
            await self._tell_phones()
        return self.state()

    async def stop_live(self) -> dict:
        if self.live_until:
            self.live_until = 0.0
            log.info("camera: live view closed")
            await self._sync_privacy(force=True)
        return self.state()

    async def keep_private(self) -> None:
        """Every few minutes: close an abandoned live view and put privacy back
        if it was turned off some other way (e.g. in the Tapo app) while home."""
        await self._sync_privacy()   # right away at startup
        while True:
            await asyncio.sleep(60)
            try:
                expired = self.live_until and not self.live
                if expired:
                    self.live_until = 0.0
                if expired or self.privacy != self.wants_privacy or int(time.time()) % 300 < 60:
                    await self._sync_privacy()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("camera: privacy check")

    async def _tell_phones(self) -> None:
        if self.on_state:
            await self.on_state(self.state())

    # ---------- main loop ----------

    async def run(self) -> None:
        """Stays connected to Mosquitto for as long as astra-core runs."""
        import aiomqtt
        while True:
            try:
                async with aiomqtt.Client(config.MQTT_HOST, config.MQTT_PORT, identifier="astra-core") as client:
                    self._client = client
                    await client.subscribe("frigate/available")
                    await client.subscribe("frigate/events")
                    log.info("camera: connected to MQTT")
                    async for message in client.messages:
                        try:
                            await self._on_message(str(message.topic), message.payload)
                        except Exception:
                            log.exception("camera: handling %s", message.topic)
            except asyncio.CancelledError:
                raise
            except Exception as e:  # Mosquitto not up yet, restarting, …
                log.info("camera: MQTT unavailable (%s); retrying", e)
            self._client = None
            if self.frigate_online:
                self.frigate_online = False
                await self._tell_phones()
            await asyncio.sleep(10)

    async def _on_message(self, topic: str, payload) -> None:
        text = payload.decode() if isinstance(payload, (bytes, bytearray)) else str(payload)
        if topic == "frigate/available":
            online = text == "online"
            if online:
                await self._apply_mode()   # Frigate starts from its config (all on)
            if online != self.frigate_online:
                self.frigate_online = online
                log.info("camera: Frigate %s", "online" if online else "offline")
                await self._tell_phones()
        elif topic == "frigate/events":
            await self._on_event(json.loads(text))

    async def _on_event(self, event: dict) -> None:
        kind = event.get("type")
        after = event.get("after") or {}
        label = after.get("label")
        if after.get("camera") != self.name or label not in ("person", "cat"):
            return
        if self.mode != "away" or after.get("false_positive", True):
            return
        event_id = after.get("id", "")
        now = time.time()
        if label == "person":
            self.last_person = now
            if event_id not in self._alerted and now - self._last_push > self.ALERT_GAP_S:
                self._alerted.add(event_id)
                self._last_push = now
                asyncio.create_task(self._alert(event_id))
        else:
            self.last_cat = now
        self._save()
        if kind == "end" and after.get("has_clip"):
            if label == "cat":
                if now - self._last_cat_clip < self.CAT_GAP_S:
                    return
                self._last_cat_clip = now
            asyncio.create_task(self._save_clip(event_id, label, after.get("start_time") or now))

    # ---------- alerts and clips ----------

    async def _alert(self, event_id: str) -> None:
        snapshot = await self.fetch(f"/api/events/{event_id}/snapshot.jpg?bbox=1&quality=80")
        message = "Someone is in the room while you're away."
        log.info("camera: person alert (event %s)", event_id)
        await self.push("Person at home", message, snapshot)
        if snapshot:
            path = storage.clip_path(config.RECORDINGS_DIR, datetime.now(), "person", "jpg")
            path.write_bytes(snapshot)
        if self.on_alert:
            await self.on_alert(message, snapshot)

    async def _save_clip(self, event_id: str, label: str, started: float) -> None:
        await asyncio.sleep(self.CLIP_READY_S)
        clip = None
        for _ in range(3):
            clip = await self.fetch(f"/api/events/{event_id}/clip.mp4", timeout=60)
            if clip and len(clip) > 10_000:
                break
            await asyncio.sleep(10)
        if not clip:
            log.warning("camera: no clip for %s event %s", label, event_id)
            await self._not_recording()
            return
        when = datetime.fromtimestamp(started)
        if label == "cat":
            # Cats go to the shared drive, so you can watch them from your phone or Mac.
            root, cap = config.CAT_RECORDINGS_DIR, config.CAT_RECORDINGS_CAP_GB
            path = storage.dated_path(root, when)
        else:
            root, cap = config.RECORDINGS_DIR, config.RECORDINGS_CAP_GB
            path = storage.clip_path(root, when, label)
        path.write_bytes(clip)
        log.info("camera: saved %s clip %s (%.1f MB)", label, path, len(clip) / 1e6)
        removed = storage.prune(root, cap)
        if removed:
            log.info("camera: %s over %d GB, removed %d oldest files", root.name, cap, removed)

    async def _not_recording(self) -> None:
        """A clip is missing while Away. Frigate can go on for hours saving video
        it then throws away (seen 2026-11-30), without recovering, so restart it
        and say so. Coming Home explains a missing clip by itself."""
        if self.mode != "away" or time.time() - self._last_restart < self.RESTART_GAP_S:
            return
        self._last_restart = time.time()
        restarted = await self.restart_recorder()
        log.warning("camera: recording looks broken, restart %s", "asked for" if restarted else "failed")
        await self.push("Astra camera", "A video didn't save. " + (
            "I'm restarting the recorder, so watching pauses for about a minute." if restarted
            else "I couldn't restart the recorder, so videos may not be saving."))

    async def restart_recorder(self) -> bool:
        """Asks Frigate to restart itself; the mode is applied again when it's back."""
        try:
            async with httpx.AsyncClient(base_url=config.FRIGATE_URL, timeout=15) as http:
                return (await http.post("/api/restart")).status_code == 200
        except httpx.HTTPError as e:
            log.info("camera: Frigate restart failed: %s", type(e).__name__)
            return False

    async def fetch(self, path: str, timeout: float = 10) -> bytes | None:
        """GET from Frigate's API; None if it isn't there."""
        try:
            async with httpx.AsyncClient(base_url=config.FRIGATE_URL, timeout=timeout) as http:
                r = await http.get(path)
                return r.content if r.status_code == 200 else None
        except httpx.HTTPError as e:
            log.info("camera: Frigate %s failed: %s", path, e)
            return None

    async def frame(self) -> bytes | None:
        """A fresh still from the camera (works in HOME mode too), for the app."""
        try:
            async with httpx.AsyncClient(timeout=8) as http:
                r = await http.get(f"{config.GO2RTC_URL}/api/frame.jpeg", params={"src": self.name})
                return r.content if r.status_code == 200 and r.content else None
        except httpx.HTTPError:
            return None

    async def push(self, title: str, message: str, image: bytes | None = None) -> bool:
        """Sends a notification to your phone.

        The photo (and a copy of the alert) goes to the laptop's own ntfy
        server, which only your Tailscale devices can reach. The pop-up itself
        goes through ntfy.sh on a private channel name: it carries only the
        short text and a link to the photo on the laptop, never the photo.
        """
        headers = {"Title": title, "Priority": "high", "Tags": "rotating_light"}
        photo_url = None
        ok = False
        try:
            async with httpx.AsyncClient(timeout=10) as http:
                if image:
                    r = await http.put(f"{config.NTFY_URL}/{self.topic}", content=image,
                                       headers=headers | {"Message": message, "Filename": "snapshot.jpg"})
                    if r.status_code == 200:
                        photo_url = (r.json().get("attachment") or {}).get("url")
                else:
                    r = await http.post(f"{config.NTFY_URL}/{self.topic}", content=message.encode(), headers=headers)
                ok = r.status_code == 200
                if not ok:
                    log.warning("camera: local push failed: %s %s", r.status_code, r.text[:200])
                if config.NTFY_PUBLIC_TOPIC:
                    public = dict(headers)
                    if photo_url:
                        public |= {"Attach": photo_url, "Click": photo_url}
                    r = await http.post(f"{config.NTFY_PUBLIC_URL}/{config.NTFY_PUBLIC_TOPIC}",
                                        content=message.encode(), headers=public)
                    ok = r.status_code == 200
                    if not ok:
                        log.warning("camera: push failed: %s %s", r.status_code, r.text[:200])
        except httpx.HTTPError as e:
            log.warning("camera: push failed: %s", e)
        return ok


def _short_tapo_error(e: Exception) -> str:
    text = str(e)
    if "Invalid authentication" in text or "-40401" in text or "credentials" in text.lower():
        return "the Tapo login was rejected (check the password, or turn on Third-Party Compatibility in the Tapo app)"
    return text[:150]


SET_CAMERA_MODE_TOOL = {"type": "function", "function": {
    "name": "set_camera_mode",
    "description": ("Switch the home camera between HOME and AWAY. Use AWAY when someone says they're leaving, "
                    "going out, or asks Astra to watch the place; HOME when they're back or ask to stop watching. "
                    "AWAY: watches for people (sends a push alert with a photo) and cats (saves clips). "
                    "HOME: the camera's privacy mode is on, so it can't see, stream or record anything."),
    "parameters": {"type": "object", "properties": {
        "mode": {"type": "string", "enum": list(MODES)},
    }, "required": ["mode"]},
}}
