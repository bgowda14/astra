import json
import sqlite3
import tarfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

from astra_core import backup, watchdog

T = datetime(2026, 12, 1, 4, 0, tzinfo=timezone.utc)


def _data(tmp_path: Path) -> Path:
    d = tmp_path / "data"
    (d / "vault" / "Memories").mkdir(parents=True)
    (d / "vault" / "Memories" / "Sir.md").write_text("- likes chai\n")
    (d / "knowledge").mkdir()
    (d / "knowledge" / "profile.md").write_text("profile")
    (d / "lights.json").write_text("{}")
    (d / ".env").write_text("SECRET=1")
    (d / "accounts.env").write_text("PASSWORD=1")
    db = sqlite3.connect(d / "brain.db")
    db.execute("CREATE TABLE memories (text TEXT)")
    db.execute("INSERT INTO memories VALUES ('likes chai')")
    db.commit()
    db.close()
    return d


def test_backup_goes_to_every_place_without_secrets(tmp_path):
    d = _data(tmp_path)
    ssd, hdd = tmp_path / "ssd", tmp_path / "hdd"
    result = backup.run(d, [ssd, hdd], T)
    assert all(p["ok"] for p in result["places"].values())
    for place in (ssd, hdd):
        with tarfile.open(place / "astra-brain-2026-12-01.tar.gz") as tar:
            names = tar.getnames()
            assert "brain.db" in names and "vault/Memories/Sir.md" in names and "knowledge/profile.md" in names
            assert not any("env" in n for n in names)
            tar.extract("brain.db", tmp_path / "out", filter="data")
    restored = sqlite3.connect(tmp_path / "out" / "brain.db")
    assert restored.execute("SELECT text FROM memories").fetchone()[0] == "likes chai"
    assert json.loads((d / "backup-status.json").read_text())["file"] == "astra-brain-2026-12-01.tar.gz"


def test_big_files_in_the_vault_are_left_out(tmp_path, monkeypatch):
    d = _data(tmp_path)
    vault = tmp_path / "Astra Brain"
    (vault / "02-Projects").mkdir(parents=True)
    (vault / "02-Projects" / "Astra.md").write_text("# Astra")
    (vault / "00-Inbox").mkdir()
    (vault / "00-Inbox" / "video.mov").write_bytes(b"x" * 2_000_000)
    monkeypatch.setattr(backup, "MAX_FILE_MB", 1)
    backup.run(d, [tmp_path / "ssd"], T, vault_dir=vault)
    with tarfile.open(tmp_path / "ssd" / "astra-brain-2026-12-01.tar.gz") as tar:
        names = tar.getnames()
    assert "vault/02-Projects/Astra.md" in names and "vault/00-Inbox/video.mov" not in names


def test_only_the_newest_14_are_kept(tmp_path):
    d = _data(tmp_path)
    ssd = tmp_path / "ssd"
    for i in range(16):
        backup.run(d, [ssd], T + timedelta(days=i))
    files = sorted(p.name for p in ssd.glob("*.tar.gz"))
    assert len(files) == 14
    assert files[0] == "astra-brain-2026-12-03.tar.gz" and files[-1] == "astra-brain-2026-12-16.tar.gz"


def test_read_only_disk_is_reported_not_fatal(tmp_path):
    d = _data(tmp_path)
    ro = tmp_path / "ro"
    ro.mkdir()
    ro.chmod(0o500)
    try:
        result = backup.run(d, [tmp_path / "ssd", ro], T)
    finally:
        ro.chmod(0o700)
    assert result["places"][str(tmp_path / "ssd")]["ok"]
    assert not result["places"][str(ro)]["ok"]


def test_unmounted_disk_is_skipped():
    assert backup._disk_missing(Path("/mnt/no-such-disk-astra/Astra/Backups"))
    assert not backup._disk_missing(Path("/home/someone/astra-data/backups"))


def test_watchdog_flags_missing_and_partial_backups(tmp_path):
    d = _data(tmp_path)
    assert watchdog.check_backup(d, T) == ["No backup has run yet"]
    ro = tmp_path / "ro"
    ro.mkdir()
    ro.chmod(0o500)
    try:
        backup.run(d, [tmp_path / "ssd", ro], T)
    finally:
        ro.chmod(0o700)
    problems = watchdog.check_backup(d, T + timedelta(hours=1))
    assert len(problems) == 1 and str(ro) in problems[0]
    assert any("No backup since" in p for p in watchdog.check_backup(d, T + timedelta(days=2)))


def test_watchdog_writes_each_problem_once_and_when_fixed(tmp_path):
    d = _data(tmp_path)
    sent = []
    assert watchdog.report(d, ["Astra is down"], T, notify=sent.append) == (["Astra is down"], [])
    assert watchdog.report(d, ["Astra is down"], T, notify=sent.append) == ([], [])
    assert watchdog.report(d, [], T, notify=sent.append) == ([], ["Astra is down"])
    text = (d / "vault" / "00-Inbox" / "Brain-Alerts.md").read_text()
    assert text.count("PROBLEM: Astra is down") == 1 and "fixed: Astra is down" in text
    assert sent == ["Astra is down"]
