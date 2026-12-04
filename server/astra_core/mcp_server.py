"""Astra's brain as an MCP server, so Claude Code on the Mac shares the same memory.

    POST /mcp      JSON-RPC 2.0 (MCP "streamable HTTP", plain JSON replies)

Connect once on the Mac:
    claude mcp add --transport http --scope user astra http://<laptop>:8000/mcp \\
        --header "Authorization: Bearer <contents of ~/astra-data/mcp-token>"

Tools: search_brain, remember, add_lesson, open_questions, answer_question,
list_vault, read_vault, write_vault.

VORTEX, the owner's work assistant, uses a second key (~/astra-data/vortex-token)
that opens a smaller brain: search finds only the memories and lessons Astra
marked sharable (share.py) and files in 07-Sharable and 02-Projects; it can read
and write only those two folders, and add lessons and facts.
Everything is saved as "sir" (the owner, who uses Claude Code). Only your own
devices (ASTRA_PERSONAL_DEVICES, plus the laptop itself) AND the secret key get
in; the key matters because the building's network also hands out 100.x
addresses. Search runs on the laptop; nothing here calls an outside service.
"""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import secrets

from fastapi import APIRouter, Request, Response
from fastapi.responses import JSONResponse

from . import actions, config, private, selfknow, share, vault

log = logging.getLogger("astra.mcp")

router = APIRouter()
OWNER = "sir"
READS = [OWNER, "household"]
VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
SERVER = {"name": "astra-brain", "version": "1.0"}
INSTRUCTIONS = (
    "This is the owner's second brain (Astra), shared by every agent. Search it before saying you don't know "
    "something about the owner, their home or their projects; then open only the vault files a search points to. "
    "Save only durable facts (two to four sentences, never transcripts) with remember, and corrections about how "
    "the owner wants things done with add_lesson. Project notes live in 02-Projects.")


def _tool(name: str, description: str, properties: dict, required: list[str]) -> dict:
    return {"name": name, "description": description,
            "inputSchema": {"type": "object", "properties": properties, "required": required}}


TOOLS = [
    _tool("search_brain",
          "Search the owner's whole second brain: past Astra conversations, notes, remembered facts, lessons, and "
          "the vault's documents (projects, ideas, Claude Code logs). By topic and/or date.",
          {"query": {"type": "string", "description": "A few words. Empty to list everything in the date range."},
           "from_date": {"type": "string", "description": "Optional, YYYY-MM-DD."},
           "to_date": {"type": "string", "description": "Optional, YYYY-MM-DD (inclusive)."}}, []),
    _tool("remember", "Save one durable fact about the owner, their home, work or projects (2-4 sentences, "
                      "self-contained, with names and dates). Never save transcripts or secrets.",
          {"fact": {"type": "string"}}, ["fact"]),
    _tool("add_lesson", "Save how the owner wants something done, e.g. after they correct you "
                        "('Always run the tests before deploying Astra.'). One clear instruction.",
          {"lesson": {"type": "string"}}, ["lesson"]),
    _tool("open_questions", "Questions Astra couldn't answer about itself, and feature requests it passed on "
                            "(answer questions from the Astra code with answer_question).", {}, []),
    _tool("answer_question", "Answer one of Astra's open questions (by id), in plain words Astra can say aloud; "
                             "for a feature request, say what was built. Astra uses it from then on.",
          {"id": {"type": "integer"}, "answer": {"type": "string"}}, ["id", "answer"]),
    _tool("list_vault", "List a folder of the vault ('' for the top, '02-Projects', ...).",
          {"folder": {"type": "string"}}, []),
    _tool("read_vault", "Read one vault file, e.g. '02-Projects/Astra.md'.",
          {"path": {"type": "string"}}, ["path"]),
    _tool("write_vault", "Write a Markdown file in the vault (only in " + ", ".join(vault.WRITABLE) + "). "
                         "Read a file first before replacing it, so nothing the owner wrote is lost.",
          {"path": {"type": "string"}, "content": {"type": "string"},
           "append": {"type": "boolean", "description": "Add to the end instead of replacing."}},
          ["path", "content"]),
]


VORTEX_TOOLS = [
    _tool("search_brain",
          "Search what Astra shares with VORTEX: the owner's projects, the Sharable folder, and the facts and "
          "lessons Astra decided are fine to share. Private memories never appear here.",
          {"query": {"type": "string", "description": "A few words."}}, ["query"]),
    _tool("remember", "Save one durable fact about the owner's work or projects (2-4 sentences, with names and dates).",
          {"fact": {"type": "string"}}, ["fact"]),
    _tool("add_lesson", "Save how the owner wants work done, after a correction or a mistake. One clear instruction.",
          {"lesson": {"type": "string"}}, ["lesson"]),
    _tool("list_vault", "List 07-Sharable or 02-Projects ('' lists both).", {"folder": {"type": "string"}}, []),
    _tool("read_vault", "Read one file in 07-Sharable or 02-Projects.", {"path": {"type": "string"}}, ["path"]),
    _tool("write_vault", "Write a Markdown file in 07-Sharable or 02-Projects. Read it first before replacing it.",
          {"path": {"type": "string"}, "content": {"type": "string"},
           "append": {"type": "boolean", "description": "Add to the end instead of replacing."}},
          ["path", "content"]),
]


def token(path=None) -> str:
    """The key agents must send; made on first use, readable only by this user."""
    path = path or config.MCP_TOKEN_FILE
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(secrets.token_urlsafe(32))
    return path.read_text().strip()


def scope(request: Request) -> str | None:
    """"full" for the owner's key, "vortex" for VORTEX's key, None for anything else."""
    got = request.headers.get("authorization", "").removeprefix("Bearer ").strip().encode()
    for name, path in (("full", config.MCP_TOKEN_FILE), ("vortex", config.VORTEX_TOKEN_FILE)):
        try:
            want = token(path)
        except OSError:
            continue
        if want and hmac.compare_digest(got, want.encode()):
            return name
    return None


def _refused(request: Request) -> Response | None:
    if (bad := private._refusal(request)) is not None:
        return bad
    if scope(request) is None:
        log.warning("mcp refused: wrong or missing key from %s", request.client.host if request.client else "?")
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    return None


async def call_vortex(name: str, args: dict) -> dict:
    """The smaller brain VORTEX sees: only what Astra shares (see share.py)."""
    brain = private.brain_source()
    if brain is None:
        return _error("Astra's memory isn't ready yet.")
    try:
        if name == "search_brain":
            query = str(args.get("query") or "").strip()
            if not query:
                return _error("Give a query.")
            found = await asyncio.to_thread(brain.search, query, share.VORTEX_OWNERS, 40)
            found = [f for f in found if f["kind"] in ("memory", "lesson")
                     and await asyncio.to_thread(share.is_shared, brain, f["kind"], f["id"])][:12]
            files = [f for f in await asyncio.to_thread(vault.search, query, 12)
                     if share.vortex_may_read(f["file"])][:8]
            return _text({"memory": actions.memory_results(found, 40, who="The owner"), "vault_files": files})
        if name == "remember":
            fact = str(args.get("fact") or "").strip()
            if len(fact.split()) < 3:
                return _error("Say the fact in a full sentence.")
            await asyncio.to_thread(brain.add, OWNER, fact, "vortex")
            return _text("Saved.")
        if name == "add_lesson":
            lesson = str(args.get("lesson") or "").strip()
            if len(lesson.split()) < 3:
                return _error("Say the lesson as one clear instruction.")
            await asyncio.to_thread(brain.add_lesson, OWNER, lesson, "vortex")
            return _text("Lesson saved.")
        if name == "list_vault":
            folder = str(args.get("folder") or "").strip().strip("/")
            if not folder:
                return _text([f + "/" for f in share.VORTEX_FOLDERS])
            if not share.vortex_may_read(folder):
                return _error("That folder is private to Astra.")
            return _text(await asyncio.to_thread(vault.listing, folder))
        if name in ("read_vault", "write_vault"):
            path = str(args.get("path") or "")
            if not share.vortex_may_read(path):
                return _error("That file is private to Astra.")
            if name == "read_vault":
                return _text(await asyncio.to_thread(vault.read, path))
            rel = await asyncio.to_thread(vault.write, path, str(args.get("content") or ""), bool(args.get("append")))
            return _text(f"Wrote {rel}.")
    except vault.VaultError as e:
        return _error(str(e))
    except Exception:
        log.exception("mcp tool %s (vortex) failed", name)
        return _error("That didn't work on Astra's side.")
    return _error(f"No tool called {name}.")


def _text(value) -> dict:
    return {"content": [{"type": "text", "text": value if isinstance(value, str) else json.dumps(value, indent=1)}]}


def _error(message: str) -> dict:
    return {"content": [{"type": "text", "text": message}], "isError": True}


async def call(name: str, args: dict) -> dict:
    brain = private.brain_source()
    if brain is None:
        return _error("Astra's memory isn't ready yet.")
    try:
        if name == "search_brain":
            query = str(args.get("query") or "").strip()
            span = actions.day_range(str(args.get("from_date") or ""), str(args.get("to_date") or ""))
            if span is None:
                return _error("Dates must look like 2026-11-30.")
            start, end = span
            if query:
                found = await asyncio.to_thread(brain.search, query, READS, 12, start, end)
                files = await asyncio.to_thread(vault.search, query)
            elif start or end:
                from datetime import datetime, timedelta
                found = await asyncio.to_thread(brain.between, READS, start or datetime.min.astimezone(),
                                                end or datetime.now().astimezone() + timedelta(minutes=1), 40)
                files = []
            else:
                return _error("Give a query, a date range, or both.")
            return _text({"memory": actions.memory_results(found, 40, who="The owner"), "vault_files": files})
        if name == "remember":
            fact = str(args.get("fact") or "").strip()
            if len(fact.split()) < 3:
                return _error("Say the fact in a full sentence.")
            await asyncio.to_thread(brain.add, OWNER, fact, "claude-code")
            return _text("Saved.")
        if name == "add_lesson":
            lesson = str(args.get("lesson") or "").strip()
            if len(lesson.split()) < 3:
                return _error("Say the lesson as one clear instruction.")
            await asyncio.to_thread(brain.add_lesson, OWNER, lesson, "claude-code")
            return _text("Lesson saved.")
        if name == "open_questions":
            return _text(await asyncio.to_thread(selfknow.open_items))
        if name == "answer_question":
            try:
                item = await asyncio.to_thread(selfknow.answer, int(args.get("id")), str(args.get("answer") or ""))
            except (ValueError, TypeError, LookupError) as e:
                return _error(str(e))
            await asyncio.to_thread(_told, item)
            return _text(f"Answered #{item['id']}.")
        if name == "list_vault":
            return _text(await asyncio.to_thread(vault.listing, str(args.get("folder") or "")))
        if name == "read_vault":
            return _text(await asyncio.to_thread(vault.read, str(args.get("path") or "")))
        if name == "write_vault":
            rel = await asyncio.to_thread(vault.write, str(args.get("path") or ""), str(args.get("content") or ""),
                                          bool(args.get("append")))
            return _text(f"Wrote {rel}.")
    except vault.VaultError as e:
        return _error(str(e))
    except Exception:
        log.exception("mcp tool %s failed", name)
        return _error("That didn't work on Astra's side.")
    return _error(f"No tool called {name}.")


def _told(item: dict) -> None:
    """A pop-up that Claude answered (just that: the question stays private)."""
    from . import watchdog
    watchdog._notify(f"Claude answered your {item['kind']} #{item['id']} to Astra. Ask Astra again any time.")


async def _answer(msg: dict, who: str = "full") -> dict | None:
    """One JSON-RPC message -> its reply (None for notifications)."""
    method, mid, params = msg.get("method"), msg.get("id"), msg.get("params") or {}
    if mid is None:
        return None
    if method == "initialize":
        asked = params.get("protocolVersion")
        result = {"protocolVersion": asked if asked in VERSIONS else VERSIONS[0],
                  "capabilities": {"tools": {"listChanged": False}},
                  "serverInfo": SERVER, "instructions": INSTRUCTIONS}
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": TOOLS if who == "full" else VORTEX_TOOLS}
    elif method == "tools/call":
        tool = call if who == "full" else call_vortex
        result = await tool(str(params.get("name", "")), params.get("arguments") or {})
    else:
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"Unknown method {method}"}}
    return {"jsonrpc": "2.0", "id": mid, "result": result}


@router.post("/mcp")
async def mcp(request: Request) -> Response:
    if (bad := _refused(request)) is not None:
        return bad
    try:
        body = await request.json()
    except ValueError:
        return JSONResponse({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Bad JSON"}},
                            status_code=400)
    batch = body if isinstance(body, list) else [body]
    who = scope(request) or "vortex"
    replies = [r for r in [await _answer(m, who) for m in batch if isinstance(m, dict)] if r is not None]
    if not replies:
        return Response(status_code=202)
    return JSONResponse(replies if isinstance(body, list) else replies[0])


@router.get("/mcp")
async def mcp_stream(request: Request) -> Response:
    # No server-to-client stream: everything is a plain request and reply.
    if (bad := _refused(request)) is not None:
        return bad
    return Response(status_code=405, headers={"Allow": "POST"})


@router.delete("/mcp")
async def mcp_end(request: Request) -> Response:
    if (bad := _refused(request)) is not None:
        return bad
    return Response(status_code=200)
