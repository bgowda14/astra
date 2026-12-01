import base64

import pytest
from fastapi.testclient import TestClient

from astra_core import config, main
from astra_core.cloud_voice import CloudVoiceError, pcm_to_wav

from .test_agent import FakeAgent, FakeSpeakers, FakeVoice, collect


class FakeCloud:
    ready = True
    name = "openai:test:marin"

    def __init__(self, fail=False):
        self.fail = fail
        self.calls = []

    async def stream(self, text):
        self.calls.append(text)
        if self.fail:
            raise CloudVoiceError("down")
        yield pcm_to_wav(b"\x01\x00" * 10)
        yield pcm_to_wav(b"\x02\x00" * 10)

    async def speak(self, text):
        return None if self.fail else pcm_to_wav(b"\x00\x00")


def run(monkeypatch, tmp_path, cloud):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "cloud_voice", cloud)
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    monkeypatch.setattr(main, "agent", FakeAgent(chunks=["Here you go. ", "It's quick."]))
    from astra_core.memory import Brain
    from .test_agent import FakeEmbedder
    monkeypatch.setattr(main, "brain", Brain(tmp_path, FakeEmbedder()))
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "hi"})
        return collect(ws)


def test_reply_streams_in_openai_voice_as_one_request(monkeypatch, tmp_path):
    cloud = FakeCloud()
    msgs = run(monkeypatch, tmp_path, cloud)
    audio = [m for m in msgs if m["type"] == "reply_audio"]
    assert cloud.calls == ["Here you go. It's quick."]          # short opening: one request
    assert len(audio) == 2 and msgs[-1]["audio_chunks"] == 2
    assert base64.b64decode(audio[0]["audio"])[:4] == b"RIFF"


def test_local_voice_takes_over_when_openai_voice_fails(monkeypatch, tmp_path):
    msgs = run(monkeypatch, tmp_path, FakeCloud(fail=True))
    audio = [m for m in msgs if m["type"] == "reply_audio"]
    assert len(audio) == 1 and base64.b64decode(audio[0]["audio"]).startswith(b"WAV:")


def test_cloud_voice_starts_on_the_first_long_sentence(monkeypatch, tmp_path):
    cloud = FakeCloud()
    monkeypatch.setattr(main, "agent", FakeAgent(chunks=[
        "Keep the same wake-up time every day. ", "It really helps your body clock."]))
    original = FakeAgent.__init__
    msgs = run_with_agent(monkeypatch, tmp_path, cloud, main.agent)
    assert cloud.calls == ["Keep the same wake-up time every day.", "It really helps your body clock."]


def run_with_agent(monkeypatch, tmp_path, cloud, agent):
    monkeypatch.setattr(main.config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(main, "voice", FakeVoice())
    monkeypatch.setattr(main, "cloud_voice", cloud)
    monkeypatch.setattr(main, "speakers", FakeSpeakers())
    monkeypatch.setattr(main, "agent", agent)
    from astra_core.memory import Brain
    from .test_agent import FakeEmbedder
    monkeypatch.setattr(main, "brain", Brain(tmp_path, FakeEmbedder()))
    with TestClient(main.app) as client, client.websocket_connect("/ws") as ws:
        ws.send_json({"type": "utterance", "id": "1", "text": "hi"})
        return collect(ws)
