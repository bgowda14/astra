"""The food diary: shared with the ASTRA Health app, and changed by voice."""

import json
import time
import uuid
from datetime import datetime, timedelta
from types import SimpleNamespace

import httpx
import openai
import pytest
from fastapi.testclient import TestClient

from astra_core import config, food, main, private, safety
from astra_core.memory import Brain

from .test_agent import FakeEmbedder

PARATHA = {"calories": 260, "protein": 5, "carbs": 36, "fat": 10}


@pytest.fixture
def brain(tmp_path, monkeypatch):
    brain = Brain(tmp_path, FakeEmbedder())
    monkeypatch.setattr(main, "brain", brain)
    monkeypatch.setattr(private, "brain_source", lambda: brain)
    monkeypatch.setattr(config, "PERSONAL_DEVICES", {"testclient"})
    main.current_speaker.set("sir")
    return brain


@pytest.fixture
def phone(brain):
    client = TestClient(main.app)   # no "with": the server's background jobs stay off
    return lambda since, *changes: client.post("/me/food/sync", json={"since": since, "changes": changes}).json()


def change(kind="entry", id=None, updated=None, deleted=False, **data):
    data = data or {"name": "Paratha", "at": time.time(), "count": 1, **PARATHA}
    return {"kind": kind, "id": id or str(uuid.uuid4()), "updated": updated or time.time(), "deleted": deleted, "data": data}


# --- the app -----------------------------------------------------------------

def test_app_and_astra_see_each_others_changes(phone, brain):
    diary = food.Diary(brain)
    mine = change()
    first = phone(0, mine)
    assert [c["id"] for c in first["changes"]] == [mine["id"]]
    added = diary.add({"name": "Samosa", "calories": 250})
    diary.set_goals({"protein": 150})
    second = phone(first["rev"])
    assert {c["kind"]: c["data"] for c in second["changes"]}["goals"]["protein"] == 150
    assert added["id"] in [c["id"] for c in second["changes"]]
    assert phone(second["rev"])["changes"] == []
    diary.remove(mine["id"])
    assert [(c["id"], c["deleted"]) for c in phone(second["rev"])["changes"]] == [(mine["id"], True)]


def test_the_later_change_wins_and_resending_is_harmless(phone, brain):
    diary = food.Diary(brain)
    mine = change(updated=time.time() - 100)
    rev = phone(0, mine)["rev"]
    assert phone(0, mine)["rev"] == rev                         # the first answer got lost
    diary.change(mine["id"], {"count": 3})
    older = {**mine, "updated": time.time() - 50, "data": {**mine["data"], "count": 2}}
    assert phone(rev, older)["changes"][0]["data"]["count"] == 3
    newer = {**mine, "updated": time.time(), "data": {**mine["data"], "count": 2}}
    assert phone(rev, newer)["changes"][0]["data"]["count"] == 2


def test_an_older_backup_asks_the_app_for_everything(phone):
    assert phone(7, change())["reset"] is True


def test_odd_numbers_and_records_are_made_safe(phone, brain):
    bad = change(name="  ", at="soon", count=-2, calories="lots", protein=1e300, carbs=None, fat=3)
    got = phone(0, bad, change(kind="secrets"), change(id="../x"), "nonsense")["changes"]
    assert len(got) == 1
    data = got[0]["data"]
    assert (data["name"], data["count"], data["calories"], data["protein"], data["fat"]) == ("Food", 0, 0, food.MOST, 3)


def test_only_my_own_devices(brain, monkeypatch):
    client = TestClient(main.app)
    assert client.post("/me/food/sync", json={"since": 0}).status_code == 400
    assert client.post("/me/food/sync", content="{}", headers={"content-type": "text/plain"}).status_code == 415
    monkeypatch.setattr(config, "PERSONAL_DEVICES", {"100.64.0.1"})
    assert client.post("/me/food/sync", json={"since": 0, "changes": []}).status_code == 403


# --- by voice ------------------------------------------------------------------

@pytest.mark.asyncio
async def test_log_uses_my_foods_unless_they_gave_numbers(phone, brain):
    phone(0, change("food", name="Protein shake", calories=200, protein=30, carbs=8, fat=4))
    guess = {"calories": 350, "protein": 20, "carbs": 30, "fat": 10}
    out = await main.tool_log_food({"name": "protein shakes", "servings": 2, **guess})
    assert out["numbers_from"] == "saved in My Foods" and out["added"]["total"].startswith("400 kcal, 60 g protein")
    out = await main.tool_log_food({"name": "protein shake", **guess, "they_gave_numbers": True})
    assert out["added"]["total"].startswith("350 kcal")
    out = await main.tool_log_food({"name": "samosa", **guess})
    assert out["numbers_from"] == "your estimate" and out["that_day_so_far"].startswith("1100 kcal")
    tomorrow = (datetime.now().astimezone() + timedelta(days=1)).isoformat()
    assert not (await main.tool_log_food({"name": "samosa", **guess, "when": tomorrow}))["ok"]


@pytest.mark.asyncio
async def test_edit_by_name_and_delete_only_after_a_yes(brain):
    diary = food.Diary(brain)
    await main.tool_log_food({"name": "paratha", **PARATHA})
    await main.tool_log_food({"name": "egg paratha", **PARATHA})
    out = await main.tool_change_food({"action": "edit", "food": "parathas", "servings": 3})
    assert out["now"]["servings"] == 3 and out["now"]["one_serving"]["calories"] == 260
    out = await main.tool_change_food({"action": "edit", "food": "chai", "servings": 3})
    assert not out["ok"] and len(out["in_the_diary"]) == 2
    await main.tool_log_food({"name": "egg curry", **PARATHA})
    assert len((await main.tool_change_food({"action": "delete", "food": "egg"}))["which"]) == 2
    asked = await main.tool_change_food({"action": "delete", "food": "egg curry"})
    today = datetime.now().date()
    assert asked["waiting_for_yes"] and len(diary.entries(today, today)) == 3
    assert "Deleted" in await safety.gate.take("sir").run()
    assert [e["name"] for e in diary.entries(today, today)] == ["paratha", "egg paratha"]


@pytest.mark.asyncio
async def test_foods_belong_to_a_meal(phone, brain):
    at = [datetime(2026, 12, 31, h, 52).timestamp() for h in (4, 5, 10, 11, 15, 16, 18, 23)]
    assert [food.meal_at(t) for t in at] == ["dinner", "breakfast", "breakfast", "lunch", "lunch", "snacks",
                                            "dinner", "dinner"]
    noon = (datetime.now().astimezone() - timedelta(days=1)).replace(hour=12, minute=0)
    rice = (await main.tool_log_food({"name": "Rice", **PARATHA, "when": noon.isoformat()}))["added"]
    chai = (await main.tool_log_food({"name": "Chai", **PARATHA, "when": noon.isoformat(), "meal": "snacks"}))["added"]
    assert (rice["meal"], chai["meal"]) == ("lunch", "snacks")
    moved = await main.tool_change_food({"action": "edit", "id": rice["id"], "meal": "dinner"})
    assert moved["now"]["meal"] == "dinner"
    later = await main.tool_change_food({"action": "edit", "id": rice["id"], "when": noon.replace(hour=8).isoformat()})
    assert later["now"]["meal"] == "breakfast"
    assert {c["data"]["name"]: c["data"]["meal"] for c in phone(0)["changes"]} == {"Rice": None, "Chai": "snacks"}
    odd = change(name="Dal", at=time.time(), meal="second dinner", **PARATHA)
    assert [c["data"]["meal"] for c in phone(0, odd)["changes"] if c["id"] == odd["id"]] == [None]


@pytest.mark.asyncio
async def test_goals_and_summaries(brain):
    today = datetime.now().date()
    assert (await main.tool_food_summary({}))["goals"] == "None set yet."
    await main.tool_set_food_goals({"protein": 100, "calories": 2000})
    out = await main.tool_set_food_goals({"protein": 150})
    assert out["before"]["protein"] == "100 g" and out["now"] == {"calories": "2000 kcal", "protein": "150 g"}
    noon = datetime.now().astimezone().replace(hour=0, minute=1) - timedelta(days=1)
    await main.tool_log_food({"name": "paratha", **PARATHA, "when": noon.isoformat()})
    await main.tool_log_food({"name": "paratha", "servings": 3, **PARATHA})
    day = await main.tool_food_summary({})
    assert day["left_to_goal"]["protein"] == "135 g left"
    week = await main.tool_food_summary({"from_date": str(today - timedelta(days=6)), "to_date": str(today)})
    assert week["days_logged"] == 2 and week["average_per_logged_day"].startswith("520 kcal")


@pytest.mark.asyncio
async def test_only_the_owners_voice(brain):
    for who in (None, "ma'am"):
        main.current_speaker.set(who)
        for tool, args in ((main.tool_log_food, {"name": "x", **PARATHA}), (main.tool_change_food, {"action": "delete"}),
                           (main.tool_food_summary, {}), (main.tool_set_food_goals, {"protein": 1})):
            assert not (await tool(args))["ok"]
    assert food.Diary(brain).entries(datetime.now().date(), datetime.now().date()) == []


@pytest.mark.asyncio
async def test_a_slip_in_the_year_is_caught(brain):
    now = datetime.now().astimezone()
    last_year = (now - timedelta(days=365)).isoformat()
    assert "check the year" in (await main.tool_log_food({"name": "x", **PARATHA, "when": last_year}))["error"]
    assert "check the year" in (await main.tool_food_summary({"from_date": last_year[:10]}))["error"]
    await main.tool_log_food({"name": "x", **PARATHA, "when": (now - timedelta(days=1)).isoformat()})
    both = await main.tool_food_summary({"from_date": "yesterday", "to_date": "today"})
    assert both["days_logged"] == 1
    assert (await main.tool_food_summary({"from_date": "yesterday"}))["total"].startswith("260 kcal")


# --- meal photos -------------------------------------------------------------

class FakeOpenAI:
    """Answers like OpenAI's chat completions, and keeps what it was asked."""
    def __init__(self, content=None, refusal=None, error=None):
        self.asked, self.error = None, error
        message = SimpleNamespace(content=content, refusal=refusal)
        self.reply = SimpleNamespace(choices=[SimpleNamespace(message=message)])
        self.chat = SimpleNamespace(completions=SimpleNamespace(create=self.create))

    async def create(self, **asked):
        self.asked = asked
        if self.error:
            raise self.error
        return self.reply


PHOTO = {"photo": "aGk=", "instructions": "Estimate.", "request": "This meal.", "schema": {"type": "object"}}


def test_photo_is_estimated_with_astras_key(brain, monkeypatch):
    monkeypatch.setattr(config, "OPENAI_API_KEY", "stand-in")
    monkeypatch.setattr(config, "OPENAI_MODEL", "a-model")
    fake = FakeOpenAI('{"description": "Dal", "calories": 300}')
    monkeypatch.setattr("openai.AsyncOpenAI", lambda **_: fake)
    client = TestClient(main.app)
    out = client.post("/me/food/estimate", json=PHOTO)
    assert out.status_code == 200 and out.json()["estimate"] == {"description": "Dal", "calories": 300}
    assert "stand-in" not in out.text
    picture, text = fake.asked["messages"][1]["content"]
    assert picture["image_url"]["url"] == "data:image/jpeg;base64,aGk=" and text["text"] == "This meal."
    assert fake.asked["response_format"]["json_schema"]["schema"] == PHOTO["schema"]
    for bad in ({}, {**PHOTO, "photo": ""}, {**PHOTO, "photo": "x" * (food.MAX_PHOTO + 1)}, {**PHOTO, "schema": "x"}):
        assert client.post("/me/food/estimate", json=bad).status_code == 400
    monkeypatch.setattr(config, "PERSONAL_DEVICES", set())
    assert client.post("/me/food/estimate", json=PHOTO).status_code == 403


def test_a_failed_estimate_says_why(brain, monkeypatch):
    client = TestClient(main.app)
    monkeypatch.setattr(config, "OPENAI_API_KEY", "")
    out = client.post("/me/food/estimate", json=PHOTO)
    assert out.status_code == 502 and "no OpenAI key" in out.json()["error"]
    monkeypatch.setattr(config, "OPENAI_API_KEY", "stand-in")
    monkeypatch.setattr(config, "OPENAI_MODEL", "a-model")
    slow = openai.APITimeoutError(request=httpx.Request("POST", "https://example.test"))
    for fake, words in ((FakeOpenAI(refusal="no"), "declined"), (FakeOpenAI("not json"), "expected form"),
                        (FakeOpenAI("[1]"), "expected form"), (FakeOpenAI(error=slow), "too long")):
        monkeypatch.setattr("openai.AsyncOpenAI", lambda fake=fake, **_: fake)
        out = client.post("/me/food/estimate", json=PHOTO)
        assert out.status_code == 502 and words in out.json()["error"]


# --- talking in the app ------------------------------------------------------

@pytest.fixture
def say(brain, monkeypatch):
    """Says something in the app, with a stand-in brain that calls the given tools and then speaks."""
    monkeypatch.setattr(config, "OPENAI_API_KEY", "stand-in")
    monkeypatch.setattr(config, "OPENAI_MODEL", "a-model")
    monkeypatch.setattr(main, "food_talk", main.Conversation())
    monkeypatch.setattr(main, "food_gate", safety.Gate())
    monkeypatch.setattr(main, "food_just_logged", [])
    client = TestClient(main.app)

    def go(text, *calls, reply="Okay.", fails=False):
        async def stream(history, said, prompt):
            go.prompt, go.history = prompt, history
            for name, args in calls:
                await main.food_agent._run_tool(name, json.dumps(args))
            if fails:
                raise main.AgentError("unavailable")
            yield reply
        monkeypatch.setattr(main.food_agent, "_stream_openai", stream)
        return client.post("/me/food/say", json={"text": text})
    return go


def today(brain):
    return [e["name"] for e in food.Diary(brain).entries(datetime.now().date(), datetime.now().date())]


def test_talking_in_the_app_logs_and_deletes_after_one_yes(say, brain):
    out = say("two parathas and a chai", ("log_food", {"name": "Paratha", "servings": 2, **PARATHA}),
              ("log_food", {"name": "Chai", "calories": 100}), reply="Added both.").json()
    assert out == {"ok": True, "reply": "Added both.", "asks": False}
    both = [("change_food", {"action": "delete", "food": n}) for n in ("paratha", "chai", "chai")]
    out = say("delete both", *both, reply="").json()
    assert out["asks"] and out["reply"] == "Delete Paratha (520 kcal) and Chai (100 kcal)?"
    assert "Paratha" in say.prompt and say.history == [("two parathas and a chai", "Added both.")]
    assert len(today(brain)) == 2
    assert say("yes").json()["reply"] == "Deleted Paratha and Chai." and today(brain) == []
    assert say("yes", reply="Yes what?").json()["reply"] == "Yes what?"      # nothing is waiting any more


def test_anything_but_a_yes_deletes_nothing(say, brain):
    for answer in ("no", "nah keep it", "no, leave them", "how much protein have I had?"):
        food.Diary(brain).add({"name": "Samosa", **PARATHA})
        say("delete the samosa", ("change_food", {"action": "delete", "food": "samosa"}))
        said = say(answer, reply="Something else.").json()["reply"]
        if answer.endswith("?"):
            assert "nothing was deleted" in say.prompt
        else:
            assert said == "Okay, I left it."
        say("yes")
        assert today(brain) == ["Samosa"]
        food.Diary(brain).remove(food.Diary(brain).entries(datetime.now().date(), datetime.now().date())[0]["id"])


def test_talking_only_reaches_the_diary_and_only_from_own_devices(say, brain, monkeypatch):
    assert set(main.food_agent.tools) == {"log_food", "change_food", "food_summary", "set_food_goals"}
    assert say("").status_code == 400 and say("x" * 1001).status_code == 400
    lost = say("a samosa", ("log_food", {"name": "Samosa", **PARATHA}), fails=True)
    assert lost.status_code == 200 and "saved" in lost.json()["reply"]
    assert say("hello", fails=True).status_code == 502
    monkeypatch.setattr(config, "PERSONAL_DEVICES", set())
    assert say("a samosa").status_code == 403


def test_the_brain_cannot_log_the_last_message_twice(say, brain):
    banana = ("log_food", {"name": "Banana", **PARATHA})
    say("add a banana and remove the idlis", banana)
    say("hmm wait, keep the idlis", banana)
    assert today(brain) == ["Banana"]
    say("and another one", banana)
    say("one banana", banana)
    assert today(brain) == ["Banana"] * 3
    assert say("had lunch", reply="What was it?\nWhat was it?").json()["reply"] == "What was it?"

