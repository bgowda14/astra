import pytest

from astra_core import config, safety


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


@pytest.fixture(autouse=True)
def safety_in_tmp(tmp_path, monkeypatch):
    """The action log stays out of the real data folder, and no yes is left waiting."""
    monkeypatch.setattr(safety, "log_folder", lambda: tmp_path / "actions")
    safety.gate.clear()


@pytest.fixture(autouse=True)
def data_in_tmp(tmp_path, monkeypatch):
    """Tests never read the real data folder. On the laptop it holds the TV's
    linked screen, which made ten TV tests fail there but pass anywhere else."""
    monkeypatch.setattr(config, "DATA_DIR", tmp_path / "astra-data")


def next_of(ws, kind):
    """The next message of this kind. The server's background jobs (camera,
    weather) can broadcast at any moment, so tests mustn't expect an order."""
    for _ in range(20):
        message = ws.receive_json()
        if message["type"] == kind:
            return message
    raise AssertionError(f"no {kind} message")


@pytest.fixture(autouse=True)
def vault_in_tmp(tmp_path, monkeypatch):
    """The vault lives on the shared drive in real use; tests never touch it."""
    monkeypatch.setattr(config, "VAULT_DIR", tmp_path / "Astra Brain")
    monkeypatch.setattr(config, "MCP_TOKEN_FILE", tmp_path / "mcp-token")
    monkeypatch.setattr(config, "VORTEX_TOKEN_FILE", tmp_path / "vortex-token")
