"""astra-core: the brain Astra Display talks to.

/health for checks, /ws for the iPhone apps. Clients send JSON messages with
a "type":

    hello      -> welcome {voice, speakers}
    ping       -> pong
    utterance  {id, text, audio?}   something said to Astra; the brain answers
    speak      {id, text, audio?}   the phone answered itself (lights, time);
                                    we add the right title and the voice
Answers come back as:
    reply_delta {id, text}           text as it streams in
    reply_audio {id, seq, text, audio}  one spoken sentence (base64 WAV)
    reply_done  {id, text, title, audio_chunks}
    reply_error {id, error, message, audio_chunks}

`audio` from the phone is base64 16 kHz mono 16-bit PCM of the command, used
to recognise who is speaking.
"""

import asyncio
import base64
import binascii
import hmac
import json
import re
import logging
import os
import time
from datetime import date, datetime, timedelta
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request, Response, WebSocket, WebSocketDisconnect
from fastapi.responses import HTMLResponse, JSONResponse, RedirectResponse

from . import actions, builds, commands, config, extract, food, hearing, knowledge, mcp_server, safety, selfknow, share, songs, storage, vault, voiceauth
from .safety import gate
from .agent import Agent, AgentError, Conversation
from .lights import Lights
from .camera import Camera, SET_CAMERA_MODE_TOOL
from . import day as day_mod
from .weather import Weather
from .spotify import Spotify, SpotifyError, MUSIC_TOOL
from . import spotify as spotify_mod
from .tv import TV, TVError, TV_TOOL
from . import youtube_cast
from .tv_lights import TVLightSync
from urllib.parse import urlencode
import contextvars
from .memory import Brain
from .speakers import Enrollment, SpeakerID, wants_enrollment
from .cloud_voice import CloudVoice, CloudVoiceError
from .tts import Voice, split_sentences, with_title

log = logging.getLogger("astra")
STARTED = time.time()


class Hub:
    """Tracks connected phones and broadcasts to them (e.g. reminders)."""

    def __init__(self) -> None:
        self.sessions: set["Session"] = set()

    @property
    def clients(self) -> set["Session"]:
        return self.sessions

    def join(self, session: "Session") -> None:
        self.sessions.add(session)
        log.info("client connected (%d online)", len(self.sessions))

    def leave(self, session: "Session") -> None:
        self.sessions.discard(session)
        log.info("client left (%d online)", len(self.sessions))

    async def broadcast(self, message: dict) -> int:
        delivered = 0
        for session in list(self.sessions):
            # Spoken reminders and timers wait for a phone that stays connected.
            if message.get("type") == "reminder" and getattr(session, "brief", False):
                continue
            try:
                await session.send(message)
                delivered += 1
            except Exception:
                self.leave(session)
        return delivered


hub = Hub()
agent = Agent()
voice = Voice()              # local Kokoro: backup voice + instant cached phrases
cloud_voice = CloudVoice()   # OpenAI Marin: main voice when configured
speakers = SpeakerID()
brain: Brain | None = None   # opened at startup (tests put their own in)
lights: Lights | None = None  # WiZ bulbs, loaded at startup
light_sync: TVLightSync | None = None  # lamps following the TV's YouTube video
camera: Camera | None = None  # Tapo camera via Frigate, started at startup
day_watcher: day_mod.DayWatcher | None = None  # Apple Calendar + work Gmail (read-only)
weather = Weather()  # Open-Meteo for the clock page and the brain
spotify = Spotify()  # music on the display phone (Spotify Connect)
tv = TV()  # the living-room TV, through the Couch TV bridge
timers = actions.Timers()  # running countdowns
# Who is talking in the reply being made right now (the tools check it).
current_speaker: contextvars.ContextVar[str | None] = contextvars.ContextVar("speaker", default=None)
current_text: contextvars.ContextVar[str] = contextvars.ContextVar("text", default="")
# What the brain did during this turn ([(tool, args)]), so a correction next turn can be understood.
turn_actions: contextvars.ContextVar[list | None] = contextvars.ContextVar("actions", default=None)


# Set when a tool turned someone away because Astra isn't sure who's speaking.
passphrase_wanted: contextvars.ContextVar[bool] = contextvars.ContextVar("passphrase_wanted", default=False)
# The questions a tool left for Astra to ask this turn before it does anything.
turn_questions: contextvars.ContextVar[list | None] = contextvars.ContextVar("questions", default=None)


def ask_first(action: str, args: dict, question: str, run) -> dict:
    """Holds an action until the person says yes. Code asks the question, not the brain."""
    asked = turn_questions.get()
    if asked:
        return {"ok": False, "error": "Something else is already waiting for a yes. One thing at a time."}
    gate.ask(current_speaker.get(), action, args, question, run)
    if asked is not None:
        asked.append(question)
    return {"ok": False, "waiting_for_yes": True,
            "note": "Not done yet. Astra asks them the question itself after your reply: don't ask it too, "
                    "don't say it's done, and keep your reply to a few words."}


def _log_tool(name: str, args: dict, result: dict) -> None:
    if result.get("waiting_for_yes"):
        return   # logged by the gate
    ok = result.get("ok", True) is not False
    safety.record(current_speaker.get(), name, args, "done" if ok else f"failed: {result.get('error', '')}")


SAY_AGAIN = "I couldn't tell that was you. Could you say it again, a little closer to the phone?"


def needs_passphrase(what: str) -> dict:
    if not voiceauth.is_set():   # nobody has one, so asking for it could never work
        return {"ok": False, "error": f"I'm not sure who's speaking, so I can't {what} yet. Say: \"{SAY_AGAIN}\""}
    passphrase_wanted.set(True)
    return {"ok": False, "need_passphrase": True,
            "error": f"I'm not sure who's speaking, so I can't {what} yet. Ask them: \"What's your passphrase?\""}


def _owner_only() -> dict | None:
    """None if the owner is speaking; otherwise the right refusal."""
    who = current_speaker.get()
    if who == "sir":
        return None
    return needs_passphrase("do that") if who is None else NOT_FOR_YOU


def _note_action(name: str, args: dict) -> None:
    done = turn_actions.get()
    if done is not None:
        done.append((name, args))


def describe_actions(done: list | None) -> str:
    return "; ".join(f"{name} {json.dumps(args, ensure_ascii=False)}" for name, args in (done or [])) or "none"


def warm_memory() -> None:
    """Loads the memory-search model and catches up the search index."""
    try:
        brain.embedder.query("warm up")
        added = brain.index_pending()
        if added:
            log.info("search index: added %d items", added)
    except Exception:
        log.exception("preparing memory search failed")


@asynccontextmanager
async def lifespan(_: FastAPI):
    global brain, lights, camera, day_watcher, light_sync
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    if brain is None:
        try:   # the vault lives on the shared drive; Astra's earlier one moves there once
            vault.ensure()
            vault.move_old_vault(config.DATA_DIR / "vault")
        except OSError as e:
            log.warning("vault setup: %s", e)
        brain = Brain()
    await asyncio.to_thread(selfknow.publish)   # "How Astra works" into the vault
    try:
        mcp_server.token()   # Claude Code's key, made once
        mcp_server.token(config.VORTEX_TOKEN_FILE)   # VORTEX's smaller key, made once
    except OSError as e:
        log.warning("mcp key: %s", e)
    from . import brainmap
    brainmap.brain_source = lambda: brain   # the live memory, for the /brain map
    private.brain_source = lambda: brain
    if lights is None:
        lights = Lights()
    if light_sync is None:
        light_sync = TVLightSync(lights, tv.address, watch=youtube_cast.follow)
        light_sync.on_change = lambda: asyncio.create_task(tell_lights())
    if hasattr(agent, "on_tool"):
        agent.on_tool = _note_action
        agent.on_result = _log_tool
    tv.on_failure = announce   # "it never started" is said out loud, even after Astra answered
    if hasattr(agent, "tools"):   # the OpenAI brain can act on the lights
        agent.tools["set_lights"] = (SET_LIGHTS_TOOL, tool_set_lights)
        agent.tools["rename_light"] = (RENAME_LIGHT_TOOL, tool_rename_light)
        agent.tools["find_light"] = (FIND_LIGHT_TOOL, tool_find_light)
        agent.tools["tv_light_sync"] = (TV_LIGHT_SYNC_TOOL, tool_tv_light_sync)
        agent.tools["set_camera_mode"] = (SET_CAMERA_MODE_TOOL, tool_set_camera_mode)
        agent.tools["get_calendar"] = (day_mod.GET_CALENDAR_TOOL, tool_get_calendar)
        agent.tools["check_email"] = (day_mod.CHECK_EMAIL_TOOL, tool_check_email)
        agent.tools["get_todos"] = (day_mod.GET_TODOS_TOOL, tool_get_todos)
        agent.tools["mark_todo_done"] = (day_mod.MARK_TODO_DONE_TOOL, tool_mark_todo_done)
        agent.tools["music"] = (MUSIC_TOOL, tool_music)
        agent.tools["tv"] = (TV_TOOL, tool_tv)
        agent.tools["add_reminder"] = (actions.ADD_REMINDER_TOOL, tool_add_reminder)
        agent.tools["list_reminders"] = (actions.LIST_REMINDERS_TOOL, tool_list_reminders)
        agent.tools["cancel_reminder"] = (actions.CANCEL_REMINDER_TOOL, tool_cancel_reminder)
        agent.tools["set_timer"] = (actions.SET_TIMER_TOOL, tool_set_timer)
        agent.tools["list_timers"] = (actions.LIST_TIMERS_TOOL, tool_list_timers)
        agent.tools["cancel_timer"] = (actions.CANCEL_TIMER_TOOL, tool_cancel_timer)
        agent.tools["add_calendar_event"] = (actions.ADD_EVENT_TOOL, tool_add_calendar_event)
        agent.tools["web_search"] = (actions.WEB_SEARCH_TOOL, tool_web_search)
        agent.tools["search_memory"] = (actions.SEARCH_MEMORY_TOOL, tool_search_memory)
        agent.tools["about_yourself"] = (actions.ABOUT_YOURSELF_TOOL, tool_about_yourself)
        agent.tools["ask_claude"] = (actions.ASK_CLAUDE_TOOL, tool_ask_claude)
        agent.tools["ask_linux"] = (actions.ASK_LINUX_TOOL, tool_ask_linux)
        agent.tools["action_log"] = (actions.ACTION_LOG_TOOL, tool_action_log)
        agent.tools["log_food"] = (food.LOG_FOOD_TOOL, tool_log_food)
        agent.tools["change_food"] = (food.CHANGE_FOOD_TOOL, tool_change_food)
        agent.tools["food_summary"] = (food.FOOD_SUMMARY_TOOL, tool_food_summary)
        agent.tools["set_food_goals"] = (food.SET_FOOD_GOALS_TOOL, tool_set_food_goals)
    if day_watcher is None:
        day_watcher = day_mod.DayWatcher(on_change=day_changed)
    if camera is None:
        camera = Camera(on_state=camera_state_changed, on_alert=camera_alert)
    log.info("astra-core %s up, data in %s, model %s, key %s",
             config.VERSION, config.DATA_DIR, agent.model, "set" if agent.available else "MISSING")
    loop = asyncio.get_running_loop()
    # Load the voice, speaker and memory-search models in the background;
    # replies work without them (phones fall back to their own voice, no titles).
    loop.run_in_executor(None, lambda: voice.load(knowledge.load()))
    loop.run_in_executor(None, speakers.load)
    loop.run_in_executor(None, warm_memory)
    clock = asyncio.create_task(reminder_clock())
    ticking = asyncio.create_task(timer_clock())
    building = asyncio.create_task(builds_watch())
    watcher = asyncio.create_task(lights_watch())
    watching = asyncio.create_task(camera.run())
    guarding = asyncio.create_task(camera.keep_private())
    reading = asyncio.create_task(day_watcher.run())
    weather.on_change = weather_changed
    forecasting = asyncio.create_task(weather.run())
    spotify.on_change = music_changed
    listening = asyncio.create_task(spotify.run())
    viewing = asyncio.create_task(tv.run())
    sharing = asyncio.create_task(share.run(lambda: brain, lambda: agent, config.OWNER_NAME))
    yield
    sharing.cancel()
    if light_sync is not None:
        await light_sync.stop()
    viewing.cancel()
    listening.cancel()
    reading.cancel()
    forecasting.cancel()
    clock.cancel()
    ticking.cancel()
    building.cancel()
    watcher.cancel()
    watching.cancel()
    guarding.cancel()


app = FastAPI(title="astra-core", version=config.VERSION, lifespan=lifespan)


def _tailscale_ips() -> set[str]:
    import subprocess
    try:
        out = subprocess.run(["tailscale", "ip"], capture_output=True, text=True, timeout=5).stdout
        return {line.strip() for line in out.splitlines() if line.strip()}
    except (OSError, subprocess.SubprocessError):
        return set()


TRUSTED_LOCAL = {"127.0.0.1", "::1", "10.42.0.1"} | _tailscale_ips() | {
    a.strip() for a in os.getenv("ASTRA_TRUSTED_LOCAL", "").split(",") if a.strip()}


def arrived_from_home(scope) -> bool:
    """True when a connection came in on Tailscale, Astra Home or this laptop.

    The building network also uses 100.x addresses, so the caller's address
    can't tell them apart; the laptop address it arrived on can.
    """
    import ipaddress
    local = (scope.get("server") or ("",))[0] or ""
    try:
        ipaddress.ip_address(local)
    except ValueError:
        return True   # not a real network socket (tests)
    return local in TRUSTED_LOCAL


class HomeOnly:
    """Refuses anything that reached the laptop over the building network."""

    def __init__(self, inner) -> None:
        self.inner = inner

    async def __call__(self, scope, receive, send):
        if scope["type"] in ("http", "websocket") and not arrived_from_home(scope):
            log.warning("refused %s from %s on %s (building network)", scope["type"],
                        (scope.get("client") or ("?",))[0], (scope.get("server") or ("?",))[0])
            if scope["type"] == "http":
                await send({"type": "http.response.start", "status": 403, "headers": [(b"content-type", b"text/plain")]})
                await send({"type": "http.response.body", "body": b"Forbidden"})
            else:
                await send({"type": "websocket.close", "code": 1008})
            return
        await self.inner(scope, receive, send)


app.add_middleware(HomeOnly)

from .brainmap import router as brainmap_router  # noqa: E402  (the /brain page)
app.include_router(brainmap_router)

from . import private  # noqa: E402  (private notes and search, /me/...)
app.include_router(private.router)
app.include_router(food.router)
app.include_router(mcp_server.router)


@app.get("/health")
async def health() -> dict:
    return {
        "status": "ok",
        "version": config.VERSION,
        "uptime_s": round(time.time() - STARTED),
        "clients": len(hub.clients),
        "brain": {"main": agent.brain_name, "model": agent.model, "fallbacks": agent.fallbacks, "last_used": agent.last_model, "key": agent.available},
        "voice": {"main": cloud_voice.name if cloud_voice.ready else "kokoro", "kokoro_ready": voice.ready},
        "speakers": {"ready": speakers.ready, "enrolled": speakers.enrolled},
        "knowledge_chars": len(knowledge.load()),
        "lights": lights.state() if lights else None,
        "memory": brain.stats() if brain else None,
        "recordings": storage.status(config.RECORDINGS_DIR),
        "camera": camera.state() if camera else None,
        "day": {**day_watcher.connected, "events": len(day_watcher.day.events), "mail": len(day_watcher.day.mail),
                "calendar_error": day_watcher.day.calendar_error, "mail_error": day_watcher.day.mail_error}
               if day_watcher else None,
    }


def from_home(request: Request) -> bool:
    """Only phones on Tailscale or Astra Home (and this laptop) see the camera."""
    return arrived_from_home(request.scope)


def live_allowed(request_or_ws) -> bool:
    return bool(camera and arrived_from_home(request_or_ws.scope) and camera.privacy is False)


@app.get("/camera/live/{path:path}")
async def camera_live_page(path: str, request: Request) -> Response:
    """go2rtc's player page and scripts, relayed (go2rtc itself stays private)."""
    if not live_allowed(request):
        return Response("Privacy mode is on.", status_code=403)
    import httpx
    async with httpx.AsyncClient(timeout=10) as http:
        r = await http.get(f"{config.GO2RTC_URL}/{path}", params=dict(request.query_params))
    return Response(r.content, status_code=r.status_code,
                    media_type=r.headers.get("content-type"), headers={"Cache-Control": "no-store"})


@app.websocket("/camera/live/api/ws")
async def camera_live_ws(ws: WebSocket) -> None:
    """The live video itself (MSE over WebSocket), relayed from go2rtc."""
    if not live_allowed(ws):
        await ws.close(code=1008)
        return
    import websockets
    await ws.accept()
    query = str(ws.url.query)
    upstream_url = config.GO2RTC_URL.replace("http", "ws", 1) + "/api/ws" + (f"?{query}" if query else "")
    try:
        async with websockets.connect(upstream_url, max_size=None) as upstream:
            async def to_camera():
                while True:
                    msg = await ws.receive()
                    if msg.get("type") == "websocket.disconnect":
                        return
                    if msg.get("text") is not None:
                        await upstream.send(msg["text"])
                    elif msg.get("bytes") is not None:
                        await upstream.send(msg["bytes"])

            async def to_phone():
                async for data in upstream:
                    if camera is None or camera.privacy is not False:
                        return   # privacy came back on: stop the stream at once
                    if isinstance(data, bytes):
                        await ws.send_bytes(data)
                    else:
                        await ws.send_text(data)

            tasks = [asyncio.create_task(to_camera()), asyncio.create_task(to_phone())]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in tasks:
                t.cancel()
    except Exception as e:
        log.info("live view relay ended: %s", e)
    finally:
        try:
            await ws.close()
        except Exception:
            pass


SPOTIFY_PAGE = """<!doctype html><html><head><meta name=viewport content="width=device-width,initial-scale=1">
<title>Astra · Spotify</title><style>body{font:16px -apple-system,system-ui,sans-serif;background:#0b0d12;color:#e8eaf0;
max-width:560px;margin:40px auto;padding:0 16px}input{width:100%;padding:10px;border-radius:8px;border:1px solid #333;
background:#151821;color:#fff;font-size:15px;box-sizing:border-box}button,a.b{display:inline-block;margin-top:10px;
padding:10px 18px;border-radius:999px;border:0;background:#1db954;color:#000;font-weight:600;text-decoration:none}
.m{color:#9aa0ad;font-size:14px}.e{color:#ff8a65}code{background:#151821;padding:2px 6px;border-radius:4px}</style></head>
<body><h2>Spotify for Astra</h2>{body}</body></html>"""


async def _tv_request(request: Request, job) -> Response:
    """The app's quick TV buttons. Only JSON is accepted, so a web page elsewhere can't press them."""
    if not request.headers.get("content-type", "").startswith("application/json"):
        return JSONResponse({"ok": False, "error": "send JSON"}, status_code=415)
    try:
        body = await request.json()
        assert isinstance(body, dict)
    except (ValueError, AssertionError):
        return JSONResponse({"ok": False, "error": "invalid JSON"}, status_code=400)
    try:
        return JSONResponse({"ok": True, **await job(body)})
    except TVError as e:
        return JSONResponse({"ok": False, "error": str(e)}, status_code=502)
    except (TypeError, ValueError):
        return JSONResponse({"ok": False, "error": "that value isn't valid"}, status_code=400)


@app.post("/debug/island")
async def island_report(request: Request) -> Response:
    """How each step of the phone's Dynamic Island listening test went (no spoken words)."""
    if not request.headers.get("content-type", "").startswith("application/json"):
        return Response(status_code=415)
    try:
        steps = (await request.json()).get("steps")
    except (ValueError, AttributeError):
        steps = None
    for step in steps[:40] if isinstance(steps, list) else []:
        log.info("island test: %s", " ".join(str(step).split())[:240])
    return JSONResponse({"ok": True})


@app.post("/lights")
async def lights_switch(request: Request) -> Response:
    """All lights on or off, for the phone's Siri shortcut. JSON only, like the TV buttons."""
    if not request.headers.get("content-type", "").startswith("application/json"):
        return JSONResponse({"ok": False, "error": "send JSON"}, status_code=415)
    try:
        body = await request.json()
    except ValueError:
        body = None
    on = body.get("on") if isinstance(body, dict) else None
    if not isinstance(on, bool):
        return JSONResponse({"ok": False, "error": "say whether the lights go on or off"}, status_code=400)
    if lights is None or not lights.bulbs:
        return JSONResponse({"ok": False, "error": "No lights are set up."}, status_code=503)
    await end_light_sync()
    state = await lights.apply(None, on=on)
    await tell_lights()
    if not all(b["reachable"] for b in state):
        return JSONResponse({"ok": False, "error": "Some lights didn't respond."}, status_code=502)
    return JSONResponse({"ok": True})


@app.get("/tv/status")
async def tv_status() -> Response:
    try:
        await tv.status()
    except TVError as e:
        return JSONResponse({"ok": False, "error": str(e)}, status_code=502)
    return JSONResponse({"ok": True, **tv.describe()})


@app.post("/tv/key")
async def tv_key(request: Request) -> Response:
    async def job(body):
        await tv.key(str(body.get("key", "")))
        return {}
    return await _tv_request(request, job)


@app.post("/tv/volume")
async def tv_volume(request: Request) -> Response:
    async def job(body):
        level = body.get("level")
        return {"volume": await tv.volume(body.get("action"), body.get("steps"),
                                          None if level is None else int(level))}
    return await _tv_request(request, job)


@app.post("/tv/power")
async def tv_power(request: Request) -> Response:
    async def job(body):
        return {"power": await tv.power(str(body.get("state", "")))}
    return await _tv_request(request, job)


TV_LINK_PAGE = """<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>Astra · TV link</title>
<style>body{font:17px -apple-system,system-ui,sans-serif;background:#0b0f1a;color:#e8ecf5;max-width:30rem;
margin:3rem auto;padding:0 16px;line-height:1.5}input,button{font:inherit;padding:.7rem;border-radius:.6rem;
border:1px solid #33405e;background:#141b2d;color:inherit;width:100%;box-sizing:border-box;margin:.3rem 0}
button{background:#2b6cf6;border:0;cursor:pointer}#out{min-height:1.5em}</style>
<h2>Link TizenTube</h2><p>__STATE__</p>
<p>1. On the TV, open TizenTube → Settings → <b>Link with TV code</b>.<br>2. Type that number here.</p>
<form><input id=code inputmode=numeric autocomplete=off placeholder="TV code"><button>Link</button></form><p id=out></p>
<script>document.querySelector("form").onsubmit=async e=>{e.preventDefault();out.textContent="Linking…";
try{const r=await fetch("/tv/link",{method:"POST",headers:{"Content-Type":"application/json"},
body:JSON.stringify({code:code.value})});const a=await r.json();out.textContent=a.ok?
"Linked. Ask Astra to play a song.":a.error;if(a.ok)code.value=""}catch{out.textContent="Astra didn't answer."}}</script>"""


@app.get("/tv/link")
async def tv_link_page() -> HTMLResponse:
    """Link TizenTube once, so songs can be played in it."""
    state = ("TizenTube is linked. If songs or light sync stop working in it, link it again." if youtube_cast.linked_screen()
             else "Not linked yet.")
    return HTMLResponse(TV_LINK_PAGE.replace("__STATE__", state), headers={"Cache-Control": "no-store"})


@app.post("/tv/link")
async def tv_link(request: Request) -> Response:
    """JSON only, so another website open in a browser can't send it."""
    if not request.headers.get("content-type", "").startswith("application/json"):
        return JSONResponse({"ok": False, "error": "send JSON"}, status_code=415)
    try:
        body = await request.json()
    except ValueError:
        body = None
    code = body.get("code") if isinstance(body, dict) else None
    try:
        await youtube_cast.pair(str(code or ""))
    except youtube_cast.CastError as e:
        return JSONResponse({"ok": False, "error": str(e)}, status_code=400)
    if light_sync is not None and light_sync.running:   # it was still listening to the old link
        following = list(light_sync.macs)
        await light_sync.stop()
        light_sync.start(following)
    return JSONResponse({"ok": True})


def _spotify_page(body: str) -> HTMLResponse:
    return HTMLResponse(SPOTIFY_PAGE.replace("{body}", body), headers={"Cache-Control": "no-store"})


@app.get("/spotify")
async def spotify_page(client_id: str = "", pasted: str = "", error: str = "") -> HTMLResponse:
    """Connect Spotify: save the Client ID, sign in, done."""
    import html
    msg = f"<p class=e>{html.escape(error)}</p>" if error else ""
    try:
        if client_id:
            spotify.set_client_id(client_id)
        if pasted:
            await spotify.finish_from_url(pasted)
            return RedirectResponse("/spotify", status_code=303)
    except SpotifyError as e:
        msg = f"<p class=e>{html.escape(str(e))}</p>"
    if spotify.signed_in:
        await spotify.refresh()
        return _spotify_page(msg + "<p>✅ Connected. " + html.escape(spotify.summary()) +
                             "</p><p class=m>Open the Music page on the phones, or say “Astra, play something”.</p>")
    if not spotify.client_id:
        return _spotify_page(msg + f"""<p>1. At <b>developer.spotify.com/dashboard</b>, create an app (Web API)
            with this redirect URI:</p><p><code>{spotify_mod.REDIRECT_URI}</code></p>
            <p>2. Paste its <b>Client ID</b> here:</p>
            <form><input name=client_id placeholder="32 letters and numbers" autocomplete=off><button>Save</button></form>""")
    return _spotify_page(msg + """<p><a class=b href="/spotify/login">Sign in to Spotify</a></p>
        <p class=m>If you're not on the laptop, the browser ends on a page that won't load (127.0.0.1).
        That's expected: copy that page's whole address and paste it here.</p>
        <form><input name=pasted placeholder="http://127.0.0.1:8000/spotify/callback?code=…" autocomplete=off>
        <button>Finish</button></form>""")


@app.get("/spotify/login")
async def spotify_login() -> Response:
    try:
        return RedirectResponse(spotify.login_url())
    except SpotifyError as e:
        return RedirectResponse("/spotify?" + urlencode({"error": str(e)}))


@app.get("/spotify/callback")
async def spotify_callback(code: str = "", state: str = "", error: str = "") -> Response:
    try:
        if error:
            raise SpotifyError(f"Spotify said: {error}")
        await spotify.finish_login(code, state)
        return RedirectResponse("/spotify")
    except SpotifyError as e:
        return RedirectResponse("/spotify?" + urlencode({"error": str(e)}))


@app.get("/camera/frame.jpg")
async def camera_frame(request: Request) -> Response:
    """A fresh still from the camera, for the app's Home page."""
    if not from_home(request):
        return Response(status_code=403)
    jpg = await camera.frame() if camera else None
    if not jpg:
        return Response(status_code=503)
    return Response(jpg, media_type="image/jpeg", headers={"Cache-Control": "no-store"})


class Session:
    """One connected phone."""

    REMEMBER_SPEAKER_S = 120   # a too-short clip keeps the last recognised speaker
    NEW_CONVERSATION_S = 300   # after 5 quiet minutes, "sir"/"ma'am" is used again once
    ENROLL_TIMEOUT_S = 180

    def __init__(self, ws: WebSocket) -> None:
        self.ws = ws
        self.client = "unknown"
        self.brief = False   # a short visit (the Dynamic Island): not told reminders
        self.conversation = Conversation()
        self.send_lock = asyncio.Lock()
        self.title: str | None = None
        self.title_at = 0.0
        self.enrollment: Enrollment | None = None
        self.enrollment_at = 0.0
        self.last_reply_at = 0.0
        self.watching_live = False   # this phone opened the camera's live view
        # The owner's own computer (the Mac app, behind the Mac's login): everything asked there is the owner's.
        self.owner_device = False
        # "Remind me to call mum" with no time: wait for the time in the next answer.
        self.pending_reminder: str | None = None
        # The last exchange with the brain (what was said and done), for learning from corrections.
        self.last_exchange: tuple[str, str, str] | None = None
        # Who's speaking, beyond the voice: a correct passphrase trusts that person here for a while.
        self.trusted: tuple[str, float] | None = None          # (title, until)
        self.passphrase_for: tuple[str, float] | None = None   # (the request that needs it, asked at)
        self.wrong_tries = 0
        self.locked_until = 0.0
        # Each person's recent conversation is their own: nobody inherits the last speaker's.
        self.histories: dict[str, Conversation] = {"guest": self.conversation}

    def use_history(self, who: str | None) -> None:
        self.conversation = self.histories.setdefault(who or "guest", Conversation())

    def locked(self) -> bool:
        return time.time() < self.locked_until

    def ask_passphrase(self, request: str) -> str:
        """Remembers what was asked and returns the question (commands.py uses it too)."""
        if self.locked():
            return "Personal things are locked on this phone for a few minutes after wrong passphrases."
        if not voiceauth.is_set():
            return SAY_AGAIN
        self.passphrase_for = (request, time.time())
        return "I'm not sure who's speaking. What's your passphrase?"

    def title_due(self) -> bool:
        """Use the title only at the start of a conversation, not in every reply."""
        return config.USE_TITLES and time.time() - self.last_reply_at > self.NEW_CONVERSATION_S

    async def send(self, message: dict) -> None:
        async with self.send_lock:
            await self.ws.send_json(message)

    def active_enrollment(self) -> Enrollment | None:
        if self.enrollment and (self.enrollment.done or time.time() - self.enrollment_at > self.ENROLL_TIMEOUT_S):
            self.enrollment = None
        return self.enrollment


def decode_audio(msg: dict) -> bytes:
    raw = msg.get("audio")
    if not raw:
        return b""
    try:
        return base64.b64decode(raw)
    except (binascii.Error, ValueError):
        return b""


async def who_is_speaking(session: Session, embedding) -> str | None:
    """Who's speaking, when Astra is sure enough to share personal things; else None.

    Sure enough: the voice matches a voiceprint at SPEAKER_STRONG or more, or it
    matches the person who gave their passphrase in the last TRUST_S. A weaker
    match only gets general help (and a passphrase question for anything personal).
    Before anyone has enrolled (and no passphrase is set), everyone is the owner.
    The owner's Mac (proved with the owner's key at hello) is always the owner."""
    if session.owner_device:
        session.title, session.title_at = "sir", time.time()
        return "sir"
    if not speakers.enrolled:
        return None if voiceauth.is_set() else "sir"
    now = time.time()
    if embedding is None:   # too short to judge: the same person, if they were sure a moment ago
        if session.title and now - session.title_at < Session.REMEMBER_SPEAKER_S:
            return session.title
        return None
    match, score = speakers.best(embedding)
    trusted = session.trusted[0] if session.trusted and now < session.trusted[1] else None
    if match and (score >= config.SPEAKER_STRONG or (match == trusted and score >= speakers.threshold)):
        session.title, session.title_at = match, now
        return match
    session.title = None
    return None


PASSPHRASE_WAIT_S = 90     # how long an asked-for passphrase is waited for
TRUST_S = 10 * 60          # a correct passphrase trusts that voice on that phone this long
WRONG_TRIES = 3
LOCK_S = 10 * 60
_NEVER_MIND = re.compile(r"^\W*(?:never ?mind|forget it|cancel|stop|no thanks?|leave it|nothing)\b", re.I)


async def check_passphrase(session: Session, rid, text: str) -> str | None:
    """A passphrase was said. Returns the request to carry on with (or None).
    The words are never logged, kept in a conversation, or sent to an AI."""
    if session.locked():
        await say(session, rid, "Personal things are locked on this phone for a few minutes. Try again later.", None)
        return None
    who = voiceauth.match(text)
    if who:
        session.wrong_tries = 0
        session.trusted = (who, time.time() + TRUST_S)
        session.title, session.title_at = who, time.time()
        request = session.passphrase_for[0] if session.passphrase_for else ""
        session.passphrase_for = None
        log.info("passphrase accepted for %s on %s", who, session.client)
        if not request:
            name = config.OWNER_NAME if who == "sir" else config.PARTNER_NAME
            await say(session, rid, f"Thanks, {name}. Go ahead.", who)
        return request or None
    session.wrong_tries += 1
    log.warning("wrong passphrase on %s (%d)", session.client, session.wrong_tries)
    if session.wrong_tries >= WRONG_TRIES:
        session.locked_until, session.trusted, session.passphrase_for = time.time() + LOCK_S, None, None
        session.wrong_tries = 0
        from . import watchdog
        asyncio.create_task(asyncio.to_thread(
            watchdog._notify, f"Someone gave a wrong Astra passphrase {WRONG_TRIES} times on {session.client}. "
                              f"Personal things are locked there for {LOCK_S // 60} minutes."))
        await say(session, rid, "That's not right. Personal things are now locked on this phone for ten minutes.",
                  None)
        return None
    await say(session, rid, "That's not right. Try once more, or say never mind.", None)
    return None


def split_long_opening(text: str, min_words: int = 22) -> tuple[str, str]:
    """A long sentence split at a comma near its middle (never right before a
    lone "sir,"), so the first half plays while the second is made."""
    words = text.split()
    if len(words) < min_words:
        return text, ""
    for i, w in enumerate(words[:-1]):
        share = (i + 1) / len(words)
        if w.endswith(",") and 0.45 <= share <= 0.7:
            if words[i + 1].lower().strip(",.") in ("sir", "ma'am") and words[i + 1].endswith(","):
                i += 1
            return " ".join(words[:i + 1]), " ".join(words[i + 1:])
    return text, ""


class Speech:
    """Synthesize short replies together and stream longer replies at sentence boundaries."""

    MIN_STREAM_CHARS = 240
    MAX_CHUNK_CHARS = 450
    FIRST_SENTENCE_CHARS = 25   # cloud voice: start speaking once a sentence this long is ready

    def __init__(self, session: Session, rid) -> None:
        self.session, self.rid = session, rid
        self.pending: list[str] = []
        self.closed = False
        self.more = asyncio.Event()
        self.sent = 0
        self.task = asyncio.create_task(self._run())

    def add(self, sentence: str) -> None:
        self.pending.append(sentence)
        self.more.set()

    async def finish(self) -> int:
        self.closed = True
        self.more.set()
        await self.task
        return self.sent

    def _take_chunk(self) -> str | None:
        """The next chunk to speak, or None if we should wait for more text."""
        if not self.pending:
            return None
        # With the streaming cloud voice, start on the first full sentence:
        # the rest is ready long before that sentence finishes playing.
        if (cloud_voice.ready and self.sent == 0 and not self.closed
                and len(self.pending[0]) >= self.FIRST_SENTENCE_CHARS):
            return self.pending.pop(0)
        if not self.closed and len(" ".join(self.pending)) < self.MIN_STREAM_CHARS:
            return None
        if (self.sent == 0 and self.closed and not cloud_voice.ready
                and len(" ".join(self.pending)) >= self.MIN_SPLIT_CHARS):
            head = self._gapless_opening()
            if head:
                return head
        chunk = self.pending.pop(0)
        while self.pending and len(chunk) + 1 + len(self.pending[0]) <= self.MAX_CHUNK_CHARS:
            chunk += " " + self.pending.pop(0)
        return chunk

    # Making speech takes ~0.6 s per second of audio on this laptop, so the
    # rest of a reply is ready in time if the opening is at least ~60% as long.
    OPENING_SHARE = 0.6
    MIN_OPENING_CHARS = 40
    MIN_SPLIT_CHARS = 120   # shorter replies are quick to make whole: one smooth clip

    def _gapless_opening(self) -> str | None:
        """For a complete reply: the shortest run of opening sentences that
        keeps playing while the rest is being made, so Astra starts talking
        sooner without a pause between the two parts. A single long sentence
        is split at a comma near its middle. None = say it all at once."""
        if len(self.pending) == 1:
            head, tail = split_long_opening(self.pending[0], min_words=18)
            if tail and len(head) >= self.OPENING_SHARE * len(tail):
                self.pending[0] = tail
                return head
            return None
        total = len(" ".join(self.pending))
        for k in range(1, len(self.pending)):
            head = " ".join(self.pending[:k])
            rest = total - len(head) - 1
            if len(head) >= self.MIN_OPENING_CHARS and len(head) >= self.OPENING_SHARE * rest:
                del self.pending[:k]
                return head
        return None

    async def _run(self) -> None:
        while True:
            chunk = self._take_chunk()
            if chunk is None:
                if self.closed and not self.pending:
                    return
                self.more.clear()
                await self.more.wait()
                continue
            if cloud_voice.ready and await self._stream_cloud(chunk):
                continue
            wav = await voice.speak(chunk) if voice.ready else None
            if wav is None:
                continue  # no voice on the server: the phone speaks the text itself
            await self._send(chunk, wav)

    async def _send(self, text: str, wav: bytes) -> None:
        await self.session.send({"type": "reply_audio", "id": self.rid, "seq": self.sent,
                                 "text": text, "audio": base64.b64encode(wav).decode()})
        self.sent += 1

    async def _stream_cloud(self, chunk: str) -> bool:
        """Speaks `chunk` in OpenAI's voice, forwarding audio as it arrives.
        False if it failed before any audio went out (use the local voice)."""
        sent_any = False
        try:
            async for wav in cloud_voice.stream(chunk):
                await self._send(chunk if not sent_any else "", wav)
                sent_any = True
        except CloudVoiceError:
            return sent_any   # mid-reply failure: what was said stays said
        return True


async def say(session: Session, rid, text: str, title: str | None, kind: str = "reply_done") -> None:
    """A complete, fixed reply (enrollment prompts, phone-side answers)."""
    speech = Speech(session, rid)
    await session.send({"type": "reply_delta", "id": rid, "text": text})
    for sentence in split_sentences(text, final=True)[0]:
        speech.add(sentence)
    chunks = await speech.finish()
    await session.send({"type": kind, "id": rid, "text": text, "title": title, "audio_chunks": chunks})


async def hear_again(session: Session, text: str, clip: bytes) -> str:
    """A better transcription when that is on. Never for a passphrase, for learning a
    voice, or for the yes that approves something: those stay on the phone and laptop."""
    private = (session.passphrase_for or session.active_enrollment() or wants_enrollment(text)
               or voiceauth.said_outright(text) or re.search(r"pass\s*(?:phrase|word|code)", text, re.I)
               or gate.anyone_waiting())
    if private or not clip:
        return text
    music = re.search(r"\b(?:play|song|songs|music|youtube|video|queue|movie|film)\b", text, re.I)
    return await hearing.better(text, clip, [*home_words(), *(songs.phrases() if music else [])])


async def answer(session: Session, msg: dict) -> None:
    rid = msg.get("id")
    text = str(msg.get("text") or "").strip()
    if not text:
        return
    started = time.perf_counter()
    clip = decode_audio(msg)
    phone_heard = text
    embedding, text = await asyncio.gather(asyncio.to_thread(speakers.embed, clip), hear_again(session, text, clip))
    if text != phone_heard:   # so the card shows what Astra is really answering
        await session.send({"type": "heard", "id": rid, "text": text})

    # Learning a voice is a short scripted conversation, not a Gemini call.
    enrollment = session.active_enrollment()
    if enrollment or wants_enrollment(text):
        if not speakers.ready:
            await say(session, rid, "I can't learn voices yet; my voice recognition isn't running.", None)
            return
        if session.locked():
            await say(session, rid, "Voice learning is locked on this phone for a few minutes. Try again later.", None)
            return
        if enrollment is None:
            session.enrollment, session.enrollment_at = Enrollment(), time.time()
            reply = session.enrollment.start()
        else:
            session.enrollment_at = time.time()
            reply = enrollment.next(text, embedding, speakers)
            if enrollment.wrong_passphrase:
                session.wrong_tries += 1
                if session.wrong_tries >= WRONG_TRIES:
                    session.locked_until, session.wrong_tries = time.time() + LOCK_S, 0
            if enrollment.done and enrollment.title in speakers.enrolled and not enrollment.wrong_passphrase:
                session.title, session.title_at = enrollment.title, time.time()
        await say(session, rid, reply, None)
        return

    # A passphrase (asked for, or said straight out): checked here, before anything
    # else sees the words. They're never logged or sent to an AI.
    waiting = session.passphrase_for and time.time() - session.passphrase_for[1] < PASSPHRASE_WAIT_S
    if waiting and _NEVER_MIND.match(text):
        session.passphrase_for = None
        await say(session, rid, "Okay.", None)
        return
    if not waiting and voiceauth.said_outright(text) and not voiceauth.is_set():
        await say(session, rid, "No passphrase has been set up, so I don't need one.", None)
        return
    if waiting or voiceauth.said_outright(text):
        request = await check_passphrase(session, rid, text)
        if not request:
            return
        text = request   # carry on with what they asked for, now that Astra knows who it is
        title = session.title
    else:
        title = await who_is_speaking(session, embedding)
    session.use_history(title)
    current_speaker.set(title)
    current_text.set(text)
    turn_actions.set([])
    passphrase_wanted.set(False)
    turn_questions.set([])
    use_title = session.title_due()
    owners = [title, "household"] if title else []

    # The answer to "shall I?": only this, said by the same person, approves it.
    if title is None and safety.is_yes(text) and gate.anyone_waiting():
        await say(session, rid, "I couldn't tell that was you. Say \u201cyes, go ahead, Astra\u201d.", None)
        return
    if (waiting_on := gate.take(title)) is not None:
        yes, no = safety.is_yes(text), safety.is_no(text)
        safety.record(title, waiting_on.action, waiting_on.args,
                      "approved" if yes else "declined" if no else "dropped: no yes")
        if yes or no:
            try:
                reply = await waiting_on.run() if yes else "Okay, I haven't."
            except Exception as e:
                log.warning("approved %s failed: %s", waiting_on.action, e)
                reply = f"That didn't work: {day_mod._short(e)}"
                safety.record(title, waiting_on.action, waiting_on.args, f"failed: {e}")
            session.conversation.add(text, reply)
            session.last_reply_at = time.time()
            await say(session, rid, reply, title)
            await asyncio.to_thread(brain.log_turn, session.client, title, text, reply, "astra")
            return

    # Short TV commands first (instant, no AI), then memory commands (remember,
    # forget, notes, reminders).
    reply = (await light_sync_fast(text) or await tv_fast(text)
             or await commands.handle(text, title, session, brain, agent))
    if reply:
        safety.record(title, "instant_command", {"said": text}, reply)
        spoken = with_title(reply, title) if use_title else reply
        session.last_reply_at = time.time()
        await say(session, rid, spoken, title)
        await asyncio.to_thread(brain.log_turn, session.client, title, text, spoken, "astra")
        return

    # Recall: the memories most relevant to this question, and what's coming up.
    if commands.asks_about_memory(text):
        memories = await asyncio.to_thread(brain.all_for, owners, 40) if owners else []
    else:
        memories = await asyncio.to_thread(brain.recall, text, owners) if owners else []
    upcoming = await asyncio.to_thread(brain.upcoming, owners) if owners else []
    lessons = await asyncio.to_thread(brain.lessons_for, text, owners) if owners else []
    memory_text = "\n".join(f"- {m.text}" for m in memories)
    lesson_text = "\n".join(f"- {m.text}" for m in lessons)
    reminder_text = "\n".join(f"- {commands.when(r.due)}: {r.text}" for r in upcoming)

    speech = Speech(session, rid)
    parts: list[str] = []
    pending = ""
    holding = asyncio.create_task(hold_on(session, rid, parts))
    try:
        async for delta in agent.stream_reply(session.conversation, text, title=title, use_title=use_title,
                                              memories=memory_text, reminders=reminder_text,
                                              lights=home_summary(), lessons=lesson_text,
                                              day=day_watcher.day.summary() if day_watcher and title == "sir" else ""):
            if not parts:
                log.info("first words in %.2fs (%s)", time.perf_counter() - started, title or "unknown voice")
            parts.append(delta)
            await session.send({"type": "reply_delta", "id": rid, "text": delta})
            sentences, pending = split_sentences(pending + delta)
            for s in sentences:
                speech.add(s)
        for s in split_sentences(pending, final=True)[0]:
            speech.add(s)
        for question in turn_questions.get():
            delta = f" {question}" if parts else question
            parts.append(delta)
            await session.send({"type": "reply_delta", "id": rid, "text": delta})
            for s in split_sentences(question, final=True)[0]:
                speech.add(s)
        reply = "".join(parts).strip()
        if not reply:
            raise AgentError("empty")
    except AgentError as e:
        if turn_questions.get():
            gate.take(title)   # they never heard the question
        holding.cancel()
        await speech.finish()
        err = Speech(session, rid)
        err.add(e.spoken)
        chunks = await err.finish()
        await session.send({"type": "reply_error", "id": rid, "error": e.code, "message": e.spoken,
                            "audio_chunks": chunks})
        return
    holding.cancel()
    chunks = await speech.finish()
    session.conversation.add(text, reply)
    session.last_reply_at = time.time()
    await session.send({"type": "reply_done", "id": rid, "text": reply, "title": title, "audio_chunks": chunks})
    await asyncio.to_thread(brain.log_turn, session.client, title, text, reply, agent.last_model)
    if passphrase_wanted.get() and title is None and not session.locked():
        session.passphrase_for = (text, time.time())
    actions_now = describe_actions(turn_actions.get())
    before, session.last_exchange = session.last_exchange, (text, reply, actions_now)
    # Learn from it in the background: lasting facts go into memory, corrections become lessons.
    if title and (len(text.split()) >= 4 or extract.sounds_like_feedback(text)):
        asyncio.create_task(learn(title, text, reply, before, actions_now))


async def hold_on(session: Session, rid, parts: list[str], after: float = 3.0) -> None:
    """If the brain hasn't started answering after a few seconds, say "One
    moment." so the silence doesn't feel broken. (Google's AI can be slow.)"""
    await asyncio.sleep(after)
    if parts or not (voice.ready or cloud_voice.ready):
        return
    wav = await voice.speak("One moment.") if voice.ready else await cloud_voice.speak("One moment.")
    if wav and not parts:
        await session.send({"type": "reply_audio", "id": rid, "seq": -1, "text": "One moment.",
                            "audio": base64.b64encode(wav).decode()})


async def learn(title: str, user: str, reply: str, before: tuple[str, str, str] | None = None,
                actions: str = "none") -> None:
    """Asks Gemini which lasting facts (if any) this exchange revealed, and, when it
    sounds like a correction or a preference, what Astra should do differently."""
    try:
        owners = [title, "household", *(t for t in ("sir", "ma'am") if t != title)]
        if len(user.split()) >= 4:
            related = await asyncio.to_thread(brain.recall, user, owners, 8, 0.3)
            ids = {m.id for m in related}
            for f in await extract.facts(agent, title, user, reply, related):
                await asyncio.to_thread(brain.add, f["owner"], f["text"], "conversation",
                                        f["replaces"] if f["replaces"] in ids else None)
                safety.record(title, "learned_fact", {"text": f["text"]})
        if extract.sounds_like_feedback(user):
            prev_user, prev_reply, prev_actions = before or ("", "", "none")
            known = await asyncio.to_thread(brain.lessons_for, f"{prev_user} {user}", owners, 8, 0.3)
            ids = {m.id for m in known}
            for lesson in await extract.lessons(agent, title, prev_user, prev_reply, prev_actions,
                                                user, reply, actions, known):
                await asyncio.to_thread(brain.add_lesson, lesson["owner"], lesson["text"], "correction",
                                        lesson["replaces"] if lesson["replaces"] in ids else None)
                safety.record(title, "learned_lesson", {"text": lesson["text"]})
    except Exception:
        log.exception("learning from a conversation failed")


COLOURS = {  # name: (hue, saturation) on the phone's colour wheel
    "red": (0.0, 1.0), "orange": (0.07, 1.0), "amber": (0.09, 1.0), "yellow": (0.15, 1.0),
    "green": (0.33, 1.0), "teal": (0.5, 0.9), "cyan": (0.52, 1.0), "blue": (0.62, 1.0),
    "purple": (0.78, 1.0), "violet": (0.75, 0.9), "pink": (0.9, 0.7), "magenta": (0.85, 1.0),
    "warm white": (0.08, 0.05), "white": (0.1, 0.05), "cool white": (0.6, 0.05),
}
MOODS = {  # matches the phone's mood buttons
    "cozy": (0.07, 0.80, 0.45), "movie": (0.72, 0.75, 0.20),
    "focus": (0.58, 0.12, 1.00), "daylight": (0.12, 0.05, 0.90),
}

SET_LIGHTS_TOOL = {"type": "function", "function": {
    "name": "set_lights",
    "description": ("Change the home's WiZ lights. Use it whenever someone asks for anything about the lights, "
                    "including follow-ups that only make sense from the conversation ('back to cozy', 'a bit "
                    "dimmer', 'now the other one'). Leave out anything that shouldn't change."),
    "parameters": {"type": "object", "additionalProperties": False, "properties": {
        "bulbs": {"type": "string", "description": "'all' (default), or one bulb's name as listed in the lights "
                                                   "summary, e.g. 'Fado'. One bulb only: never switch the other."},
        "on": {"type": "boolean", "description": "true to switch on, false to switch off"},
        "mood": {"type": "string", "enum": list(MOODS), "description": "a preset scene"},
        "color": {"type": "string", "enum": list(COLOURS)},
        "brightness": {"type": "integer", "minimum": 5, "maximum": 100, "description": "percent"},
    }},
}}


RENAME_LIGHT_TOOL = {"type": "function", "function": {
    "name": "rename_light",
    "description": ("Give a bulb a new name ('call Bulb 1 Fado', 'rename the lamp to reading light'). After that "
                    "its new name is the only one that works. Use find_light first if they don't know which "
                    "bulb is which. Say the new name back."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["bulb", "new_name"], "properties": {
        "bulb": {"type": "string", "description": "the bulb's current name"},
        "new_name": {"type": "string", "description": "up to 20 letters, numbers or spaces"},
    }},
}}

FIND_LIGHT_TOOL = {"type": "function", "function": {
    "name": "find_light",
    "description": ("Blink one bulb three times so they can see which it is ('which one is Bulb 1?', 'show me "
                    "Fado'). Then tell them to say what they'd like to call it, if they want to rename it."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["bulb"], "properties": {
        "bulb": {"type": "string", "description": "the bulb's name"},
    }},
}}


def _no_such_bulb(said: str) -> dict:
    return {"ok": False, "error": f"no bulb called {said}; the bulbs are "
                                  f"{', '.join(b.name for b in lights.bulbs.values())}"}


async def tool_rename_light(args: dict) -> dict:
    if lights is None or not lights.bulbs:
        return {"ok": False, "error": "no lights are set up"}
    if current_speaker.get() is None:
        return needs_passphrase("rename the lights")
    mac = lights.find(str(args.get("bulb") or ""))
    if mac is None:
        return _no_such_bulb(str(args.get("bulb") or ""))
    try:
        old = lights.rename(mac, str(args.get("new_name") or ""))
    except ValueError as e:
        return {"ok": False, "error": str(e)}
    await tell_lights()
    return {"ok": True, "was": old, "now": lights.bulbs[mac].name, "bulbs": lights_summary()}


async def tool_find_light(args: dict) -> dict:
    if lights is None or not lights.bulbs:
        return {"ok": False, "error": "no lights are set up"}
    mac = lights.find(str(args.get("bulb") or ""))
    if mac is None:
        return _no_such_bulb(str(args.get("bulb") or ""))
    await end_light_sync([mac])
    await lights.flash(mac)
    await tell_lights()
    return {"ok": True, "blinked": lights.bulbs[mac].name}


async def tool_set_lights(args: dict) -> dict:
    """The brain's lights tool: applies the change and tells every phone."""
    if lights is None or not lights.bulbs:
        return {"ok": False, "error": "no lights are set up"}
    target = str(args.get("bulbs") or "all").strip()
    everything = target.lower() in ("all", "both", "")
    macs = None if everything else [lights.find(target)]
    if not everything and macs == [None]:
        return _no_such_bulb(target)
    hue = sat = bright = None
    if args.get("mood") in MOODS:
        hue, sat, bright = MOODS[args["mood"]]
    if args.get("color") in COLOURS:
        hue, sat = COLOURS[args["color"]]
    if isinstance(args.get("brightness"), (int, float)):
        bright = max(5, min(100, args["brightness"])) / 100
    on = args.get("on") if isinstance(args.get("on"), bool) else None
    before = lights_summary()
    await end_light_sync(macs)
    state = await lights.apply(macs, on=on, hue=hue, saturation=sat, brightness=bright)
    await tell_lights()
    ok = all(b["reachable"] for b in state if macs is None or b["mac"] in macs)
    return {"ok": ok,
            "result": "Done, the change was applied just now." if ok else "Some bulbs didn't respond.",
            "before": before, "now": lights_summary()}


TV_LIGHT_SYNC_TOOL = {"type": "function", "function": {
    "name": "tv_light_sync",
    "description": ("Start or stop TV light sync: the lamps follow the colours of the YouTube video on the TV "
                    "(TizenTube or YouTube only; not Netflix, live TV, HDMI or games). Use it for 'sync my lights "
                    "with the TV', 'make the lamps match the TV', 'stop syncing the lights'."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["on"], "properties": {
        "on": {"type": "boolean", "description": "true to start, false to stop"},
        "bulb": {"type": "string", "description": "one bulb's name, if they named one; the others stay as they "
                                                 "are. Leave out for all of them. For 'only sync Fado', also "
                                                 "stop any other bulb that is syncing."},
    }},
}}


def lights_message() -> dict:
    """The bulbs for the apps, with which of them follow the TV and how that is going."""
    bulbs = [{**b, "sync": bool(light_sync and light_sync.follows(b["mac"]))} for b in lights.state()] if lights else []
    return {"type": "lights_state", "bulbs": bulbs, "sync": light_sync.status() if light_sync else "off"}


async def tell_lights() -> None:
    await hub.broadcast(lights_message())


async def start_light_sync(macs: list[str] | None = None) -> str:
    if lights is None or not lights.bulbs or light_sync is None:
        return "There are no lights set up to sync."
    if not tv.address:
        return "I don't know the TV's address, so I can't sync the lights with it."
    already = not light_sync.start(macs)
    await tell_lights()
    found = await light_sync.sees()
    if found == "video" and macs:
        names = " and ".join(lights.bulbs[m].name for m in macs)
        return f"{names} was already following the TV." if already else f"Done. {names} is following the TV."
    if found == "video":
        return "The lights are already following the TV." if already else "Done. Your lights are following the TV."
    if found == "no tv" and tv.now and not tv.is_on(tv.now):
        return "Light sync is on, but the TV is off. Your lights will follow once a YouTube video is playing."
    if found == "no tv":
        return ("Light sync is on, but TizenTube on the TV isn't connected to me, so I can't see the video. "
                "Link it again on my TV link page: in TizenTube, open Settings, then Link with TV code.")
    return "Light sync is on. Your lights will follow the TV once a YouTube video is playing."


async def end_light_sync(macs: list[str] | None = None, restore: bool = False) -> bool:
    """Takes these lamps (None = all) off TV light sync; the others keep following.
    With restore, they go back to how they were before it started."""
    if light_sync is None:
        return False
    released = await light_sync.release(macs)
    if released and restore and lights is not None:
        await lights.resend(released)
        await tell_lights()
    return bool(released)


async def switch_light_sync(msg: dict) -> None:
    """A sync button in the app, for one lamp or (without "bulbs") all of them."""
    macs = msg.get("bulbs")
    if lights is None or light_sync is None or not tv.address or not isinstance(msg.get("on"), bool):
        return
    if macs is not None:
        macs = [m for m in macs if m in lights.bulbs] if isinstance(macs, list) else []
        if not macs:
            return
    if msg["on"]:
        light_sync.start(macs)
    else:
        await end_light_sync(macs, restore=True)
    await tell_lights()


async def light_sync_fast(text: str) -> str | None:
    """'Sync my lights with the TV' / 'stop syncing my lights', without the AI."""
    wanted = commands.light_sync_command(text)
    if wanted is None:
        return None
    if wanted:
        return await start_light_sync()
    return "Stopped. Your lights are back to how they were." if await end_light_sync(restore=True) \
        else "The lights weren't syncing with the TV."


async def tool_tv_light_sync(args: dict) -> dict:
    macs, said = None, str(args.get("bulb") or "").strip()
    if said and said.lower() not in ("all", "both") and lights is not None:
        if (mac := lights.find(said)) is None:
            return _no_such_bulb(said)
        macs = [mac]
    if args.get("on") is True:
        return {"ok": True, "result": await start_light_sync(macs)}
    stopped = await end_light_sync(macs, restore=True)
    return {"ok": True, "result": "stopped, put back as before" if stopped else "it wasn't on"}


def home_summary() -> str:
    """Lights and camera, for the brain's system prompt."""
    return (lights_summary() + ("\n" + light_sync.summary() if light_sync else "")
            + ("\n" + camera.summary() if camera else "") + "\n" + weather.summary()
            + "\n" + spotify.summary() + "\n" + tv.summary())


def light_names() -> list[str]:
    """The bulbs' names, for the phone's recognizer ("Fado" isn't an everyday word)."""
    if lights is None:
        return []
    return [b.name for b in lights.bulbs.values()]


def home_words() -> list[str]:
    """What the home has names for. These matter more than song names: every light request needs them."""
    return [*light_names(), "Astra", "Linux", "ask Linux", "TizenTube", "Spotify"]


def lights_summary() -> str:
    """'Bulb 1: on, red, 60%; Bulb 2: off' — for the brain's instructions."""
    if lights is None or not lights.bulbs:
        return "No lights set up."
    def colour(b):
        if b["saturation"] < 0.15:
            return "white"
        return min(COLOURS, key=lambda n: (abs(COLOURS[n][0] - b["hue"]) % 1.0) if COLOURS[n][1] > 0.5 else 9)
    return "; ".join(f"{b['name']}: " + (f"on, {colour(b)}, {round(b['brightness'] * 100)}%" if b["on"] else "off")
                     + ("" if b["reachable"] else " (not responding)") for b in lights.state())


async def set_lights(msg: dict) -> None:
    """A phone changed the lights: apply it and tell every phone the result."""
    if lights is None:
        return
    def num(key):
        v = msg.get(key)
        return float(v) if isinstance(v, (int, float)) else None
    on = msg.get("on") if isinstance(msg.get("on"), bool) else None
    macs = msg.get("bulbs") if isinstance(msg.get("bulbs"), list) else None
    await end_light_sync(macs)
    state = await lights.apply(macs, on=on, hue=num("hue"), saturation=num("saturation"),
                               brightness=num("brightness"))
    await tell_lights()


async def tool_set_camera_mode(args: dict) -> dict:
    """The brain's camera tool: HOME or AWAY."""
    if camera is None:
        return {"ok": False, "error": "no camera is set up"}
    before = camera.mode
    try:
        state = await camera.set_mode(str(args.get("mode", "")))
    except ValueError as e:
        return {"ok": False, "error": str(e)}
    return {"ok": True, "before": before, "now": state["mode"], "camera_online": state["online"]}


NOT_FOR_YOU = {"ok": False, "error": f"Only {config.OWNER_NAME}'s recognised voice can hear their calendar and email."}


async def tool_get_calendar(args: dict) -> dict:
    """The brain's calendar tool: read-only, and only for the owner's voice."""
    if (refused := _owner_only()) is not None:
        return refused
    days = max(1, min(int(args.get("days") or 7), 14))
    try:
        events = await asyncio.to_thread(day_mod.read_calendar, days)
    except Exception as e:
        return {"ok": False, "error": day_mod._short(e)}
    now = datetime.now().astimezone()
    return {"ok": True, "events": [e.spoken(now) for e in events[:40]] or ["Nothing scheduled."], "note": safety.OUTSIDE}


async def tool_check_email(args: dict) -> dict:
    """The brain's email tool: read-only, and only for the owner's voice."""
    if (refused := _owner_only()) is not None:
        return refused
    if day_watcher is None:
        return {"ok": False, "error": "email isn't set up"}
    day = day_watcher.day
    if time.time() - day.updated > 120:
        day = await day_watcher.refresh()
    if day.mail_error:
        return {"ok": False, "error": day.mail_error}
    only = day_mod._kind((args.get("only") or "all").lower())
    about = (args.get("about") or "").lower().strip()
    mails = [m for m in day.mail
             if (only == "all" or (only == "unread" and m.unread) or m.kind == only)
             and (not about or about in f"{m.sender} {m.subject} {m.summary}".lower())]
    return {"ok": True, "emails": [m.spoken() for m in mails[:12]] or ["No matching emails in the last 3 days."],
            "note": safety.OUTSIDE}


async def tool_get_todos(args: dict) -> dict:
    """The brain's to-do list tool: only for the owner's voice."""
    if (refused := _owner_only()) is not None:
        return refused
    if day_watcher is None:
        return {"ok": False, "error": "email isn't set up"}
    day = day_watcher.day
    if time.time() - day.updated > 120:
        day = await day_watcher.refresh()
    if day.mail_error:
        return {"ok": False, "error": day.mail_error}
    return {"ok": True, "todos": [t.spoken() for t in day.todos[:15]] or ["Nothing on the list."],
            "note": safety.OUTSIDE}


async def tool_mark_todo_done(args: dict) -> dict:
    if (refused := _owner_only()) is not None:
        return refused
    todo_id = str(args.get("id", "")).strip("[] ")
    if not day_watcher or not day_watcher.mark_done(todo_id):
        return {"ok": False, "error": f"no to-do with id {todo_id}"}
    await hub.broadcast({"type": "priorities_state", "todos": day_watcher.day.todos_json()})
    return {"ok": True, "left": len(day_watcher.day.todos)}


# ---------------------------------------------------------------- reminders, timers, calendar, web

def _speaker_owner() -> str | None:
    return current_speaker.get()


def _aware(iso: str) -> datetime | None:
    """An ISO time from the brain, as an aware local time (a bare time counts as local)."""
    from .memory import parse_when
    return parse_when(str(iso).replace("Z", "+00:00"))


async def copy_to_apple_reminders(owner, task: str, due) -> None:
    """Also puts the owner's reminders in their Apple Reminders app (best effort;
    Astra's own reminder is set either way)."""
    if owner != "sir":
        return
    try:
        await asyncio.to_thread(actions.add_todo, task, due, day_mod._accounts())
    except Exception as e:
        log.info("Apple Reminders copy skipped: %s", str(e)[:120])


commands.on_reminder_added = copy_to_apple_reminders


async def tool_add_reminder(args: dict) -> dict:
    who = _speaker_owner()
    if who is None:
        return needs_passphrase("set reminders")
    task = str(args.get("task", "")).strip().rstrip(".")
    due = _aware(args.get("when", ""))
    if not task or due is None:
        return {"ok": False, "error": "I need what to remind about and a valid time."}
    if due <= datetime.now().astimezone():
        return {"ok": False, "error": "That time has already passed; ask for another time."}
    await asyncio.to_thread(brain.add_reminder, who, task, due)
    await copy_to_apple_reminders(who, task, due)
    return {"ok": True, "task": task, "when": commands.when(due)}


async def tool_list_reminders(args: dict) -> dict:
    who = _speaker_owner()
    if who is None:
        return needs_passphrase("share reminders")
    found = await asyncio.to_thread(brain.upcoming, [who, "household"], 15)
    return {"ok": True, "reminders": [f"{commands.when(r.due)}: {r.text}" for r in found] or ["None."]}


async def tool_cancel_reminder(args: dict) -> dict:
    who = _speaker_owner()
    if who is None:
        return needs_passphrase("change reminders")
    found = await asyncio.to_thread(brain.find_reminder, str(args.get("about", "")), [who, "household"])
    if not found:
        return {"ok": False, "error": "No reminder like that."}

    async def run() -> str:
        await asyncio.to_thread(brain.drop_reminder, found)
        return f"Cancelled the reminder to {found.text}."

    return ask_first("cancel_reminder", {"about": found.text},
                     f"Cancel the reminder to {found.text}, {commands.when(found.due)}? Yes or no?", run)


async def tool_set_timer(args: dict) -> dict:
    seconds = max(1, min(int(args.get("seconds") or 0), 86400))
    t = timers.add(seconds, str(args.get("label", "")), _speaker_owner())
    await hub.broadcast({"type": "timers", "items": timers.json()})
    return {"ok": True, "timer": t.label or "timer", "length": actions.say_duration(seconds)}


async def tool_list_timers(args: dict) -> dict:
    return {"ok": True, "timers": [f"{t.label or 'Timer'}: {actions.say_duration(t.left())} left"
                                   for t in timers.items] or ["No timers running."]}


async def tool_cancel_timer(args: dict) -> dict:
    t = timers.cancel(str(args.get("label", "")))
    if t is None:
        return {"ok": False, "error": "No matching timer is running."}
    await hub.broadcast({"type": "timers", "items": timers.json()})
    return {"ok": True, "stopped": t.label or "timer"}


async def tool_add_calendar_event(args: dict) -> dict:
    """Writes to the owner's calendar: their voice only, and only after they say yes."""
    if current_speaker.get() is None:
        return needs_passphrase("change the calendar")
    if current_speaker.get() != "sir":
        return {"ok": False, "error": f"Only {config.OWNER_NAME}'s recognised voice can change their calendar."}
    title = str(args.get("title", "")).strip()
    all_day = bool(args.get("all_day"))
    start = _aware(args.get("start", ""))
    if not title or start is None:
        return {"ok": False, "error": "I need a title and a valid start time."}
    if start < datetime.now().astimezone() - timedelta(hours=1) and not all_day:
        return {"ok": False, "error": "That time has already passed."}
    minutes, location = int(args.get("minutes") or 60), str(args.get("location", ""))
    said_when = f"all day on {start:%A, %B} {start.day}" if all_day else commands.when(start)

    async def run() -> str:
        name = await asyncio.to_thread(actions.add_event, title, start, minutes, all_day, location,
                                       day_mod._accounts())
        if day_watcher:
            asyncio.create_task(day_watcher.refresh())   # show it on the Calendar page
        return f"Added {title} to {name}, {said_when}."

    place = f" at {location}" if location else ""
    return ask_first("add_calendar_event", {"title": title, "start": start.isoformat(), "location": location},
                     f"Add \u201c{title}\u201d to your calendar {said_when}{place}? Yes or no?", run)


async def tool_web_search(args: dict) -> dict:
    query = str(args.get("query", "")).strip()
    if not query:
        return {"ok": False, "error": "nothing to search for"}
    try:
        text = await actions.web_search(query)
    except Exception as e:
        log.warning("web search failed: %s", str(e)[:160])
        return {"ok": False, "error": "I couldn't reach the internet just now."}
    return {"ok": True, "answer": text or "Nothing useful came back.", "note": safety.OUTSIDE}


async def tool_search_memory(args: dict) -> dict:
    """Old conversations, notes and facts. Each voice searches only its own (and
    the household's); an unrecognised voice searches nothing."""
    who = _speaker_owner()
    if who is None:
        return needs_passphrase("search personal memories")
    query = str(args.get("query", "") or "").strip()
    span = actions.day_range(str(args.get("from_date", "") or ""), str(args.get("to_date", "") or ""))
    if span is None:
        return {"ok": False, "error": "Dates must look like 2026-11-30."}
    start, end = span
    owners = [who, "household"]
    if query:
        found = await asyncio.to_thread(brain.search, query, owners, actions.MEMORY_RESULTS, start, end)
    elif start or end:
        found = await asyncio.to_thread(brain.between, owners, start or datetime.min.astimezone(),
                                        end or datetime.now().astimezone() + timedelta(minutes=1),
                                        actions.MEMORY_DAY_RESULTS)
    else:
        return {"ok": False, "error": "Tell me what to look for, or which day."}
    lines = actions.memory_results(found, actions.MEMORY_DAY_RESULTS if not query else actions.MEMORY_RESULTS)
    # The vault (projects, ideas, Claude Code logs) is the owner's, so only their voice reaches it.
    if who == "sir":
        try:
            if query:
                for hit in await asyncio.to_thread(vault.search, query, actions.VAULT_RESULTS):
                    lines.append(f"vault file {hit['file']}: {hit['snippet']}")
            if start or end:
                lines += (await asyncio.to_thread(vault.claude_days, start, end))[:actions.MEMORY_DAY_RESULTS]
        except OSError as e:
            log.warning("vault search: %s", e)
    return {"ok": True, "found": lines} if lines else {"ok": True, "found": [], "note": "Nothing matching."}


async def tool_action_log(args: dict) -> dict:
    """What Astra did: for the owner's voice only, since it covers everyone."""
    if (refused := _owner_only()) is not None:
        return refused
    lines = await asyncio.to_thread(safety.recent, str(args.get("day") or ""))
    return {"ok": True, "done": lines or ["Nothing logged that day."]}


async def tool_about_yourself(args: dict) -> dict:
    question = str(args.get("question") or "").strip() or "overview"
    return {"ok": True, **await asyncio.to_thread(selfknow.about, question),
            "if_not_fully_answered": ("If this doesn't fully answer what was asked, call ask_claude (kind question) "
                                      "now, without asking first, answer what you can, and say you've asked Claude, "
                                      "who'll answer overnight.")}


async def tool_ask_claude(args: dict) -> dict:
    who = _speaker_owner()
    if who is None:
        return needs_passphrase("pass things to Claude")
    text = str(args.get("text") or "").strip()
    if len(text.split()) < 3:
        return {"ok": False, "error": "Say it as one clear sentence."}
    kind = str(args.get("kind") or "question")
    item = await asyncio.to_thread(selfknow.ask, text, kind, who)
    when = ("Claude answers questions overnight, and I'll know it next time you ask" if item["kind"] == "question"
            else "Claude will build it the next time the owner works on Astra in Claude Code")
    return {"ok": True, "passed_on": item["text"], "what_happens": when}


# ---------------------------------------------------------------- the food diary (ASTRA Health)

def _food_owner_only() -> dict | None:
    if current_speaker.get() is None:
        return needs_passphrase("open the food diary")
    if current_speaker.get() != "sir":
        return {"ok": False, "error": f"Only {config.OWNER_NAME}'s recognised voice can use their food diary."}
    return None


def _day(text) -> date | None:
    """"yesterday" or a YYYY-MM-DD from the brain; empty means today."""
    said = str(text or "today").strip().lower()
    if said in ("today", "yesterday"):
        return datetime.now().date() - timedelta(days=said == "yesterday")
    try:
        return date.fromisoformat(str(text)[:10]) if text else datetime.now().date()
    except ValueError:
        return None


def _eaten_at(args: dict) -> tuple[float | None, str | None]:
    """(when, problem): the time given, or None if there was none."""
    if not args.get("when"):
        return None, None
    at = _aware(args["when"])
    if at is None:
        return None, "That isn't a valid time."
    if at > datetime.now().astimezone() + timedelta(minutes=10):
        return None, "That time hasn't come yet; the diary is only for what they already ate."
    if at < datetime.now().astimezone() - timedelta(days=300):   # the brain can slip on the year, above all in January
        return None, f"That's about a year back. Today is {datetime.now():%Y-%m-%d}; check the year."
    return at.timestamp(), None


async def tool_log_food(args: dict) -> dict:
    if (refused := _food_owner_only()) is not None:
        return refused
    name = str(args.get("name") or "").strip()
    if not name:
        return {"ok": False, "error": "I need to know what they ate."}
    at, problem = _eaten_at(args)
    if problem:
        return {"ok": False, "error": problem}
    diary = food.Diary(brain)
    entry = {"name": name, "at": at, "count": args.get("servings") or 1, "meal": args.get("meal"),
             **{k: args.get(k) for k in food.MACROS}}
    known = [f for f in await asyncio.to_thread(diary.foods) if food.same_name(f["name"], name)]
    if known:
        entry |= {"name": known[0]["name"], "food_id": known[0]["id"]}
        if not args.get("they_gave_numbers"):
            entry |= {k: known[0][k] for k in food.MACROS}
    source = ("their own numbers" if args.get("they_gave_numbers") else
              "saved in My Foods" if known else "your estimate")
    if source == "your estimate":
        entry["note"] = "Estimated by Astra from what you said."
    added = await asyncio.to_thread(diary.add, entry)
    day = datetime.fromtimestamp(added["at"]).date()
    report = await asyncio.to_thread(food.day_report, diary, day)
    return {"ok": True, "added": food.describe(added), "numbers_from": source,
            "that_day_so_far": report["total"], "left_to_goal": report["left_to_goal"]}


async def tool_change_food(args: dict) -> dict:
    """Edits straight away; a deletion waits for a yes."""
    if (refused := _food_owner_only()) is not None:
        return refused
    day = _day(args.get("day"))
    if day is None:
        return {"ok": False, "error": "The day must be today, yesterday or look like 2026-11-30."}
    diary = food.Diary(brain)
    if args.get("id"):
        found = [e for e in await asyncio.to_thread(diary.entries, date(1970, 1, 2), datetime.now().date())
                 if e["id"] == args["id"]]
    else:
        found = food.matching(await asyncio.to_thread(diary.entries, day, day), str(args.get("food") or ""))
    if not found:
        eaten = await asyncio.to_thread(diary.entries, day, day)
        return {"ok": False, "error": "Nothing like that in the diary that day.",
                "in_the_diary": [food.describe(e) for e in eaten]}
    if len(found) > 1:
        return {"ok": False, "error": "More than one fits. Ask which, or use the id.",
                "which": [food.describe(e) for e in found]}
    entry = found[0]

    if args.get("action") == "delete":
        async def run() -> str:
            gone = await asyncio.to_thread(diary.remove, entry["id"])
            return f"Deleted the {entry['name']}." if gone else "That was already gone."

        if (waiting := food_deletions.get()) is not None:   # in the app: one yes for all of them
            if all(e["id"] != entry["id"] for e in waiting):
                waiting.append(entry)
            return {"ok": False, "waiting_for_yes": True, "note": "Not deleted yet. The app asks them by itself, "
                                                                    "so say nothing about this deletion."}
        said = food.describe(entry)
        return ask_first("delete_food", {"food": entry["name"], "when": said["when"]},
                         f"Delete {entry['name']}, {food.total([entry])['calories']:.0f} calories, "
                         f"from {said['when']}? Yes or no?", run)

    at, problem = _eaten_at(args)
    if problem:
        return {"ok": False, "error": problem}
    new = {k: args[k] for k in food.MACROS if args.get(k) is not None}
    if at is not None:
        new |= {"at": at, "meal": None}     # a new time can mean another meal
    if args.get("meal") in food.MEALS:
        new["meal"] = args["meal"]
    if args.get("servings"):
        new["count"] = args["servings"]
    if str(args.get("new_name") or "").strip():
        new["name"] = args["new_name"]
    if not new:
        return {"ok": False, "error": "I need to know what to change."}
    changed = await asyncio.to_thread(diary.change, entry["id"], new)
    if changed is None:
        return {"ok": False, "error": "That was already gone."}
    return {"ok": True, "before": food.describe(entry), "now": food.describe(changed)}


async def tool_food_summary(args: dict) -> dict:
    if (refused := _food_owner_only()) is not None:
        return refused
    first = _day(args.get("from_date"))
    last = _day(args.get("to_date")) if args.get("to_date") else first
    if first is None or last is None or last < first:
        return {"ok": False, "error": "Dates must look like 2026-11-30, the first one first."}
    if (last - first).days > 92:
        return {"ok": False, "error": f"That's over three months, the most I can add up. Today is "
                                      f"{datetime.now():%Y-%m-%d}; check the year and call this again."}
    diary = food.Diary(brain)
    if (datetime.now().date() - last).days > 300 and not await asyncio.to_thread(diary.entries, first, last):
        return {"ok": False, "error": f"Nothing is logged that far back. Today is {datetime.now():%Y-%m-%d}; "
                                      "check the year and ask again."}
    if first == last:
        return {"ok": True, **await asyncio.to_thread(food.day_report, diary, first)}
    return {"ok": True, **await asyncio.to_thread(food.range_report, diary, first, last)}


async def tool_set_food_goals(args: dict) -> dict:
    if (refused := _food_owner_only()) is not None:
        return refused
    new = {k: args[k] for k in food.MACROS if args.get(k) is not None}
    if not new:
        return {"ok": False, "error": "I need a number for calories, protein, carbs or fat."}
    diary = food.Diary(brain)
    before = await asyncio.to_thread(diary.goals)
    after = await asyncio.to_thread(diary.set_goals, new)
    return {"ok": True, "before": food.goal_lines(before), "now": food.goal_lines(after)}


# --- talking inside the ASTRA Health app

food_said: contextvars.ContextVar[str] = contextvars.ContextVar("food_said", default="")
food_just_logged: list[str] = []    # what the message before this one added
_MORE = re.compile(r"\b(again|another|more|same|extra|seconds?|too|also)\b", re.IGNORECASE)


async def tool_log_food_in_app(args: dict) -> dict:
    """Logs it, unless the brain is only repeating what the last message already added."""
    name, said = str(args.get("name") or ""), food_said.get()
    if (any(food.same_name(name, n) for n in food_just_logged)
            and not food._words(name) & food._words(said) and not _MORE.search(said)):
        return {"ok": False, "error": "That is already in the diary from their last message, so it wasn't added again. "
                                      "Don't say you added it."}
    return await tool_log_food(args)


food_agent = Agent()                # the same brain model, with nothing but the diary's tools
food_agent.tools = {"log_food": (food.LOG_FOOD_TOOL, tool_log_food_in_app),
                    "change_food": (food.CHANGE_FOOD_TOOL, tool_change_food),
                    "food_summary": (food.FOOD_SUMMARY_TOOL, tool_food_summary),
                    "set_food_goals": (food.SET_FOOD_GOALS_TOOL, tool_set_food_goals)}
food_talk = Conversation()
food_gate = safety.Gate()           # its own, so a yes in the app never answers a question asked at home
food_talk_lock = asyncio.Lock()
food_deletions: contextvars.ContextVar[list | None] = contextvars.ContextVar("food_deletions", default=None)
food_changes: contextvars.ContextVar[list | None] = contextvars.ContextVar("food_changes", default=None)


def _food_result(name: str, args: dict, result: dict) -> None:
    _log_tool(name, args, result)
    if result.get("ok") and name != "food_summary" and food_changes.get() is not None:
        food_changes.get().append((name, result))


food_agent.on_result = _food_result


def _delete_together(entries: list[dict]) -> str:
    """Asks once about everything they wanted gone, and returns the question."""
    names = [f"{e['name']} ({food.total([e])['calories']:.0f} kcal)" for e in entries]

    async def run() -> str:
        diary = food.Diary(brain)
        gone = [e["name"] for e in entries if await asyncio.to_thread(diary.remove, e["id"])]
        return f"Deleted {_and(gone)}." if gone else "That was already gone."

    return food_gate.ask("sir", "delete_food", {"food": _and([e["name"] for e in entries])},
                         f"Delete {_and(names)}?", run)


def _and(names: list[str]) -> str:
    return " and ".join([", ".join(names[:-1]), names[-1]] if len(names) > 1 else names)


async def talk_about_food(text: str) -> dict:
    """One thing said in the app. The app is on the owner's own phone and can already
    change the diary by itself, so no voice check is needed here."""
    current_speaker.set("sir")
    deletions, changes = [], []
    food_deletions.set(deletions)
    food_changes.set(changes)
    food_said.set(text)

    if (waiting := food_gate.take("sir")) is not None:
        yes, no = safety.is_yes(text), safety.is_no(text)
        safety.record("sir", waiting.action, waiting.args,
                      "approved" if yes else "declined" if no else "dropped: no yes")
        if yes or no:
            reply = await waiting.run() if yes else "Okay, I left it."
            food_talk.add(text, reply)
            return {"ok": True, "reply": reply, "asks": False}

    prompt = await asyncio.to_thread(lambda: food.talk_prompt(food.Diary(brain), waiting.question if waiting else ""))
    parts: list[str] = []
    try:
        if not food_agent.openai_on:   # the backup model has no tools, so it could only pretend
            raise AgentError("no_key")
        async for piece in food_agent._stream_openai(food_talk.history(), text, prompt):
            parts.append(piece)
    except AgentError as e:
        log.warning("food talk: %s", e.code)
        if not changes:
            return {"ok": False, "error": "I couldn't reach my AI model just now. Try again in a moment."}
        parts = ["That's saved, but I lost my connection before I could say more."]
        deletions.clear()
    food_just_logged[:] = [result["added"]["food"] for name, result in changes if name == "log_food"]
    if deletions:
        question = _delete_together(deletions)
        parts = [*parts, " ", question] if changes else [question]   # nothing else worth saying before it
    lines = [line.strip() for line in "".join(parts).splitlines() if line.strip()]
    reply = "\n".join(dict.fromkeys(lines)) or "Done."     # the model now and then says its line twice
    food_talk.add(text, reply)
    await asyncio.to_thread(brain.log_turn, "astra-health", "sir", text, reply, f"openai:{config.OPENAI_MODEL}")
    return {"ok": True, "reply": reply, "asks": bool(deletions)}


@app.post("/me/food/say")
async def food_say(request: Request) -> JSONResponse:
    if no := private._refusal(request, needs_json=True):
        return no
    text = (await private._body(request)).get("text")
    if not isinstance(text, str) or not 0 < len(text.strip()) <= 1000:
        return private._fail(400, "I didn't catch that.")
    async with food_talk_lock:
        out = await talk_about_food(text.strip())
    return JSONResponse(out, status_code=200 if out["ok"] else 502, headers={"Cache-Control": "no-store"})


async def tool_ask_linux(args: dict) -> dict:
    """The owner's builds on the laptop: ask, check, answer, install (after a yes) or cancel."""
    if refusal := _owner_only():
        return refusal
    action, text = str(args.get("action") or "status"), str(args.get("text") or "").strip()
    if action == "build":
        try:
            item = await asyncio.to_thread(builds.request, text, current_speaker.get())
        except ValueError as e:
            return {"ok": False, "error": str(e)}
        return {"ok": True, "number": item["id"], "asked_for": item["text"],
                "what_happens": "The laptop is starting on it. It usually takes 10 to 40 minutes. You'll say when it's "
                                "ready, and nothing is installed until they say yes."}
    if action == "status":
        items = [i for i in await asyncio.to_thread(builds.every) if i["status"] != "cancelled"][-4:]
        return {"ok": True, "builds": [builds.describe(i) for i in items] or ["No builds yet."]}
    states = {"answer": ("question",), "install": ("ready",),
              "cancel": ("queued", "building", "question", "ready", "review")}.get(action)
    if states is None:
        return {"ok": False, "error": "I can build, check, answer, install or cancel."}
    item = await asyncio.to_thread(builds.pick, args.get("number"), states)
    if item is None:
        return {"ok": False, "error": f"There's no such build to {action}.",
                "builds": [builds.describe(i) for i in await asyncio.to_thread(builds.every)][-3:]}
    if action == "answer":
        if not text:
            return {"ok": False, "error": f"The question is: {item['question']}"}
        await asyncio.to_thread(builds.answer, item["id"], text)
        return {"ok": True, "number": item["id"], "what_happens": "The laptop carries on with that answer."}
    if action == "cancel":
        await asyncio.to_thread(builds.cancel, item["id"])
        return {"ok": True, "cancelled": item["text"]}

    async def go() -> str:
        if not await asyncio.to_thread(builds.approve, item["id"], item["commit"]):
            return "That build has changed since, so I haven't installed it."
        return "Okay, installing it. I'll be gone for a few seconds, then I'll tell you how it went."
    return ask_first("install_build", {"number": item["id"], "what": item["text"]},
                     f"Install build {item['id']}, {item['text'].rstrip('.')}? I'll restart for a few seconds. "
                     "Yes or no?", go)


async def builds_watch() -> None:
    """Says so when a build is ready, has a question, failed or was installed."""
    if any(i["status"] in builds.ACTIVE and i["status"] not in ("question", "ready") for i in builds.every()):
        builds.wake()   # the laptop was restarted in the middle
    while True:
        await asyncio.sleep(5)
        try:
            await tell_build_news()
        except Exception:
            log.exception("builds watch")


async def tell_build_news() -> None:
    for item in await asyncio.to_thread(builds.every):
        if item["told"] == item["status"] or not (text := builds.news(item)):
            continue
        if not hub.sessions or not await announce(text):
            return   # nobody is listening: try again later
        await asyncio.to_thread(builds.update, item["id"], (item["status"],), told=item["status"])


async def announce(text: str) -> int:
    """Says `text` in Astra's voice on every connected phone (timers and slow TV jobs use it)."""
    wav = await cloud_voice.speak(text) if cloud_voice.ready else None
    if wav is None and voice.ready:
        wav = await voice.speak(text)
    return await hub.broadcast({"type": "reminder", "id": 0, "text": text,
                                "audio": base64.b64encode(wav).decode() if wav else None})


async def timer_clock() -> None:
    """Rings each timer when it runs out, and tells the phones when the list changes."""
    last: list[str] = []
    while True:
        await asyncio.sleep(1)
        try:
            for t in timers.due():
                await announce(f"Your {t.label} timer is done." if t.label else "Your timer is done.")
            ids = [t["id"] for t in timers.json()]
            if ids != last:
                last = ids
                await hub.broadcast({"type": "timers", "items": timers.json()})
        except Exception:
            log.exception("timer clock")


async def weather_changed(now: dict) -> None:
    await hub.broadcast({"type": "weather_state", **now})


async def music_changed(state: dict) -> None:
    await hub.broadcast({"type": "music_state", **state})


# The phone gives up on a reply after about 20 s of silence; waking a TV can take longer.
TV_PATIENCE_S = 11.0
_tv_jobs: set[asyncio.Task] = set()
PLAY_PATIENCE_S = 16.0   # finding a video and starting it takes longer, and the answer should be true
STILL_WORKING = {"ok": True, "still_working": True,
                 "note": "Not confirmed. Say you're still trying, never that it is playing or done."}


async def patiently(job, seconds: float | None = None) -> tuple[bool, object]:
    """(True, result) if the job ends in time. Otherwise it carries on by itself,
    and Astra speaks up only if it fails."""
    task = asyncio.ensure_future(job)
    done, _ = await asyncio.wait({task}, timeout=TV_PATIENCE_S if seconds is None else seconds)
    if done:
        return True, task.result()

    async def follow() -> None:
        try:
            result = await task
            if isinstance(result, dict) and result.get("ok") is False:
                await announce(str(result.get("error")))
        except (TVError, SpotifyError) as e:
            await announce(str(e))
        except Exception:
            log.exception("a slow TV job failed")

    follower = asyncio.create_task(follow())
    _tv_jobs.add(follower)
    follower.add_done_callback(_tv_jobs.discard)
    return False, None


async def tv_do(action: str, value: str, level: int | None = None) -> str:
    """Carries out a short TV command and returns what to say."""
    if action == "power":
        done, _ = await patiently(tv.power(value))
        if value == "on":
            return "The TV is on." if done else "Turning the TV on."
        return "TV off." if done else "Turning the TV off."
    if action == "key":
        await tv.key(value)
        return {"pause": "Paused.", "play": "Playing.", "home": "TV home."}.get(value, "Done.")
    if value in ("mute", "unmute"):
        await tv.mute(value == "mute")
        return "TV muted." if value == "mute" else "TV unmuted."
    if value == "level":
        await tv.volume(level=level)
        return f"TV volume {min(100, level or 0)}."
    await tv.volume(value)
    return f"TV volume {value}."


async def tv_fast(text: str) -> str | None:
    """A short TV command, done without the AI. None if the words aren't one."""
    found = commands.tv_command(text)
    if not found and commands.is_bare_media_command(text):
        # "Pause" or "louder" on its own: ask the TV before deciding.
        try:
            found = commands.bare_tv_command(text, await tv.status(), bool(spotify.state.get("playing")))
        except TVError:
            return None
    if not found:
        return None
    try:
        return await tv_do(*found)
    except TVError as e:
        return str(e)


_last_song: dict[str, tuple[str, float]] = {}   # speaker -> (what they asked to play, when)
SONG_FIX_S = 180


def learn_song_fix(query: str) -> None:
    """A new song asked for right after another, in words that sound like a
    correction ("no, I meant Belageddu"): the first name was misheard, so remember
    what it should have been."""
    who = current_speaker.get()
    if not who:
        return
    before = _last_song.get(who)
    _last_song[who] = (query, time.time())
    if before and time.time() - before[1] < SONG_FIX_S and extract.sounds_like_feedback(current_text.get()):
        if songs.learn(before[0], query):
            log.info("song correction learned for %s", who)


async def tool_tv(args: dict) -> dict:
    """The brain's TV tool."""
    action = str(args.get("action", ""))

    def number(key):
        return int(args[key]) if isinstance(args.get(key), (int, float)) else None

    async def work() -> dict:
        if action == "status":
            await tv.status()
            return {"ok": True, "tv": tv.describe()}
        if action == "power":
            return {"ok": True, "power": await tv.power(str(args.get("state", "")))}
        if action == "volume":
            return {"ok": True, "volume": await tv.volume(args.get("direction"), number("steps"), number("level"))}
        if action == "key":
            keys = args.get("keys") if isinstance(args.get("keys"), list) else []
            await tv.key(*keys)
            return {"ok": True}
        if action == "open_app":
            await tv.ensure_on()
            return {"ok": True, "opened": await tv.open_app(str(args.get("app", "")))}
        if action == "play_youtube":
            query = str(args.get("query") or "").strip()
            if not query:
                return {"ok": False, "error": "say what to play"}
            learn_song_fix(query)
            return {"ok": True, **await tv.play_youtube(query, args.get("music") is not False)}
        if action == "play_show":
            title = str(args.get("title") or "").strip()
            if not title:
                return {"ok": False, "error": "say which show or film"}
            return {"ok": True, **await tv.play_show(title, str(args.get("service") or "") or None)}
        return {"ok": False, "error": f"unknown TV action {action!r}"}

    try:
        done, result = await patiently(work(), PLAY_PATIENCE_S if action == "play_youtube" else None)
        return result if done else STILL_WORKING
    except TVError as e:
        return {"ok": False, "error": str(e)}


async def music_on_tv(args: dict) -> dict:
    """Spotify on the TV. Buttons go through the TV's remote; choosing a song
    needs Astra signed in to the account the TV uses."""
    action, query = str(args.get("action", "")), str(args.get("query") or "").strip()

    async def play() -> dict:
        await tv.ensure_on()
        await tv.open_app("spotify")
        if not spotify.signed_in:
            return {"ok": False, "error": "Spotify is open on the TV, but I'm not connected to your Spotify "
                                          "account yet, so pick the song on the TV."}
        device = await spotify.tv_device()
        return {"ok": True, "where": "TV", **await spotify.play_search(
            query, str(args.get("kind") or "track"), device_id=device)}

    try:
        if action == "play" and query:
            done, result = await patiently(play())
            return result if done else STILL_WORKING
        if action in ("play", "pause", "next", "previous"):
            await tv.key(action)
            return {"ok": True, "where": "TV"}
        if action == "volume":
            level, change = args.get("level"), args.get("level_change")
            if isinstance(level, (int, float)):
                return {"ok": True, "volume": await tv.volume(level=int(level))}
            if isinstance(change, (int, float)) and change:
                return {"ok": True, "volume": await tv.volume("up" if change > 0 else "down")}
            return {"ok": False, "error": "give a level or a change"}
        if action == "queue":
            if not query:
                return {"ok": False, "error": "say what to add"}
            return {"ok": True, **await spotify.add_to_queue(query)}
        if action == "status":
            await spotify.refresh()
            return {"ok": True, "now": spotify.summary(), "tv": tv.summary()}
        return {"ok": False, "error": f"unknown music action {action!r}"}
    except (TVError, SpotifyError) as e:
        return {"ok": False, "error": str(e)}


async def tool_music(args: dict) -> dict:
    """The brain's music tool (Spotify on the display phone, or the TV)."""
    action, query = str(args.get("action", "")), str(args.get("query") or "").strip()
    if args.get("where") == "tv":
        return await music_on_tv(args)
    if not spotify.signed_in:
        # No Spotify account here, so music means whatever the TV is playing.
        if action == "play" and query:
            return await tool_tv({"action": "play_youtube", "query": query})
        if action in ("play", "pause", "next", "previous"):
            return await music_on_tv(args)
    try:
        if action == "status":
            await spotify.refresh()
            return {"ok": True, "now": spotify.summary(), "up_next": [
                f"{t['title']} by {t['artist']}" for t in spotify.state.get("queue", [])[:5]]}
        if action == "play" and query:
            return {"ok": True, **await spotify.play_search(query, str(args.get("kind") or "track"))}
        if action == "queue":
            if not query:
                return {"ok": False, "error": "say what to add"}
            return {"ok": True, **await spotify.add_to_queue(query)}
        if action == "volume":
            return await music_volume(args.get("level"), args.get("level_change"))
        if action in ("play", "pause", "next", "previous"):
            await spotify.control(action)
            return {"ok": True, "now": spotify.summary()}
        return {"ok": False, "error": f"unknown music action {action!r}"}
    except SpotifyError as e:
        return {"ok": False, "error": str(e)}


async def music_volume(level, change) -> dict:
    """Spotify can't set an iPhone's volume, so the display phone sets its own."""
    level = int(level) if isinstance(level, (int, float)) else None
    change = int(change) if isinstance(change, (int, float)) else None
    if level is None and change is None:
        return {"ok": False, "error": "give a level or a change"}
    if spotify.state.get("volume_ok"):
        base = spotify.state.get("volume") or 50
        await spotify.control("volume", level=level if level is not None else base + change)
        return {"ok": True}
    sent = await hub.broadcast({"type": "music_volume", **({"level": level} if level is not None else {"change": change})})
    return {"ok": bool(sent), "note": "the display phone sets its own volume"}


async def day_changed(day) -> None:
    await hub.broadcast({"type": "calendar_state", "events": day.calendar_json()})
    await hub.broadcast({"type": "priorities_state", "todos": day.todos_json()})


async def camera_state_changed(state: dict) -> None:
    await hub.broadcast({"type": "camera_state", **state})


async def camera_alert(message: str, snapshot: bytes | None) -> None:
    """A person while AWAY: the phones show it too (the push goes out separately)."""
    await hub.broadcast({"type": "camera_alert", "text": message})


async def lights_watch() -> None:
    """Finds bulbs (and their current IPs) and notices changes made elsewhere
    (wall switch, WiZ app), keeping the phones' Lights pages up to date."""
    last = None
    while True:
        try:
            following = set(light_sync.macs) if light_sync and light_sync.running else set()
            if lights is not None and not (following and following >= set(lights.bulbs)):
                if not following:
                    await lights.discover()
                await lights.refresh(skip=following)
                state = lights.state()
                if state != last:
                    await tell_lights()
                    last = state
        except Exception:
            log.exception("lights watch")
        await asyncio.sleep(30)


async def reminder_clock() -> None:
    """Says each reminder on the connected phones when it's due."""
    while True:
        await asyncio.sleep(10)
        await deliver_due_reminders()


async def deliver_due_reminders() -> None:
    """Sends due reminders to every connected phone (kept until one is online)."""
    if True:
        try:
            if not hub.sessions or brain is None:
                return
            for r in await asyncio.to_thread(brain.due_reminders):
                title = r.owner if r.owner in ("sir", "ma'am") else None
                task = r.text[0].upper() + r.text[1:]
                if config.USE_TITLES and title:
                    text = f"Reminder, {title}: {task}."
                else:
                    text = f"Hey, quick reminder: {r.text}."
                wav = await cloud_voice.speak(text) if cloud_voice.ready else None
                if wav is None and voice.ready:
                    wav = await voice.speak(text)
                sent = await hub.broadcast({"type": "reminder", "id": r.id, "text": text,
                                            "audio": base64.b64encode(wav).decode() if wav else None})
                if sent:
                    await asyncio.to_thread(brain.mark_delivered, r.id)
                    log.info("reminder delivered to %d phone(s): %s", sent, r.text)
        except Exception:
            log.exception("reminder clock")


async def speak_for_phone(session: Session, msg: dict) -> None:
    """The phone answered on its own (lights, time); add the title and voice."""
    rid = msg.get("id")
    text = str(msg.get("text") or "").strip()
    if not text:
        return
    embedding = await asyncio.to_thread(speakers.embed, decode_audio(msg))
    title = await who_is_speaking(session, embedding)
    session.use_history(title)
    spoken = with_title(text, title) if session.title_due() else text
    session.last_reply_at = time.time()
    await say(session, rid, spoken, title)
    heard = str(msg.get("heard") or "").strip()
    if heard:
        # So the brain knows what just happened ("turn it back to cozy" next).
        session.conversation.add(heard, spoken)
        await asyncio.to_thread(brain.log_turn, session.client, title, heard, spoken, "phone")


def is_owner_device(session: Session, msg: dict) -> bool:
    """The owner's own computer: it sends the owner's brain key (the same one Claude
    Code uses on /mcp) from one of the owner's devices, over Tailscale or at home.
    Phones never send it; they're recognised by voice."""
    key = str(msg.get("owner_key") or "").strip()
    want = mcp_server.token()
    if not key or not want:
        return False
    caller = session.ws.client.host if session.ws.client else ""
    if caller not in {"127.0.0.1", "::1"} | config.PERSONAL_DEVICES or not arrived_from_home(session.ws.scope):
        log.warning("owner key refused from %s (not one of your devices)", caller)
        return False
    if not hmac.compare_digest(key.encode(), want.encode()):
        log.warning("wrong owner key from %s", caller)
        return False
    log.info("owner device connected: %s", session.client)
    return True


warming: set[asyncio.Task] = set()   # held so they aren't dropped halfway
APP_ACTIONS = ("lights", "light_sync", "timer_cancel", "music_control", "todo_done", "camera_live", "camera_mode")


async def handle(session: Session, msg: dict) -> None:
    kind = msg.get("type")
    if kind in APP_ACTIONS:   # a tap in the app
        safety.record(session.title, f"app_{kind}", {k: v for k, v in msg.items() if k not in ("type", "audio")})
    if kind == "hello":
        session.client = str(msg.get("client") or "unknown")
        session.brief = msg.get("brief") is True
        session.owner_device = is_owner_device(session, msg)
        warming.add(task := asyncio.create_task(hearing.warm()))
        task.add_done_callback(warming.discard)
        await session.send({
            "type": "welcome",
            "server": "astra-core",
            "version": config.VERSION,
            "brain": agent.available,
            "voice": voice.ready,
            "speakers": speakers.enrolled,
            "message": "Astra's brain is online.",
            "owner_device": session.owner_device,
            # Names the phone's speech recognizer should expect (bulbs, then Tamil and Kannada songs).
            # Bulbs first: Ask Astra only takes the first hundred.
            "words": list(dict.fromkeys([*home_words(), *songs.phrases()])),
        })
    elif kind == "ping":
        await session.send({"type": "pong", "t": msg.get("t")})
    elif kind == "utterance":
        # Answer in the background so this phone can keep talking to us.
        asyncio.create_task(answer(session, msg))
    elif kind == "speak":
        asyncio.create_task(speak_for_phone(session, msg))
    elif kind == "lights":
        asyncio.create_task(set_lights(msg))
    elif kind == "light_sync":
        asyncio.create_task(switch_light_sync(msg))
    elif kind == "debug":
        # Measurements from the phone (e.g. each loud sound, for tuning clap detection).
        fields = " ".join(f"{k}={v:.3f}" if isinstance(v, float) else f"{k}={v}"
                          for k, v in msg.items() if k != "type")
        log.info("phone %s: %s", session.client, fields)
    elif kind == "lights_get":
        await session.send(lights_message())
        if camera:
            await session.send({"type": "camera_state", **camera.state()})
        if day_watcher:
            await session.send({"type": "calendar_state", "events": day_watcher.day.calendar_json()})
            await session.send({"type": "priorities_state", "todos": day_watcher.day.todos_json()})
        if weather.now:
            await session.send({"type": "weather_state", **weather.now})
        await session.send({"type": "music_state", **spotify.public()})
        await session.send({"type": "timers", "items": timers.json()})
    elif kind == "timer_cancel":
        timers.cancel(str(msg.get("label", "")))
        await hub.broadcast({"type": "timers", "items": timers.json()})
    elif kind == "music_control":
        # Play/pause, skip, jump to a song in Up next, seek, from the Music page.
        try:
            await spotify.control(str(msg.get("action", "")), index=msg.get("index", 0),
                                  position_ms=msg.get("position_ms", 0), on=msg.get("on"),
                                  level=msg.get("level", 50))
        except SpotifyError as e:
            await session.send({"type": "music_state", **spotify.public(), "error": str(e)})
    elif kind == "music_get":
        if spotify.signed_in:
            await spotify.refresh()
        await session.send({"type": "music_state", **spotify.public()})
    elif kind == "todo_done":
        # Ticked off on the Priorities page (hides it in Astra; Gmail untouched).
        if day_watcher and day_watcher.mark_done(str(msg.get("id", ""))):
            await hub.broadcast({"type": "priorities_state", "todos": day_watcher.day.todos_json()})
    elif kind == "camera_live":
        # The phone asks to open (you agreed to lift privacy mode) or close the live view.
        if camera:
            if msg.get("on"):
                session.watching_live = True
                await camera.start_live()
            else:
                session.watching_live = False
                await camera.stop_live()
    elif kind == "camera_mode":
        if camera and msg.get("mode") in ("home", "away"):
            await camera.set_mode(msg["mode"])
    else:
        await session.send({"type": "error", "error": f"unknown message type: {kind!r}"})


@app.websocket("/ws")
async def websocket(ws: WebSocket) -> None:
    await ws.accept()
    session = Session(ws)
    hub.join(session)
    try:
        while True:
            raw = await ws.receive_text()
            try:
                msg = json.loads(raw)
            except json.JSONDecodeError:
                await session.send({"type": "error", "error": "invalid JSON"})
                continue
            await handle(session, msg)
    except WebSocketDisconnect:
        pass
    finally:
        hub.leave(session)
        if session.watching_live and camera:
            # The phone went away with the live view open: privacy goes back on.
            await camera.stop_live()


def run() -> None:
    import uvicorn

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    uvicorn.run(app, host=config.HOST, port=config.PORT, ws_ping_interval=20, ws_ping_timeout=20,
                ws_max_size=4 * 1024 * 1024)


if __name__ == "__main__":
    run()
