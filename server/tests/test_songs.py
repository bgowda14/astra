import asyncio

import pytest

from astra_core import config, songs, tv as tvmod


@pytest.mark.parametrize("heard, meant", [
    # Taken from what Astra's own history shows the phone wrote.
    ("Khuda Mele Khuda Ve Chi", "Koodamela Koodavechi Rummy"),
    ("Ranjit Tame", "Ranjithame Varisu"),
    ("Ranjit Tae Tamil song", "Ranjithame Varisu"),
    ("iregae polo", "Iragai Poley Naan Mahaan Alla"),
    # And from the Mac's recognizer.
    ("Vasigara", "Vaseegara Minnale"),
    ("Kannana Kane", "Kannaana Kanney Viswasam"),
    ("Bela Jedu song", "Belageddu Kirik Party"),
    ("Singara Siri", "Singara Siriye Kantara"),
])
def test_misheard_names_are_put_right(heard, meant):
    assert songs.correct(heard) == meant


@pytest.mark.parametrize("query", [
    "Blinding Lights", "Baby Justin Bieber", "Ae Dil Hai Mushkil", "Tum Hi Ho Arijit Singh", "Shape of You",
    "peaceful Tamil songs", "Tamil romantic songs from 2010", "Tamil songs", "latest Kannada hits",
    "Believer Imagine Dragons", "Perfect Ed Sheeran", "Kesariya", "lofi beats", "pasta recipe",
    "Anirudh hits", "Rajkumar songs", "Puneeth Rajkumar hits", "Despacito", "Naatu Naatu", "Shaitaan Jailer 2", "One Sun One Moon Jailer 2", "Hotel California", "Senorita",
])
def test_other_requests_are_left_alone(query):
    assert songs.correct(query) == query


def test_names_added_at_home(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    (tmp_path / "songs.txt").write_text("# mine\nZinda Banda Test | My Film\n@A Singer\n=Word\n")
    assert songs.correct("Sinda Panda Test") == "Zinda Banda Test My Film"
    words = songs.phrases()
    assert words[0] == "Zinda Banda Test" and "A Singer" in words and "Word" in words
    assert len(words) == len(set(words))


def test_another_songs_official_video_does_not_win():
    # The real results for "Ranjit Tame": a Punjabi singer called Ranjit has the only "official video".
    found = [{"id": "a", "title": "Full Video: Ranjithame - Varisu (Tamil) | Thalapathy Vijay", "channel": "T-Series"},
             {"id": "b", "title": "PAUNE ATTH | OFFICIAL VIDEO | RANJIT BAWA", "channel": "Moviebox Record Label"}]
    assert tvmod.pick_video(found, "Ranjit Tame")["id"] == "a"
    assert tvmod.pick_video(found, "Ranjithame Varisu")["id"] == "a"


def test_search_uses_the_repaired_name(monkeypatch):
    monkeypatch.delenv("YOUTUBE_API_KEY", raising=False)
    asked = []

    async def search(query):
        asked.append(query)
        return [{"id": "abcdefghijk", "title": query, "channel": ""}]

    made = tvmod.TV(search_fallback=search)
    asyncio.run(made.find_video("Ranjit Tame"))
    asyncio.run(made.find_video("Ranjit Tame", music=False))
    assert asked == ["Ranjithame Varisu", "Ranjit Tame"]
