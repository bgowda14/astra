"""Astra's brain: Gemini with a home-assistant personality, streaming replies.

Each connected phone gets its own short-term Conversation (recent turns). The
long-term second brain (facts, preferences, vault) arrives in M4 and will add
recalled memories to the system prompt here.
"""

import json
import logging
import time
from collections.abc import AsyncIterator
from datetime import datetime
from pathlib import Path

from . import config, knowledge, voiceauth

log = logging.getLogger("astra.agent")

PERSONA_FILE = Path(__file__).with_name("persona.md")

# How to address whoever is speaking. Names reach Gemini only through the
# household notes in ~/astra-data/knowledge (the user asked for that).
ADDRESS_KNOWN = ('You are speaking with the person you address as "{title}". This is the start of the '
                 'conversation: address them as "{title}" once in this reply.')
ADDRESS_KNOWN_LATER = ('You are speaking with the person you address as "{title}". You have already '
                       'addressed them by title in this conversation, so do not say "{title}" in this '
                       'reply; just answer naturally.')
NAMES = {"sir": config.OWNER_NAME, "ma'am": config.PARTNER_NAME}
ADDRESS_PLAIN = ('You are speaking with {name}. Don\'t use titles like "sir" or "ma\'am" at all. '
                 'Use {name}\'s name only now and then, where a person naturally would (a greeting, '
                 'or to soften news), never in every reply.')
ADDRESS_UNKNOWN = (
    "You don't recognise this voice: it may be a guest, or the voice wasn't clear enough. "
    'Be friendly and helpful. Don\'t share personal '
    "information about the household, and decline anything sensitive (email, messages, the "
    "camera, personal memories). If they want something personal, say you're not sure who's speaking and ")
ASK_PASSPHRASE = ("ask \"What's your passphrase?\" (just that; never repeat a passphrase back or ask them to spell it).")
ASK_AGAIN = "ask them to say it again, a little closer to the phone. Never ask for a passphrase: none is set."

# Spoken when something goes wrong, keyed by error code.
SPOKEN_ERRORS = {
    "no_key": "My brain doesn't have its Gemini key yet, so I can only do the basics for now.",
    "bad_key": "My Gemini key isn't working. It may need to be replaced.",
    "rate_limited": "I've hit my free limit for the moment. Give me a minute and ask again.",
    "unavailable": "Google's AI service isn't responding properly right now. Try again in a moment.",
    "slow": "Google's AI service is very slow at the moment, so I couldn't get an answer. Try again shortly.",
    "empty": "Sorry, I lost my train of thought. Could you say that again?",
}


class AgentError(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code
        self.spoken = SPOKEN_ERRORS.get(code, SPOKEN_ERRORS["unavailable"])


class Conversation:
    """Recent turns with one phone. Forgets after a long pause."""

    MAX_TURNS = 12           # user+model pairs kept as context
    IDLE_RESET_S = 30 * 60   # a new conversation after 30 quiet minutes

    def __init__(self) -> None:
        self.turns: list[tuple[str, str]] = []
        self.last_active = 0.0

    def history(self) -> list[tuple[str, str]]:
        if time.time() - self.last_active > self.IDLE_RESET_S:
            self.turns.clear()
        return list(self.turns)

    def add(self, user: str, reply: str) -> None:
        self.turns.append((user, reply))
        self.turns = self.turns[-self.MAX_TURNS:]
        self.last_active = time.time()


def system_prompt(now: datetime | None = None, title: str | None = "sir",
                  notes: str | None = None, use_title: bool = True,
                  memories: str = "", reminders: str = "", lights: str = "", day: str = "",
                  lessons: str = "") -> str:
    """The persona (re-read each time, so edits to persona.md apply at once),
    who's speaking, what Astra knows about the household, and the current
    time. title=None means an unknown voice, which gets no household notes."""
    now = (now or datetime.now()).astimezone()
    stamp = now.strftime("%A, %B %d, %Y, %I:%M %p").replace(" 0", " ")
    if not title:
        address = ADDRESS_UNKNOWN + (ASK_PASSPHRASE if voiceauth.is_set() else ASK_AGAIN)
    else:
        if config.USE_TITLES:
            address = (ADDRESS_KNOWN if use_title else ADDRESS_KNOWN_LATER).format(title=title)
        else:
            address = ADDRESS_PLAIN.format(name=NAMES.get(title, "a member of the household"))
    if not title:
        notes_text = "(Hidden: you don't recognise this voice.)"
    else:
        if notes is None:
            notes = knowledge.load()
        notes_text = notes or "(Nothing yet.)"
    note = f" ({config.OWNER_NAME} is {config.OWNER_NOTE})" if config.OWNER_NOTE else ""
    persona = (PERSONA_FILE.read_text(encoding="utf-8")
               .replace("{{OWNER}}", config.OWNER_NAME)
               .replace("{{PARTNER}}", config.PARTNER_NAME)
               .replace("{{OWNER_NOTE}}", note)
               .replace("{{MAIL_FOCUS}}", config.MAIL_FOCUS or "priority")
               .replace("{{ADDRESS}}", address)
               .replace("{{KNOWLEDGE}}", notes_text)
               .replace("{{MEMORIES}}", (memories or "(Nothing relevant.)") if title else "(Hidden.)")
               .replace("{{LESSONS}}", (lessons or "(None yet.)") if title else "(Hidden.)")
               .replace("{{REMINDERS}}", (reminders or "(None.)") if title else "(Hidden.)")
               .replace("{{LIGHTS}}", lights or "No lights set up.")
               .replace("{{DAY}}", day if (day and title == "sir") else
                        f"(Only shown to {config.OWNER_NAME}'s recognised voice.)" if title != "sir" else "(Not connected yet.)"))
    return f"{persona}\n\nRight now it is {stamp} ({now.tzname()})."


FIRST_WORDS_TIMEOUT_S = 18.0  # Gemini can be slow when Google is busy; wait, don't give up early
RETRY_NEXT_MODEL = {404, 500, 503, 504}  # overloaded / retired / broken -> try the backup


class Agent:
    def __init__(self, api_key: str | None = None, model: str | None = None,
                 fallbacks: list[str] | None = None) -> None:
        self.model = model or config.GEMINI_MODEL
        self.fallbacks = fallbacks if fallbacks is not None else ([] if model else config.GEMINI_FALLBACKS)
        self._key = api_key if api_key is not None else config.GEMINI_API_KEY
        self._client = None
        self._levels: dict[str, str] = {}
        self.last_model = self.model
        self._openai = None
        self._openai_effort: str | None = "none"   # lowest reasoning the model accepts (see _stream_openai)
        # Things the brain can do in the home: {name: (OpenAI tool schema, async handler(args) -> dict)}.
        # Filled in by main.py (e.g. set_lights). Only the OpenAI brain uses them.
        self.tools: dict[str, tuple[dict, object]] = {}
        self.on_tool = None   # called with (name, args) before each tool runs (main.py notes the turn's actions)
        self.on_result = None  # called with (name, args, result) after it (main.py logs it)

    @property
    def available(self) -> bool:
        return bool(self._key) or self.openai_on

    @property
    def gemini_available(self) -> bool:
        return bool(self._key)

    @property
    def openai_on(self) -> bool:
        """OpenAI is the main brain when a key and a model are configured."""
        return bool(config.OPENAI_API_KEY and config.OPENAI_MODEL)

    @property
    def brain_name(self) -> str:
        return f"openai:{config.OPENAI_MODEL}" if self.openai_on else self.model

    def _get_client(self):
        if self._client is None:
            from google import genai
            self._client = genai.Client(api_key=self._key)
        return self._client

    # Some models refuse MINIMAL thinking; remember the lowest one each accepts.
    _THINKING_LEVELS = ["MINIMAL", "LOW"]

    def _thinking(self, model: str):
        """As little "thinking" as the model allows, so the first words arrive
        fast enough to speak. Gemini 2.x uses a budget, 3.x a level."""
        from google.genai import types
        if model.startswith("gemini-2"):
            return types.ThinkingConfig(thinking_budget=0)
        level = self._levels.get(model, self._THINKING_LEVELS[0])
        return types.ThinkingConfig(thinking_level=types.ThinkingLevel[level])

    def _raise_thinking(self, model: str) -> bool:
        """Step this model up one thinking level. False if there's none left."""
        current = self._levels.get(model, self._THINKING_LEVELS[0])
        i = self._THINKING_LEVELS.index(current)
        if i + 1 >= len(self._THINKING_LEVELS):
            return False
        self._levels[model] = self._THINKING_LEVELS[i + 1]
        log.info("model %s: thinking level -> %s", model, self._levels[model])
        return True

    async def stream_reply(self, conversation: Conversation, text: str,
                           title: str | None = "sir", use_title: bool = True,
                           memories: str = "", reminders: str = "", lights: str = "",
                           day: str = "", lessons: str = "") -> AsyncIterator[str]:
        """Yields reply text as Gemini produces it, addressing the speaker by
        `title` (None = unrecognised voice). If a model is overloaded, retired
        or too slow to start, quietly tries the next one."""
        if not self.available:
            raise AgentError("no_key")

        prompt = system_prompt(title=title, use_title=use_title, memories=memories, reminders=reminders,
                               lights=lights, day=day, lessons=lessons)

        # Main brain: OpenAI (the user's paid credit). If it can't start an
        # answer (no credit left, outage, too slow), fall back to Gemini.
        if self.openai_on:
            started = False
            try:
                async for piece in self._stream_openai(conversation.history(), text, prompt):
                    started = True
                    yield piece
                self.last_model = f"openai:{config.OPENAI_MODEL}"
                return
            except AgentError as e:
                if started or not self.gemini_available:
                    raise
                log.warning("openai couldn't answer (%s); falling back to Gemini", e.code)

        from google.genai import types

        contents = []
        for user, reply in conversation.history():
            contents.append(types.Content(role="user", parts=[types.Part(text=user)]))
            contents.append(types.Content(role="model", parts=[types.Part(text=reply)]))
        contents.append(types.Content(role="user", parts=[types.Part(text=text)]))

        models = [self.model, *[m for m in self.fallbacks if m != self.model]]
        last_error: AgentError | None = None
        for model in models:
            while True:
                started = False
                try:
                    async for piece in self._stream_one(model, contents, prompt):
                        started = True
                        yield piece
                    self.last_model = model
                    return
                except _ThinkingUnsupported:
                    if self._raise_thinking(model):
                        continue  # same model, one level up
                    last_error = AgentError("unavailable")
                    break
                except _RetryNext as e:
                    if started:
                        raise AgentError("unavailable") from e
                    log.warning("model %s unusable (%s); trying next", model, e)
                    last_error = AgentError("unavailable")
                    break
        raise last_error or AgentError("unavailable")

    async def _stream_one(self, model: str, contents, prompt: str) -> AsyncIterator[str]:
        import asyncio

        from google.genai import errors, types

        cfg = types.GenerateContentConfig(
            system_instruction=prompt,
            temperature=0.7,
            max_output_tokens=500,
            thinking_config=self._thinking(model),
        )
        try:
            stream = await asyncio.wait_for(
                self._get_client().aio.models.generate_content_stream(model=model, contents=contents, config=cfg),
                FIRST_WORDS_TIMEOUT_S)
            chunks = stream.__aiter__()
            first = True
            while True:
                try:
                    chunk = await (asyncio.wait_for(chunks.__anext__(), FIRST_WORDS_TIMEOUT_S) if first
                                   else chunks.__anext__())
                except StopAsyncIteration:
                    return
                if chunk.text:
                    first = False
                    yield chunk.text
        except TimeoutError as e:
            # Slow, not broken: the backup models are slower still, so don't
            # cascade through them (that only made the wait longer).
            log.warning("gemini %s: no words after %.0fs", model, FIRST_WORDS_TIMEOUT_S)
            raise AgentError("slow") from e
        except errors.APIError as e:
            log.warning("gemini %s error %s: %s", model, e.code, e.message)
            if e.code == 429:
                raise AgentError("rate_limited") from e
            if e.code in (400, 401, 403) and "key" in str(e.message).lower():
                raise AgentError("bad_key") from e
            if e.code == 400 and "thinking level" in str(e.message).lower():
                raise _ThinkingUnsupported() from e
            if e.code in RETRY_NEXT_MODEL or e.code == 400:
                raise _RetryNext(f"{e.code}") from e
            raise AgentError("unavailable") from e
        except (AgentError, _RetryNext, _ThinkingUnsupported):
            raise
        except Exception as e:  # network trouble
            log.warning("gemini call failed: %r", e)
            raise _RetryNext(repr(e)) from e


    async def _stream_openai(self, history: list[tuple[str, str]], text: str, prompt: str) -> AsyncIterator[str]:
        """Streams a reply from OpenAI's Chat Completions API."""
        import asyncio

        import openai

        if self._openai is None:
            self._openai = openai.AsyncOpenAI(api_key=config.OPENAI_API_KEY, timeout=30, max_retries=0)
        messages = [{"role": "system", "content": prompt}]
        for user, reply in history:
            messages += [{"role": "user", "content": user}, {"role": "assistant", "content": reply}]
        messages.append({"role": "user", "content": text})

        model = config.OPENAI_MODEL
        rounds = 0
        while True:
            extra = {"reasoning_effort": self._openai_effort} if self._openai_effort else {}
            if self.tools and rounds < 3:
                extra["tools"] = [schema for schema, _ in self.tools.values()]
            try:
                stream = await asyncio.wait_for(self._openai.chat.completions.create(
                    model=model, messages=messages, stream=True, max_completion_tokens=800, **extra),
                    FIRST_WORDS_TIMEOUT_S)
                chunks = stream.__aiter__()
                first = True
                calls: dict[int, dict] = {}
                while True:
                    try:
                        chunk = await (asyncio.wait_for(chunks.__anext__(), FIRST_WORDS_TIMEOUT_S) if first
                                       else chunks.__anext__())
                    except StopAsyncIteration:
                        break
                    if not chunk.choices:
                        continue
                    delta = chunk.choices[0].delta
                    if delta.content:
                        first = False
                        yield delta.content
                    for tc in delta.tool_calls or []:   # a tool call arrives in pieces
                        first = False
                        c = calls.setdefault(tc.index, {"id": "", "name": "", "args": ""})
                        c["id"] = tc.id or c["id"]
                        if tc.function and tc.function.name:
                            c["name"] = tc.function.name
                        if tc.function and tc.function.arguments:
                            c["args"] += tc.function.arguments
                if not calls:
                    return
                # The brain wants to act: run the tools, give it the results,
                # and let it say what it did.
                rounds += 1
                messages.append({"role": "assistant", "content": None, "tool_calls": [
                    {"id": c["id"], "type": "function", "function": {"name": c["name"], "arguments": c["args"] or "{}"}}
                    for c in calls.values()]})
                for c in calls.values():
                    result = await self._run_tool(c["name"], c["args"])
                    messages.append({"role": "tool", "tool_call_id": c["id"], "content": json.dumps(result)})
                continue
            except openai.BadRequestError as e:
                # Reasoning models want as little "thinking" as possible for
                # speed; step through the levels this model accepts, or drop
                # the setting for models that don't reason at all.
                msg = str(e).lower()
                if "reasoning_effort" in msg or "reasoning effort" in msg:
                    order = ["none", "minimal", "low", None]
                    self._openai_effort = order[order.index(self._openai_effort) + 1]
                    log.info("openai %s: reasoning_effort -> %s", model, self._openai_effort)
                    continue
                log.warning("openai %s bad request: %s", model, str(e)[:200])
                raise AgentError("unavailable") from e
            except openai.AuthenticationError as e:
                raise AgentError("bad_key") from e
            except openai.RateLimitError as e:
                log.warning("openai rate limit / quota: %s", str(e)[:200])
                raise AgentError("rate_limited") from e
            except TimeoutError as e:
                log.warning("openai %s: no words after %.0fs", model, FIRST_WORDS_TIMEOUT_S)
                raise AgentError("slow") from e
            except openai.APIError as e:
                log.warning("openai %s error: %s", model, str(e)[:200])
                raise AgentError("unavailable") from e


    async def _run_tool(self, name: str, raw_args: str) -> dict:
        entry = self.tools.get(name)
        if entry is None:
            return {"ok": False, "error": f"no tool called {name}"}
        try:
            args = json.loads(raw_args or "{}")
        except ValueError:
            return {"ok": False, "error": "arguments weren't valid JSON"}
        if self.on_tool:
            self.on_tool(name, args)
        try:
            log.info("brain uses %s %s", name, args)
            result = await entry[1](args)
        except Exception as e:
            log.exception("tool %s failed", name)
            result = {"ok": False, "error": str(e)}
        if self.on_result:
            self.on_result(name, args, result)
        return result


class _RetryNext(Exception):
    """This model can't answer right now; the next one might."""


class _ThinkingUnsupported(Exception):
    """The model rejected our thinking level; try it one level higher."""


def log_turn(data_dir: Path, client: str, user: str, reply: str, model: str,
             speaker: str | None = None) -> None:
    """Append every exchange to a daily JSONL file: raw material for the
    second brain (M4). Stays on the server's SSD."""
    folder = data_dir / "conversations"
    folder.mkdir(parents=True, exist_ok=True)
    now = datetime.now().astimezone()
    line = {"t": now.isoformat(timespec="seconds"), "client": client, "speaker": speaker or "unknown",
            "user": user, "astra": reply, "model": model}
    with open(folder / f"{now:%Y-%m-%d}.jsonl", "a", encoding="utf-8") as f:
        f.write(json.dumps(line, ensure_ascii=False) + "\n")
