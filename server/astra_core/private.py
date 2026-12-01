"""Private notes and search, for your own devices only.

    GET    /me/notes          the latest notes
    POST   /me/notes          {"text", "id", "at"}: save one
    DELETE /me/notes/<n>      remove one for good
    POST   /me/search         {"query"}: notes, memories and past conversations

Nothing here calls an AI company or any other outside service: notes are saved
in brain.db on this laptop and searched with the small local meaning model.
Only the devices listed in ASTRA_PERSONAL_DEVICES (their Tailscale addresses)
may use these, so the home display and other people's phones can't read them.
"""

import asyncio
import ipaddress
import logging
from datetime import datetime, timedelta

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse

from . import config
from .memory import now, parse_when

log = logging.getLogger("astra.private")

router = APIRouter(prefix="/me")
# Set by main.py at startup (see brainmap.py for why this isn't an import).
brain_source = lambda: None  # noqa: E731

OWNER = "sir"
READS = [OWNER, "household"]
MAX_CHARS = 4000


def _fail(status: int, error: str) -> JSONResponse:
    return JSONResponse({"ok": False, "error": error}, status_code=status)


def _known_name(host_header: str) -> bool:
    """True for this server's own kinds of address. A web page that points its
    own domain at the laptop (DNS rebinding) arrives with a different name."""
    host = host_header.rsplit(":", 1)[0] if not host_header.endswith("]") else host_header
    host = host.strip("[]").lower()
    if host in ("localhost", "testserver") or host.endswith(".ts.net"):
        return True
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        return False


def _refusal(request: Request, needs_json: bool = False) -> JSONResponse | None:
    caller = request.client.host if request.client else ""
    if caller not in {"127.0.0.1", "::1"} | config.PERSONAL_DEVICES:
        log.warning("private notes refused to %s", caller)
        return _fail(403, "Private notes only open on your own devices.")
    if not _known_name(request.headers.get("host", "")):
        return _fail(403, "Private notes only open on your own devices.")
    # A JSON body can't be sent here by some other web page without permission.
    if needs_json and not request.headers.get("content-type", "").startswith("application/json"):
        return _fail(415, "Send JSON.")
    if brain_source() is None:
        return _fail(503, "Astra's memory isn't ready yet.")
    return None


async def _body(request: Request) -> dict:
    try:
        body = await request.json()
    except ValueError:
        return {}
    return body if isinstance(body, dict) else {}


def _written_at(value) -> datetime | None:
    """When the phone says the note was made (it may have waited to be sent)."""
    at = parse_when(value) if isinstance(value, str) else None
    return at.astimezone() if at and at <= now() + timedelta(minutes=5) else None


@router.get("/notes")
async def notes(request: Request) -> JSONResponse:
    if no := _refusal(request):
        return no
    found = await asyncio.to_thread(brain_source().recent_notes, READS)
    return JSONResponse({"ok": True, "notes": found}, headers={"Cache-Control": "no-store"})


@router.post("/notes")
async def add_note(request: Request) -> JSONResponse:
    if no := _refusal(request, needs_json=True):
        return no
    body = await _body(request)
    text = str(body.get("text") or "").strip()
    if not text or len(text) > MAX_CHARS:
        return _fail(400, f"A note needs between 1 and {MAX_CHARS} characters.")
    brain = brain_source()
    client_id = str(body.get("id") or "")[:64] or None
    note_id = await asyncio.to_thread(brain.add_note, OWNER, text, client_id, _written_at(body.get("at")))
    log.info("private note %d saved", note_id)   # never its words
    return JSONResponse({"ok": True, "note": await asyncio.to_thread(brain.note, note_id)})


@router.delete("/notes/{note_id}")
async def delete_note(note_id: int, request: Request) -> JSONResponse:
    if no := _refusal(request):
        return no
    if not await asyncio.to_thread(brain_source().delete_note, note_id, READS):
        return _fail(404, "That note is already gone.")
    return JSONResponse({"ok": True})


@router.post("/search")
async def search(request: Request) -> JSONResponse:
    if no := _refusal(request, needs_json=True):
        return no
    query = str((await _body(request)).get("query") or "")[:500]
    found = await asyncio.to_thread(brain_source().search, query, READS)
    return JSONResponse({"ok": True, "results": found}, headers={"Cache-Control": "no-store"})
