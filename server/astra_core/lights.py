"""WiZ lights, controlled locally over the home network (UDP, no cloud).

Bulbs are known by MAC address (stable) and found by a broadcast scan of the
home network, so they keep working when their IP addresses change. Each
phone sends the state it wants ("both on, this colour, 60%"); we apply it and
broadcast the resulting state, so every phone's Lights page stays in sync.

    ~/astra-data/lights.json     {"bulbs": {"aabbccddeeff": {"name": "Bulb 1"}, ...},
                                  "broadcast": "<your network's broadcast address>"}
"""

import asyncio
import colorsys
import json
import logging
import re
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path

from . import config

log = logging.getLogger("astra.lights")

# Below this saturation the wheel means "white", which bulbs do far better with
# their white LEDs (colour temperature) than by mixing red, green and blue.
WHITE_BELOW_SATURATION = 0.15


# How the recognizer writes a number after "bulb": "bulb one", "bulb to", "lamp for".
_NUMBERS = {"one": "1", "won": "1", "two": "2", "to": "2", "too": "2", "three": "3", "four": "4", "for": "4"}


def _spoken(name: str, short: bool = False) -> str:
    """A bulb's name, or what was said, in one comparable form. With short, also
    without "the" in front and "light", "lamp" or "bulb" after."""
    said = " ".join(re.sub(r"[^a-z0-9 ]+", " ", name.lower()).split())
    said = re.sub(r"\b(bulb|lamp|light) (?:number )?(\w+)",
                  lambda m: f"{m[1]} {_NUMBERS.get(m[2], m[2])}", said)
    if short:
        said = re.sub(r"^(?:(?:the|my) )+", "", said)
        said = re.sub(r"(?<=\w) (?:light|lamp|bulb)$", "", said)
    return said.replace(" ", "")


@dataclass
class Bulb:
    mac: str
    name: str
    ip: str | None = None
    on: bool = False
    hue: float = 0.08          # 0..1, the colour wheel's angle
    saturation: float = 0.7    # 0..1, wheel centre (white) to edge (full colour)
    brightness: float = 0.8    # 0..1
    reachable: bool = False
    last_seen: float = 0.0

    def public(self) -> dict:
        d = asdict(self)
        d.pop("last_seen")
        return d


def kelvin_for(hue: float, saturation: float) -> int:
    """White shade for the wheel's centre: warmer on the orange side, cooler on the blue."""
    warm_side = abs(((hue + 0.5) % 1.0) - 0.5) < 0.25   # reds/oranges/yellows
    return 2700 if warm_side else 5000


def pilot_for(b: Bulb):
    """The WiZ command for a bulb's wanted state."""
    from pywizlight import PilotBuilder
    level = max(10, min(255, round(b.brightness * 255)))
    if b.saturation < WHITE_BELOW_SATURATION:
        return PilotBuilder(brightness=level, colortemp=kelvin_for(b.hue, b.saturation))
    r, g, bl = colorsys.hsv_to_rgb(b.hue % 1.0, min(1.0, b.saturation), 1.0)
    return PilotBuilder(brightness=level, rgb=(round(r * 255), round(g * 255), round(bl * 255)))


@dataclass
class Lights:
    store: Path = field(default_factory=lambda: config.DATA_DIR / "lights.json")
    bulbs: dict[str, Bulb] = field(default_factory=dict)
    broadcast: str = "255.255.255.255"

    def __post_init__(self) -> None:
        self._lock = asyncio.Lock()
        self._load()

    # --- config -----------------------------------------------------------

    def _load(self) -> None:
        try:
            data = json.loads(self.store.read_text())
        except (OSError, ValueError):
            data = {}
        self.broadcast = data.get("broadcast", self.broadcast)
        for i, (mac, info) in enumerate(sorted(data.get("bulbs", {}).items()), 1):
            self.bulbs[mac] = Bulb(mac=mac, name=info.get("name", f"Bulb {i}"), ip=info.get("ip"))

    def _save(self) -> None:
        data = {"broadcast": self.broadcast,
                "bulbs": {m: {"name": b.name, "ip": b.ip} for m, b in self.bulbs.items()}}
        self.store.parent.mkdir(parents=True, exist_ok=True)
        self.store.write_text(json.dumps(data, indent=2))

    def find(self, name: str) -> str | None:
        """The MAC of the bulb a spoken name means: exact first ("bulb one" is
        "Bulb 1", "the Fado light" is "Fado"), then a close match ("fado" heard
        as "fato"), as long as only one bulb fits."""
        import difflib
        for short in (False, True):
            said = _spoken(name, short)
            keys = [(_spoken(b.name, short), mac) for mac, b in self.bulbs.items()]
            exact = [mac for key, mac in keys if key == said]
            if exact:
                return exact[0] if len(exact) == 1 else None
        if any(c.isdigit() for c in said):   # "Bulb 1" must never turn into "Bulb 2"
            return None
        close = [mac for key, mac in keys if difflib.SequenceMatcher(None, said, key).ratio() >= 0.75]
        return close[0] if len(close) == 1 else None

    def rename(self, mac: str, new_name: str) -> str:
        """Gives a bulb a new name (kept in lights.json). Returns the name it had."""
        new_name = " ".join(new_name.split())
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 '-]{0,19}", new_name):
            raise ValueError("A light's name can be up to 20 letters, numbers or spaces.")
        if new_name.lower() in ("all", "both", "everything", "lights", "light"):
            raise ValueError(f"\u201c{new_name}\u201d would be confused with all the lights.")
        taken = [b for m, b in self.bulbs.items() if m != mac and b.name.lower() == new_name.lower()]
        if taken:
            raise ValueError(f"Another light is already called {taken[0].name}.")
        old, self.bulbs[mac].name = self.bulbs[mac].name, new_name
        self._save()
        return old

    async def flash(self, mac: str, times: int = 3) -> None:
        """Blinks one bulb so you can see which it is, then puts it back."""
        b = self.bulbs[mac]
        was_on, was_level = b.on, b.brightness
        for _ in range(times):
            await self.apply([mac], on=False)
            await asyncio.sleep(0.5)
            await self.apply([mac], on=True, brightness=1.0)
            await asyncio.sleep(0.5)
        await self.apply([mac], on=was_on, brightness=was_level)

    def state(self) -> list[dict]:
        return [b.public() for b in sorted(self.bulbs.values(), key=lambda b: b.name)]

    # --- finding bulbs ----------------------------------------------------------

    async def discover(self) -> int:
        """Broadcast scan; learns new bulbs and updates IP addresses."""
        from pywizlight.discovery import discover_lights
        try:
            found = await discover_lights(broadcast_space=self.broadcast, wait_time=3)
        except OSError as e:
            log.warning("light discovery failed: %s", e)
            found = []
        changed = self._from_neighbours()
        for light in found:
            mac = (light.mac or "").lower().replace(":", "")
            if not mac:
                continue
            bulb = self.bulbs.get(mac)
            if bulb is None:
                bulb = Bulb(mac=mac, name=f"Bulb {len(self.bulbs) + 1}")
                self.bulbs[mac] = bulb
                log.info("found a new bulb %s at %s", mac, light.ip)
                changed = True
            if bulb.ip != light.ip:
                bulb.ip, changed = light.ip, True
            bulb.reachable, bulb.last_seen = True, time.time()
        if changed:
            self._save()
        return len(found)

    def _from_neighbours(self, arp_table: str = "/proc/net/arp") -> bool:
        """Known bulbs found by MAC in the laptop's address table. Works even
        when bulbs ignore the broadcast scan (the laptop is their DHCP host)."""
        try:
            lines = Path(arp_table).read_text().splitlines()[1:]
        except OSError:
            return False
        changed = False
        for line in lines:
            parts = line.split()
            if len(parts) < 4 or parts[2] == "0x0":      # incomplete entry
                continue
            ip, mac = parts[0], parts[3].lower().replace(":", "")
            bulb = self.bulbs.get(mac)
            if bulb and bulb.ip != ip:
                bulb.ip, changed = ip, True
                log.info("bulb %s is at %s", bulb.name, ip)
        return changed

    async def refresh(self, skip: set[str] = frozenset()) -> None:
        """Reads each bulb's real state (someone may have used the WiZ app or a switch).
        Lamps following the TV are skipped: their colour of the moment isn't their own."""
        for b in list(self.bulbs.values()):
            if not b.ip or b.mac in skip:
                continue
            try:
                light = self._light(b)
                await asyncio.wait_for(light.updateState(), 2)
                st = light.state          # this pywizlight keeps the parsed state here...
                if isinstance(st, list):  # ...wrapped in a one-item list
                    st = st[0] if st else None
                if st is None:
                    raise RuntimeError("no state")
                b.on = bool(st.get_state())
                if st.get_brightness():
                    b.brightness = st.get_brightness() / 255
                rgb = st.get_rgb()
                if rgb and any(rgb):
                    h, s, _ = colorsys.rgb_to_hsv(*(c / 255 for c in rgb))
                    b.hue, b.saturation = h, s
                elif st.get_colortemp():
                    b.saturation = 0.0
                b.reachable, b.last_seen = True, time.time()
            except Exception:
                b.reachable = False

    # --- control -----------------------------------------------------------------

    def _light(self, b: Bulb):
        from pywizlight import wizlight
        if not hasattr(self, "_clients"):
            self._clients: dict[str, object] = {}
        client = self._clients.get(b.mac)
        if client is None or getattr(client, "ip", None) != b.ip:
            client = wizlight(b.ip)
            self._clients[b.mac] = client
        return client

    async def apply(self, macs: list[str] | None, on: bool | None = None, hue: float | None = None,
                    saturation: float | None = None, brightness: float | None = None) -> list[dict]:
        """Sets the wanted state on some bulbs (None = all) and returns every bulb's state."""
        targets = [self.bulbs[m] for m in (list(self.bulbs) if macs is None else macs) if m in self.bulbs]
        async with self._lock:
            for b in targets:
                if hue is not None:
                    b.hue = hue % 1.0
                if saturation is not None:
                    b.saturation = max(0.0, min(1.0, saturation))
                if brightness is not None:
                    b.brightness = max(0.05, min(1.0, brightness))
                if on is not None:
                    b.on = on
                elif hue is not None or saturation is not None or brightness is not None:
                    b.on = True   # picking a colour turns the light on
            await asyncio.gather(*(self._send(b) for b in targets))
        return self.state()

    async def resend(self, macs: list[str] | None = None) -> list[dict]:
        """Sends bulbs (None = all) their wanted state again (puts them back after TV light sync)."""
        async with self._lock:
            await asyncio.gather(*(self._send(b) for m, b in self.bulbs.items() if macs is None or m in macs))
        return self.state()

    async def _send(self, b: Bulb) -> None:
        if not b.ip:
            b.reachable = False
            return
        try:
            light = self._light(b)
            if b.on:
                await asyncio.wait_for(light.turn_on(pilot_for(b)), 2)
            else:
                await asyncio.wait_for(light.turn_off(), 2)
            b.reachable, b.last_seen = True, time.time()
        except Exception as e:
            log.warning("bulb %s (%s) didn't respond: %r", b.name, b.ip, e)
            b.reachable = False
