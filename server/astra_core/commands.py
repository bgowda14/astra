"""Memory commands Astra handles itself, before (or instead of) Gemini:

    "remember that my car is a blue Civic"     -> stored as a memory
    "forget that I like oat milk"              -> that memory is dropped
    "forget the lesson about songs"            -> that lesson is dropped
    "take a note: buy cat food"                -> added to the notes
    "remind me to call the dentist at 3"       -> a reminder, spoken when due
    "cancel the reminder about the dentist"    -> cancelled

Each returns what Astra should say, or None if the words aren't a command.
"""

import asyncio
import re
import secrets
from datetime import datetime, timedelta

from . import config, extract, knowledge
from .memory import Brain, in_future, now
from .safety import gate

_FORGET = re.compile(r"^(?:hey\s+)?(?:astra[,\s]+)?(?:please\s+)?forget\s+(?:that\s+|about\s+|the fact that\s+)?(?P<what>.+)$", re.I)
_RULE = re.compile(r"^(?:the\s+|that\s+)?(?:lesson|rule)s?\s+(?:about|for|on)\s+(?P<what>.+)$", re.I)
_NOTE = re.compile(r"^(?:hey\s+)?(?:astra[,\s]+)?(?:please\s+)?(?:take|make|add|write)\s+(?:a\s+)?note(?:\s+that)?[:,]?\s+(?P<what>.+)$"
                   r"|^note(?:\s+that)?[:,]\s*(?P<what2>.+)$", re.I)
_REMIND = re.compile(r"\bremind\s+(?:me|us|him|her)\b", re.I)
_CANCEL = re.compile(r"\b(?:cancel|delete|remove|clear)\b.*\breminder\b(?:\s+(?:about|for|to)\s+(?P<what>.+))?", re.I)
_NAMES = "|".join(re.escape(n.lower()) for n in (config.OWNER_NAME, config.PARTNER_NAME))
_ABOUT_MEMORY = re.compile(rf"\bwhat (?:do|else do) you (?:remember|know) about (?:me|us|her|him|{_NAMES})\b"
                           r"|\bwhat have you (?:learned|remembered)\b", re.I)


_TV_LEAD = re.compile(r"^(?:(?:hey|ok|okay|astra|please|can you|could you|would you)\s+)+")
_TV_TAIL = re.compile(r"(?:\s+(?:please|astra|now|for me))+$")
# Whole sentences only, so "is the TV on?" or "play Suits on the TV" still reach the brain.
_TV_PHRASES = [(re.compile(pattern), action) for pattern, action in (
    (r"(?:turn|switch|power) on (?:the )?tv|(?:turn|switch|power) (?:the )?tv on|(?:the )?tv on", ("power", "on")),
    (r"(?:turn|switch|power) off (?:the )?tv|(?:turn|switch|power) (?:the )?tv off|(?:the )?tv off", ("power", "off")),
    (r"(?:turn )?(?:the )?tv (?:volume )?up|(?:turn up|increase|raise) (?:the )?tv(?: volume)?"
     r"|(?:turn )?(?:up )?(?:the )?volume up on (?:the )?tv|turn up the volume on (?:the )?tv"
     r"|(?:turn )?(?:the )?(?:tv )?volume up on (?:the )?tv|(?:turn )?(?:the )?tv volume up"
     r"|(?:make )?(?:the )?tv louder|(?:the )?tv volume louder", ("volume", "up")),
    (r"(?:turn )?(?:the )?tv (?:volume )?down|(?:turn down|decrease|lower|reduce) (?:the )?tv(?: volume)?"
     r"|(?:turn )?(?:the )?volume down on (?:the )?tv|turn down the volume on (?:the )?tv"
     r"|(?:turn )?(?:the )?tv volume down"
     r"|(?:make )?(?:the )?tv (?:quieter|softer)|(?:the )?tv volume quieter", ("volume", "down")),
    (r"(?:set )?(?:the )?tv volume (?:to |at )?(?P<level>\d{1,3})(?: percent)?", ("volume", "level")),
    (r"mute (?:the )?tv|(?:the )?tv mute", ("volume", "mute")),
    (r"unmute (?:the )?tv|(?:the )?tv unmute", ("volume", "unmute")),
    (r"pause (?:the )?tv|(?:the )?tv pause|pause (?:it |this )?on (?:the )?tv", ("key", "pause")),
    (r"(?:play|resume|unpause) (?:the )?tv|(?:the )?tv (?:play|resume)|(?:resume|unpause) (?:it |this )?on (?:the )?tv",
     ("key", "play")),
    (r"(?:the )?tv home(?: screen)?|(?:go )?(?:to )?home on (?:the )?tv|go to (?:the )?tv home(?: screen)?",
     ("key", "home")),
)]
# Without the word "TV" these mean the phone's music, unless the TV is what's playing.
_BARE = {"pause": ("key", "pause"), "pause it": ("key", "pause"), "play": ("key", "play"),
         "resume": ("key", "play"), "louder": ("volume", "up"), "volume up": ("volume", "up"),
         "turn it up": ("volume", "up"), "quieter": ("volume", "down"), "volume down": ("volume", "down"),
         "turn it down": ("volume", "down")}


def _plain(text: str) -> str:
    words = re.sub(r"\bt\.? ?v\b\.?", "tv", text.lower().replace("television", "tv").replace("telly", "tv"))
    words = " ".join(re.sub(r"[^a-z0-9' ]+", " ", words).split())
    return _TV_TAIL.sub("", _TV_LEAD.sub("", words))


_LAMPS = r"(?:(?:my|the|both|all(?: the)?) )?(?:lights?|lamps?|bulbs?)"
_SYNC = r"(?:sync|synch|syncing|synching|synced|match|matching|follow|following)"
_SYNC_ON = re.compile(
    rf"(?:start )?{_SYNC} {_LAMPS}(?: up)? (?:with|to) (?:the |my )?tv(?: colou?rs?)?"
    rf"|(?:make|have|let) {_LAMPS} (?:sync|match|follow) (?:with |to )?(?:the |my )?tv(?: colou?rs?)?"
    rf"|(?:turn on|start|switch on|enable) (?:the )?(?:tv )?(?:light|lights|lamp|ambient|ambilight) sync(?:ing)?"
    rf"|(?:turn on|start|switch on|enable) (?:the )?tv sync|(?:tv )?(?:light|lights|ambient) sync on|ambilight(?: mode)?(?: on)?")
_SYNC_OFF = re.compile(
    rf"(?:stop|end|quit) {_SYNC} {_LAMPS}(?: (?:with|to) (?:the |my )?tv)?"
    rf"|(?:stop|end) (?:the )?(?:tv )?(?:light|lights|lamp|ambient|ambilight) sync(?:ing)?|(?:stop|end) (?:the )?tv sync(?:ing)?"
    rf"|(?:turn off|switch off|disable) (?:the )?(?:tv )?(?:light|lights|lamp|ambient|ambilight|tv) sync(?:ing)?"
    rf"|(?:tv )?(?:light|lights|ambient) sync off|ambilight(?: mode)? off"
    rf"|(?:unsync|desync) {_LAMPS}(?: from (?:the )?tv)?"
    rf"|stop {_LAMPS} (?:from )?{_SYNC}(?: (?:with|to) (?:the |my )?tv)?")


def light_sync_command(text: str) -> bool | None:
    """True for "sync my lights with the TV", False for "stop syncing my lights", else None."""
    said = _plain(text).replace("tv's", "tv")
    if _SYNC_OFF.fullmatch(said):
        return False
    if _SYNC_ON.fullmatch(said):
        return True
    return None


def tv_command(text: str) -> tuple[str, str, int | None] | None:
    """(action, value, level) for a short TV command that needs no thinking."""
    said = _plain(text)
    for pattern, (action, value) in _TV_PHRASES:
        m = pattern.fullmatch(said)
        if m:
            return action, value, int(m.group("level")) if value == "level" else None
    return None


def is_bare_media_command(text: str) -> bool:
    return _plain(text) in _BARE


def bare_tv_command(text: str, now: dict | None, phone_playing: bool) -> tuple[str, str, int | None] | None:
    """"Pause" or "louder" go to the TV only when it is on, says it is playing
    something, and the music on the phone isn't."""
    found = _BARE.get(_plain(text))
    if not found or phone_playing or not now or now.get("power") != "on":
        return None
    state = (now.get("playing") or {}).get("state")
    wanted = ("paused",) if found == ("key", "play") else ("playing", "buffering")
    return (*found, None) if state in wanted else None


_COUNTS = {"a": 1, "an": 1, "the": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6}
_COIN = re.compile(r"(?:(?:flip|toss) (?:a |the )?coin|(?:do |give me )?(?:a )?coin (?:flip|toss)|heads or tails)"
                   r"(?: again)?")
_DICE = re.compile(rf"(?:roll|role|throw) (?:(?P<count>{'|'.join(_COUNTS)}|\d{{1,2}}) )?"
                   r"(?:(?:(?P<sides>\d{1,4}|six|twenty)[ -]?sided )?(?:die|dice)|d(?P<d>\d{1,4}))(?: again)?")
MAX_DICE, MAX_SIDES = 10, 1000


def flip_coin() -> str:
    return secrets.choice(("Heads.", "Tails."))


def roll_dice(count: int = 1, sides: int = 6) -> str | None:
    """None if that's more dice or sides than Astra will say out loud."""
    if not (1 <= count <= MAX_DICE and 2 <= sides <= MAX_SIDES):
        return None
    rolls = [secrets.randbelow(sides) + 1 for _ in range(count)]
    if count == 1:
        return f"You rolled {rolls[0]}."
    listed = ", ".join(map(str, rolls[:-1]))
    return f"You rolled {listed} and {rolls[-1]}, {sum(rolls)} in total."


def chance_command(text: str) -> str | None:
    """"Flip a coin" or "roll a die": decided here, so the AI never picks the result."""
    said = _plain(text)
    if _COIN.fullmatch(said):
        return flip_coin()
    m = _DICE.fullmatch(said)
    if not m:
        return None
    count, sides = m.group("count") or "one", m.group("sides") or m.group("d") or "6"
    return roll_dice(_COUNTS[count] if count in _COUNTS else int(count),
                     {"six": 6, "twenty": 20}.get(sides) or int(sides))


def asks_about_memory(text: str) -> bool:
    return bool(_ABOUT_MEMORY.search(text))


def when(dt: datetime) -> str:
    """'at 6:00 PM', 'tomorrow at 9:30 AM', 'on Friday at 8:00 AM'."""
    today = now().date()
    clock = dt.strftime("%I:%M %p").lstrip("0")
    if dt.date() == today:
        return f"at {clock}"
    if dt.date() == today + timedelta(days=1):
        return f"tomorrow at {clock}"
    if dt.date() < today + timedelta(days=7):
        return f"on {dt:%A} at {clock}"
    return f"on {dt:%B} {dt.day} at {clock}"


def _ask_to_forget(owner: str, found, drop, done: str) -> str:
    async def run() -> str:
        await asyncio.to_thread(drop, found)
        return done

    short = found.text.rstrip(".")
    return gate.ask(owner, "forget", {"text": short}, f"Forget this: \u201c{short}\u201d? Yes or no?", run)


def ask_to_cancel(owner: str, brain: Brain, found) -> str:
    async def run() -> str:
        await asyncio.to_thread(brain.drop_reminder, found)
        return f"Cancelled the reminder to {found.text}."

    return gate.ask(owner, "cancel_reminder", {"about": found.text},
                    f"Cancel the reminder to {found.text}, {when(found.due)}? Yes or no?", run)


# Set by main: called with (owner, task, due) after a reminder is saved (e.g. to copy it to Apple Reminders).
on_reminder_added = None


async def _added(title, task, due) -> None:
    if on_reminder_added:
        await on_reminder_added(title, task, due)


async def handle(text: str, title: str | None, session, brain: Brain, agent) -> str | None:
    owners = [title, "household"] if title else []

    # Waiting for the time of a reminder asked for a moment ago.
    if session.pending_reminder and title:
        task = session.pending_reminder
        session.pending_reminder = None
        parsed = await extract.reminder(agent, f"remind me to {task} {text}")
        if parsed and parsed[1] and in_future(parsed[1]):
            await asyncio.to_thread(brain.add_reminder, title, task, parsed[1])
            await _added(title, task, parsed[1])
            return f"Done. I'll remind you to {task} {when(parsed[1])}."
        return "Sorry, I didn't catch a time, so I haven't set it. Just ask again with the time."

    fact = knowledge.parse_remember(text)
    if fact:
        if not title:
            return session.ask_passphrase(text)
        related = await asyncio.to_thread(brain.recall, fact, owners, 8, 0.3)
        for f in await extract.restate(agent, title, fact, related):
            ids = {m.id for m in related}
            await asyncio.to_thread(brain.add, f["owner"], f["text"], "told",
                                    f["replaces"] if f["replaces"] in ids else None)
        return "Noted. I'll remember that."

    m = _FORGET.match(text.strip())
    if m:
        if not title:
            return session.ask_passphrase(text)
        what = m.group("what")
        rule = _RULE.match(what)
        if rule:   # "forget the lesson about songs": only the lessons
            found = await asyncio.to_thread(brain.find_lesson, rule.group("what"), owners)
            if not found:
                return "I don't have a lesson like that."
            return _ask_to_forget(title, found, brain.drop_lesson, "Done, I'll stop doing it that way.")
        found = await asyncio.to_thread(brain.find_memory, what, owners)
        if found:
            return _ask_to_forget(title, found, brain.drop_memory, "Done, I've forgotten that.")
        found = await asyncio.to_thread(brain.find_lesson, what, owners)
        if found:
            return _ask_to_forget(title, found, brain.drop_lesson, "Done, I've forgotten that.")
        return "I don't have anything like that remembered."

    m = _NOTE.match(text.strip())
    if m:
        await asyncio.to_thread(brain.add_note, title, (m.group("what") or m.group("what2")).strip())
        return "Noted."

    m = _CANCEL.search(text)
    if m:
        if not title:
            return session.ask_passphrase(text)
        found = await asyncio.to_thread(brain.find_reminder, m.group("what") or text, owners)
        if not found:
            return "I couldn't find a reminder like that."
        return ask_to_cancel(title, brain, found)

    if _REMIND.search(text):
        if not title:
            return session.ask_passphrase(text)
        parsed = await extract.reminder(agent, text)
        if not parsed:
            return "Sorry, I couldn't set that reminder just now. Please try again in a moment."
        task, due = parsed
        if due is None:
            session.pending_reminder = task
            return "When should I remind you?"
        if not in_future(due):
            return "That time has already passed. When should I remind you instead?"
        await asyncio.to_thread(brain.add_reminder, title, task, due)
        await _added(title, task, due)
        return f"I'll remind you to {task} {when(due)}."

    return None
