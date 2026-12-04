"""What Astra shares with VORTEX: only what it judged sharable, the projects and 07-Sharable."""

import asyncio

from astra_core import config, mcp_server, share, vault

from .test_brain_link import client, rpc  # noqa: F401  (the MCP test client)


def vtool(c, name, **args):
    r = rpc(c, "tools/call", {"name": name, "arguments": args}, key=mcp_server.token(config.VORTEX_TOKEN_FILE))
    assert r.status_code == 200
    return r.json()["result"]


def test_word_rules_share_only_clear_work_items():
    assert share.rule("Bharath builds VORTEX in Swift and deploys it with Docker")
    assert not share.rule("Bharath has a doctor appointment on Friday")
    assert not share.rule("Bharath's partner likes the lights orange")
    assert not share.rule("Bharath likes green tea")


class FakeAgent:
    """Says yes to everything, to show the private-word check still wins."""
    gemini_available = True


def test_ai_answers_are_used_but_private_words_still_win(client, monkeypatch):  # noqa: F811
    brain = client.brain
    work = brain.add("sir", "Bharath prefers Swift for his Mac apps")
    health = brain.add("sir", "Bharath takes his medicine at nine")

    async def yes(agent, prompt, schema):
        return {"items": [{"id": i, "share": True} for i in range(2)]}
    monkeypatch.setattr("astra_core.extract._ask_json", yes)
    asyncio.run(share.judge(brain, FakeAgent(), "Bharath"))
    assert share.is_shared(brain, "memory", work)
    assert not share.is_shared(brain, "memory", health)
    share.publish(brain)
    text = vault.read("07-Sharable/Shared-Memory.md")
    assert "Swift" in text and "medicine" not in text


def test_vortex_key_sees_only_what_is_shared(client):  # noqa: F811
    brain = client.brain
    brain.add("sir", "Bharath's VORTEX project runs its hub in Docker on the Linux laptop")
    brain.add("sir", "Bharath and his partner are flying to Goa next month")
    asyncio.run(share.judge(brain, None, "Bharath"))
    vault.write("02-Projects/VORTEX.md", "# VORTEX\nThe hub runs on the Linux laptop.")
    vault.write("01-About-Me/Me.md", "# Me\nThe Linux laptop is in the bedroom.")

    names = {t["name"] for t in rpc(client, "tools/list", key=mcp_server.token(config.VORTEX_TOKEN_FILE))
             .json()["result"]["tools"]}
    assert names == {"search_brain", "remember", "add_lesson", "list_vault", "read_vault", "write_vault"}

    out = vtool(client, "search_brain", query="Linux laptop hub Goa partner")["content"][0]["text"]
    assert "Docker" in out and "02-Projects/VORTEX.md" in out
    assert "Goa" not in out and "01-About-Me" not in out
    assert vtool(client, "read_vault", path="01-About-Me/Me.md")["isError"]
    assert vtool(client, "list_vault", folder="05-Astra")["isError"]
    assert vtool(client, "write_vault", path="03-Ideas/x.md", content="x")["isError"]
    assert not vtool(client, "write_vault", path="07-Sharable/Notes.md", content="# ok").get("isError")
    assert "07-Sharable/" in vtool(client, "list_vault")["content"][0]["text"]
    # The owner's own key still sees everything.
    full = rpc(client, "tools/call", {"name": "read_vault", "arguments": {"path": "01-About-Me/Me.md"}}).json()
    assert "bedroom" in full["result"]["content"][0]["text"]
    assert (config.VORTEX_TOKEN_FILE.stat().st_mode & 0o077) == 0


def test_private_words_hide_items_even_after_an_ai_yes(client):  # noqa: F811
    brain = client.brain
    car = brain.add("sir", "Bharath drives a leased 2025 Tesla Model 3")
    share.record(brain, "memory", car, True, "ai")
    assert not share.is_shared(brain, "memory", car)
    assert share.shared_items(brain, "memory") == []
