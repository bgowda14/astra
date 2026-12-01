"""Daily backup of Astra's second brain, kept on two disks.

    python -m astra_core.backup          (run daily at 04:00 by astra-backup.timer)

Each run makes one file, astra-brain-YYYY-MM-DD.tar.gz, holding:
    brain.db     a consistent snapshot (SQLite's own backup, safe while Astra runs)
    vault/       the whole vault (Astra Brain on the shared drive; files over 25 MB left out)
    knowledge/   the profile and other files you wrote
    *.json/.txt  small settings (lights, pronunciations, songs, ...)

It is written to every folder in ASTRA_BACKUP_DIRS (the SSD and the hard disk)
and only the newest KEEP files are kept in each. Passwords and keys (.env,
accounts.env, camera.env) are left out on purpose. A folder that can't be
written (the hard disk while Windows keeps it read-only) is skipped and
reported in backup-status.json, which the watchdog reads.
"""

import json
import logging
import os
import sqlite3
import sys
import tarfile
import tempfile
from datetime import datetime
from pathlib import Path

from . import config

log = logging.getLogger("astra.backup")

KEEP = config.BACKUP_KEEP
PREFIX = "astra-brain-"
FOLDERS = ("knowledge",)
MAX_FILE_MB = 25
SMALL_FILES = ("lights.json", "pronunciations.json", "songs.txt", "camera.json", "todos-done.json",
               "tv_screen.json")
STATUS = "backup-status.json"


def _snapshot_db(src: Path, dst: Path) -> None:
    """Copies the database with SQLite's backup API, so a write in progress can't corrupt it."""
    source = sqlite3.connect(f"file:{src}?mode=ro", uri=True)
    target = sqlite3.connect(dst)
    try:
        source.backup(target)
    finally:
        target.close()
        source.close()


def _small(info: tarfile.TarInfo) -> tarfile.TarInfo | None:
    """Leaves out very big files (videos, disk images) dropped into the vault."""
    return None if info.isfile() and info.size > MAX_FILE_MB * 1_000_000 else info


def make_archive(data_dir: Path, out: Path, vault_dir: Path | None = None) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        with tarfile.open(out, "w:gz") as tar:
            db = data_dir / "brain.db"
            if db.exists():
                snap = Path(tmp) / "brain.db"
                _snapshot_db(db, snap)
                tar.add(snap, arcname="brain.db")
            vault_dir = vault_dir or data_dir / "vault"
            if vault_dir.is_dir():
                tar.add(vault_dir, arcname="vault", filter=_small)
            for name in FOLDERS:
                if (data_dir / name).is_dir():
                    tar.add(data_dir / name, arcname=name)
            for name in SMALL_FILES:
                if (data_dir / name).is_file():
                    tar.add(data_dir / name, arcname=name)


def prune(folder: Path, keep: int = KEEP) -> list[str]:
    """Deletes all but the newest `keep` backups in a folder. Returns the names removed."""
    files = sorted(folder.glob(f"{PREFIX}*.tar.gz"))
    removed = []
    for f in files[:-keep] if keep > 0 else files:
        f.unlink()
        removed.append(f.name)
    return removed


def _disk_missing(target: Path) -> bool:
    """True for a folder on an external/second disk (/mnt, /media) that isn't mounted,
    so a backup never lands on the SSD's empty mount point by mistake."""
    parts = target.parts
    if len(parts) < 3 or parts[1] not in ("mnt", "media"):
        return False
    path = target
    while path != path.parent:
        if path.exists() and os.path.ismount(path) and path != Path("/"):
            return False
        path = path.parent
    return True


def run(data_dir: Path | None = None, targets: list[Path] | None = None, today: datetime | None = None,
        vault_dir: Path | None = None) -> dict:
    if data_dir is None:
        data_dir, vault_dir = config.DATA_DIR, vault_dir or config.VAULT_DIR
    data_dir = Path(data_dir)
    targets = targets if targets is not None else config.BACKUP_DIRS
    today = today or datetime.now().astimezone()
    name = f"{PREFIX}{today:%Y-%m-%d}.tar.gz"
    result = {"time": today.isoformat(timespec="seconds"), "file": name, "places": {}}

    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / name
        try:
            make_archive(data_dir, archive, vault_dir)
        except Exception as e:  # noqa: BLE001 - reported, never crashes the timer silently
            result["error"] = f"could not build the backup: {e}"
            _save_status(data_dir, result)
            return result
        result["size_kb"] = archive.stat().st_size // 1024
        data = archive.read_bytes()

    for target in targets:
        if _disk_missing(target):
            result["places"][str(target)] = {"ok": False, "error": "disk not mounted"}
            continue
        try:
            target.mkdir(parents=True, exist_ok=True)
            part = target / (name + ".part")
            part.write_bytes(data)
            part.replace(target / name)
            removed = prune(target)
            kept = len(list(target.glob(f"{PREFIX}*.tar.gz")))
            result["places"][str(target)] = {"ok": True, "kept": kept, "removed": removed}
        except OSError as e:
            result["places"][str(target)] = {"ok": False, "error": e.strerror or str(e)}
    _save_status(data_dir, result)
    return result


def _save_status(data_dir: Path, result: dict) -> None:
    try:
        (data_dir / STATUS).write_text(json.dumps(result, indent=2), encoding="utf-8")
    except OSError as e:
        log.warning("could not save backup status: %s", e)


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    result = run()
    print(json.dumps(result, indent=2))
    if "error" in result:
        return 1
    # Success if at least one disk has today's copy; the watchdog flags the rest.
    return 0 if any(p["ok"] for p in result["places"].values()) else 1


if __name__ == "__main__":
    sys.exit(main())
