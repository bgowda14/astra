"""What Astra knows about itself, and the questions it passes to Claude.

    capabilities.md (next to this file)       how Astra works, written from the code by Claude
      -> vault 06-System/Astra-Capabilities.md   a copy to read in Obsidian
    ~/astra-data/questions.json               questions and feature requests for Claude
      -> vault 00-Inbox/Questions-for-Claude.md  open ones, to read
      -> vault 06-System/Astra-Answers.md        Claude's answers

"How does your voice fingerprint work?" is answered from the sections of
capabilities.md (and earlier answers) that match the question. Anything it
doesn't cover goes to Claude with ask(): every night the Mac has Claude Code
answer the open questions from the code (brain_sync.py), through the
open_questions / answer_question tools on /mcp. Feature requests are only
listed for the owner's next Claude Code session. What the owner wants built
right away goes to the laptop instead (builds.py).
"""

from __future__ import annotations

import json
import logging
import re
import threading
from datetime import datetime
from pathlib import Path

from . import config, vault

log = logging.getLogger("astra.selfknow")

SOURCE = Path(__file__).with_name("capabilities.md")
KINDS = ("question", "feature")
MAX_SECTIONS = 3
_lock = threading.Lock()
_COMMON = set("a an and are as at be by can do does for from how i in is it its me my of on or so the this to "
              "what when where which who why will with you your yourself".split())


def _store() -> Path:
    return config.DATA_DIR / "questions.json"


def _load() -> list[dict]:
    try:
        return json.loads(_store().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []


def _save(items: list[dict]) -> None:
    path = _store()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(items, indent=1, ensure_ascii=False), encoding="utf-8")
    tmp.replace(path)
    _render(items)


def _now() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


# --- reading about itself -------------------------------------------------------------

def sections(text: str | None = None) -> list[tuple[str, str]]:
    """capabilities.md as (heading, body) pairs."""
    text = SOURCE.read_text(encoding="utf-8") if text is None else text
    parts = re.split(r"^## ", text, flags=re.M)[1:]
    return [(p.split("\n", 1)[0].strip(), p.split("\n", 1)[1].strip() if "\n" in p else "") for p in parts]


def _words(text: str) -> set[str]:
    return {w for w in re.findall(r"[a-z]+", text.lower()) if len(w) > 2 and w not in _COMMON}


def about(question: str) -> dict:
    """The parts of Astra's self-description (and Claude's earlier answers) that fit the question."""
    asked = _words(question)
    scored = []
    for heading, body in sections():
        title, words = _words(heading), _words(body)
        score = 3 * len(asked & title) + len(asked & words)
        scored.append((score, heading, body))
    scored.sort(key=lambda s: s[0], reverse=True)
    best = [f"## {h}\n{b}" for score, h, b in scored[:MAX_SECTIONS] if score > 0]
    if not best:   # nothing specific: the overview at least
        best = [f"## {h}\n{b}" for h, b in sections()[:1]]
    answered = [f"Q: {q['text']}\nA (from Claude, {q['answered'][:10]}): {q['answer']}"
                for q in _load() if q.get("answer") and len(asked & _words(q["text"])) >= max(1, len(asked) // 3)]
    return {"about_astra": best, "earlier_answers": answered[-3:]}


# --- questions for Claude ------------------------------------------------------------------

def ask(text: str, kind: str = "question", who: str | None = None) -> dict:
    text = " ".join(str(text).split())
    kind = kind if kind in KINDS else "question"
    with _lock:
        items = _load()
        for q in items:   # the same question twice: keep one
            if q["kind"] == kind and not q.get("answer") and _words(q["text"]) == _words(text):
                return q
        item = {"id": max((q["id"] for q in items), default=0) + 1, "kind": kind, "text": text,
                "who": who or "unknown", "asked": _now(), "answer": "", "answered": ""}
        items.append(item)
        _save(items)
    log.info("for Claude (%s): %s", kind, text)
    return item


def open_items(kind: str | None = None) -> list[dict]:
    return [q for q in _load() if not q.get("answer") and not q.get("done") and (kind is None or q["kind"] == kind)]


def answer(qid: int, text: str) -> dict:
    """Claude's answer to an open question (or, for a feature request, what was done)."""
    text = str(text).strip()
    if len(text.split()) < 3:
        raise ValueError("Write the answer in full sentences.")
    with _lock:
        items = _load()
        for q in items:
            if q["id"] == int(qid):
                q["answer"], q["answered"] = text, _now()
                _save(items)
                return q
    raise LookupError(f"No question {qid}.")


# --- the vault copies ------------------------------------------------------------------------

def publish(base: Path | None = None) -> None:
    """Copies capabilities.md into the vault (06-System) and refreshes the question notes."""
    base = base or vault.root()
    try:
        (base / vault.SYSTEM).mkdir(parents=True, exist_ok=True)
        (base / vault.SYSTEM / "Astra-Capabilities.md").write_text(
            SOURCE.read_text(encoding="utf-8").replace(
                "# How Astra works", "# How Astra works\n\n_A copy of astra_core/capabilities.md; edits here are "
                "overwritten. Ask Claude to change the original._", 1), encoding="utf-8")
        _render(_load(), base)
    except OSError as e:
        log.warning("couldn't write Astra's self-description to the vault: %s", e)


def _render(items: list[dict], base: Path | None = None) -> None:
    base = base or vault.root()
    try:
        open_q = [q for q in items if not q.get("answer") and q["kind"] == "question"]
        features = [q for q in items if not q.get("answer") and q["kind"] == "feature"]
        lines = ["# Questions for Claude\n\nWritten by Astra when it couldn't answer something about itself. Claude "
                 "answers the questions every night at 04:00; feature requests wait for your next Claude Code "
                 "session.\n\n## Open questions\n\n"]
        lines += [f"- #{q['id']} ({q['asked'][:10]}, {q['who']}): {q['text']}\n" for q in open_q] or ["- None.\n"]
        lines += ["\n## Feature requests\n\n"]
        lines += [f"- #{q['id']} ({q['asked'][:10]}, {q['who']}): {q['text']}\n" for q in features] or ["- None.\n"]
        (base / vault.INBOX).mkdir(parents=True, exist_ok=True)
        (base / vault.INBOX / "Questions-for-Claude.md").write_text("".join(lines), encoding="utf-8")
        done = [q for q in items if q.get("answer")]
        out = ["# Claude's answers\n\nWhat Claude told Astra about itself. Astra uses these when asked again.\n"]
        out += [f"\n## #{q['id']} {q['text']}\n\n_{q['kind']}, asked {q['asked'][:10]} by {q['who']}, answered "
                f"{q['answered'][:10]}_\n\n{q['answer']}\n" for q in reversed(done)]
        (base / vault.SYSTEM).mkdir(parents=True, exist_ok=True)
        (base / vault.SYSTEM / "Astra-Answers.md").write_text("".join(out), encoding="utf-8")
    except OSError as e:
        log.warning("couldn't write the question notes: %s", e)
