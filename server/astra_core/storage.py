"""Where camera recordings live, organised by date.

Layout (on the Entertainment drive, readable from Windows and Linux):

    Astra/Recordings/
      2026/
        2026-11 November/
          2026-11-16 (Mon)/
            Cats/      14-05-33.mp4
            Alerts/    02-14-09.mp4, 02-14-09.jpg   (person detected while away)
            Motion/    09-30-00.mp4

One folder per year, month and day, then one folder per kind, so no folder
ever fills up with thousands of files. File names are the time the clip
started, which keeps each day folder sorted in time order. Names avoid ":"
and other characters Windows can't use.
"""

from datetime import date, datetime
from pathlib import Path

KINDS = {"cat": "Cats", "person": "Alerts", "motion": "Motion"}

_MONTHS = ["January", "February", "March", "April", "May", "June", "July",
           "August", "September", "October", "November", "December"]
_DAYS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]


def day_dir(root: Path, d: date) -> Path:
    return (root / f"{d.year}"
            / f"{d.year}-{d.month:02d} {_MONTHS[d.month - 1]}"
            / f"{d.isoformat()} ({_DAYS[d.weekday()]})")


def clip_path(root: Path, started: datetime, kind: str, ext: str = "mp4") -> Path:
    """Path for a new clip; creates its folder and never overwrites a file."""
    if kind not in KINDS:
        raise ValueError(f"unknown clip kind {kind!r}, expected one of {sorted(KINDS)}")
    folder = day_dir(root, started.date()) / KINDS[kind]
    folder.mkdir(parents=True, exist_ok=True)
    stem = started.strftime("%H-%M-%S")
    path = folder / f"{stem}.{ext}"
    n = 2
    while path.exists():
        path = folder / f"{stem} ({n}).{ext}"
        n += 1
    return path


def dated_path(root: Path, started: datetime, ext: str = "mp4") -> Path:
    """Like `clip_path`, for a folder that holds only one kind (e.g. Cat Recordings):
    root/2026/2026-11 November/2026-11-17 (Tue)/14-05-33.mp4"""
    folder = day_dir(root, started.date())
    folder.mkdir(parents=True, exist_ok=True)
    stem = started.strftime("%H-%M-%S")
    path = folder / f"{stem}.{ext}"
    n = 2
    while path.exists():
        path = folder / f"{stem} ({n}).{ext}"
        n += 1
    return path


def list_day(root: Path, d: date) -> dict[str, list[str]]:
    """Clips for one day, grouped by kind, oldest first."""
    base = day_dir(root, d)
    return {
        kind: sorted(p.name for p in (base / folder).glob("*") if p.is_file())
        if (base / folder).is_dir() else []
        for kind, folder in KINDS.items()
    }


def status(root: Path) -> dict:
    """Whether the recordings drive is mounted and writable."""
    try:
        root.mkdir(parents=True, exist_ok=True)
        probe = root / ".astra-write-test"
        probe.write_text("ok")
        probe.unlink()
        return {"path": str(root), "writable": True}
    except OSError as e:
        return {"path": str(root), "writable": False, "error": e.strerror or str(e)}


def prune(root: Path, cap_gb: float) -> int:
    """Deletes the oldest recordings until the folder is under `cap_gb`.

    Oldest by modification time, so clips are removed in the order they were
    made. Empty day/month folders left behind are removed too. Returns how
    many files were deleted.
    """
    files = [p for p in root.rglob("*") if p.is_file() and not p.name.startswith(".")]
    total = sum(p.stat().st_size for p in files)
    cap = cap_gb * 1e9
    removed = 0
    for p in sorted(files, key=lambda p: p.stat().st_mtime):
        if total <= cap:
            break
        total -= p.stat().st_size
        p.unlink()
        removed += 1
    if removed:
        for d in sorted((d for d in root.rglob("*") if d.is_dir()), key=lambda d: len(d.parts), reverse=True):
            try:
                d.rmdir()   # only succeeds when empty
            except OSError:
                pass
    return removed
