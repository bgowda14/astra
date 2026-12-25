import time
from datetime import datetime, timedelta
from email.message import EmailMessage

import pytest

from astra_core import day as day_mod
from astra_core.agent import system_prompt


class FakeIMAP:
    """Records every IMAP command; fails the test on anything that writes."""

    def __init__(self, *a, **k):
        self.calls = []

    def login(self, user, pw):
        self.calls.append(("login", user))

    def select(self, box, readonly=False):
        assert readonly, "the inbox must be opened read-only"
        self.calls.append(("select", box, readonly))
        return "OK", [b"2"]

    def uid(self, cmd, *args):
        self.calls.append(("uid", cmd) + args)
        assert cmd in ("SEARCH", "FETCH"), f"IMAP {cmd} would change the mailbox"
        if cmd == "SEARCH":
            return "OK", [b"7 8"]
        assert "PEEK" in args[1], "fetching without PEEK marks mail as read"
        msg = EmailMessage()
        msg["From"] = "Dana Lee <dana@acme.example>"
        msg["Subject"] = "Can you confirm Thursday?" if args[0] == b"8" else "Weekly newsletter"
        msg["Date"] = "Tue, 17 Nov 2026 09:00:00 -0700"
        msg["Message-ID"] = f"<m{args[0].decode()}@acme>"
        msg.set_content("Please confirm the 45 minute visit. The deadline is tomorrow.")
        flags = b"8 (FLAGS () UID 8)" if args[0] == b"8" else b"7 (FLAGS (\\Seen) UID 7)"
        return "OK", [(flags, msg.as_bytes())]

    def logout(self):
        self.calls.append(("logout",))


@pytest.fixture
def accounts(tmp_path, monkeypatch):
    f = tmp_path / "accounts.env"
    f.write_text("GMAIL_ADDRESS=me@example.com\nGMAIL_APP_PASSWORD=abcd efgh ijkl mnop\n")
    monkeypatch.setattr(day_mod, "ACCOUNTS_FILE", f)
    return f


def test_inbox_is_read_only_and_newest_first(accounts, monkeypatch):
    fake = FakeIMAP()
    monkeypatch.setattr(day_mod.imaplib, "IMAP4_SSL", lambda *a, **k: fake)
    mails = day_mod.read_inbox()
    assert [m.subject for m in mails] == ["Can you confirm Thursday?", "Weekly newsletter"]
    assert mails[0].unread and not mails[1].unread
    assert mails[0].sender == "Dana Lee"
    assert ("select", "INBOX", True) in fake.calls


@pytest.mark.asyncio
async def test_sorting_falls_back_to_keywords_without_a_brain(monkeypatch):
    monkeypatch.setattr(day_mod.config, "OPENAI_API_KEY", "")
    monkeypatch.setattr(day_mod.config, "MAIL_FOCUS_WORDS", ["lease"])
    mails = [day_mod.Mail("a", "Dana", "Your lease renewal", time.time(), True),
             day_mod.Mail("b", "Shop", "Your receipt", time.time(), False)]
    await day_mod.sort_mail(mails, {})
    assert mails[0].kind == "priority" and mails[1].kind == ""


@pytest.mark.asyncio
async def test_your_own_focus_shapes_the_sorting(monkeypatch):
    monkeypatch.setattr(day_mod.config, "OPENAI_API_KEY", "")
    monkeypatch.setattr(day_mod.config, "MAIL_FOCUS", "house move")
    monkeypatch.setattr(day_mod.config, "MAIL_FOCUS_ABOUT", "anything about the move")
    monkeypatch.setattr(day_mod.config, "MAIL_FOCUS_SKIP", "furniture adverts")
    prompt = day_mod._for_owner(day_mod.SORT_PROMPT)
    assert '"priority" (anything about the move)' in prompt and "marketing, furniture adverts" in prompt
    assert "{priority}" not in prompt and "{skip}" not in prompt
    # Mail cached under the focus's own name still counts as priority.
    mails = [day_mod.Mail("a", "Dana", "Keys", time.time(), True)]
    await day_mod.sort_mail(mails, {"a": {"kind": "house move", "summary": "", "todo": ""}})
    assert mails[0].kind == "priority"
    day = day_mod.Day(mail=mails)
    assert "1 house move-related" in day.summary(datetime(2026, 11, 17, 8, 0).astimezone())


def test_day_summary_puts_priority_mail_first():
    now = datetime(2026, 11, 17, 8, 0).astimezone()
    d = day_mod.Day(
        events=[day_mod.Event("Visit from Acme", now + timedelta(hours=6), None, False, "Zoom", "Work")],
        mail=[day_mod.Mail("b", "Shop", "Receipt", time.time(), True, kind="other"),
              day_mod.Mail("a", "Dana", "Visit Thursday", time.time(), True, kind="priority",
                           summary="Wants you to confirm Thursday.")])
    text = d.summary(now)
    assert "today 2:00 PM: Visit from Acme at Zoom" in text
    assert "1 priority" in text
    assert "Dana: Visit Thursday" in text and "Receipt" not in text


def test_your_day_is_only_for_kath():
    assert "Visit from Acme" in system_prompt(title="sir", day="- today: Visit from Acme")
    for other in ("ma'am", None):
        p = system_prompt(title=other, day="- today: Visit from Acme")
        assert "Visit from Acme" not in p


@pytest.mark.asyncio
async def test_email_and_calendar_tools_refuse_other_voices():
    from astra_core import main
    for who in ("ma'am", None):
        main.current_speaker.set(who)
        assert (await main.tool_check_email({}))["ok"] is False
        assert (await main.tool_get_calendar({"days": 3}))["ok"] is False


@pytest.mark.asyncio
async def test_check_email_filters(monkeypatch):
    from astra_core import main
    w = day_mod.DayWatcher()
    w.day = day_mod.Day(updated=time.time(), mail=[
        day_mod.Mail("a", "Dana", "Visit Thursday", time.time(), True, kind="priority"),
        day_mod.Mail("b", "Bank", "Statement ready", time.time(), True, kind="important")])
    monkeypatch.setattr(main, "day_watcher", w)
    main.current_speaker.set("sir")
    got = await main.tool_check_email({"only": "priority"})
    assert got["ok"] and len(got["emails"]) == 1 and "Dana" in got["emails"][0]
    got = await main.tool_check_email({"about": "bank"})
    assert "Statement" in got["emails"][0]


def test_instinct_digest_is_recognised():
    assert day_mod.is_digest("Instinct", "assistant@instinct.example", "Your to-do list for Tuesday")
    assert day_mod.is_digest("Muse", "muse@meta.example", "Today's priorities")
    assert not day_mod.is_digest("Dana Lee", "dana@acme.example", "Your to-do list")      # not the assistant
    assert not day_mod.is_digest("Instinct", "assistant@instinct.example", "Welcome to Instinct")  # not a list


@pytest.mark.asyncio
async def test_todos_put_instinct_first_and_skip_duplicates(tmp_path, monkeypatch):
    monkeypatch.setattr(day_mod, "DONE_FILE", tmp_path / "done.json")
    w = day_mod.DayWatcher()
    digest = day_mod.Mail("d1", "Instinct", "Your to-do list", time.time(), True, address="hi@instinct.example")
    w.cache["digest:d1"] = {"todos": [{"text": "Reply to Dana at Acme to confirm", "who": "Dana", "due": "Thursday"}]}
    mails = [digest,
             day_mod.Mail("m1", "Dana Lee", "Visit", time.time(), True, kind="priority",
                          todo="Reply to Dana to confirm Thursday"),
             day_mod.Mail("m2", "Corner Garage", "Booking", time.time(), True, kind="priority",
                          todo="Confirm the Corner Garage booking by Friday"),
             day_mod.Mail("m3", "Shop", "Receipt", time.time(), False, kind="other")]
    todos = await w._todos(mails)
    assert [t.source for t in todos] == ["instinct", "astra"]          # Dana once, from Instinct
    assert "Corner Garage" in todos[1].text
    w.day.todos = todos
    assert w.mark_done(todos[1].id)
    assert [t.source for t in await w._todos(mails)] == ["instinct"]  # done stays done
    assert todos[0].id == (await w._todos(mails))[0].id                # stable ids


@pytest.mark.asyncio
async def test_todo_tools_are_kath_only():
    from astra_core import main
    main.current_speaker.set("ma'am")
    assert (await main.tool_get_todos({}))["ok"] is False
    assert (await main.tool_mark_todo_done({"id": "a1"}))["ok"] is False


def test_digest_sent_from_your_own_gmail_counts(accounts):
    assert day_mod.is_digest("Alex", "me@example.com", "To-do list for today")
    assert not day_mod.is_digest("Alex", "me@example.com", "Lunch?")


@pytest.mark.asyncio
async def test_done_stays_done_in_instincts_next_list(tmp_path, monkeypatch):
    monkeypatch.setattr(day_mod, "CACHE_FILE", tmp_path / "c.json")
    monkeypatch.setattr(day_mod, "DONE_FILE", tmp_path / "d.json")
    w = day_mod.DayWatcher()

    def digest(key, *items):
        w.cache["digest:" + key] = {"todos": [{"text": t, "who": who} for t, who in items]}
        return [day_mod.Mail(key, "Instinct", "Your to-do list", time.time(), True, address="hi@instinct.example")]

    w.day.todos = await w._todos(digest("d1", ("Reply to Dana at Acme to confirm the interview", "Acme")))
    assert w.mark_done(w.day.todos[0].id)
    later = digest("d2", ("Reply to Dana at Acme and confirm the interview", "Acme"),
                   ("Send Acme the signed offer letter", "Acme"),
                   ("Reply to Dana at Globex to confirm the interview", "Globex"))
    left = [t.text for t in await w._todos(later)]
    assert left == ["Send Acme the signed offer letter", "Reply to Dana at Globex to confirm the interview"]
    again = day_mod.DayWatcher()          # after a restart
    again.cache = w.cache
    assert len(await again._todos(later)) == 2
    assert not day_mod.same_todo("Pay rent by Jan 1", "", "Pay rent by Feb 1", "")
