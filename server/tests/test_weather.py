import pytest

from astra_core import weather as weather_mod


class FakeResponse:
    def raise_for_status(self):
        pass

    def json(self):
        return {"current": {"temperature_2m": 72.4, "apparent_temperature": 70.1, "weather_code": 2, "is_day": 1,
                            "wind_speed_10m": 5.2, "relative_humidity_2m": 20},
                "daily": {"temperature_2m_max": [80, 78], "temperature_2m_min": [55, 54],
                          "precipitation_probability_max": [10, 40], "weather_code": [2, 61],
                          "sunrise": ["", ""], "sunset": ["", ""]}}


class FakeClient:
    def __init__(self, *a, **k):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *a):
        pass

    async def get(self, url, params=None):
        assert "latitude" in params and "longitude" in params and len(params) < 12   # only coordinates leave
        return FakeResponse()


@pytest.mark.asyncio
async def test_weather_summary_and_symbol(monkeypatch):
    monkeypatch.setattr(weather_mod.httpx, "AsyncClient", FakeClient)
    seen = []

    async def on_change(now):
        seen.append(now)

    w = weather_mod.Weather(on_change=on_change)
    now = await w.refresh()
    assert now["temp"] == 72 and now["symbol"] == "cloud.sun.fill" and now["condition"] == "Partly cloudy"
    assert "Tomorrow 78°/54°, light rain, 40% rain" in w.summary()
    assert seen and seen[0]["high"] == 80


def test_no_weather_yet():
    assert "unavailable" in weather_mod.Weather().summary()
