"""What to do with something heard by an always-listening speaker (the Echo Dot
to come). Phones and the Mac don't use this: they have a button or their own
wake word. Nothing here touches audio; it decides from the recognised words.
"""

from __future__ import annotations

import re

STOP_WORDS = ("stop", "stop it", "bas", "ruko")
FOLLOW_UP_S = 8.0      # after a reply, how long no wake word is needed
ECHO_TAIL_S = 1.0      # her own voice can still arrive just after she finishes
_WAKE = re.compile(r"^(?:(?:hey|ok|okay) )?(?:astra|astro|ostra|astrah)\b ?")


def _words(text: str) -> str:
    return " ".join(re.sub(r"[^a-z0-9]+", " ", text.lower()).split())


def is_stop(text: str) -> bool:
    return _WAKE.sub("", _words(text)) in STOP_WORDS


def is_own_voice(heard: str, said: str) -> bool:
    """True when what was heard is mostly Astra's own reply coming back."""
    words, mine = _words(heard).split(), set(_words(said).split())
    return bool(words) and sum(w in mine for w in words) / len(words) >= 0.8


def decide(heard: str, speaking: bool, saying: str = "", since_reply: float | None = None) -> str:
    """"stop", "request" or "ignore".

    speaking:    Astra is talking right now.
    saying:      the reply she is saying, or just said.
    since_reply: seconds since she finished, or None if she hasn't replied."""
    words = _words(heard)
    if not words:
        return "ignore"
    just_spoke = speaking or (since_reply is not None and since_reply < ECHO_TAIL_S)
    if is_stop(words):
        return "stop" if speaking or (since_reply is not None and since_reply < FOLLOW_UP_S) else "ignore"
    if just_spoke and is_own_voice(words, saying):
        return "ignore"
    if _WAKE.match(words):
        return "request"
    if not speaking and since_reply is not None and since_reply < FOLLOW_UP_S:
        return "request"
    return "ignore"
