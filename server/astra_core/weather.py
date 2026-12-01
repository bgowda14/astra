"""Live weather for the clock page and the brain (Open-Meteo: free, no key).

Only the city's coordinates are sent (New York by default; set
ASTRA_WEATHER_LAT / ASTRA_WEATHER_LON / ASTRA_WEATHER_PLACE to change).
"""

from __future__ import annotations

import asyncio
import logging
import time

import httpx

from . import config

log = logging.getLogger("astra.weather")

# WMO weather codes → (words, SF Symbol by day, SF Symbol by night)
CODES = {
    0: ("Clear", "sun.max.fill", "moon.stars.fill"),
    1: ("Mostly clear", "sun.max.fill", "moon.stars.fill"),
    2: ("Partly cloudy", "cloud.sun.fill", "cloud.moon.fill"),
    3: ("Cloudy", "cloud.fill", "cloud.fill"),
    45: ("Fog", "cloud.fog.fill", "cloud.fog.fill"), 48: ("Fog", "cloud.fog.fill", "cloud.fog.fill"),
    51: ("Light drizzle", "cloud.drizzle.fill", "cloud.drizzle.fill"),
    53: ("Drizzle", "cloud.drizzle.fill", "cloud.drizzle.fill"),
    55: ("Heavy drizzle", "cloud.drizzle.fill", "cloud.drizzle.fill"),
    61: ("Light rain", "cloud.rain.fill", "cloud.rain.fill"), 63: ("Rain", "cloud.rain.fill", "cloud.rain.fill"),
    65: ("Heavy rain", "cloud.heavyrain.fill", "cloud.heavyrain.fill"),
    66: ("Freezing rain", "cloud.sleet.fill", "cloud.sleet.fill"), 67: ("Freezing rain", "cloud.sleet.fill", "cloud.sleet.fill"),
    71: ("Light snow", "cloud.snow.fill", "cloud.snow.fill"), 73: ("Snow", "cloud.snow.fill", "cloud.snow.fill"),
    75: ("Heavy snow", "cloud.snow.fill", "cloud.snow.fill"), 77: ("Snow", "cloud.snow.fill", "cloud.snow.fill"),
    80: ("Showers", "cloud.sun.rain.fill", "cloud.moon.rain.fill"), 81: ("Showers", "cloud.rain.fill", "cloud.rain.fill"),
    82: ("Heavy showers", "cloud.heavyrain.fill", "cloud.heavyrain.fill"),
    85: ("Snow showers", "cloud.snow.fill", "cloud.snow.fill"), 86: ("Snow showers", "cloud.snow.fill", "cloud.snow.fill"),
    95: ("Thunderstorm", "cloud.bolt.rain.fill", "cloud.bolt.rain.fill"),
    96: ("Thunderstorm, hail", "cloud.bolt.rain.fill", "cloud.bolt.rain.fill"),
    99: ("Thunderstorm, hail", "cloud.bolt.rain.fill", "cloud.bolt.rain.fill"),
}


class Weather:
    REFRESH_S = 15 * 60

    def __init__(self, on_change=None) -> None:
        self.on_change = on_change
        self.now: dict = {}

    async def refresh(self) -> dict:
        params = {
            "latitude": config.WEATHER_LAT, "longitude": config.WEATHER_LON,
            "current": "temperature_2m,apparent_temperature,weather_code,is_day,wind_speed_10m,relative_humidity_2m",
            "daily": "temperature_2m_max,temperature_2m_min,precipitation_probability_max,weather_code,sunrise,sunset",
            "temperature_unit": "fahrenheit", "wind_speed_unit": "mph", "timezone": "auto", "forecast_days": 2,
        }
        async with httpx.AsyncClient(timeout=15) as http:
            r = await http.get("https://api.open-meteo.com/v1/forecast", params=params)
            r.raise_for_status()
            data = r.json()
        cur, daily = data["current"], data["daily"]
        words, sun, moon = CODES.get(int(cur["weather_code"]), ("", "cloud.fill", "cloud.fill"))
        tomorrow = CODES.get(int(daily["weather_code"][1]), ("",))[0]
        self.now = {
            "place": config.WEATHER_PLACE,
            "temp": round(cur["temperature_2m"]), "feels": round(cur["apparent_temperature"]),
            "condition": words, "symbol": sun if cur.get("is_day") else moon,
            "high": round(daily["temperature_2m_max"][0]), "low": round(daily["temperature_2m_min"][0]),
            "rain": int(daily["precipitation_probability_max"][0] or 0),
            "wind": round(cur["wind_speed_10m"]), "humidity": round(cur["relative_humidity_2m"]),
            "tomorrow": {"high": round(daily["temperature_2m_max"][1]), "low": round(daily["temperature_2m_min"][1]),
                         "condition": tomorrow, "rain": int(daily["precipitation_probability_max"][1] or 0)},
            "updated": time.time(),
        }
        if self.on_change:
            await self.on_change(self.now)
        return self.now

    def summary(self) -> str:
        w = self.now
        if not w:
            return "Weather: unavailable right now."
        t = w["tomorrow"]
        return (f"Weather in {w['place']}: {w['temp']}°F, {w['condition'].lower()} (feels like {w['feels']}°), "
                f"today {w['high']}°/{w['low']}°, {w['rain']}% chance of rain, wind {w['wind']} mph. "
                f"Tomorrow {t['high']}°/{t['low']}°, {t['condition'].lower()}, {t['rain']}% rain.")

    async def run(self) -> None:
        if not config.WEATHER_ENABLED:
            return
        while True:
            try:
                await self.refresh()
            except asyncio.CancelledError:
                raise
            except Exception as e:
                log.warning("weather: %s", e)
            await asyncio.sleep(self.REFRESH_S)
