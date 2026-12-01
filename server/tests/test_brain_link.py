import pytest
from fastapi.testclient import TestClient

from astra_core import config, main, mcp_server, private, vault
from astra_core.memory import Brain

from .test_agent import FakeEmbedder


# --- the vault ----------------------------------------------------------------

def test_vault_starts_with_its_folders_and_never_overwrites(tmp_path):
    base = tmp_path / "v"
    vault.ensure(base)
    assert (base / "02-Projects" / "00-Project-Index.md").exists() and (base / "Home.md").exists()
    (base / "Home.md").write_text("mine")
    vault.ensure(base)
    assert (base / "Home.md").read_text() == "mine"


def test_old_vault_moves_into_05_astra_and_old_copy_is_cleared(tmp_path):
    old, base = tmp_path / "vault", tmp_path / "Astra Brain"
    (old / "Memories").mkdir(parents=True)
    (old / "Memories" / "Sir.md").write_text("- likes chai")
    (old / "00-Inbox").mkdir()
    (old / "00-Inbox" / "Brain-Alerts.md").write_text("# alerts")
    (base / "Memories").mkdir(parents=True)          # the old read-only copy
    (base / "READ-ME.md").write_text("copy")
    assert vault.move_old_vault(old, base)
    assert (base / "05-Astra" / "Memories" / "Sir.md").read_text() == "- likes chai"
    assert (base / "00-Inbox" / "Brain-Alerts.md").exists()
    assert not (base / "Memories").exists() and not (base / "READ-ME.md").exists()
    assert (tmp_path / "vault.moved").is_dir() and not old.exists()
    assert not vault.move_old_vault(old, base)


def test_agents_write_only_where_allowed_and_never_outside(tmp_path):
    base = tmp_path / "v"
    vault.ensure(base)
    vault.write("02-Projects/Astra.md", "# Astra", base=base)
    vault.write("02-Projects/Astra.md", "more", append=True, base=base)
    assert vault.read("02-Projects/Astra.md", base) == "# Astra\nmore"
    for bad in ("05-Astra/Lessons.md", "Home.md", "02-Projects/../05-Astra/x.md", "02-Projects/x.sh",
                "/etc/passwd.md", "02-Projects/.obsidian/x.md"):
        with pytest.raises(vault.VaultError):
            vault.write(bad, "x", base=base)
    with pytest.raises(vault.VaultError):
        vault.read("../secret.md", base)


def test_vault_search_finds_projects_by_words(tmp_path):
    base = tmp_path / "v"
    vault.ensure(base)
    vault.write("02-Projects/Couch TV.md", "# Couch TV\nControls the Samsung TV from the laptop.", base=base)
    hits = vault.search("samsung tv", base=base)
    assert hits[0]["file"] == "02-Projects/Couch TV.md" and "Samsung" in hits[0]["snippet"]


# --- lessons --------------------------------------------------------------------

def test_lessons_are_found_when_relevant_replaced_and_forgotten(tmp_path):
    brain = Brain(tmp_path, FakeEmbedder())
    first = brain.add_lesson("sir", "When playing Kannada songs, prefer the original film version")
    brain.add_lesson("sir", "When playing Kannada songs, prefer the original film version")
    assert len(brain.all_lessons(["sir"])) == 1 and brain.all_lessons(["sir"])[0].id != first
    hits = brain.lessons_for("play kannada songs", ["sir", "household"], min_score=0.1)
    assert "original film version" in hits[0].text
    assert brain.lessons_for("play kannada songs", ["ma'am"], min_score=0.1) == []
    assert "original film version" in (tmp_path / "vault" / "Lessons.md").read_text()
    assert brain.forget_lesson("kannada songs original film version", ["sir"])
    assert brain.all_lessons(["sir"]) == []


# --- the MCP connection ------------------------------------------------------------

@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setattr(config, "DATA_DIR", tmp_path)
    monkeypatch.setattr(config, "PERSONAL_DEVICES", {"testclient"})
    brain = Brain(tmp_path, FakeEmbedder())
    monkeypatch.setattr(main, "brain", brain)
    monkeypatch.setattr(private, "brain_source", lambda: brain)
    vault.ensure()
    with TestClient(main.app) as c:
        c.brain = brain
        yield c


def rpc(c, method, params=None, key=None, mid=1):
    key = mcp_server.token() if key is None else key
    return c.post("/mcp", json={"jsonrpc": "2.0", "id": mid, "method": method, "params": params or {}},
                  headers={"Authorization": f"Bearer {key}"})


def tool(c, name, **args):
    r = rpc(c, "tools/call", {"name": name, "arguments": args})
    assert r.status_code == 200
    return r.json()["result"]


def test_mcp_needs_the_key(client):
    assert rpc(client, "tools/list", key="wrong").status_code == 401
    assert client.post("/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).status_code == 401
    assert (config.MCP_TOKEN_FILE.stat().st_mode & 0o077) == 0


def test_mcp_handshake_and_tool_list(client):
    r = rpc(client, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                   "clientInfo": {"name": "claude-code", "version": "x"}})
    assert r.json()["result"]["protocolVersion"] == "2025-06-18"
    notify = client.post("/mcp", json={"jsonrpc": "2.0", "method": "notifications/initialized"},
                         headers={"Authorization": f"Bearer {mcp_server.token()}"})
    assert notify.status_code == 202
    names = {t["name"] for t in rpc(client, "tools/list").json()["result"]["tools"]}
    assert names == {"search_brain", "remember", "add_lesson", "open_questions", "answer_question",
                     "list_vault", "read_vault", "write_vault"}


def test_mcp_remember_lesson_search_and_vault(client):
    tool(client, "remember", fact="Bharath's Astra server is an HP laptop running Linux Mint")
    tool(client, "add_lesson", lesson="Always run the Astra tests before deploying")
    tool(client, "write_vault", path="02-Projects/Astra.md", content="# Astra\nHome assistant on the laptop.")
    out = tool(client, "search_brain", query="Astra laptop deploying")["content"][0]["text"]
    assert "HP laptop" in out and "run the Astra tests" in out and "02-Projects/Astra.md" in out
    assert "Astra.md" in tool(client, "list_vault", folder="02-Projects")["content"][0]["text"]
    assert "Home assistant" in tool(client, "read_vault", path="02-Projects/Astra.md")["content"][0]["text"]
    refused = tool(client, "write_vault", path="05-Astra/Lessons.md", content="x")
    assert refused["isError"]
    assert client.brain.all_for(["sir"])[0].source == "claude-code"
