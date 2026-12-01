#!/usr/bin/env python3
"""Keeps the second brain up to date from this Mac, every night at 04:00 (launchd).

1. Claude Code, day by day: what you asked and what Claude answered in each
   session, grouped by project, into 04-Claude-Code/YYYY/YYYY-MM/YYYY-MM-DD.md.
   Tool output and file contents are left out, and anything that looks like a
   key, token or password is blanked.
2. Claude's own notes (its memory files) into 04-Claude-Code/Memory/.
3. Projects: every code project on this Mac gets a note in 02-Projects with a
   block of facts kept up to date (folder, GitHub, dates, what it's made of,
   recent Claude Code days). What you or Claude write in the note is never
   touched; only the block between the astra:auto markers is.
4. Astra's questions about itself: if any are open, Claude Code answers them
   from the code (claude -p, read-only tools plus answer_question).

Everything goes to Astra's memory connection on the laptop (/mcp, over
Tailscale) with the key in ~/.astra/brain-token. Standard library only, so it
runs on the Mac's own Python 3.9.

    python3 mac/brain_sync.py             # since the last run (first run: everything)
    python3 mac/brain_sync.py --dry-run   # show what would be written
"""

from __future__ import annotations

import collections
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path

HOME = Path.home()
CLAUDE = HOME / ".claude" / "projects"
STATE_DIR = HOME / ".astra"
TOKEN_FILE = STATE_DIR / "brain-token"
STATE_FILE = STATE_DIR / "brain-sync.json"
URL_FILE = STATE_DIR / "brain-url"      # e.g. http://<laptop's Tailscale address>:8000/mcp (install.sh)
URL = os.environ.get("ASTRA_BRAIN_URL") or (URL_FILE.read_text().strip() if URL_FILE.exists() else "")

# Where projects are looked for, and what isn't one.
SKIP_DIRS = {"Library", ".Trash", "node_modules", "Downloads", ".codex", ".cache", ".npm", ".claude",
             "Applications", "Music", "Movies", "Pictures", ".venv", "venv", ".git"}
SKIP_PATH = re.compile(r"/(old_[^/]*|test|tmp|\.tmp)(/|$)", re.I)
PLAIN_PARENTS = {"git", "Documents", "Projects", "projects", "code", "Code", "src", "dev", "Developer"}
MAX_PROMPT, MAX_ANSWER = 1500, 2500
AUTO_START = "<!-- astra:auto (kept up to date every night at 04:00; write above or below, not inside) -->"
AUTO_END = "<!-- /astra:auto -->"
SECRETS = [
    re.compile(r"sk-[A-Za-z0-9_-]{16,}"), re.compile(r"AIza[0-9A-Za-z_-]{30,}"),
    re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}"), re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"xox[abpr]-[A-Za-z0-9-]{10,}"), re.compile(r"Bearer\s+[A-Za-z0-9._~+/=-]{16,}"),
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S),
    re.compile(r"(?i)\b(api[_-]?key|secret|token|password|passwd|app[_-]?password)\b(\s*[:=]\s*)\S+"),
]
NOISE = re.compile(r"<(system-reminder|command-[a-z-]+|local-command-[a-z-]+)>.*?</\1>", re.S)


def redact(text: str) -> str:
    for pattern in SECRETS:
        text = pattern.sub(lambda m: (m.group(1) + m.group(2) + "[hidden]") if m.re.groups >= 2 else "[hidden]",
                           text)
    return text


def clip(text: str, limit: int) -> str:
    text = text.strip()
    return text if len(text) <= limit else text[:limit].rstrip() + " …"


# --------------------------------------------------------------------------- talking to Astra

class Brain:
    def __init__(self, dry: bool = False) -> None:
        self.dry = dry
        self.key = TOKEN_FILE.read_text().strip() if TOKEN_FILE.exists() else ""
        self.n = 0

    def call(self, tool: str, **args) -> str:
        if self.dry and tool == "write_vault":
            print(f"  would write {args['path']} ({len(args['content'])} chars)")
            return ""
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": "tools/call",
                           "params": {"name": tool, "arguments": args}}).encode()
        req = urllib.request.Request(URL, data=body, method="POST", headers={
            "Content-Type": "application/json", "Authorization": f"Bearer {self.key}"})
        with urllib.request.urlopen(req, timeout=60) as r:
            result = json.loads(r.read())["result"]
        text = result["content"][0]["text"]
        if result.get("isError"):
            raise LookupError(text)
        return text

    def read(self, path: str) -> str | None:
        try:
            return self.call("read_vault", path=path)
        except LookupError:
            return None

    def write(self, path: str, content: str) -> None:
        self.call("write_vault", path=path, content=content)


# --------------------------------------------------------------------------- projects

GENERATED = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


def name_for(path: Path) -> str:
    parent = path.parent
    base = path.name.strip()
    if GENERATED.search(base):          # "Turbo/bgowda-0a19fc14-…": the folder above names it
        return parent.name.strip()
    if parent == HOME or parent.name in PLAIN_PARENTS:
        return base
    return f"{parent.name.strip()} - {base}"


def note_name(name: str) -> str:
    return re.sub(r"[\\/:*?\"<>|#^\[\]]", "-", name).strip(" .-") or "Project"


def git(path: Path, *args: str) -> str:
    try:
        return subprocess.run(["/usr/bin/git", "-C", str(path), *args], capture_output=True, text=True,
                              timeout=20).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def find_projects(cwds: set[str]) -> dict[str, Path]:
    """{project name: folder}: git repos up to 4 levels under home, plus folders
    Claude Code has worked in. Copies with the same name: the latest one wins."""
    found: list[Path] = []
    for root, dirs, _files in os.walk(HOME):
        here = Path(root)
        depth = len(here.relative_to(HOME).parts)
        if ".git" in dirs and here != HOME:
            found.append(here)
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS and not d.startswith(".") and depth < 4]
    for cwd in cwds:
        p = Path(cwd)
        if p.is_dir() and p != HOME and HOME in p.parents and "Library" not in p.parts:
            found.append(p)
    best: dict[str, Path] = {}
    by_remote: dict[str, str] = {}
    for p in sorted(set(found), key=_last_change, reverse=True):
        if SKIP_PATH.search(str(p)) or any(part in SKIP_DIRS for part in p.relative_to(HOME).parts):
            continue
        # A folder inside an already-found project belongs to that project.
        if any(q != p and q in p.parents for q in found if not SKIP_PATH.search(str(q))):
            continue
        name = note_name(name_for(p))
        remote = git(p, "remote", "get-url", "origin")
        if name in best or (remote and remote in by_remote):
            continue          # an older copy of a project already found (newest first)
        best[name] = p
        if remote:
            by_remote[remote] = name
    return best


def _last_change(p: Path) -> float:
    stamp = git(p, "log", "-1", "--format=%ct")
    try:
        return float(stamp) if stamp else p.stat().st_mtime
    except OSError:
        return 0.0


def readme_summary(p: Path) -> str:
    for name in ("README.md", "readme.md", "README.MD", "Readme.md", "README.txt", "README", "description.md"):
        f = p / name
        if f.is_file():
            try:
                text = f.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            paras = [x.strip() for x in re.split(r"\n\s*\n", text) if x.strip()]
            for para in paras:
                if para.startswith(("#", "!", "<", "[!", "```", "|", "---")):
                    continue
                return clip(" ".join(para.split()), 500)
    return ""


EXT = {".py": "Python", ".swift": "Swift", ".js": "JavaScript", ".ts": "TypeScript", ".tsx": "TypeScript",
       ".jsx": "JavaScript", ".java": "Java", ".kt": "Kotlin", ".go": "Go", ".rs": "Rust", ".c": "C",
       ".cpp": "C++", ".h": "C/C++", ".cs": "C#", ".rb": "Ruby", ".php": "PHP", ".html": "HTML", ".css": "CSS",
       ".scss": "CSS", ".sh": "Shell", ".ipynb": "Notebooks", ".dart": "Dart", ".vue": "Vue", ".svelte": "Svelte",
       ".sql": "SQL", ".m": "Objective-C"}


def facts(p: Path) -> dict:
    files = git(p, "ls-files").splitlines()
    if not files:
        files = [str(f.relative_to(p)) for f in p.rglob("*") if f.is_file()
                 and not any(part in SKIP_DIRS or part.startswith(".") for part in f.relative_to(p).parts)][:5000]
    langs = collections.Counter(EXT[Path(f).suffix.lower()] for f in files if Path(f).suffix.lower() in EXT)
    total = sum(langs.values()) or 1
    remote = re.sub(r"//[^@/]+@", "//", git(p, "remote", "get-url", "origin"))
    first = git(p, "log", "--reverse", "--format=%cs", "--max-parents=0").splitlines()
    last = git(p, "log", "-1", "--format=%cs|%s")
    try:
        top = sorted(x.name + ("/" if x.is_dir() else "") for x in p.iterdir() if not x.name.startswith("."))
    except OSError:
        top = []
    return {"remote": remote, "first": first[0] if first else "", "last": last, "files": len(files),
            "langs": ", ".join(f"{k} {round(100 * v / total)}%" for k, v in langs.most_common(4)), "top": top[:25]}


def auto_block(p: Path, f: dict, days: list[str]) -> str:
    rows = [AUTO_START, f"- **Folder:** `~/{p.relative_to(HOME)}`"]
    if f["remote"]:
        rows.append(f"- **Repository:** {f['remote']}")
    if f["first"] or f["last"]:
        last_date, _, last_msg = f["last"].partition("|")
        rows.append(f"- **Started:** {f['first'] or '?'} · **Last commit:** {last_date or '?'}"
                    + (f" ({clip(last_msg, 80)})" if last_msg else ""))
    if f["langs"]:
        rows.append(f"- **Made of:** {f['langs']} ({f['files']} files)")
    if f["top"]:
        rows.append("- **Top level:** " + ", ".join(f"`{t}`" for t in f["top"]))
    if days:
        links = ", ".join(f"[[04-Claude-Code/{d[:4]}/{d[:7]}/{d}|{d}]]" for d in days[-8:][::-1])
        rows.append(f"- **Claude Code days:** {links}")
    rows.append(AUTO_END)
    return "\n".join(rows)


def project_note(name: str, p: Path, block: str, existing: str | None) -> str:
    if existing and AUTO_START in existing and AUTO_END in existing:
        head, rest = existing.split(AUTO_START, 1)
        return head + block + rest.split(AUTO_END, 1)[1]
    if existing:   # written by hand without a block: add it under the title
        lines = existing.split("\n", 1)
        return lines[0] + "\n\n" + block + "\n" + (lines[1] if len(lines) > 1 else "")
    about = readme_summary(p) or "(Say what this is in a sentence or two.)"
    return (f"---\npath: ~/{p.relative_to(HOME)}\nstatus: \n---\n# {name}\n\n{block}\n\n## What it is\n{about}\n\n"
            "## State\n- Done:\n- Next:\n\n## How to run\n\n## Decisions\n\n## Gotchas\n")


def index_note(existing: str | None, entries: list[tuple[str, str, str]]) -> str:
    lines = [f"- [[{n}]]: {clip(about, 140)}" + (f" · last active {when}" if when else "")
             for n, about, when in sorted(entries, key=lambda e: e[2] or "", reverse=True)]
    block = "\n".join([AUTO_START, *lines, AUTO_END])
    if existing and AUTO_START in existing and AUTO_END in existing:
        head, rest = existing.split(AUTO_START, 1)
        return head + block + rest.split(AUTO_END, 1)[1]
    return (existing or "# Projects\n").rstrip() + "\n\n" + block + "\n"


def what_it_is(note: str) -> str:
    m = re.search(r"## What it is\n(.+?)(\n## |\Z)", note, re.S)
    text = " ".join(m.group(1).split()) if m else ""
    return "" if text.startswith("(Say what") else text


# --------------------------------------------------------------------------- Claude Code sessions

def _text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return ""


def sessions(since: date) -> tuple[dict, set[str]]:
    """{day: {cwd: {session: {"title", "turns": [(time, prompt, answer)]}}}}, and every cwd seen."""
    days: dict = collections.defaultdict(lambda: collections.defaultdict(dict))
    cwds: set[str] = set()
    for f in CLAUDE.glob("*/*.jsonl"):
        try:
            if datetime.fromtimestamp(f.stat().st_mtime).date() < since:
                continue
            lines = f.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        titles, turns = {}, collections.defaultdict(list)
        for line in lines:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            kind, sid = d.get("type"), d.get("sessionId")
            if kind == "custom-title":
                titles[sid] = d.get("customTitle", "")
            if kind not in ("user", "assistant") or d.get("isSidechain") or d.get("isMeta"):
                continue
            if d.get("cwd"):
                cwds.add(d["cwd"])
            text = NOISE.sub("", _text((d.get("message") or {}).get("content"))).strip()
            if not text:
                continue
            if kind == "user":
                origin = d.get("origin") or {}
                if (isinstance(origin, dict) and origin.get("kind") not in (None, "human")) \
                        or d.get("turnOrigin") not in (None, "human") or d.get("toolUseResult") is not None:
                    continue
                turns[sid].append([d.get("timestamp", ""), d.get("cwd", ""), text, ""])
            elif turns[sid]:
                turns[sid][-1][3] = text      # the last text before the next prompt is the answer
        for sid, items in turns.items():
            for stamp, cwd, prompt, answer in items:
                try:
                    when = datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone()
                except ValueError:
                    continue
                if when.date() < since:
                    continue
                entry = days[when.date().isoformat()][cwd].setdefault(sid, {"title": titles.get(sid, ""), "turns": []})
                entry["turns"].append((when.strftime("%H:%M"), prompt, answer))
    return days, cwds


def day_note(day: str, by_cwd: dict, owner_of) -> str:
    out = [f"# Claude Code, {datetime.fromisoformat(day).strftime('%A %d %B %Y')}\n"]
    for cwd in sorted(by_cwd, key=lambda c: owner_of(c) or c):
        project = owner_of(cwd)
        out.append(f"\n## {f'[[{project}]]' if project else '`' + cwd.replace(str(HOME), '~') + '`'}\n")
        for sid, s in sorted(by_cwd[cwd].items(), key=lambda kv: kv[1]["turns"][0][0]):
            title = s["title"] or clip(s["turns"][0][1].split("\n")[0], 70)
            out.append(f"\n### {title} ({s['turns'][0][0]}–{s['turns'][-1][0]})\n")
            for at, prompt, answer in sorted(s["turns"]):
                out.append(f"\n**You** ({at}): {redact(clip(prompt, MAX_PROMPT))}\n")
                if answer:
                    out.append(f"\n**Claude**: {redact(clip(answer, MAX_ANSWER))}\n")
    return "".join(out)


def memory_notes() -> dict[str, str]:
    """Claude's own memory files, one note per project."""
    notes = {}
    for folder in CLAUDE.glob("*/memory"):
        files = sorted(folder.glob("*.md"))
        if not files:
            continue
        name = folder.parent.name.replace(f"-Users-{HOME.name}-", "").replace(f"-Users-{HOME.name}", "home") or "home"
        chat = re.search(r"scratch-(\d{4}-\d{2}-\d{2})", name)
        if chat:   # the desktop app's chats keep their memory in a scratch folder per day
            name = f"Desktop chat {chat.group(1)}"
        parts = [f"# What Claude remembers: {name}\n\n_Copied from Claude Code's memory every night; read-only._\n"]
        for f in files:
            try:
                parts.append(f"\n---\n\n## {f.stem}\n\n{redact(f.read_text(encoding='utf-8', errors='replace'))}\n")
            except OSError:
                pass
        notes[note_name(name)] = "".join(parts)
    return notes


# --------------------------------------------------------------------------- Astra's questions

CLAUDE_BIN = HOME / ".local" / "bin" / "claude"
REPO = Path(__file__).resolve().parent.parent
ANSWER_PROMPT = """Astra (the home assistant in this repository) has questions about itself that it couldn't answer.
Use the astra MCP tool open_questions to see them. For each one whose kind is "question" (skip feature requests):
find the real answer in this repository's code (server/astra_core, ios, mac; server/astra_core/capabilities.md is
Astra's current self-description), then call answer_question with its id and an answer in two to five plain
sentences that Astra can say aloud: accurate, no file names, code or jargon. If the code doesn't settle it, say so
honestly instead of guessing. Don't change any files."""


def answer_questions(brain: Brain) -> int:
    """If Astra has open questions, Claude Code answers them from the code (once a night)."""
    try:
        waiting = [q for q in json.loads(brain.call("open_questions")) if q.get("kind") == "question"]
    except (LookupError, ValueError):
        return 0
    if not waiting or brain.dry or not CLAUDE_BIN.exists():
        return len(waiting) if brain.dry else 0
    try:
        done = subprocess.run(
            [str(CLAUDE_BIN), "-p", ANSWER_PROMPT, "--allowedTools",
             "Read,Grep,Glob,mcp__astra__open_questions,mcp__astra__answer_question"],
            cwd=REPO, capture_output=True, text=True, timeout=900)
        print(done.stdout[-1500:].strip())
        if done.returncode:
            print(f"Claude Code couldn't answer this time: {done.stderr[-500:].strip()}", file=sys.stderr)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"Claude Code didn't run: {e}", file=sys.stderr)
    left = [q for q in json.loads(brain.call("open_questions")) if q.get("kind") == "question"]
    return len(waiting) - len(left)


# --------------------------------------------------------------------------- the run

def main() -> int:
    dry = "--dry-run" in sys.argv
    brain = Brain(dry)
    if not brain.key or not URL:
        print(f"No key at {TOKEN_FILE} or address at {URL_FILE}; run mac/install.sh.", file=sys.stderr)
        return 1
    state = json.loads(STATE_FILE.read_text()) if STATE_FILE.exists() else {}
    # Re-do the last finished day too, so a session that ran past midnight is complete.
    since = date.fromisoformat(state["last_day"]) - timedelta(days=1) if state.get("last_day") else date(2000, 1, 1)
    try:
        days, cwds = sessions(since)
        all_cwds: set[str] = set()
        projects = find_projects(cwds | all_cwds | set(state.get("cwds", [])))

        def owner_of(cwd: str) -> str | None:
            p = Path(cwd)
            for name, folder in projects.items():
                if p == folder or folder in p.parents:
                    return name
            return None

        active = collections.defaultdict(set, {k: set(v) for k, v in state.get("active", {}).items()})
        for day, by_cwd in sorted(days.items()):
            brain.write(f"04-Claude-Code/{day[:4]}/{day[:7]}/{day}.md", day_note(day, by_cwd, owner_of))
            for cwd in by_cwd:
                if owner_of(cwd):
                    active[owner_of(cwd)].add(day)
        for name, text in memory_notes().items():
            brain.write(f"04-Claude-Code/Memory/{name}.md", text)

        entries = []
        for name, folder in sorted(projects.items()):
            path = f"02-Projects/{name}.md"
            existing = brain.read(path)
            note = project_note(name, folder, auto_block(folder, facts(folder), sorted(active[name])), existing)
            if note != existing:
                brain.write(path, note)
            last = max(active[name]) if active[name] else (facts(folder)["last"].partition("|")[0])
            entries.append((name, what_it_is(note), last))
        brain.write("02-Projects/00-Project-Index.md", index_note(brain.read("02-Projects/00-Project-Index.md"), entries))
        answered = answer_questions(brain)
    except (urllib.error.URLError, OSError) as e:
        print(f"Couldn't reach Astra ({e}); will try again next run.", file=sys.stderr)
        return 1
    if not dry:
        STATE_DIR.mkdir(exist_ok=True)
        STATE_FILE.write_text(json.dumps({
            "last_day": date.today().isoformat(), "last_run": datetime.now().isoformat(timespec="seconds"),
            "cwds": sorted(cwds | set(state.get("cwds", [])) | all_cwds),
            "active": {k: sorted(v) for k, v in active.items()}}, indent=1))
    print(f"{len(days)} day(s) of Claude Code, {len(projects)} project(s) synced; "
          f"{answered} question(s) from Astra {'waiting' if dry else 'answered'}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
