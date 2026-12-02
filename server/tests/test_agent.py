import zlib
import base64
from datetime import datetime

import pytest
from fastapi.testclient import TestClient

from astra_core import agent as agent_mod
from astra_core import main
from astra_core.agent import AgentError, Conversation, system_prompt
from astra_core.memory import Brain
import numpy as np


class FakeAgent:
    model = "fake"
    last_model = "fake"
    available = True

    def __init__(self, chunks=None, error=None):
        self.chunks = chunks or ["Hello ", "there."]
        self.error = error
        self.seen = []

    async def stream_reply(self, conversation, text, title="sir", use_title=True, memories="", reminders="", lights="", day="", lessons=""):
        self.memories_seen = getattr(self, "memories_seen", []) + [memories]
        self.seen.append((conversation.history(), text, title))
        self.use_title = getattr(self, "use_title_log", [])
        self.use_title.append(use_title)
        self.use_title_log = self.use_title
        if self.error:
            raise AgentError(self.error)
        for c in self.chunks:
            yield c


class FakeEmbedder:
    """Bag-of-words vectors: texts sharing words score close, like the real model."""

    DIM = 256

    def _vec(self, text):
        import re
        v = np.zeros(self.DIM, dtype=np.float32)
        for w in re.findall(r"[a-z']+", text.lower()):
            if len(w) > 2:
                v[zlib.crc32(w.encode()) % self.DIM] += 1   # stable across runs, unlike hash()
        n = np.linalg.norm(v)
        return v / n if n else v

    def documents(self, texts):
        return np.stack([self._vec(t) for t in texts])

    def query(self, text):
        return self._vec(text)


class FakeVoice:
    ready = True

    def load(self, *args):
        pass

    async def speak(self, text):
        return b"WAV:" + text.encode()


class FakeSpeakers:
    """Recognises audio b"sir..." as sir and b"maam..." as ma'am."""

    ready = True

    def __init__(self, enrolled=()):
        self.prints = {t: None for t in enrolled}

    @property
    def enrolled(self):
        return list(self.prints)

    def load(self):
        pass

    def embed(self, pcm):
        return pcm.decode() if pcm else None

    threshold = 0.5

    def best(self, emb):
        """'sir-voice' scores 0.9; 'sir-voice@0.6' scores 0.6 (an unsure match)."""
        if emb is None:
            return None, 0.0
        title = "sir" if emb.startswith("sir") else "ma'am" if emb.startswith("maam") else None
        score = float(emb.split("@", 1)[1]) if "@" in emb else 0.9
        return (title, score) if title in self.prints else (None, 0.0)

    def identify(self, emb):
        title, score = self.best(emb)
        return (title if score >= self.threshold else None), score

    def enroll(self, title, samples):
        self.prints[title] = samples


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    monkeypatch.setattr(main, "brain", Brain(tmp_path, FakeEmbedder()))
    with TestClient(main.app) as c:
        yield c


def collect(ws):
    """Read messages until the reply finishes."""
    out = []
    while True:
        m = ws.receive_json()
        out.append(m)
        if m["type"] in ("reply_done", "reply_error"):
            return out


def test_utterance_streams_reply_and_logs(client, monkeypatch, tmp_path):
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "hello", "client": "test-phone"})
        ws.receive_json()
        ws.send_json({"type": "utterance", "id": "a1", "text": "hi"})
        msgs = collect(ws)
    assert [m["type"] for m in msgs] == ["reply_delta", "reply_delta", "reply_audio", "reply_done"]
    audio = msgs[2]
    assert audio["text"] == "Hello there." and base64.b64decode(audio["audio"]) == b"WAV:Hello there."
    assert msgs[-1] == {"type": "reply_done", "id": "a1", "text": "Hello there.", "title": "sir", "audio_chunks": 1}
    turns = main.brain.recent_turns()
    assert len(turns) == 1 and turns[0]["client"] == "test-phone" and turns[0]["astra"] == "Hello there."


def b64(s: str) -> str:
    return base64.b64encode(s.encode()).decode()


def test_everyone_is_sir_until_someone_enrolls(client, monkeypatch):
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "hi", "audio": b64("maam-voice")})
        assert collect(ws)[-1]["title"] == "sir"


def test_recognised_voices_get_their_title_and_strangers_none(client, monkeypatch):
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=["sir", "ma'am"]))
    with client.websocket_connect("/ws") as ws:
        for i, (clip, expected) in enumerate([("maam-voice", "ma'am"), ("sir-voice", "sir"), ("guest", None)]):
            ws.send_json({"type": "utterance", "id": str(i), "text": "hi", "audio": b64(clip)})
            assert collect(ws)[-1]["title"] == expected
    assert [seen[2] for seen in fake.seen] == ["ma'am", "sir", None]


def test_phone_answers_get_title_and_voice(client, monkeypatch):
    monkeypatch.setattr(main, "speakers", FakeSpeakers(enrolled=["ma'am"]))
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "speak", "id": "s", "text": "The lights are off.", "audio": b64("maam-voice")})
        msgs = collect(ws)
    assert msgs[-1]["text"] == "The lights are off, ma'am." and msgs[-1]["audio_chunks"] == 1


def test_learning_a_voice_by_conversation(client, monkeypatch):
    fake_speakers = FakeSpeakers()
    monkeypatch.setattr(main, "speakers", fake_speakers)
    from astra_core.speakers import PHRASES
    with client.websocket_connect("/ws") as ws:
        def say(text, clip="maam-voice"):
            ws.send_json({"type": "utterance", "id": text[:8], "text": text, "audio": b64(clip)})
            return collect(ws)[-1]["text"]
        assert "Alex, or Sam" in say("Astra, learn my voice")
        assert PHRASES[0] in say("ma'am")
        for phrase in PHRASES[:-1]:
            say(phrase)
        assert "recognise your voice" in say(PHRASES[-1])
    assert fake_speakers.enrolled == ["ma'am"]


def test_conversation_context_carries_over(client, monkeypatch):
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    with client.websocket_connect("/ws") as ws:
        for i, text in enumerate(["first", "second"]):
            ws.send_json({"type": "utterance", "id": str(i), "text": text})
            collect(ws)
    assert fake.seen[1] == ([("first", "Hello there.")], "second", "sir")


def test_errors_are_spoken(client, monkeypatch):
    monkeypatch.setattr(main, "agent", FakeAgent(error="rate_limited"))
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "x", "text": "hi"})
        msgs = collect(ws)
    assert msgs[-1]["type"] == "reply_error"
    assert msgs[-1]["error"] == "rate_limited"
    assert "limit" in msgs[-1]["message"]


@pytest.mark.asyncio
async def test_missing_key_raises_no_key():
    a = agent_mod.Agent(api_key="")
    with pytest.raises(AgentError) as e:
        async for _ in a.stream_reply(Conversation(), "hi"):
            pass
    assert e.value.code == "no_key"


@pytest.mark.asyncio
async def test_falls_back_when_main_model_is_overloaded(monkeypatch):
    a = agent_mod.Agent(api_key="k", model="busy", fallbacks=["backup"])

    async def fake_stream_one(model, contents, prompt):
        if model == "busy":
            raise agent_mod._RetryNext("503")
        yield "From the backup."

    monkeypatch.setattr(a, "_stream_one", fake_stream_one)
    out = [p async for p in a.stream_reply(Conversation(), "hi")]
    assert out == ["From the backup."] and a.last_model == "backup"


@pytest.mark.asyncio
async def test_all_models_down_is_spoken_as_unavailable(monkeypatch):
    a = agent_mod.Agent(api_key="k", model="busy", fallbacks=["also-busy"])

    async def fake_stream_one(model, contents, prompt):
        raise agent_mod._RetryNext("503")
        yield  # pragma: no cover

    monkeypatch.setattr(a, "_stream_one", fake_stream_one)
    with pytest.raises(AgentError) as e:
        async for _ in a.stream_reply(Conversation(), "hi"):
            pass
    assert e.value.code == "unavailable"


def test_conversation_trims_and_resets():
    c = Conversation()
    for i in range(20):
        c.add(f"u{i}", f"a{i}")
    assert len(c.history()) == Conversation.MAX_TURNS
    c.last_active -= Conversation.IDLE_RESET_S + 1
    assert c.history() == []


def test_system_prompt_has_time_and_persona():
    p = system_prompt(datetime(2026, 11, 16, 9, 5))
    assert "Astra" in p and "November 16, 2026" in p and "9:05 AM" in p
    assert 'address them as "sir" once' in p and "{{ADDRESS}}" not in p


def test_system_prompt_for_maam_and_strangers():
    assert 'address them as "ma\'am" once' in system_prompt(title="ma'am")
    assert 'do not say "sir"' in system_prompt(title="sir", use_title=False)
    stranger = system_prompt(title=None)
    assert "don't recognise this voice" in stranger and "personal" in stranger


def test_title_only_at_the_start_of_a_conversation(client, monkeypatch):
    fake = FakeAgent()
    monkeypatch.setattr(main, "agent", fake)
    with client.websocket_connect("/ws") as ws:
        for i in range(3):
            ws.send_json({"type": "utterance", "id": str(i), "text": "hi"})
            collect(ws)
        ws.send_json({"type": "speak", "id": "s", "text": "The lights are off."})
        assert collect(ws)[-1]["text"] == "The lights are off."   # no "sir" mid-conversation
    assert fake.use_title_log == [True, False, False]


def test_slow_brain_says_one_moment(client, monkeypatch):
    class SlowAgent(FakeAgent):
        async def stream_reply(self, *a, **k):
            import asyncio
            await asyncio.sleep(0.3)
            yield "Here you go."
    monkeypatch.setattr(main, "agent", SlowAgent())
    original = main.hold_on
    monkeypatch.setattr(main, "hold_on", lambda s, r, p: original(s, r, p, after=0.05))
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "hi"})
        msgs = collect(ws)
    audio = [m["text"] for m in msgs if m["type"] == "reply_audio"]
    assert audio[0] == "One moment." and msgs[-1]["text"] == "Here you go."


def test_default_is_no_titles(client, monkeypatch):
    from astra_core import config
    monkeypatch.setattr(config, "USE_TITLES", False)
    p = system_prompt(title="sir")
    assert "speaking with Alex" in p and 'Don\'t use titles like "sir"' in p
    with client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "speak", "id": "s", "text": "The lights are off."})
        assert collect(ws)[-1]["text"] == "The lights are off."


@pytest.mark.asyncio
async def test_openai_is_main_brain_with_gemini_fallback(monkeypatch):
    from astra_core import config
    monkeypatch.setattr(config, "OPENAI_API_KEY", "sk-test")
    monkeypatch.setattr(config, "OPENAI_MODEL", "fast-model")
    a = agent_mod.Agent(api_key="gemini-key", model="gem", fallbacks=[])

    async def openai_ok(history, text, prompt):
        yield "From OpenAI."

    async def openai_broke(history, text, prompt):
        raise AgentError("rate_limited")
        yield  # pragma: no cover

    async def gemini(model, contents, prompt):
        yield "From Gemini."

    monkeypatch.setattr(a, "_stream_one", gemini)
    monkeypatch.setattr(a, "_stream_openai", openai_ok)
    assert [p async for p in a.stream_reply(Conversation(), "hi")] == ["From OpenAI."]
    assert a.last_model == "openai:fast-model"

    monkeypatch.setattr(a, "_stream_openai", openai_broke)   # e.g. credit ran out
    assert [p async for p in a.stream_reply(Conversation(), "hi")] == ["From Gemini."]
