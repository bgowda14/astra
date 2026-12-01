"""What Astra knows about the household: plain Markdown files on this server.

    ~/astra-data/knowledge/
      profile.md     about you, your partner, the home (written by you)
      learned.md     things you told Astra to remember ("Astra, remember that...")
      *.md           anything else you drop in

All of it is added to Astra's instructions for recognised voices, so it can
answer "what's my name?" or "when is her birthday?". Unknown voices get none
of it. This is the simple first step; the full second brain (M4) adds
automatic fact extraction and search over past conversations.
"""

import re
from datetime import datetime
from pathlib import Path

from . import config

MAX_CHARS = 20000   # keeps every prompt small and fast
LEARNED = "learned.md"

_REMEMBER = re.compile(
    r"^(?:hey\s+)?(?:astra[,\s]+)?(?:please\s+)?(?:remember|don't forget)\s+(?:that\s+)?(?P<fact>.+)$",
    re.IGNORECASE)


def folder() -> Path:
    return config.DATA_DIR / "knowledge"


def load() -> str:
    """All knowledge files as one block of text, profile first."""
    d = folder()
    if not d.is_dir():
        return ""
    files = sorted(d.glob("*.md"), key=lambda p: (p.name != "profile.md", p.name == LEARNED, p.name))
    parts = []
    for f in files:
        text = f.read_text(encoding="utf-8").strip()
        if text:
            parts.append(text)
    joined = "\n\n".join(parts)
    return joined[:MAX_CHARS]


def parse_remember(text: str) -> str | None:
    """'Remember that my sister is called Priya' -> 'my sister is called Priya'."""
    m = _REMEMBER.match(text.strip())
    if not m:
        return None
    fact = m.group("fact").strip().rstrip(".")
    return fact if len(fact.split()) >= 2 else None


def remember(fact: str, title: str) -> None:
    """Adds a fact, noting who said it ("my" means the speaker)."""
    d = folder()
    d.mkdir(parents=True, exist_ok=True)
    path = d / LEARNED
    if not path.exists():
        path.write_text("# Things I've been told\n\n", encoding="utf-8")
    who = "him (sir)" if title == "sir" else "her (ma'am)" if title == "ma'am" else title
    stamp = datetime.now().astimezone().strftime("%Y-%m-%d")
    with open(path, "a", encoding="utf-8") as f:
        f.write(f"- {stamp}, told by {who}: {fact[0].upper() + fact[1:]}.\n")
