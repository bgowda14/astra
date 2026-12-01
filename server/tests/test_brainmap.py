from astra_core import brainmap
from astra_core.memory import Brain

from .test_agent import FakeEmbedder


def test_profile_parsing():
    facts = brainmap.parse_profile("# Household\n\n## Sir: Alex\n### Hobbies\n- **Chess** club\n## Home\n- Cats live here.\n")
    assert facts == [{"person": "Alex", "topic": "Hobbies", "fact": "Chess club"},
                     {"person": "Home", "topic": "About", "fact": "Cats live here."}]


def test_map_includes_learned_memories(tmp_path, monkeypatch):
    monkeypatch.setattr(brainmap.knowledge, "load", lambda: "## Ma'am: Sam\n- Loves mint tea.\n")
    b = Brain(tmp_path, FakeEmbedder())
    b.add("ma'am", "Sam's birthday trip is to Lisbon")
    data = brainmap.build(b)
    kinds = {n["kind"] for n in data["nodes"]}
    assert {"core", "person", "topic", "fact", "memory"} <= kinds
    assert data["learned"][0]["person"] == "Sam"


def test_strangers_cant_open_it(monkeypatch):
    from fastapi import HTTPException
    from types import SimpleNamespace
    import pytest
    monkeypatch.setattr(brainmap, "_tailnet_ips", lambda: {"100.64.1.19"})
    with pytest.raises(HTTPException):
        brainmap._private(SimpleNamespace(client=SimpleNamespace(host="100.64.9.50")))   # building network
    brainmap._private(SimpleNamespace(client=SimpleNamespace(host="100.64.1.19")))     # your Mac
