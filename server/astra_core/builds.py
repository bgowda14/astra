"""Things the owner asked the laptop to build ("Astra, ask Linux to make this").

    ~/astra-data/builds/<number>.json   one request and how far it got
    ~/astra-data/builds/wake            there is work; systemd starts builder.py when it appears

Astra writes requests, answers and approvals here; builder.py, a separate
service, does the work. Neither can skip the other's part: Astra can't build,
and the builder installs only what the owner approved with a spoken yes.
"""

from __future__ import annotations

import fcntl
import json
import os
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

from . import config, safety

MAX_PER_DAY = int(os.getenv("ASTRA_BUILDS_PER_DAY", "6"))   # builds use the owner's Claude plan

# queued -> building -> ready -> approved -> installing -> installed
#              |-> question (the owner answers) -> queued
#              |-> review (touches something only a person should change)
#              |-> failed        any time before installing: cancelled
ACTIVE = ("queued", "building", "question", "ready", "approved", "installing")
WORK = ("queued", "approved")


def folder() -> Path:
    return config.DATA_DIR / "builds"


@contextmanager
def _locked():
    """Astra and the builder are two processes, so a file lock."""
    folder().mkdir(parents=True, exist_ok=True)
    with open(folder() / ".lock", "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def _now() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _write(item: dict) -> None:
    path = folder() / f"{item['id']}.json"
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(item, indent=1, ensure_ascii=False), encoding="utf-8")
    tmp.replace(path)


def every() -> list[dict]:
    items = []
    for path in folder().glob("*.json"):
        try:
            items.append(json.loads(path.read_text(encoding="utf-8")))
        except (OSError, ValueError):
            continue
    return sorted(items, key=lambda i: i["id"])


def get(number: int) -> dict | None:
    return next((i for i in every() if i["id"] == number), None)


def wake() -> None:
    folder().mkdir(parents=True, exist_ok=True)
    (folder() / "wake").touch()


def request(text: str, who: str) -> dict:
    text = safety.redact(" ".join(str(text).split()))
    if len(text.split()) < 4:
        raise ValueError("Say what to build in one clear sentence.")
    with _locked():
        items = every()
        for i in items:
            if i["status"] in ACTIVE and i["text"].lower() == text.lower():
                return i
        if sum(i["asked"][:10] == _now()[:10] for i in items) >= MAX_PER_DAY:
            raise ValueError(f"That's {MAX_PER_DAY} builds today already, which is the daily limit.")
        item = {"id": max((i["id"] for i in items), default=0) + 1, "text": text, "who": who, "asked": _now(),
                "status": "queued", "changed": _now(), "told": "queued", "tries": 0, "answers": [],
                "question": "", "summary": "", "error": "", "branch": "", "commit": ""}
        _write(item)
    wake()
    return item


def update(number: int, only_from: tuple[str, ...] | None = None, **fields) -> dict | None:
    """Changes a request. With only_from, nothing happens unless it is in one of those states."""
    with _locked():
        item = get(number)
        if item is None or (only_from and item["status"] not in only_from):
            return None
        item.update(fields, changed=_now())
        _write(item)
    return item


def answer(number: int, text: str) -> dict | None:
    item = get(number)
    if item is None:
        return None
    pair = {"question": item["question"], "answer": safety.redact(" ".join(str(text).split()))}
    done = update(number, ("question",), status="queued", told="queued", tries=0, question="",
                  answers=[*item["answers"], pair])
    if done:
        wake()
    return done


def approve(number: int, commit: str) -> dict | None:
    """The owner said yes to installing exactly this commit."""
    item = get(number)
    if item is None or item["commit"] != commit:
        return None
    done = update(number, ("ready",), status="approved", told="approved", approved=_now())
    if done:
        wake()
    return done


def cancel(number: int) -> dict | None:
    return update(number, ("queued", "building", "question", "ready", "review", "failed"),
                  status="cancelled", told="cancelled")


def pick(number, states: tuple[str, ...]) -> dict | None:
    """The request they mean: by number, or the newest one in the right state."""
    fitting = [i for i in every() if i["status"] in states]
    if isinstance(number, int) and not isinstance(number, bool) and number > 0:
        return next((i for i in fitting if i["id"] == number), None)
    return fitting[-1] if fitting else None


def news(item: dict) -> str:
    """What Astra says when a request reaches a new state, or "" for nothing."""
    n = item["id"]
    return {
        "question": f"Build {n} has a question. {item['question']}",
        "ready": f"Build {n} is ready and tested. {item['summary']} Say \u201cinstall build {n}\u201d if you want it.",
        "review": f"Build {n} is done, but it changes something I'm not allowed to install by myself. "
                  f"{item['error']} Look at it with Claude first.",
        "installed": f"Build {n} is installed. {item['summary']}",
        "failed": f"Build {n} didn't work. {item['error']}",
    }.get(item["status"], "")


def describe(item: dict) -> str:
    doing = {"queued": "waiting to start", "building": "being built now", "question": "waiting for your answer",
             "ready": "ready to install", "review": "needs a look with Claude", "approved": "about to be installed",
             "installing": "being installed"}.get(item["status"], item["status"])
    extra = item["question"] or item["error"] or item["summary"]
    return f"Build {item['id']} ({item['text']}): {doing}." + (f" {extra}" if extra else "")
