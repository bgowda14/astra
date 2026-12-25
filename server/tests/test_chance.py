import asyncio

import pytest

from astra_core import commands, main


@pytest.mark.parametrize("said", ["Flip a coin", "Hey Astra, can you toss a coin for me?", "Heads or tails?"])
def test_coin(said):
    assert {commands.chance_command(said) for _ in range(200)} == {"Heads.", "Tails."}


def test_die():
    seen = {commands.chance_command("Roll a die") for _ in range(500)}
    assert seen == {f"You rolled {n}." for n in range(1, 7)}


def test_several_dice_and_sides(monkeypatch):
    monkeypatch.setattr(commands.secrets, "randbelow", lambda n: n - 1)
    assert commands.chance_command("roll two dice") == "You rolled 6 and 6, 12 in total."
    assert commands.chance_command("roll a d20") == "You rolled 20."
    assert commands.chance_command("roll a 20-sided die") == "You rolled 20."


@pytest.mark.parametrize("said", ["what is a coin flip", "remind me to flip a coin", "roll 50 dice", "roll a d1"])
def test_other_words_go_on(said):
    assert commands.chance_command(said) is None


def test_brain_tool():
    def run(args):
        return asyncio.run(main.tool_coin_or_dice(args))

    assert run({"what": "coin"})["result"] in ("Heads.", "Tails.")
    assert run({"what": "dice"})["result"].startswith("You rolled ")
    assert run({"what": "dice", "count": 99})["ok"] is False
