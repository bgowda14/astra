"""Small structured Gemini calls behind the second brain:

- facts():    after a conversation turn, which lasting facts are worth keeping
- lessons():  after a correction ("no, I meant…", "from now on…"), how they want things done
- reminder(): "remind me to call mum tomorrow at six" -> task + exact time
- restate():  "remember that my car is blue" -> "Alex's car is blue."

Each returns plain Python data, or an empty result if Gemini is unavailable,
so a failure never breaks the conversation itself.
"""

import json
import logging
import re
from datetime import datetime

from . import config
from .memory import Memory, now

log = logging.getLogger("astra.extract")

WHO = {"sir": f"{config.OWNER_NAME} (addressed as sir)", "ma'am": f"{config.PARTNER_NAME} (addressed as ma'am)"}

_FACTS_PROMPT = """You keep the long-term memory of Astra, the AI assistant of a home. The household: {owner} ("sir") and their partner {partner} ("ma'am").

The speaker in this exchange is {who}. "I", "me" and "my" mean the speaker. Today is {today}.

Exchange:
Speaker: {user}
Astra: {reply}

Extract durable facts worth remembering for weeks or longer: preferences, likes and dislikes, people and relationships, pets, plans and upcoming events, routines, possessions, work, study, decisions.

Do NOT extract: questions, small talk, passing moods ("I'm tired"), general knowledge, things only Astra said, or anything sensitive: passwords, PINs, codes, ID / card / account numbers, immigration or visa status, medical details, exact addresses.

Write each fact as one short third-person sentence that makes sense on its own, using names ("{partner}'s favourite tea is green tea.", "{owner} has a dentist appointment on 2030-01-15."). Turn relative dates into absolute dates.
owner: "sir" or "ma'am" if the fact is about that person, "household" if it's shared or about the home.

Memories that already exist (id: text):
{existing}
If a new fact updates or contradicts one of them, set "replaces" to that id; otherwise null. Don't repeat facts that already exist unchanged.

Return {{"facts": []}} when nothing qualifies, which is common."""

_FACTS_SCHEMA = {
    "type": "object",
    "properties": {"facts": {"type": "array", "items": {
        "type": "object",
        "properties": {
            "owner": {"type": "string", "enum": ["sir", "ma'am", "household"]},
            "text": {"type": "string"},
            "replaces": {"type": "integer", "nullable": True},
        },
        "required": ["owner", "text"],
    }}},
    "required": ["facts"],
}

_LESSONS_PROMPT = """You help Astra, a home AI assistant, learn how the people in its home want things done. The household: {owner} ("sir") and their partner {partner} ("ma'am"). The speaker now is {who}.

What happened just before:
Speaker: {prev_user}
Astra: {prev_reply}
Astra's actions: {prev_actions}

What the speaker says now:
Speaker: {user}
Astra: {reply}
Astra's actions now: {actions}

Did the speaker correct Astra, or say how Astra should do something in future? Examples: "no, I meant the Kannada version" (Astra picked the wrong song), "too bright, I like it at 40" (a preference for how lights are set), "from now on call me Bharath", "next time ask before turning the TV off", "when I say movie mode use purple at 20%".

If so, write each lesson as ONE short instruction Astra can follow next time, general enough to apply again but no broader than what was said, naming the person ("When {owner} asks for a song without saying which version, play the original film version."). Don't make lessons from one-off requests that are not corrections or preferences, from small talk, or from anything sensitive (passwords, health, money). Don't repeat an existing lesson unchanged; if a new one updates one, set "replaces" to its id.

Existing lessons (id: text):
{existing}

Return {{"lessons": []}} when there's nothing to learn, which is common."""

_LESSONS_SCHEMA = {
    "type": "object",
    "properties": {"lessons": {"type": "array", "items": {
        "type": "object",
        "properties": {
            "owner": {"type": "string", "enum": ["sir", "ma'am", "household"]},
            "text": {"type": "string"},
            "replaces": {"type": "integer", "nullable": True},
        },
        "required": ["owner", "text"],
    }}},
    "required": ["lessons"],
}

# Words that suggest a correction or a standing preference; only then is the
# (slower, background) lesson check asked at all.
_FEEDBACK = re.compile(
    r"\b(no|nope|not (?:that|this|the)|wrong|i meant|i mean|i said|i asked|instead|actually|stop|don'?t|do not|"
    r"next time|from now on|in future|in the future|always|never|whenever|when i say|i prefer|i'd rather|"
    r"i like it|too (?:loud|quiet|bright|dark|dim|fast|slow|long|short)|that's not|that is not|not what)\b", re.I)


def sounds_like_feedback(text: str) -> bool:
    return bool(_FEEDBACK.search(text or ""))


_REMINDER_PROMPT = """Today is {today}, time zone {tz}. The speaker said:
"{text}"

Extract the reminder. "task" is what to remind them about, phrased as an instruction to them ("call the dentist"). "due" is when, as ISO 8601 with the UTC offset (e.g. 2026-11-16T18:00:00-07:00). Interpret "tonight" as 8 PM, "this evening" as 6 PM, "in the morning" as 8 AM, "this afternoon" as 3 PM, and times without AM/PM sensibly given the current time. If no time at all is given, set "due" to null."""

_REMINDER_SCHEMA = {
    "type": "object",
    "properties": {"task": {"type": "string"}, "due": {"type": "string", "nullable": True}},
    "required": ["task"],
}


def _today() -> str:
    t = now()
    return t.strftime("%A, %Y-%m-%d, %I:%M %p")


async def _ask_json(agent, prompt: str, schema: dict) -> dict | None:
    if not getattr(agent, "gemini_available", False) or not hasattr(agent, "_get_client"):
        return None
    from google.genai import types
    cfg = types.GenerateContentConfig(
        temperature=0.1, max_output_tokens=600,
        response_mime_type="application/json", response_schema=schema,
        thinking_config=agent._thinking(agent.model))
    for model in [agent.model, *agent.fallbacks]:
        try:
            resp = await agent._get_client().aio.models.generate_content(model=model, contents=prompt, config=cfg)
            return json.loads(resp.text or "{}")
        except Exception as e:  # rate limit, overload, odd output: try the next model
            log.warning("memory call to %s failed: %s", model, str(e)[:160])
    return None


async def facts(agent, title: str, user: str, reply: str, existing: list[Memory]) -> list[dict]:
    listing = "\n".join(f"{m.id}: {m.text}" for m in existing) or "(none)"
    data = await _ask_json(agent, _FACTS_PROMPT.format(
        owner=config.OWNER_NAME, partner=config.PARTNER_NAME,
        who=WHO.get(title, title), today=_today(), user=user, reply=reply or "(nothing yet)",
        existing=listing), _FACTS_SCHEMA)
    out = []
    for f in (data or {}).get("facts", []):
        text = str(f.get("text", "")).strip()
        if len(text.split()) >= 3:
            out.append({"owner": f.get("owner", title), "text": text, "replaces": f.get("replaces")})
    return out


async def lessons(agent, title: str, prev_user: str, prev_reply: str, prev_actions: str,
                  user: str, reply: str, actions: str, existing: list[Memory]) -> list[dict]:
    listing = "\n".join(f"{m.id}: {m.text}" for m in existing) or "(none)"
    data = await _ask_json(agent, _LESSONS_PROMPT.format(
        owner=config.OWNER_NAME, partner=config.PARTNER_NAME, who=WHO.get(title, title),
        prev_user=prev_user or "(nothing)", prev_reply=prev_reply or "(nothing)", prev_actions=prev_actions or "none",
        user=user, reply=reply or "(nothing yet)", actions=actions or "none", existing=listing), _LESSONS_SCHEMA)
    out = []
    for item in (data or {}).get("lessons", []):
        text = str(item.get("text", "")).strip()
        if len(text.split()) >= 4:
            out.append({"owner": item.get("owner", title), "text": text, "replaces": item.get("replaces")})
    return out


async def restate(agent, title: str, fact: str, existing: list[Memory]) -> list[dict]:
    """Something the speaker explicitly asked to remember, as clean facts."""
    found = await facts(agent, title, f"Remember that {fact}", "Noted.", existing)
    if found:
        return found
    name = {"sir": config.OWNER_NAME, "ma'am": config.PARTNER_NAME}.get(title, "The speaker")
    return [{"owner": title, "text": f"{name} said: {fact}", "replaces": None}]


async def reminder(agent, text: str) -> tuple[str, datetime | None] | None:
    t = now()
    data = await _ask_json(agent, _REMINDER_PROMPT.format(today=_today(), tz=t.tzname(), text=text),
                           _REMINDER_SCHEMA)
    if not data or not data.get("task"):
        return None
    from .memory import parse_when
    return str(data["task"]).strip().rstrip("."), parse_when(data.get("due")) if data.get("due") else None
