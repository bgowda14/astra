"""What Astra shares with VORTEX, and what stays private.

The owner's work agent, VORTEX, may see the owner's projects and a Sharable folder in
the vault, never the rest of the brain. Astra decides, one memory and one lesson at a
time, whether it is fine to share:

- sharable: work, projects, tools, coding and tech preferences, how the owner wants
  work done, general likes that a work assistant would need
- private (the default when unsure): health, money, family and relationships, the
  partner, where anyone is or will be, the home and its devices, the camera, feelings,
  schedules, anything about other people, and anything secret

Decisions are kept in brain.db (table `sharing`), so each item is judged once. Every
few minutes the new ones are judged (Gemini when it is available, word rules when it
isn't) and `07-Sharable/Shared-Memory.md` is rewritten from the sharable ones. Files
the owner or Claude Code puts in 07-Sharable themselves are shared as they are.
"""

from __future__ import annotations

import asyncio
import logging
import re

from . import vault

log = logging.getLogger("astra.share")

SHARABLE = vault.SHARABLE
# What VORTEX may read in the vault: the Sharable folder and every project.
VORTEX_FOLDERS = (SHARABLE, vault.PROJECTS)
VORTEX_OWNERS = ["sir", "household"]
BATCH = 12   # small enough that the answer fits in one short AI reply

SCHEMA = """
CREATE TABLE IF NOT EXISTS sharing (
    kind TEXT NOT NULL, ref INTEGER NOT NULL, sharable INTEGER NOT NULL, judge TEXT NOT NULL,
    PRIMARY KEY (kind, ref));
"""

_PROMPT = """You guard the privacy of {owner}'s second brain. {owner}'s work assistant (an AI that builds software and runs errands on his computers) may see some of these items. Decide for each one whether it is fine to share with that work assistant.

Share (true): his projects, code, apps, tools, computers and how they are set up, how he wants work done, coding and design preferences, study and career, general tastes a work assistant needs (favourite colours for a design, music he likes to work to).

Keep private (false): health, body, medicine; money, bank, salary, purchases; his partner, family, friends and any other person's details; relationships and feelings; where anyone lives, is, or will be; daily schedule, trips, appointments; the home, its rooms, lights, camera and security; passwords, codes, IDs, numbers of any kind; anything embarrassing or that he would not want a coworker to read. When unsure, keep it private.

Items (id: text):
{items}

Answer for every id."""

_SCHEMA = {
    "type": "object",
    "properties": {"items": {"type": "array", "items": {
        "type": "object",
        "properties": {"id": {"type": "integer"}, "share": {"type": "boolean"}},
        "required": ["id", "share"],
    }}},
    "required": ["items"],
}

_PRIVATE_WORDS = re.compile(
    r"\b(health|doctor|hospital appointment|medic\w*|pill|sick|ill|blood|weight|money|bank|salary|paid|pay|price|"
    r"bought|buy|card|loan|rent|partner|wife|husband|girlfriend|boyfriend|ma'am|mom|mum|mother|dad|father|"
    r"sister|brother|family|friend|love|feel\w*|sad|angry|address|lives|home|house|room|bedroom|lights?|camera|"
    r"tapo|alarm|password|pin|passcode|visa|passport|immigration|phone number|birthday|trip|travel\w*|flight|"
    r"appointment|tomorrow|tonight|morning|evening|schedule|calendar|sleep\w*|wake|lease\w*|car|tesla|vehicle|"
    r"drives?)\b", re.I)
_WORK_WORDS = re.compile(
    r"\b(project|app|code|coding|swift|python|typescript|repo|github|git|build|deploy|server|api|vortex|astra|"
    r"claude|codex|chatgpt|gemini|xcode|simulator|design|ui|font|website|backend|frontend|test\w*|cli|docker|"
    r"linux|mac|macbook|laptop|tailscale|syncthing|telegram|workflow|prefers|wants .* done|from now on)\b", re.I)


def rule(text: str) -> bool:
    """Word rules, for when Astra's AI can't be asked: share only clear work items with nothing private in them."""
    return bool(_WORK_WORDS.search(text)) and not _PRIVATE_WORDS.search(text)


def ensure_table(brain) -> None:
    with brain._lock:
        brain.db.executescript(SCHEMA)
        brain.db.commit()


def pending(brain, limit: int = BATCH) -> list[tuple[str, int, str]]:
    """Active memories and lessons of the owner (and the household) that haven't been judged yet."""
    ensure_table(brain)
    marks = ",".join("?" * len(VORTEX_OWNERS))
    out = []
    with brain._lock:
        for kind, table in (("lesson", "lessons"), ("memory", "memories")):
            rows = brain.db.execute(
                f"SELECT id, text FROM {table} t WHERE active=1 AND owner IN ({marks}) AND NOT EXISTS "
                f"(SELECT 1 FROM sharing s WHERE s.kind=? AND s.ref=t.id) ORDER BY id DESC LIMIT ?",
                (*VORTEX_OWNERS, kind, limit))
            out += [(kind, r["id"], r["text"]) for r in rows]
    return out[:limit]


def record(brain, kind: str, ref: int, sharable: bool, judge: str) -> None:
    with brain._lock:
        brain.db.execute("INSERT OR REPLACE INTO sharing (kind, ref, sharable, judge) VALUES (?,?,?,?)",
                         (kind, ref, int(sharable), judge))
        brain.db.commit()


def is_shared(brain, kind: str, ref: int) -> bool:
    ensure_table(brain)
    table = "lessons" if kind == "lesson" else "memories"
    with brain._lock:
        row = brain.db.execute(f"SELECT s.sharable, t.text FROM sharing s JOIN {table} t ON t.id=s.ref "
                               "WHERE s.kind=? AND s.ref=?", (kind, ref)).fetchone()
    # The private-word check runs again on every read, so a newly added word also hides older items.
    return bool(row and row["sharable"] and not _PRIVATE_WORDS.search(row["text"]))


async def judge(brain, agent=None, owner_name: str = "the owner") -> int:
    """Judges the items waiting. Returns how many were judged."""
    items = await asyncio.to_thread(pending, brain)
    if not items:
        return 0
    answers: dict[int, bool] = {}
    if agent is not None:
        from .extract import _ask_json
        listing = "\n".join(f"{i}: {text}" for i, (_, _, text) in enumerate(items))
        data = await _ask_json(agent, _PROMPT.format(owner=owner_name, items=listing), _SCHEMA)
        for a in (data or {}).get("items", []):
            if isinstance(a.get("id"), int) and isinstance(a.get("share"), bool):
                answers[a["id"]] = a["share"]
    for i, (kind, ref, text) in enumerate(items):
        if i in answers:
            # The AI may share only what has nothing obviously private in it.
            shared = answers[i] and not _PRIVATE_WORDS.search(text)
            await asyncio.to_thread(record, brain, kind, ref, shared, "ai")
        else:
            await asyncio.to_thread(record, brain, kind, ref, rule(text), "rules")
    log.info("sharing: judged %d item(s)", len(items))
    return len(items)


def shared_items(brain, kind: str) -> list:
    """The sharable memories or lessons, oldest first."""
    ensure_table(brain)
    table = "lessons" if kind == "lesson" else "memories"
    marks = ",".join("?" * len(VORTEX_OWNERS))
    with brain._lock:
        return list(r for r in brain.db.execute(
            f"SELECT t.* FROM {table} t JOIN sharing s ON s.kind=? AND s.ref=t.id AND s.sharable=1 "
            f"WHERE t.active=1 AND t.owner IN ({marks}) ORDER BY t.id", (kind, *VORTEX_OWNERS))
            if not _PRIVATE_WORDS.search(r["text"]))


def publish(brain, base=None) -> None:
    """Rewrites 07-Sharable/Shared-Memory.md from what Astra decided to share."""
    try:
        lessons = shared_items(brain, "lesson")
        facts = shared_items(brain, "memory")
        lines = ["# Shared memory\n\nWhat Astra decided VORTEX (the work assistant) may know. Written by Astra; "
                 "edits here are overwritten. To share a document, put your own file in this folder.\n",
                 "\n## How the owner wants work done\n\n"]
        lines += [f"- {r['text']} _({r['created'][:10]})_\n" for r in lessons] or ["- (nothing yet)\n"]
        lines.append("\n## Facts\n\n")
        lines += [f"- {r['text']} _({r['created'][:10]})_\n" for r in facts] or ["- (nothing yet)\n"]
        path = vault.resolve(f"{SHARABLE}/Shared-Memory.md", base)
        path.parent.mkdir(parents=True, exist_ok=True)
        part = path.with_name(path.name + ".part")
        part.write_text("".join(lines), encoding="utf-8")
        part.replace(path)
    except (OSError, vault.VaultError) as e:
        log.warning("shared memory write failed: %s", e)


def vortex_may_read(rel: str) -> bool:
    top = str(rel or "").strip().lstrip("/").split("/", 1)[0]
    return top in VORTEX_FOLDERS


async def run(brain_source, agent_source, owner_name: str, every: float = 300) -> None:
    """Background loop: judge new items, then refresh the shared file when anything changed."""
    first = True
    while True:
        try:
            brain = brain_source()
            if brain is not None:
                judged = 0
                while (n := await judge(brain, agent_source(), owner_name)) > 0:
                    judged += n
                    await asyncio.sleep(5)   # a big first backlog shouldn't eat the free AI limit at once
                if judged or first:
                    await asyncio.to_thread(publish, brain)
                first = False
        except Exception:
            log.exception("sharing round failed")
        await asyncio.sleep(every)
