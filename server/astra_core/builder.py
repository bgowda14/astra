"""Builds what the owner asked for, on the laptop. Runs as its own service (astra-builder).

For each request: a fresh copy of the code from GitHub, Claude Code works on it
inside a sealed box, the tests run, and the result is pushed as a branch. It is
installed only after the owner's yes (builds.approve), and put back if Astra
doesn't come up healthy.

The box (bubblewrap) can write only to that one copy of the code. The home
folder is hidden inside it: no ~/astra-data, no accounts, no keys, no GitHub
login, no live Astra. Claude Code's own sign-in is the one thing let through,
because it needs it to work. The network is open to Claude Code, and closed
while the finished code is tested.
"""

from __future__ import annotations

import json
import logging
import os
import re
import shutil
import subprocess
import time
import urllib.request
from pathlib import Path

from . import builds, safety

log = logging.getLogger("astra.builder")

HOME = Path.home()
ROOT = HOME / "build"
REPO = ROOT / "astra"            # a clone used only for building
WORK = ROOT / "work"
UV_CACHE = ROOT / "uv-cache"     # its own, so a build can't alter the packages the live Astra uses
LIVE = HOME / "astra" / "server"
UV = HOME / ".local" / "bin" / "uv"
CLAUDE = HOME / ".local" / "bin" / "claude"
GH = HOME / ".local" / "bin" / "gh"      # holds the GitHub sign-in; only used outside the box
SIGN_IN = HOME / ".claude" / ".credentials.json"
MODEL = os.getenv("ASTRA_BUILD_MODEL", "sonnet")
BUILD_S = 40 * 60
TEST_S = 15 * 60
HEALTH = "http://127.0.0.1:8000/health"
AUTHOR = ("Bharath Gowda", "133321025+bgowda14@users.noreply.github.com")

# Never installed by voice: the guard rails, this builder, what runs on the laptop, and new packages.
PROTECTED = re.compile(r"^(?:server/astra_core/(?:safety|voiceauth|builds|builder|config|mcp_server)\.py"
                       r"|server/deploy/.*|server/pyproject\.toml|server/uv\.lock|\.github/.*|CLAUDE\.md|AGENTS\.md"
                       r"|\.gitattributes|\.gitmodules)$")

SCHEMA = {"type": "object", "additionalProperties": False, "required": ["outcome", "summary", "question"],
          "properties": {
              "outcome": {"type": "string", "enum": ["built", "question", "cannot"]},
              "summary": {"type": "string", "description": "one or two short spoken sentences: what it does now and "
                                                           "how to use it, or why it can't be built"},
              "question": {"type": "string", "description": "only for outcome question: the one thing to ask"}}}

PROMPT = """You are adding a feature to Astra, a home voice assistant. The code is in this folder; the server is in \
server/. Read CLAUDE.md first and follow it.

The owner asked by voice, so words may be misheard:
<request>
{text}
</request>
{answers}
How to work:
- Make the smallest change that does what was asked, in the style of the code around it, with tests.
- Run the tests from server/ with: .venv/bin/python -m pytest -q
- You are in a sealed copy. Don't commit or push (that happens after you), don't install packages, and don't contact \
the home's lights, TV, camera or the running Astra. Use fakes in tests, as the existing tests do.
- Anything that spends money, sends messages, or deletes things must go through ask_first() so the owner is asked. \
Never weaken safety.py or who is allowed to do what.
- If the request is unclear in a way that changes what you'd build, or it needs an account, a purchase, a new package \
or a key, stop and return outcome "question" with one short question. Never invent a key.
- If it can't be done in this code, return outcome "cannot" and say why.
Finish with the structured result. The summary is spoken aloud: plain words, no code or file names."""


_KEYS = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY|\b(?:sk|rk|pk)-[A-Za-z0-9_-]{16,}|\b(?:gh[pous]|github_pat)_[A-Za-z0-9_]{20,}"
                   r"|\bAKIA[0-9A-Z]{16}\b|\bAIza[0-9A-Za-z_-]{35}\b|\bxox[abpr]-[A-Za-z0-9-]{10,}")


class BuildError(Exception):
    """Its text is spoken to the owner."""


class Cancelled(Exception):
    pass


def run(*args, cwd: Path | None = None, timeout: int = 300, check: bool = True, env: dict | None = None) -> str:
    done = subprocess.run([str(a) for a in args], cwd=cwd, timeout=timeout, capture_output=True, text=True,
                          env={**os.environ, **(env or {})}, stdin=subprocess.DEVNULL)
    if check and done.returncode:
        log.error("%s failed: %s", " ".join(map(str, args[:4])), safety.redact((done.stderr or done.stdout)[-1500:]))
        if "push" in args:
            raise BuildError("I couldn't upload it to GitHub.")
        raise BuildError("A step went wrong on the laptop. Claude can find it in the builder's log.")
    return done.stdout.strip()


def git(*args, cwd: Path | None = None, **kw) -> str:
    return run("git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
               "-c", "credential.helper=", "-c", f"credential.https://github.com.helper=!{GH} auth git-credential",
               "-c", f"user.name={AUTHOR[0]}", "-c", f"user.email={AUTHOR[1]}", *args, cwd=cwd or REPO, **kw)


def boxed(work: Path, *command, network: bool, sign_in: bool) -> list[str]:
    """The command, wrapped so that it can only write to `work`."""
    box = ["bwrap", "--die-with-parent", "--new-session", "--unshare-pid", "--unshare-ipc", "--clearenv",
           "--ro-bind", "/usr", "/usr", "--ro-bind", "/etc", "/etc",
           "--symlink", "usr/bin", "/bin", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
           "--symlink", "usr/sbin", "/sbin",
           "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--tmpfs", "/run",
           "--ro-bind-try", "/run/systemd/resolve", "/run/systemd/resolve",
           "--tmpfs", str(HOME)]
    if not network:
        box += ["--unshare-net"]
    if sign_in:
        real = CLAUDE.resolve()
        box += ["--ro-bind", str(real), str(CLAUDE), "--dir", str(SIGN_IN.parent), "--bind", str(SIGN_IN), str(SIGN_IN)]
    box += ["--bind", str(work), str(work), "--ro-bind", str(work / ".git"), str(work / ".git"),
            "--chdir", str(work),
            "--setenv", "HOME", str(HOME), "--setenv", "PATH", f"{CLAUDE.parent}:/usr/bin:/bin",
            "--setenv", "LANG", "C.UTF-8", "--setenv", "DISABLE_AUTOUPDATER", "1",
            "--setenv", "BASH_DEFAULT_TIMEOUT_MS", "600000", "--setenv", "BASH_MAX_TIMEOUT_MS", "900000"]
    return [*box, "--", *map(str, command)]


def fresh_sign_in(now: float | None = None) -> None:
    """Claude Code renews its sign-in by itself, but not inside the box. Renew it first if it
    would run out during a build."""
    def left() -> float:
        try:
            expires = json.loads(SIGN_IN.read_text())["claudeAiOauth"]["expiresAt"]
        except (OSError, ValueError, KeyError, TypeError):
            raise BuildError("Claude Code isn't signed in on the laptop.") from None
        return expires / 1000 - (now or time.time())
    if left() > BUILD_S + 300:
        return
    if left() > 240:
        time.sleep(left() - 240)   # it only renews when nearly out
    run(CLAUDE, "-p", "Say ok.", "--model", MODEL, "--tools", "", "--strict-mcp-config", "--no-session-persistence",
        cwd=ROOT, timeout=180, check=False)
    if left() < BUILD_S:
        raise BuildError("Claude Code's sign-in on the laptop has run out. Sign in there again.")


def workspace(item: dict) -> Path:
    """A copy of the code for this request: new from main, or the one from before a question."""
    work = WORK / str(item["id"])
    git("fetch", "-q", "--prune", "origin")
    if not (work / ".git").exists():
        shutil.rmtree(work, ignore_errors=True)
        git("worktree", "prune")
        WORK.mkdir(parents=True, exist_ok=True)
        git("worktree", "add", "-q", "-B", item["branch"], work, "origin/main")
    run(UV, "sync", "-q", "--frozen", cwd=work / "server", timeout=1200, env={"UV_CACHE_DIR": str(UV_CACHE)})
    return work


def clean_up(number: int) -> None:
    work = WORK / str(number)
    if work.exists():
        git("worktree", "remove", "--force", work, check=False)
        shutil.rmtree(work, ignore_errors=True)


def branch_name(item: dict) -> str:
    slug = "-".join(re.findall(r"[a-z0-9]+", item["text"].lower())[:6])[:40].strip("-")
    return f"claude/build-{item['id']}-{slug}"


def ask_claude(item: dict, work: Path) -> dict:
    answers = "".join(f"\nYou asked: {a['question']}\nThe owner answered: {a['answer']}\n" for a in item["answers"])
    command = boxed(work, CLAUDE, "-p", PROMPT.format(text=item["text"], answers=answers),
                    "--model", MODEL, "--output-format", "json", "--json-schema", json.dumps(SCHEMA),
                    "--tools", "Read,Edit,Write,Glob,Grep,Bash", "--allowedTools", "Read,Edit,Write,Glob,Grep,Bash",
                    "--permission-mode", "acceptEdits", "--strict-mcp-config", "--no-session-persistence",
                    network=True, sign_in=True)
    out = ROOT / "last-build.json"
    with open(out, "w") as f:
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=f, stderr=subprocess.STDOUT)
        until = time.time() + BUILD_S
        try:
            while child.poll() is None:
                if (builds.get(item["id"]) or {}).get("status") != "building":
                    raise Cancelled
                if time.time() > until:
                    raise BuildError(f"It took longer than {BUILD_S // 60} minutes, so I stopped it.")
                time.sleep(2)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
    return result_of(out.read_text(encoding="utf-8", errors="replace"))


def result_of(text: str) -> dict:
    for line in reversed(text.strip().splitlines()):
        try:
            reply = json.loads(line)
        except ValueError:
            continue
        if not isinstance(reply, dict) or reply.get("type") != "result":
            continue
        result = reply.get("structured_output")
        if isinstance(result, dict) and result.get("outcome") in ("built", "question", "cannot"):
            return result
        log.error("claude: %s", safety.redact(str(reply.get("result"))[:500]))
        if re.search(r"limit", str(reply.get("result")), re.I):
            raise BuildError("Your Claude plan has reached its usage limit for now.")
        break
    raise BuildError("Claude stopped without finishing.")


def run_tests(work: Path) -> None:
    done = subprocess.run(boxed(work, "sh", "-c", "cd server && exec .venv/bin/python -m pytest -q -p no:cacheprovider",
                                network=False, sign_in=False),
                          capture_output=True, text=True, timeout=TEST_S, stdin=subprocess.DEVNULL)
    if done.returncode:
        log.error("tests: %s", done.stdout[-3000:])
        raise BuildError("The tests didn't pass, so I haven't kept it.")


def check_changes(work: Path) -> list[str]:
    """What changed, after refusing anything that shouldn't leave the box."""
    if any(p != work / ".git" for p in work.rglob(".git") if ".venv" not in p.parts):
        raise BuildError("It left another repository inside the code, so I stopped.")
    git("add", "-A", cwd=work)
    changed = [f for f in git("diff", "--cached", "--name-only", "-z", "origin/main", cwd=work).split("\0") if f]
    if not changed:
        raise BuildError("Claude didn't change anything.")
    if re.search(r"^:\d+ 1[26]0000 ", git("diff", "--cached", "--raw", "origin/main", cwd=work), re.M):
        raise BuildError("It added a link to another place on the laptop, so I stopped.")
    added = "\n".join(line[1:] for line in git("diff", "--cached", "origin/main", cwd=work).splitlines()
                      if line.startswith("+") and not line.startswith("+++"))
    if _KEYS.search(added) or any(Path(f).name.startswith(".env") for f in changed):
        raise BuildError("It contains something that looks like a password or key, so I didn't upload it.")
    return changed


def build(item: dict) -> None:
    n = item["id"]
    if not item["branch"]:
        item = builds.update(n, branch=branch_name(item)) or item
    fresh_sign_in()
    work = workspace(item)
    result = ask_claude(item, work)
    summary = safety.redact(" ".join(result["summary"].split()))[:400]
    if result["outcome"] == "question":
        question = safety.redact(" ".join(result["question"].split()))[:400] or "What exactly should it do?"
        builds.update(n, ("building",), status="question", question=question)
        return
    if result["outcome"] == "cannot":
        clean_up(n)
        builds.update(n, ("building",), status="failed", error=summary)
        return
    changed = check_changes(work)
    run_tests(work)
    if (builds.get(n) or {}).get("status") != "building":
        raise Cancelled
    title = item["text"][:1].upper() + item["text"][1:]
    title = title if len(title) <= 68 else title[:65].rsplit(" ", 1)[0] + "..."
    git("commit", "-q", "-m", f"{title}\n\n{summary}\n\nAsked for by voice (build {n}), built on the laptop.\n\n"
        "Co-Authored-By: Claude <noreply@anthropic.com>", cwd=work)
    commit = git("rev-parse", "HEAD", cwd=work)
    git("push", "-q", "origin", f"HEAD:refs/heads/{item['branch']}", cwd=work, timeout=120)
    clean_up(n)
    held = [f for f in changed if PROTECTED.match(f)]
    builds.update(n, ("building",), status="review" if held else "ready", commit=commit, summary=summary,
                  error=f"It touches {len(held)} protected file{'s' if len(held) != 1 else ''}." if held else "")


# ------------------------------------------------------------------ installing

def healthy(wait_s: int = 90) -> bool:
    until = time.time() + wait_s
    while time.time() < until:
        time.sleep(3)
        try:
            with urllib.request.urlopen(HEALTH, timeout=5) as r:
                if json.load(r).get("status") == "ok":
                    return True
        except (OSError, ValueError):
            continue
    return False


def restart() -> bool:
    run("systemctl", "--user", "restart", "astra-core", timeout=120, check=False)
    return healthy()


def install(item: dict) -> None:
    """Joins an approved build to the main code, tests the two together, and puts it live."""
    n, work = item["id"], WORK / f"{item['id']}"
    clean_up(n)
    git("fetch", "-q", "--prune", "origin")
    if git("rev-parse", f"origin/{item['branch']}") != item["commit"]:
        raise BuildError("The build changed after you approved it, so I haven't installed it.")
    WORK.mkdir(parents=True, exist_ok=True)
    git("worktree", "add", "-q", "--detach", work, "origin/main")
    try:
        git("merge", "-q", "--no-ff", "-m", f"Merge build {n}: {item['text'][:60]}", item["commit"], cwd=work)
    except BuildError:
        raise BuildError("It clashes with newer changes. Claude needs to join them by hand.") from None
    if any(PROTECTED.match(f) for f in git("diff", "--name-only", "origin/main", "HEAD", cwd=work).splitlines()):
        raise BuildError("It touches protected files, so it can't be installed by voice.")
    run(UV, "sync", "-q", "--frozen", cwd=work / "server", timeout=1200, env={"UV_CACHE_DIR": str(UV_CACHE)})
    run_tests(work)
    before = ROOT / "rollback" / f"before-build-{n}.tgz"
    before.parent.mkdir(parents=True, exist_ok=True)
    run("tar", "--exclude", "./.venv", "--exclude", "__pycache__", "-czf", before, "-C", LIVE, ".")
    before.chmod(0o600)   # it holds the live settings
    new = ROOT / "install.tar"
    git("archive", "-o", new, "HEAD:server", cwd=work)
    run("tar", "-xf", new, "-C", LIVE)
    run(UV, "sync", "-q", "--no-dev", "--frozen", cwd=LIVE, timeout=1200)
    if not restart():
        run("tar", "-xzf", before, "-C", LIVE)
        back = restart()
        raise BuildError("Astra didn't start with it, so I put the old version back."
                         if back else "Astra didn't start with it, and the old version isn't answering either.")
    try:
        git("push", "-q", "origin", "HEAD:refs/heads/main", cwd=work, timeout=120)
    except BuildError:
        log.error("build %s is live but main wasn't pushed", n)
        builds.update(n, summary=f"{item['summary']} GitHub didn't take the change, so tell Claude.")
    clean_up(n)
    builds.update(n, ("installing",), status="installed")


# ------------------------------------------------------------------ the queue

def recover() -> None:
    """After a crash or a restart: nothing else is building, so these were cut off."""
    for item in builds.every():
        if item["status"] == "building":
            builds.update(item["id"], ("building",), status="queued")
        elif item["status"] == "installing":
            builds.update(item["id"], ("installing",), status="failed",
                          error="The laptop stopped in the middle of installing it. Check it with Claude.")


def next_item() -> dict | None:
    waiting = [i for i in builds.every() if i["status"] in builds.WORK]
    return min(waiting, key=lambda i: (i["status"] != "approved", i["id"])) if waiting else None


def do(item: dict) -> None:
    n, installing = item["id"], item["status"] == "approved"
    tries = item["tries"] + (0 if installing else 1)
    item = builds.update(n, (item["status"],), status="installing" if installing else "building", tries=tries)
    if item is None:
        return
    log.info("build %s: %s", n, item["status"])
    try:
        if tries > 2:
            raise BuildError("It was cut off twice, so I stopped trying.")
        install(item) if installing else build(item)
    except Cancelled:
        clean_up(n)
    except (BuildError, subprocess.TimeoutExpired, OSError) as e:
        log.exception("build %s", n)
        clean_up(n)
        error = str(e) if isinstance(e, BuildError) else "Something on the laptop went wrong."
        builds.update(n, ("building", "installing"), status="failed", error=error)
    log.info("build %s: now %s", n, (builds.get(n) or {}).get("status"))


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    (builds.folder() / "wake").unlink(missing_ok=True)   # anything newer starts us again
    recover()
    while (item := next_item()) is not None:
        do(item)


if __name__ == "__main__":
    main()
