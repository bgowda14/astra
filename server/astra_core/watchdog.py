"""Checks every 10 minutes that the second brain is healthy (astra-watchdog.timer).

    python -m astra_core.watchdog

Looks at: Astra itself, the camera software, free disk and memory, and
whether last night's backup reached both disks. A new problem is written to
vault/00-Inbox/Brain-Alerts.md (and sent as a pop-up when ntfy is set up);
it is written again only when it clears, so the file doesn't fill with repeats.
The pop-up text names the problem only, never anything personal.

It also refreshes the read-only copy of the vault on the shared drive, so the
Mac can open it in Obsidian.
"""

import json
import logging
import os
import shutil
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timedelta
from pathlib import Path

from . import backup, config

log = logging.getLogger("astra.watchdog")

MIN_FREE_DISK_GB = 10
MIN_FREE_RAM_MB = 400
BACKUP_MAX_AGE = timedelta(hours=26)
STATE = "watchdog-state.json"
ALERTS = Path("00-Inbox") / "Brain-Alerts.md"
MIRROR_NOTE = "READ-ME.md"


def _run(cmd: list[str]) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def _healthy() -> bool:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{config.PORT}/health", timeout=10) as r:
            return r.status == 200
    except OSError:
        return False


def check_astra(wait_s: float = 30) -> str | None:
    # A deploy or crash-restart takes a few seconds: look again before calling it down.
    if _healthy() or (time.sleep(wait_s) or _healthy()):
        return None
    state = _run(["systemctl", "--user", "is-active", "astra-core"]) or "unknown"
    return f"Astra is not answering (service: {state})"


def check_camera() -> str | None:
    if not shutil.which("docker"):
        return None
    running = _run(["docker", "inspect", "-f", "{{.State.Running}}", "frigate"])
    if running == "":
        return None          # no camera stack on this machine
    return None if running == "true" else "The camera software (Frigate) has stopped"


def check_disk(path: Path = Path.home()) -> str | None:
    free_gb = shutil.disk_usage(path).free / 1e9
    return None if free_gb >= MIN_FREE_DISK_GB else f"The SSD is almost full ({free_gb:.1f} GB free)"


def check_memory(meminfo: Path = Path("/proc/meminfo")) -> str | None:
    try:
        for line in meminfo.read_text().splitlines():
            if line.startswith("MemAvailable:"):
                free_mb = int(line.split()[1]) // 1024
                return None if free_mb >= MIN_FREE_RAM_MB else f"Memory is almost full ({free_mb} MB free)"
    except (OSError, ValueError):
        pass
    return None


def check_backup(data_dir: Path, now: datetime) -> list[str]:
    path = data_dir / backup.STATUS
    if not path.exists():
        return ["No backup has run yet"]
    try:
        status = json.loads(path.read_text(encoding="utf-8"))
        when = datetime.fromisoformat(status["time"])
    except (OSError, ValueError, KeyError):
        return ["The backup status file is unreadable"]
    problems = []
    if "error" in status:
        problems.append(f"Last backup failed: {status['error']}")
    if now - when > BACKUP_MAX_AGE:
        problems.append(f"No backup since {when:%Y-%m-%d %H:%M}")
    for place, info in status.get("places", {}).items():
        if not info.get("ok"):
            problems.append(f"Backup did not reach {place} ({info.get('error', 'unknown error')})")
    return problems


def mirror_vault(src: Path, dst: Path) -> int:
    """Makes dst a copy of src. Files only in dst are removed, except hidden ones
    (Obsidian keeps its settings in .obsidian) and the note explaining the copy."""
    if not src.is_dir():
        return 0
    dst.mkdir(parents=True, exist_ok=True)
    copied = 0
    wanted = set()
    for f in src.rglob("*"):
        rel = f.relative_to(src)
        if any(p.startswith(".") for p in rel.parts) or not f.is_file():
            continue
        wanted.add(rel)
        out = dst / rel
        s = f.stat()
        if out.exists() and out.stat().st_size == s.st_size and int(out.stat().st_mtime) == int(s.st_mtime):
            continue
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(f, out)
        copied += 1
    for f in sorted(dst.rglob("*"), reverse=True):
        rel = f.relative_to(dst)
        if any(p.startswith(".") for p in rel.parts) or rel == Path(MIRROR_NOTE):
            continue
        if f.is_file() and rel not in wanted:
            f.unlink()
        elif f.is_dir() and not any(f.iterdir()):
            f.rmdir()
    note = dst / MIRROR_NOTE
    if not note.exists():
        note.write_text("# Astra Brain (copy)\n\nThis folder is a copy of Astra's memory, refreshed every 10 "
                        "minutes. Read it here (Obsidian works), but don't edit it: changes are overwritten. "
                        "Tell Astra instead, or edit the notes in the app.\n", encoding="utf-8")
    return copied


def _notify(text: str) -> None:
    if not config.NTFY_PUBLIC_TOPIC:
        return
    try:
        req = urllib.request.Request(f"{config.NTFY_PUBLIC_URL}/{config.NTFY_PUBLIC_TOPIC}",
                                     data=text.encode(), headers={"Title": "Astra brain"}, method="POST")
        urllib.request.urlopen(req, timeout=10).close()
    except OSError as e:
        log.warning("pop-up failed: %s", e)


def report(data_dir: Path, problems: list[str], now: datetime, notify=_notify) -> tuple[list[str], list[str]]:
    """Writes problems that are new and ones that cleared. Returns (new, cleared)."""
    state_path = data_dir / STATE
    try:
        before = set(json.loads(state_path.read_text(encoding="utf-8")).get("open", []))
    except (OSError, ValueError):
        before = set()
    current = set(problems)
    new, cleared = sorted(current - before), sorted(before - current)
    if new or cleared:
        alerts = data_dir / "vault" / ALERTS
        alerts.parent.mkdir(parents=True, exist_ok=True)
        fresh = not alerts.exists()
        with open(alerts, "a", encoding="utf-8") as f:
            if fresh:
                f.write("# Brain alerts\n\nWritten by the watchdog every time something breaks or recovers.\n\n")
            for p in new:
                f.write(f"- {now:%Y-%m-%d %H:%M} PROBLEM: {p}\n")
            for p in cleared:
                f.write(f"- {now:%Y-%m-%d %H:%M} fixed: {p}\n")
        for p in new:
            notify(p)
    state_path.write_text(json.dumps({"checked": now.isoformat(timespec="seconds"), "open": sorted(current)},
                                     indent=2), encoding="utf-8")
    return new, cleared


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    data_dir = config.DATA_DIR
    now = datetime.now().astimezone()
    problems = [p for p in (check_astra(), check_camera(), check_disk(), check_memory()) if p]
    problems += check_backup(data_dir, now)
    new, cleared = report(data_dir, problems, now)
    try:
        copied = mirror_vault(data_dir / "vault", config.VAULT_MIRROR_DIR)
    except OSError as e:
        copied = 0
        log.warning("vault copy failed: %s", e)
    print(json.dumps({"problems": problems, "new": new, "cleared": cleared, "vault_files_copied": copied}))
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONUNBUFFERED", "1")
    sys.exit(main())
