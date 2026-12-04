"""The second brain's vault: plain Markdown files, one folder on the shared drive.

    ~/AstraDrive/Astra Brain/           (config.VAULT_DIR; the Mac opens it in Obsidian)
      Home.md                           start page
      00-Inbox/                         quick drops, Brain-Alerts.md from the watchdog
      01-About-Me/                      who you are (filled from AI-app exports later)
      02-Projects/                      one note per project + 00-Project-Index.md
      03-Ideas/                         ideas worth keeping
      04-Claude-Code/                   daily logs of Claude Code sessions (from the Mac at 04:00)
      05-Astra/                         written by Astra: conversations, memories, notes, lessons
      06-System/                        how the brain works
      07-Sharable/                      what VORTEX (the work assistant) may read: Astra's Shared-Memory.md
                                        plus any file put here (see share.py)

The vault holds documents; brain.db holds the quick facts. Agents search first
and open only the files a search points to. Writing from outside (Claude Code)
is allowed only in the folders listed in WRITABLE, never in 05-Astra, and
nothing here ever deletes a file.
"""

from __future__ import annotations

import logging
import re
import shutil
from pathlib import Path

from . import config

log = logging.getLogger("astra.vault")

INBOX, ABOUT, PROJECTS, IDEAS, CLAUDE, ASTRA, SYSTEM, SHARABLE = (
    "00-Inbox", "01-About-Me", "02-Projects", "03-Ideas", "04-Claude-Code", "05-Astra", "06-System", "07-Sharable")
FOLDERS = (INBOX, ABOUT, PROJECTS, IDEAS, CLAUDE, ASTRA, SYSTEM, SHARABLE)
WRITABLE = (INBOX, ABOUT, PROJECTS, IDEAS, CLAUDE, SHARABLE)
MAX_READ = 40_000
MAX_WRITE = 2_000_000

STARTERS = {
    "Home.md": """# Astra Brain

Everything Astra and Claude Code know, in one place. Search Astra first; the files hold the full story.

- [[00-Inbox]]: drop anything here; sort it later
- [[02-Projects/00-Project-Index|Projects]]: everything you've built
- [[03-Ideas]]: ideas worth keeping
- [[07-Sharable/Shared-Memory|Sharable]]: what VORTEX may see (Astra decides; projects are shared too)
- [[04-Claude-Code]]: what we did in Claude Code, day by day
- [[05-Astra/Lessons|Lessons]]: how you want Astra to do things (learned from your corrections)
- [[05-Astra/Memories/Sir|What Astra remembers]], [[05-Astra/Notes|Notes]], [[05-Astra/Reminders|Reminders]]
- [[06-System/System-Map|How this brain works]]
""",
    f"{SYSTEM}/System-Map.md": """# System map

- **The node:** the Linux laptop (automation-server). Astra runs there and keeps this vault on its
  shared drive (Samba share "Astra", folder "Astra Brain"), backed up every night at 04:00 (newest 14).
- **Quick facts:** brain.db on the laptop (memories, notes, conversations, lessons), searched by
  meaning on the laptop itself.
- **Documents:** this vault. Projects, ideas, daily Claude Code logs.
- **Agents:** Astra (voice, iPhone) and Claude Code on the Mac (through Astra's memory connection at
  /mcp over Tailscale). Both read and write the same brain. There is no second copy.
- **Rules:** facts go to the brain, documents to the vault; never whole transcripts in the brain;
  code stays in its own project folder, never in the vault.
- **Written by Astra only:** 05-Astra (rebuilt from brain.db; edits there are overwritten).
""",
    f"{PROJECTS}/00-Project-Index.md": """# Projects

One line per project. Each project has its own note in this folder.

""",
    f"{PROJECTS}/Project-Note-Template.md": """---
path:
repo:
status: active
---
# Project name

## What it is

## State
- Done:
- Next:

## How to run

## Decisions

## Gotchas
""",
    f"{INBOX}/README.md": "# Inbox\n\nDrop anything here: links, thoughts, screenshots. Sort into Projects or Ideas later.\n",
    f"{IDEAS}/README.md": "# Ideas\n\nOne note per idea, or one long list. Astra and Claude Code can add here too.\n",
    f"{ABOUT}/README.md": "# About me\n\nWho you are, how you work, how you like agents to behave. Filled in from your AI-app exports later.\n",
}


def root() -> Path:
    return config.VAULT_DIR


def astra_dir() -> Path:
    return root() / ASTRA


def ensure(base: Path | None = None) -> None:
    """Creates the folders and starter files that are missing (never overwrites)."""
    base = base or root()
    for folder in FOLDERS:
        (base / folder).mkdir(parents=True, exist_ok=True)
    for rel, text in STARTERS.items():
        path = base / rel
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")


def move_old_vault(old: Path, base: Path | None = None) -> bool:
    """One time: Astra's earlier vault (~/astra-data/vault) moves into 05-Astra, and
    the read-only copy the watchdog used to make on the shared drive is cleared away.
    The old folder is kept, renamed, in case anything needs comparing."""
    base = base or root()
    if not old.is_dir() or (old.parent / (old.name + ".moved")).exists():
        return False
    ensure(base)
    target = base / ASTRA
    for item in old.iterdir():
        dest = (base / INBOX / item.name) if item.name == INBOX else (target / item.name)
        if item.name == INBOX:
            for f in item.iterdir():
                if f.is_file() and not (base / INBOX / f.name).exists():
                    shutil.copy2(f, base / INBOX / f.name)
            continue
        if item.is_dir():
            shutil.copytree(item, dest, dirs_exist_ok=True)
        elif item.is_file():
            shutil.copy2(item, dest)
    # The old read-only copy (same names, at the top level) is now stale.
    for name in ("Conversations", "Memories", "Notes.md", "Reminders.md", "READ-ME.md"):
        stale = base / name
        if stale.is_dir():
            shutil.rmtree(stale)
        elif stale.is_file():
            stale.unlink()
    old.rename(old.parent / (old.name + ".moved"))
    log.info("vault moved to %s", base)
    return True


class VaultError(Exception):
    pass


def resolve(rel: str, base: Path | None = None) -> Path:
    """A path inside the vault; anything trying to step outside it is refused."""
    base = (base or root()).resolve()
    rel = str(rel or "").strip().lstrip("/").replace("\\", "/")
    if any(part in ("..", "") or part.startswith(".") for part in rel.split("/")) and rel:
        raise VaultError("That path isn't allowed.")
    path = (base / rel).resolve()
    if path != base and base not in path.parents:
        raise VaultError("That path is outside the vault.")
    return path


def listing(rel: str = "", base: Path | None = None) -> list[str]:
    path = resolve(rel, base)
    if not path.is_dir():
        raise VaultError(f"No folder called {rel}.")
    out = []
    for item in sorted(path.iterdir(), key=lambda p: (p.is_file(), p.name.lower())):
        if item.name.startswith("."):
            continue
        out.append(item.name + ("/" if item.is_dir() else ""))
    return out


def read(rel: str, base: Path | None = None) -> str:
    path = resolve(rel, base)
    if not path.is_file():
        raise VaultError(f"No file called {rel}.")
    text = path.read_text(encoding="utf-8", errors="replace")
    return text if len(text) <= MAX_READ else text[:MAX_READ] + f"\n\n[... cut at {MAX_READ} characters]"


def write(rel: str, content: str, append: bool = False, base: Path | None = None) -> str:
    """Writes a Markdown file in one of the WRITABLE folders. Never deletes anything."""
    rel = str(rel or "").strip().lstrip("/")
    top = rel.split("/", 1)[0]
    if top not in WRITABLE:
        raise VaultError(f"Agents may write only in: {', '.join(WRITABLE)}.")
    if not rel.endswith(".md"):
        raise VaultError("Only Markdown (.md) files.")
    if len(content) > MAX_WRITE:
        raise VaultError("That's too long for one file.")
    path = resolve(rel, base)
    path.parent.mkdir(parents=True, exist_ok=True)
    if append and path.exists():
        with open(path, "a", encoding="utf-8") as f:
            f.write(content if content.startswith("\n") else "\n" + content)
    else:
        part = path.with_name(path.name + ".part")
        part.write_text(content, encoding="utf-8")
        part.replace(path)
    return rel


def search(query: str, limit: int = 8, base: Path | None = None, skip: tuple[str, ...] = (ASTRA,)) -> list[dict]:
    """Vault files whose name or text contains the query's words, best first.
    05-Astra is skipped by default: the same things are searched by meaning in brain.db."""
    base = base or root()
    words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 2]
    if not words or not base.is_dir():
        return []
    hits = []
    for path in base.rglob("*.md"):
        rel = path.relative_to(base)
        if rel.parts[0] in skip or any(p.startswith(".") for p in rel.parts):
            continue
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        low, name = text.lower(), str(rel).lower()
        score = sum(2 * (w in name) + min(low.count(w), 5) for w in words)
        covered = sum((w in low or w in name) for w in words) / len(words)
        if covered >= 0.5:
            first = min((low.find(w) for w in words if w in low), default=0)
            snippet = " ".join(text[max(0, first - 120): first + 240].split())
            hits.append((covered, score, {"file": str(rel), "snippet": snippet}))
    hits.sort(key=lambda h: (h[0], h[1]), reverse=True)
    return [h[2] for h in hits[:limit]]


def claude_days(start, end, max_days: int = 7, base: Path | None = None) -> list[str]:
    """What was worked on in Claude Code from start to end (local datetimes, end
    exclusive), from the daily logs' headings: one short line per session."""
    from datetime import date, timedelta
    base = base or root()
    first = start.date() if start else date.today() - timedelta(days=max_days - 1)
    last = (end - timedelta(seconds=1)).date() if end else date.today()
    first = max(first, last - timedelta(days=max_days - 1))
    lines = []
    day = first
    while day <= last:
        path = base / CLAUDE / f"{day:%Y}" / f"{day:%Y-%m}" / f"{day.isoformat()}.md"
        project = ""
        if path.is_file():
            for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
                if line.startswith("## "):
                    project = line[3:].strip().strip("[]`")
                elif line.startswith("### "):
                    lines.append(f"{day.isoformat()} Claude Code, {project}: {line[4:].strip()}")
        day += timedelta(days=1)
    return lines
