import pytest

from astra_core import config


@pytest.fixture(autouse=True)
def titles_on(monkeypatch):
    """Most tests were written for the sir/ma'am mode; the default is off
    (tests that check the default turn it off themselves)."""
    monkeypatch.setattr(config, "USE_TITLES", True)


@pytest.fixture(autouse=True)
def no_cloud_voice(monkeypatch):
    """Tests use the fake local voice unless they opt into the cloud one."""
    monkeypatch.setattr(config, "OPENAI_TTS_VOICE", "")


@pytest.fixture(autouse=True)
def no_live_weather(monkeypatch):
    """Tests never call the weather service."""
    monkeypatch.setattr(config, "WEATHER_ENABLED", False)


def next_of(ws, kind):
    """The next message of this kind. The server's background jobs (camera,
    weather) can broadcast at any moment, so tests mustn't expect an order."""
    for _ in range(20):
        message = ws.receive_json()
        if message["type"] == kind:
            return message
    raise AssertionError(f"no {kind} message")
