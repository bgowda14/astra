"""Building features on the laptop: the queue, the sealed box, and installing only after a yes."""
import json
import subprocess
from pathlib import Path

import pytest

from astra_core import builder, builds, main, safety


def test_a_request_waits_for_the_builder():
    item = builds.request("Add a coin flip when I ask for one", "sir")
    assert item["id"] == 1 and item["status"] == "queued" and (builds.folder() / "wake").exists()
    assert builds.request("add a coin flip when I ask for one", "sir")["id"] == 1      # not twice
    assert builds.request("Tell me a joke every morning", "sir")["id"] == 2
    with pytest.raises(ValueError):
        builds.request("something", "sir")
    for i in range(builds.MAX_PER_DAY - 2):
        builds.request(f"Make feature number {i} please", "sir")
    with pytest.raises(ValueError, match="daily limit"):
        builds.request("One more feature for today", "sir")


def test_only_the_approved_commit_can_be_installed():
    n = builds.request("Add a coin flip when asked", "sir")["id"]
    assert builds.approve(n, "") is None                                # not built yet
    builds.update(n, status="ready", commit="abc")
    assert builds.approve(n, "other") is None
    assert builds.approve(n, "abc")["status"] == "approved"
    assert builds.cancel(n) is None                                     # too late


def test_an_answer_sends_it_back_to_the_builder():
    n = builds.request("Add a coin flip when asked", "sir")["id"]
    builds.update(n, status="question", question="Out loud or on the screen?")
    item = builds.answer(n, "Out loud")
    assert item["status"] == "queued" and item["answers"] == [
        {"question": "Out loud or on the screen?", "answer": "Out loud"}]
    assert builds.answer(n, "Again") is None


@pytest.mark.asyncio
async def test_the_tool_is_the_owners_and_installing_needs_a_yes():
    ask = {"action": "build", "text": "Add a coin flip when asked", "number": 0}
    main.turn_questions.set([])
    for who in (None, "ma'am"):
        main.current_speaker.set(who)
        assert not (await main.tool_ask_linux(ask))["ok"]
    assert builds.every() == []
    main.current_speaker.set("sir")
    assert (await main.tool_ask_linux(ask))["number"] == 1
    install = {"action": "install", "text": "", "number": 0}
    assert not (await main.tool_ask_linux(install))["ok"]               # nothing ready
    builds.update(1, status="ready", commit="abc", summary="I can flip a coin.")
    assert (await main.tool_ask_linux(install))["waiting_for_yes"]
    assert builds.get(1)["status"] == "ready"
    assert "Yes or no?" in main.turn_questions.get()[0]
    assert "installing" in await safety.gate.take("sir").run()
    assert builds.get(1)["status"] == "approved"
    main.current_speaker.set(None)


@pytest.mark.asyncio
async def test_news_is_told_once_and_waits_for_a_listener(monkeypatch):
    said = []

    async def announce(text):
        said.append(text)
        return 1

    monkeypatch.setattr(main, "announce", announce)
    monkeypatch.setattr(main.hub, "sessions", set())
    builds.request("Add a coin flip when asked", "sir")
    builds.update(1, status="ready", summary="I can flip a coin.")
    await main.tell_build_news()
    assert not said
    monkeypatch.setattr(main.hub, "sessions", {"phone"})
    await main.tell_build_news()
    await main.tell_build_news()
    assert len(said) == 1 and "install build 1" in said[0]


# ------------------------------------------------------------------ the builder

def test_the_box_hides_home_and_everything_private(tmp_path):
    box = builder.boxed(tmp_path, "true", network=False, sign_in=False)
    text = " ".join(box)
    assert f"--tmpfs {builder.HOME}" in text and "--unshare-net" in box and "--clearenv" in box
    assert [box[i + 1] for i, a in enumerate(box) if a == "--bind"] == [str(tmp_path)]
    for private in ("astra-data", ".ssh", ".config", ".credentials", str(builder.LIVE)):
        assert private not in text
    withs = builder.boxed(tmp_path, "true", network=True, sign_in=True)
    assert [withs[i + 1] for i, a in enumerate(withs) if a == "--bind"] == [str(builder.SIGN_IN), str(tmp_path)]


def test_claudes_result_is_read_from_its_output():
    good = {"outcome": "built", "summary": "Done.", "question": ""}
    line = json.dumps({"type": "result", "structured_output": good})
    assert builder.result_of(f"a warning\n{line}\n") == good
    with pytest.raises(builder.BuildError, match="usage limit"):
        builder.result_of(json.dumps({"type": "result", "result": "You've hit your limit"}))
    with pytest.raises(builder.BuildError):
        builder.result_of("nothing useful")


def test_what_can_never_be_installed_by_voice():
    for path in ("server/astra_core/safety.py", "server/astra_core/builder.py", "server/deploy/deploy.sh",
                 "server/pyproject.toml", "server/uv.lock", ".github/workflows/x.yml"):
        assert builder.PROTECTED.match(path), path
    for path in ("server/astra_core/songs.py", "server/tests/test_songs.py", "README.md"):
        assert not builder.PROTECTED.match(path), path


def sh(*args, cwd):
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


@pytest.fixture
def laptop(tmp_path, monkeypatch):
    """A pretend GitHub, build folder and live Astra, with real git."""
    hub, seed, live = tmp_path / "hub.git", tmp_path / "seed", tmp_path / "live"
    sh("git", "init", "-q", "--bare", "-b", "main", str(hub), cwd=tmp_path)
    sh("git", "clone", "-q", str(hub), str(seed), cwd=tmp_path)
    (seed / "server" / "astra_core").mkdir(parents=True)
    (seed / "server" / "astra_core" / "app.py").write_text("old\n")
    sh("git", "checkout", "-q", "-B", "main", cwd=seed)
    sh("git", "add", "-A", cwd=seed)
    sh("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "start", cwd=seed)
    sh("git", "push", "-q", "origin", "main", cwd=seed)
    (live / "astra_core").mkdir(parents=True)
    (live / "astra_core" / "app.py").write_text("old\n")
    (live / ".env").write_text("KEEP=1\n")
    root = tmp_path / "build"
    root.mkdir()
    sh("git", "clone", "-q", str(hub), str(root / "astra"), cwd=tmp_path)
    for name, value in {"ROOT": root, "REPO": root / "astra", "WORK": root / "work", "LIVE": live,
                        "UV": Path("/usr/bin/true")}.items():
        monkeypatch.setattr(builder, name, value)
    monkeypatch.setattr(builder, "fresh_sign_in", lambda: None)
    monkeypatch.setattr(builder, "run_tests", lambda work: None)
    monkeypatch.setattr(builder, "restart", lambda: True)

    def claude(edit, outcome="built", question=""):
        def fake(item, work):
            edit(work / "server" / "astra_core")
            return {"outcome": outcome, "summary": "It does it.", "question": question}
        monkeypatch.setattr(builder, "ask_claude", fake)

    return type("Laptop", (), {"hub": hub, "live": live, "claude": staticmethod(claude)})


def test_built_then_installed_only_after_approval(laptop):
    laptop.claude(lambda code: (code / "app.py").write_text("new\n"))
    builds.request("Add a coin flip when asked", "sir")
    builder.main()
    item = builds.get(1)
    assert item["status"] == "ready" and item["branch"] == "claude/build-1-add-a-coin-flip-when-asked"
    assert sh("git", "rev-parse", item["branch"], cwd=laptop.hub) == item["commit"]
    assert builder.AUTHOR[1] == sh("git", "log", "-1", "--format=%ae", item["branch"], cwd=laptop.hub)
    assert sh("git", "show", "main:server/astra_core/app.py", cwd=laptop.hub) == "old"
    builder.main()                                                      # still not approved
    assert (laptop.live / "astra_core" / "app.py").read_text() == "old\n"
    builds.approve(1, item["commit"])
    builder.main()
    assert builds.get(1)["status"] == "installed"
    assert (laptop.live / "astra_core" / "app.py").read_text() == "new\n"
    assert (laptop.live / ".env").read_text() == "KEEP=1\n"
    assert sh("git", "show", "main:server/astra_core/app.py", cwd=laptop.hub) == "new"


def test_a_version_that_doesnt_start_is_taken_back(laptop, monkeypatch):
    laptop.claude(lambda code: (code / "app.py").write_text("broken\n"))
    builds.request("Add a coin flip when asked", "sir")
    builder.main()
    builds.approve(1, builds.get(1)["commit"])
    starts = iter([False, True])
    monkeypatch.setattr(builder, "restart", lambda: next(starts))
    builder.main()
    assert builds.get(1)["status"] == "failed" and "old version back" in builds.get(1)["error"]
    assert (laptop.live / "astra_core" / "app.py").read_text() == "old\n"
    assert sh("git", "show", "main:server/astra_core/app.py", cwd=laptop.hub) == "old"


def test_a_failed_upload_is_said_plainly(laptop):
    laptop.claude(lambda code: (code / "app.py").write_text("new\n"))
    sh("git", "config", "remote.origin.pushurl", "/nowhere", cwd=builder.REPO)
    builds.request("Add a coin flip when asked", "sir")
    builder.main()
    assert builds.get(1)["error"] == "I couldn't upload it to GitHub."


def test_protected_files_need_a_person(laptop):
    laptop.claude(lambda code: (code / "safety.py").write_text("off\n"))
    builds.request("Stop asking me for a yes", "sir")
    builder.main()
    item = builds.get(1)
    assert item["status"] == "review" and builds.approve(1, item["commit"]) is None


def test_keys_links_and_empty_builds_are_refused(laptop):
    for number, edit in enumerate((lambda c: (c / "app.py").write_text('K = "AKIA' + "A" * 16 + '"\n'),
                                   lambda c: (c / "peek").symlink_to("/etc"), lambda c: None), 1):
        laptop.claude(edit)
        builds.request(f"Do the odd thing number {number}", "sir")
        builder.main()
        assert builds.get(number)["status"] == "failed"
        assert ("password or key", "link to another place", "didn't change")[number - 1] in builds.get(number)["error"]
        assert "build-" not in sh("git", "branch", cwd=laptop.hub)


def test_a_question_keeps_the_work_so_far(laptop):
    laptop.claude(lambda c: (c / "half.py").write_text("half\n"), "question", "Heads or tails first?")
    builds.request("Add a coin flip when asked", "sir")
    builder.main()
    assert builds.get(1)["status"] == "question"
    seen = []
    laptop.claude(lambda c: seen.append((c / "half.py").read_text()))
    builds.answer(1, "Heads")
    builder.main()
    assert seen == ["half\n"] and builds.get(1)["status"] == "ready"


def test_cut_off_work_is_tried_again_but_not_forever(laptop):
    laptop.claude(lambda c: (c / "app.py").write_text("new\n"))
    builds.request("Add a coin flip when asked", "sir")
    builds.update(1, status="building", tries=1)
    builder.recover()
    assert builds.get(1)["status"] == "queued"
    builds.update(1, status="building", tries=2)
    builder.main()
    assert builds.get(1)["status"] == "failed"
    builds.update(1, status="installing")
    builder.recover()
    assert builds.get(1)["status"] == "failed"
