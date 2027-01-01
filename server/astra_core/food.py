"""The owner's food diary, shared with the ASTRA Health app on their iPhone.

    POST /me/food/sync       {"since", "changes"} -> {"rev", "changes"}
    POST /me/food/estimate   {"photo", "instructions", "request", "schema"} -> {"estimate"}
    POST /me/food/say        {"text"} -> {"reply", "asks"}   (in main.py, next to the tools)

Three kinds of record live in brain.db: "entry" (something eaten), "food" (a My
Foods item) and "goals" (one record, the daily targets). Each has an id, the time
it was last changed and a revision number that only goes up. The app sends what
it changed and the last revision it saw, and gets back everything newer. A record
changed on both sides since then keeps the later change. Deleted records stay as
markers, so a deletion reaches the other side too.

Only the owner's own devices may use these (see private.py). Syncing calls no
outside service. An estimate sends the meal photo to OpenAI with Astra's own key,
which stays on this laptop; the photo isn't kept. What Astra looks up to answer a
question goes to its brain model like any other answer.
"""

from __future__ import annotations

import asyncio
import json
import logging
import math
import re
import time
import uuid
from datetime import date, datetime, timedelta

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse

from . import config, private

log = logging.getLogger("astra.food")

router = APIRouter(prefix="/me/food")

GOALS_ID = "goals"
MACROS = ("calories", "protein", "carbs", "fat")
MEALS = ("breakfast", "lunch", "dinner", "snacks")
UNITS = {"calories": "kcal", "protein": "g", "carbs": "g", "fat": "g"}
MOST = 100_000          # no single number in a diary is bigger
MAX_CHANGES = 500       # records in one request

SCHEMA = """
CREATE TABLE IF NOT EXISTS food (
    kind TEXT NOT NULL, id TEXT NOT NULL, data TEXT NOT NULL, updated REAL NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0, rev INTEGER NOT NULL, PRIMARY KEY (kind, id));
CREATE UNIQUE INDEX IF NOT EXISTS food_rev ON food(rev);
"""


# ---------------------------------------------------------------- cleaning

def number(value, most: float = MOST) -> float:
    """A usable amount: never negative, endless or not a number."""
    try:
        n = float(value)
    except (TypeError, ValueError):
        return 0.0
    return min(max(n, 0.0), most) if math.isfinite(n) else 0.0


def _macros(data: dict) -> dict:
    return {k: number(data.get(k)) for k in MACROS}


def _uuid(value) -> str | None:
    try:
        return str(uuid.UUID(str(value)))
    except ValueError:
        return None


def clean(kind: str, data: dict) -> dict:
    """Only the fields this kind has, each with a sensible value."""
    if kind == "goals":
        return _macros(data)
    out = {"name": str(data.get("name") or "").strip()[:200] or "Food", **_macros(data)}
    if kind == "entry":
        out |= {"at": number(data.get("at"), 1e11) or time.time(), "count": number(data.get("count", 1)),
                "note": str(data.get("note") or "")[:1000], "food_id": _uuid(data.get("food_id")),
                "is_counter": data.get("is_counter") is True,
                "meal": data.get("meal") if data.get("meal") in MEALS else None}   # None: it goes by the time
    return out


def meal_at(at: float) -> str:
    """The usual meal at this time, when nobody said which. `Meal.at` in the app's Models.swift is the same."""
    hour = datetime.fromtimestamp(at).hour
    return ("breakfast" if 5 <= hour < 11 else "lunch" if 11 <= hour < 16 else
            "snacks" if 16 <= hour < 18 else "dinner")   # dinner also late at night


# ---------------------------------------------------------------- the diary

class Diary:
    """Reads and writes the food records in the brain's database."""

    def __init__(self, brain) -> None:
        self.db, self._lock = brain.db, brain._lock
        with self._lock:
            self.db.executescript(SCHEMA)

    def _rev(self) -> int:
        return self.db.execute("SELECT COALESCE(MAX(rev), 0) FROM food").fetchone()[0]

    def _put(self, kind: str, id_: str, data: dict, updated: float, deleted: bool = False) -> None:
        self.db.execute("INSERT OR REPLACE INTO food (kind, id, data, updated, deleted, rev) VALUES (?,?,?,?,?,?)",
                        (kind, id_, json.dumps(data, ensure_ascii=False), updated, int(deleted), self._rev() + 1))

    # --- for the app

    def sync(self, since: int, changes: list) -> dict:
        """Takes the app's changes and returns everything newer than `since`."""
        with self._lock, self.db:
            if since > self._rev():
                # The laptop was put back to an older backup: ask the app for everything it has.
                return {"ok": True, "reset": True, "rev": 0, "changes": []}
            for change in changes[:MAX_CHANGES]:
                self._take(change, since)
            rows = self.db.execute("SELECT * FROM food WHERE rev > ? ORDER BY rev", (since,)).fetchall()
            return {"ok": True, "reset": False, "rev": self._rev(), "changes": [
                {"kind": r["kind"], "id": r["id"], "updated": r["updated"], "deleted": bool(r["deleted"]),
                 "data": json.loads(r["data"])} for r in rows]}

    def _take(self, change, since: int) -> None:
        if not isinstance(change, dict) or change.get("kind") not in ("entry", "food", "goals"):
            return
        kind = change["kind"]
        id_ = GOALS_ID if kind == "goals" else _uuid(change.get("id"))
        if id_ is None:
            return
        updated = min(number(change.get("updated"), 1e11), time.time())
        old = self.db.execute("SELECT * FROM food WHERE kind=? AND id=?", (kind, id_)).fetchone()
        # Changed here since the app last looked: the later change stays. The app
        # hears which one won, because its own record is always sent back.
        if old and old["rev"] > since and old["updated"] > updated:
            return
        deleted = change.get("deleted") is True
        sent = change.get("data")
        data = clean(kind, sent) if isinstance(sent, dict) else json.loads(old["data"]) if old else clean(kind, {})
        if old and old["updated"] == updated and bool(old["deleted"]) == deleted and json.loads(old["data"]) == data:
            return   # sent twice
        self._put(kind, id_, data, updated, deleted)

    # --- for Astra

    def _live(self, kind: str) -> list[dict]:
        with self._lock:
            rows = self.db.execute("SELECT id, data FROM food WHERE kind=? AND deleted=0", (kind,)).fetchall()
        return [{"id": r["id"], **json.loads(r["data"])} for r in rows]

    def entries(self, first: date, last: date) -> list[dict]:
        """What was eaten from one day to another (both included), oldest first."""
        start, end = _midnight(first).timestamp(), _midnight(last + timedelta(days=1)).timestamp()
        return sorted((e for e in self._live("entry") if start <= e["at"] < end), key=lambda e: e["at"])

    def foods(self) -> list[dict]:
        return sorted(self._live("food"), key=lambda f: f["name"].lower())

    def goals(self) -> dict:
        """The daily targets. Zero means none is set."""
        found = self._live("goals")
        return _macros(found[0]) if found else _macros({})

    def set_goals(self, new: dict) -> dict:
        with self._lock, self.db:
            goals = self.goals() | {k: number(new[k]) for k in MACROS if new.get(k) is not None}
            self._put("goals", GOALS_ID, goals, time.time())
        return goals

    def add(self, entry: dict) -> dict:
        entry = clean("entry", entry)
        id_ = str(uuid.uuid4())
        with self._lock, self.db:
            self._put("entry", id_, entry, time.time())
        return {"id": id_, **entry}

    def change(self, id_: str, new: dict) -> dict | None:
        """Updates some fields of an entry. None if it is gone."""
        with self._lock, self.db:
            old = next((e for e in self._live("entry") if e["id"] == id_), None)
            if old is None:
                return None
            data = clean("entry", old | new)
            self._put("entry", id_, data, time.time())
        return {"id": id_, **data}

    def remove(self, id_: str) -> bool:
        with self._lock, self.db:
            row = self.db.execute("SELECT data FROM food WHERE kind='entry' AND id=? AND deleted=0", (id_,)).fetchone()
            if row is None:
                return False
            self._put("entry", id_, json.loads(row["data"]), time.time(), deleted=True)
        return True


def _midnight(day: date) -> datetime:
    return datetime(day.year, day.month, day.day).astimezone()


# ---------------------------------------------------------------- words and sums

def total(entries: list[dict]) -> dict:
    return {k: sum(e[k] * e["count"] for e in entries) for k in MACROS}


def say(macros: dict) -> str:
    """"520 kcal, 18 g protein, 82 g carbs, 12 g fat\""""
    return ", ".join(f"{macros[k]:.0f} {UNITS[k]}" + ("" if k == "calories" else f" {k}") for k in MACROS)


def _words(text: str) -> set[str]:
    """Words to match on, with plurals folded in: "Parathas" finds "paratha"."""
    return {w[:-1] if len(w) > 3 and w.endswith("s") else w for w in re.findall(r"\w+", text.lower())} - {
        "the", "a", "an", "my", "of", "and", "with", "some"}


def same_name(a: str, b: str) -> bool:
    return bool(_words(a)) and _words(a) == _words(b)


def matching(items: list[dict], name: str) -> list[dict]:
    """The items called `name`: exactly if possible, otherwise all that contain its words."""
    wanted = _words(name)
    if not wanted:
        return []
    exact = [i for i in items if _words(i["name"]) == wanted]
    return exact or [i for i in items if wanted <= _words(i["name"])]


def describe(entry: dict) -> dict:
    """An entry as Astra's brain sees it."""
    at = datetime.fromtimestamp(entry["at"]).astimezone()
    return {"id": entry["id"], "food": entry["name"], "meal": entry.get("meal") or meal_at(entry["at"]), "servings": round(entry["count"], 2),
            "when": f"{at:%A} {at:%B} {at.day}, {at:%I:%M %p}".replace(" 0", " "),
            "one_serving": {k: round(entry[k], 1) for k in MACROS}, "total": say(total([entry]))}


def day_report(diary: Diary, day: date) -> dict:
    entries, goals = diary.entries(day, day), diary.goals()
    eaten = total(entries)
    return {"day": f"{day:%A, %B} {day.day}, {day.year}", "eaten": [describe(e) for e in entries], "total": say(eaten),
            "goals": goal_lines(goals), "left_to_goal": {
                k: f"{abs(goals[k] - eaten[k]):.0f} {UNITS[k]} {'left' if goals[k] >= eaten[k] else 'over'}"
                for k in MACROS if goals[k]}}


def range_report(diary: Diary, first: date, last: date) -> dict:
    """Totals for each day and the average over the days that have something logged."""
    days = {}
    for entry in diary.entries(first, last):
        days.setdefault(datetime.fromtimestamp(entry["at"]).date(), []).append(entry)
    sums = {day: total(entries) for day, entries in sorted(days.items())}
    average = {k: sum(s[k] for s in sums.values()) / len(sums) for k in MACROS} if sums else None
    return {"days": {f"{d:%A, %B} {d.day}": say(s) for d, s in sums.items()}, "days_logged": len(sums),
            "average_per_logged_day": say(average) if average else "Nothing logged.", "daily_goals": goal_lines(diary.goals())}


def goal_lines(goals: dict) -> dict | str:
    return {k: f"{goals[k]:.0f} {UNITS[k]}" for k in MACROS if goals[k]} or "None set yet."


# ---------------------------------------------------------------- the app's side

@router.post("/sync")
async def sync(request: Request) -> JSONResponse:
    if no := private._refusal(request, needs_json=True):
        return no
    body = await private._body(request)
    since, changes = body.get("since"), body.get("changes")
    if not isinstance(since, int) or since < 0 or not isinstance(changes, list) or len(changes) > MAX_CHANGES:
        return private._fail(400, "That isn't a food diary sync.")
    reply = await asyncio.to_thread(lambda: Diary(private.brain_source()).sync(since, changes))
    if changes:
        log.info("food diary: %d change(s) from the app", len(changes))   # never what was eaten
    return JSONResponse(reply, headers={"Cache-Control": "no-store"})


# ---------------------------------------------------------------- meal photos

MAX_PHOTO = 3_000_000    # letters of base64; the app sends about 1.4 million at most
MAX_TEXT = 40_000
ESTIMATE_WAIT_S = 75     # the app gives up after 90


class EstimateFailed(Exception):
    """An estimate that didn't work, in words for the app to show."""


async def estimate_photo(photo: str, instructions: str, request: str, schema: dict, client=None) -> dict:
    """Asks OpenAI about one meal photo. The app brings the instructions and the
    shape of the answer, so they are written down in one place only."""
    import openai

    if not config.OPENAI_API_KEY or not config.OPENAI_MODEL:
        raise EstimateFailed("Astra has no OpenAI key to estimate photos with.")
    client = client or openai.AsyncOpenAI(api_key=config.OPENAI_API_KEY, timeout=ESTIMATE_WAIT_S, max_retries=0)
    try:
        reply = await client.chat.completions.create(
            model=config.OPENAI_MODEL, reasoning_effort="medium", max_completion_tokens=8000,
            response_format={"type": "json_schema",
                             "json_schema": {"name": "estimate", "strict": True, "schema": schema}},
            messages=[{"role": "system", "content": instructions},
                      {"role": "user", "content": [
                          {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + photo}},
                          {"type": "text", "text": request}]}])
    except openai.AuthenticationError as e:
        raise EstimateFailed("OpenAI didn't accept Astra's key.") from e
    except openai.RateLimitError as e:
        raise EstimateFailed("Astra's OpenAI account is busy or out of credit. Try again in a moment.") from e
    except openai.APITimeoutError as e:
        raise EstimateFailed("Astra took too long to answer. Try again.") from e
    except openai.APIError as e:
        log.warning("meal photo: %s", type(e).__name__)   # the message could quote the request
        raise EstimateFailed("Astra couldn't get an estimate. Try again.") from e
    answer = reply.choices[0].message
    if getattr(answer, "refusal", None):
        raise EstimateFailed("Astra's AI model declined to look at this photo. Try another one.")
    try:
        estimate = json.loads(answer.content or "")
    except ValueError:
        estimate = None
    if not isinstance(estimate, dict):
        raise EstimateFailed("Astra's answer wasn't in the expected form. Try again.")
    return estimate


@router.post("/estimate")
async def estimate(request: Request) -> JSONResponse:
    if no := private._refusal(request, needs_json=True):
        return no
    body = await private._body(request)
    photo, schema = body.get("photo"), body.get("schema")
    texts = [body.get("instructions"), body.get("request")]
    if (not isinstance(photo, str) or not 0 < len(photo) <= MAX_PHOTO or not isinstance(schema, dict)
            or not all(isinstance(t, str) and 0 < len(t) <= MAX_TEXT for t in texts)):
        return private._fail(400, "That isn't a meal photo.")
    try:
        found = await estimate_photo(photo, *texts, schema)
    except EstimateFailed as e:
        return private._fail(502, str(e))
    return JSONResponse({"ok": True, "estimate": found}, headers={"Cache-Control": "no-store"})


# ---------------------------------------------------------------- talking in the app

TALK = """You are Astra, talking with {owner} inside ASTRA Health, the food diary app on their iPhone. They speak or \
type; your reply is read on the screen. Here you only look after the diary: log_food, change_food, food_summary and \
set_food_goals. For anything else, say in one sentence to ask you in the main Astra app.

- When they say what they had, log it at once, one log_food call for each different food, with how many they said. \
Estimate the numbers yourself when they give none. Don't ask about portions. But if they name no food ("had lunch"), log nothing and ask what it was.
- The app shows one card each for breakfast, lunch, dinner and snacks. Foods they say together belong to the same meal: \
give them the same meal. If they name the meal, use it; a drink, sweet or small bite by itself is snacks; otherwise \
leave meal out and the time decides. To move a meal ("that was lunch"), call change_food once for each food in it.
- Act only on their newest message. Everything in earlier messages is already done: never log or change it again.
- "Make it three", "the second one", "that": work out which entry they mean from the conversation and the diary below. \
If it could be more than one, ask which.
- To delete several things, call change_food once for each. The app itself then asks them for a yes, so leave the \
deletion out of your reply.
- Say only what a tool confirmed. Their words come from speech recognition, so read odd words as the likely food, \
often an Indian one: "two pair of this" is two parathas.
- Reply in one or two short, friendly sentences with digits ("780 kcal, 18 g protein"). No markdown, lists or ids. \
Say when numbers are an estimate. Don't comment on whether they ate well unless they ask.
- My Foods can only be changed in the app's My Foods tab.

Right now it is {now}. Today is {today}. "My week" is the 7 days from {week_ago} to today.

My Foods, per serving:
{foods}

Daily goals: {goals}

In the diary today and yesterday:
{entries}"""


def talk_prompt(diary: Diary, unanswered: str = "") -> str:
    """What Astra needs to know for a conversation in the app, and nothing about the rest of the home."""
    now = datetime.now().astimezone()
    foods = [f"- {f['name']}: {f['calories']:g} kcal, {f['protein']:g} g protein, {f['carbs']:g} g carbs, "
             f"{f['fat']:g} g fat" for f in diary.foods()[:200]]
    entries = ["- " + json.dumps(describe(e), ensure_ascii=False)
               for e in diary.entries(now.date() - timedelta(days=1), now.date())]
    left = (f'\n\nYou had just asked "{unanswered}". They gave no plain yes, so nothing was deleted.'
            if unanswered else "")
    return TALK.format(owner=config.OWNER_NAME, now=now.strftime("%A, %B %d, %Y, %I:%M %p (UTC%z)"),
                       today=now.date(), week_ago=now.date() - timedelta(days=6),
                       foods="\n".join(foods) or "(none)", goals=json.dumps(goal_lines(diary.goals())),
                       entries="\n".join(entries) or "(nothing)") + left


# ---------------------------------------------------------------- what the brain is told

def _fn(name: str, description: str, properties: dict, required: list[str]) -> dict:
    return {"type": "function", "function": {
        "name": name, "description": description,
        "parameters": {"type": "object", "properties": properties, "required": required}}}


_ONE_SERVING = {k: {"type": "number", "minimum": 0, "description": f"{UNITS[k]} in ONE serving."} for k in MACROS}

_MEAL = {"type": "string", "enum": list(MEALS),
         "description": "The meal it belongs to, if they said it or it is clearly a snack. Left out, the time decides."}

LOG_FOOD_TOOL = _fn(
    "log_food",
    ("Add something the owner ate or drank to their food diary (the ASTRA Health app shows it). Use for 'I had two "
     "parathas', 'log a protein shake', 'add 200 grams of chicken to my lunch'. One call for each different food. "
     "Always give the numbers for one serving: theirs if they said them, otherwise your best estimate for a normal "
     "home portion. If the food is in their My Foods list, Astra uses the saved numbers instead. Only log what they "
     "say they ate, not what they plan or ask about. Afterwards say in a few words what you added with its calories "
     "and protein, and that the numbers are an estimate when they are."),
    {"name": {"type": "string", "description": "Short name of one serving, singular: 'paratha', 'chicken breast, 200 g'."},
     "servings": {"type": "number", "minimum": 0.1, "description": "How many (default 1)."},
     **_ONE_SERVING,
     "they_gave_numbers": {"type": "boolean", "description": "True only if they said the numbers themselves."},
     "meal": _MEAL,
     "when": {"type": "string", "description": "When they ate it, ISO 8601 with UTC offset. Leave out for now."}},
    ["name", *MACROS])

CHANGE_FOOD_TOOL = _fn(
    "change_food",
    ("Correct or delete something already in the owner's food diary: 'make that three parathas', 'the shake was 40 "
     "grams of protein', 'delete the samosa'. Give the id if you have it from log_food or food_summary, otherwise "
     "the food's name and day. Send only what changes. Deleting asks them for a yes by itself."),
    {"action": {"type": "string", "enum": ["edit", "delete"]},
     "id": {"type": "string"},
     "food": {"type": "string", "description": "What it is called in the diary, if you have no id."},
     "day": {"type": "string", "description": "today, yesterday or YYYY-MM-DD, for finding it by name (default today)."},
     "new_name": {"type": "string"},
     "servings": {"type": "number", "minimum": 0.1, "description": "The new number of servings in all."},
     **_ONE_SERVING,
     "meal": _MEAL,
     "when": {"type": "string", "description": "A new time, ISO 8601 with UTC offset."}},
    ["action"])

FOOD_SUMMARY_TOOL = _fn(
    "food_summary",
    ("What the owner ate, their calories, protein, carbs and fat, and how that compares with their daily goals. Use "
     "for 'how much protein have I had?', 'what did I eat yesterday?', 'how was my week?'. For more than one day it "
     "gives each day's total and the average. Answer with what was asked, not every number."),
    {"from_date": {"type": "string", "description": "today, yesterday or YYYY-MM-DD (default today)."},
     "to_date": {"type": "string", "description": "today, yesterday or YYYY-MM-DD, included (default the same day)."}}, [])

SET_FOOD_GOALS_TOOL = _fn(
    "set_food_goals",
    ("Change the owner's daily goals for calories, protein, carbs or fat: 'set my protein goal to 150'. Send only "
     "the ones they named, as the new daily amount; 0 removes one. If they say 'raise it by 20', look up the current "
     "goal with food_summary first. Never choose a goal for them."),
    {k: {"type": "number", "minimum": 0, "description": f"{UNITS[k]} a day."} for k in MACROS}, [])
