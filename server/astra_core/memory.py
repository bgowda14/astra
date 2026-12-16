"""Astra's second brain: everything it remembers, on this server's SSD.

    ~/astra-data/brain.db        SQLite: conversations, memories, notes, reminders
    Astra Brain/05-Astra/        the same, as Obsidian-friendly Markdown (vault.py)

Memories belong to a person ("sir", "ma'am") or to the whole household. Each
has an embedding (a 384-number summary of its meaning, computed locally by a
small open-source model), so the ones relevant to a question can be found in
milliseconds and added to Astra's instructions. Nothing here leaves the
server except the few memories added to a prompt.
"""

import json
import logging
import os
import re
import sqlite3
import threading
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

import numpy as np

from . import config

log = logging.getLogger("astra.memory")

OWNERS = ("sir", "ma'am", "household")
RECALL_K = 6
RECALL_MIN_SCORE = 0.5
LESSONS_K = 4
LESSON_MIN_SCORE = 0.45   # a little looser than facts: a lesson about "songs" should reach "play X"
SAME_FACT_SCORE = 0.9      # a new fact this close to an old one replaces it
SEARCH_MIN_SCORE = 0.6     # closeness in meaning that counts as a search result on its own
SEARCH_NEAR_BEST = 0.12    # ...if also this near the closest one (drops stragglers)
SEARCH_WORD_BONUS = 0.3    # how much matching the typed words lifts a result
_COMMON = set("a about all an and are at be been but by can did do does for from get had has have how i in is it "
              "its me my of on or our say said she should tell that the them then there they this to was we "
              "were what when where which who why will with you your".split())

SCHEMA = """
CREATE TABLE IF NOT EXISTS conversations (
    id INTEGER PRIMARY KEY, t TEXT NOT NULL, client TEXT, speaker TEXT,
    user TEXT NOT NULL, astra TEXT NOT NULL, model TEXT);
CREATE TABLE IF NOT EXISTS memories (
    id INTEGER PRIMARY KEY, created TEXT NOT NULL, owner TEXT NOT NULL,
    text TEXT NOT NULL, source TEXT NOT NULL, embedding BLOB,
    active INTEGER NOT NULL DEFAULT 1, replaced_by INTEGER);
CREATE TABLE IF NOT EXISTS notes (
    id INTEGER PRIMARY KEY, created TEXT NOT NULL, owner TEXT, text TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS reminders (
    id INTEGER PRIMARY KEY, created TEXT NOT NULL, owner TEXT, text TEXT NOT NULL,
    due TEXT NOT NULL, delivered TEXT, cancelled INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS vectors (
    kind TEXT NOT NULL, ref INTEGER NOT NULL, embedding BLOB NOT NULL, PRIMARY KEY (kind, ref));
CREATE TABLE IF NOT EXISTS lessons (
    id INTEGER PRIMARY KEY, created TEXT NOT NULL, owner TEXT NOT NULL, text TEXT NOT NULL,
    source TEXT NOT NULL, embedding BLOB NOT NULL, active INTEGER NOT NULL DEFAULT 1, replaced_by INTEGER);
CREATE INDEX IF NOT EXISTS memories_owner ON memories(owner, active);
CREATE INDEX IF NOT EXISTS reminders_due ON reminders(delivered, cancelled, due);
"""


def now() -> datetime:
    return datetime.now().astimezone()


@dataclass
class Memory:
    id: int
    created: str
    owner: str
    text: str
    source: str
    score: float = 0.0


@dataclass
class Reminder:
    id: int
    owner: str | None
    text: str
    due: datetime


class Embedder:
    """Turns text into meaning-vectors with a small local model (BGE-small)."""

    MODEL = "BAAI/bge-small-en-v1.5"

    def __init__(self) -> None:
        self._model = None
        self._lock = threading.Lock()

    def _load(self):
        if self._model is None:
            from fastembed import TextEmbedding
            cache = config.MODELS_DIR / "fastembed"
            os.environ.setdefault("FASTEMBED_CACHE_PATH", str(cache))
            self._model = TextEmbedding(self.MODEL, cache_dir=str(cache), threads=2)
        return self._model

    def documents(self, texts: list[str]) -> np.ndarray:
        with self._lock:
            return np.array(list(self._load().embed(texts)), dtype=np.float32)

    def query(self, text: str) -> np.ndarray:
        with self._lock:
            return np.array(list(self._load().query_embed([text]))[0], dtype=np.float32)


class Brain:
    def __init__(self, data_dir: Path | None = None, embedder=None, vault_dir: Path | None = None) -> None:
        self.data_dir = Path(data_dir or config.DATA_DIR)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        # Astra's own part of the vault (05-Astra on the shared drive); tests keep it in data_dir.
        if vault_dir is not None:
            self.vault = Path(vault_dir)
        elif data_dir is None:
            from . import vault
            self.vault = vault.astra_dir()
        else:
            self.vault = self.data_dir / "vault"
        self.embedder = embedder or Embedder()
        self._lock = threading.RLock()
        self.db = sqlite3.connect(self.data_dir / "brain.db", check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)
        if "client_id" not in {r["name"] for r in self.db.execute("PRAGMA table_info(notes)")}:
            self.db.execute("ALTER TABLE notes ADD COLUMN client_id TEXT")
        self.db.execute("CREATE UNIQUE INDEX IF NOT EXISTS notes_client ON notes(client_id)")
        self.db.commit()
        self._import_old_files()

    def stats(self) -> dict:
        with self._lock:
            q = lambda sql: self.db.execute(sql).fetchone()[0]  # noqa: E731
            return {
                "conversations": q("SELECT COUNT(*) FROM conversations"),
                "memories": q("SELECT COUNT(*) FROM memories WHERE active=1"),
                "notes": q("SELECT COUNT(*) FROM notes"),
                "reminders_upcoming": q("SELECT COUNT(*) FROM reminders WHERE delivered IS NULL AND cancelled=0"),
            }

    # --- conversations ---------------------------------------------------

    def log_turn(self, client: str, speaker: str | None, user: str, astra: str, model: str) -> None:
        t = now()
        with self._lock:
            self.db.execute("INSERT INTO conversations (t, client, speaker, user, astra, model) VALUES (?,?,?,?,?,?)",
                            (t.isoformat(timespec="seconds"), client, speaker or "unknown", user, astra, model))
            self.db.commit()
        self._vault_conversation(t, speaker, user, astra)

    def recent_turns(self, limit: int = 20) -> list[sqlite3.Row]:
        with self._lock:
            return list(self.db.execute("SELECT * FROM conversations ORDER BY id DESC LIMIT ?", (limit,)))[::-1]

    # --- memories ----------------------------------------------------------

    def add(self, owner: str, text: str, source: str = "told", replaces: int | None = None) -> int:
        """Stores a fact. A near-duplicate of an existing fact replaces it."""
        if owner not in OWNERS:
            owner = "household"
        text = text.strip().rstrip(".") + "."
        vec = self.embedder.documents([text])[0]
        with self._lock:
            if replaces is None:
                twin = self._closest(vec, [owner])
                if twin and twin.score >= SAME_FACT_SCORE:
                    replaces = twin.id
            cur = self.db.execute(
                "INSERT INTO memories (created, owner, text, source, embedding) VALUES (?,?,?,?,?)",
                (now().isoformat(timespec="seconds"), owner, text, source, vec.tobytes()))
            new_id = cur.lastrowid
            if replaces:
                self.db.execute("UPDATE memories SET active=0, replaced_by=? WHERE id=?", (new_id, replaces))
            self.db.commit()
        log.info("remembered for %s (%s): %s", owner, source, text)
        self._vault_memories()
        return new_id

    def recall(self, query: str, owners: list[str], k: int = RECALL_K,
               min_score: float = RECALL_MIN_SCORE) -> list[Memory]:
        """The memories most relevant to `query`, best first."""
        if not owners:
            return []
        vec = self.embedder.query(query)
        return self._search(vec, owners, k, min_score)

    def all_for(self, owners: list[str], limit: int = 60) -> list[Memory]:
        with self._lock:
            rows = self.db.execute(
                f"SELECT * FROM memories WHERE active=1 AND owner IN ({','.join('?' * len(owners))}) "
                "ORDER BY id DESC LIMIT ?", (*owners, limit))
            return [Memory(r["id"], r["created"], r["owner"], r["text"], r["source"]) for r in rows]

    def forget(self, about: str, owners: list[str]) -> Memory | None:
        """Forgets the memory that best matches `about` (if it's a clear match)."""
        hit = self.find_memory(about, owners)
        if hit:
            self.drop_memory(hit)
        return hit

    def find_memory(self, about: str, owners: list[str]) -> Memory | None:
        hits = self.recall(about, owners, k=1, min_score=0.6)
        return hits[0] if hits else None

    def drop_memory(self, hit: Memory) -> None:
        with self._lock:
            self.db.execute("UPDATE memories SET active=0 WHERE id=?", (hit.id,))
            self.db.commit()
        log.info("forgot: %s", hit.text)
        self._vault_memories()

    def _closest(self, vec: np.ndarray, owners: list[str]) -> Memory | None:
        hits = self._search(vec, owners, 1, -1.0)
        return hits[0] if hits else None

    def _search(self, vec: np.ndarray, owners: list[str], k: int, min_score: float) -> list[Memory]:
        with self._lock:
            rows = list(self.db.execute(
                f"SELECT * FROM memories WHERE active=1 AND owner IN ({','.join('?' * len(owners))})", owners))
        if not rows:
            return []
        matrix = np.stack([np.frombuffer(r["embedding"], dtype=np.float32) for r in rows])
        scores = matrix @ vec
        best = np.argsort(-scores)[:k]
        return [Memory(rows[i]["id"], rows[i]["created"], rows[i]["owner"], rows[i]["text"], rows[i]["source"],
                       float(scores[i])) for i in best if scores[i] >= min_score]

    # --- lessons: how each person wants things done ----------------------------
    # Learned from corrections ("no, I meant the Kannada one", "from now on…") and
    # added to Astra's instructions whenever they're relevant to what's asked.

    def add_lesson(self, owner: str, text: str, source: str = "correction", replaces: int | None = None) -> int:
        if owner not in OWNERS:
            owner = "household"
        text = text.strip().rstrip(".") + "."
        vec = self.embedder.documents([text])[0]
        with self._lock:
            if replaces is None:
                twin = self._lesson_hits(vec, [owner], 1, SAME_FACT_SCORE)
                replaces = twin[0].id if twin else None
            cur = self.db.execute(
                "INSERT INTO lessons (created, owner, text, source, embedding) VALUES (?,?,?,?,?)",
                (now().isoformat(timespec="seconds"), owner, text, source, vec.tobytes()))
            new_id = cur.lastrowid
            if replaces:
                self.db.execute("UPDATE lessons SET active=0, replaced_by=? WHERE id=?", (new_id, replaces))
            self.db.commit()
        log.info("lesson for %s (%s): %s", owner, source, text)
        self._vault_lessons()
        return new_id

    def lessons_for(self, query: str, owners: list[str], k: int = LESSONS_K,
                    min_score: float = LESSON_MIN_SCORE) -> list[Memory]:
        """The lessons that apply to what's being asked, best first."""
        if not owners or not query.strip():
            return []
        return self._lesson_hits(self.embedder.query(query), owners, k, min_score)

    def all_lessons(self, owners: list[str], limit: int = 200) -> list[Memory]:
        with self._lock:
            rows = self.db.execute(
                f"SELECT * FROM lessons WHERE active=1 AND owner IN ({','.join('?' * len(owners))}) "
                "ORDER BY id DESC LIMIT ?", (*owners, limit))
            return [Memory(r["id"], r["created"], r["owner"], r["text"], r["source"]) for r in rows]

    def forget_lesson(self, about: str, owners: list[str]) -> Memory | None:
        hit = self.find_lesson(about, owners)
        if hit:
            self.drop_lesson(hit)
        return hit

    def find_lesson(self, about: str, owners: list[str]) -> Memory | None:
        hits = self.lessons_for(about, owners, k=1, min_score=0.6)
        return hits[0] if hits else None

    def drop_lesson(self, hit: Memory) -> None:
        with self._lock:
            self.db.execute("UPDATE lessons SET active=0 WHERE id=?", (hit.id,))
            self.db.commit()
        self._vault_lessons()

    def _lesson_hits(self, vec: np.ndarray, owners: list[str], k: int, min_score: float) -> list[Memory]:
        with self._lock:
            rows = list(self.db.execute(
                f"SELECT * FROM lessons WHERE active=1 AND owner IN ({','.join('?' * len(owners))})", owners))
        if not rows:
            return []
        scores = np.stack([np.frombuffer(r["embedding"], dtype=np.float32) for r in rows]) @ vec
        best = np.argsort(-scores)[:k]
        return [Memory(rows[i]["id"], rows[i]["created"], rows[i]["owner"], rows[i]["text"], rows[i]["source"],
                       float(scores[i])) for i in best if scores[i] >= min_score]

    # --- notes ---------------------------------------------------------------
    # Notes are never put into an AI prompt: they stay on this server.

    def add_note(self, owner: str | None, text: str, client_id: str | None = None,
                 created: datetime | None = None) -> int:
        """Saves a note. A phone re-sending the same `client_id` doesn't add it twice."""
        t = created or now()
        with self._lock:
            if client_id:
                row = self.db.execute("SELECT id FROM notes WHERE client_id=?", (client_id,)).fetchone()
                if row:
                    return row["id"]
            cur = self.db.execute("INSERT INTO notes (created, owner, text, client_id) VALUES (?,?,?,?)",
                                  (t.isoformat(timespec="seconds"), owner, text, client_id))
            self.db.commit()
            self._append(self.vault / "Notes.md", "# Notes\n\n", self._note_line(t, owner, text))
            return cur.lastrowid

    def recent_notes(self, owners: list[str], limit: int = 50) -> list[dict]:
        with self._lock:
            rows = self.db.execute(
                f"SELECT * FROM notes WHERE owner IS NULL OR owner IN ({','.join('?' * len(owners))}) "
                "ORDER BY created DESC, id DESC LIMIT ?", (*owners, limit))
            return [self._note(r) for r in rows]

    def note(self, note_id: int) -> dict | None:
        with self._lock:
            row = self.db.execute("SELECT * FROM notes WHERE id=?", (note_id,)).fetchone()
            return self._note(row) if row else None

    def delete_note(self, note_id: int, owners: list[str]) -> bool:
        """Removes a note for good, from the database and the vault."""
        with self._lock:
            cur = self.db.execute(
                f"DELETE FROM notes WHERE id=? AND (owner IS NULL OR owner IN ({','.join('?' * len(owners))}))",
                (note_id, *owners))
            if not cur.rowcount:
                return False
            self.db.execute("DELETE FROM vectors WHERE kind='note' AND ref=?", (note_id,))
            self.db.commit()
            lines = [self._note_line(datetime.fromisoformat(r["created"]), r["owner"], r["text"])
                     for r in self.db.execute("SELECT * FROM notes ORDER BY created, id")]
            try:
                self.vault.mkdir(parents=True, exist_ok=True)
                (self.vault / "Notes.md").write_text("# Notes\n\n" + "".join(lines), encoding="utf-8")
            except OSError as e:
                log.warning("vault write failed: %s", e)
        return True

    @staticmethod
    def _note(r: sqlite3.Row) -> dict:
        return {"kind": "note", "id": r["id"], "at": r["created"], "text": r["text"], "reply": ""}

    @staticmethod
    def _note_line(t: datetime, owner: str | None, text: str) -> str:
        return f"- {t:%Y-%m-%d %H:%M} ({owner or 'unknown'}): {text}\n"

    # --- search over everything, on this server ------------------------------

    _TEXTS = {"note": ("notes", "text"), "chat": ("conversations", "user || char(10) || astra")}

    def index_pending(self, batch: int = 32) -> int:
        """Works out the meaning-vector of any note or conversation that lacks one."""
        done = 0
        for kind, (table, column) in self._TEXTS.items():
            while True:
                with self._lock:
                    rows = list(self.db.execute(
                        f"SELECT id, {column} AS body FROM {table} WHERE id NOT IN "
                        "(SELECT ref FROM vectors WHERE kind=?) ORDER BY id LIMIT ?", (kind, batch)))
                if not rows:
                    break
                vecs = self.embedder.documents([r["body"][:1500] for r in rows])
                with self._lock:
                    for r, vec in zip(rows, vecs):
                        # Skip anything deleted or changed while it was being read.
                        same = self.db.execute(f"SELECT 1 FROM {table} WHERE id=? AND {column}=?",
                                               (r["id"], r["body"])).fetchone()
                        if same:
                            self.db.execute("INSERT OR REPLACE INTO vectors (kind, ref, embedding) VALUES (?,?,?)",
                                            (kind, r["id"], np.asarray(vec, dtype=np.float32).tobytes()))
                            done += 1
                    self.db.commit()
                if len(rows) < batch:
                    break
        return done

    def search(self, query: str, owners: list[str], limit: int = 30,
               start: datetime | None = None, end: datetime | None = None) -> list[dict]:
        """Notes, remembered facts and past conversations matching `query` by meaning
        or by its words, best first. Only the given people's own (and shared) items,
        and only from start..end when given."""
        query = query.strip()
        if not query or not owners:
            return []
        self.index_pending()
        vec = self.embedder.query(query)
        words = [w for w in re.findall(r"\w+", query.lower()) if len(w) > 2 and w not in _COMMON]
        marks = ",".join("?" * len(owners))
        with self._lock:
            rows = [("note", r["id"], r["created"], r["text"], "", r["embedding"]) for r in self.db.execute(
                "SELECT n.*, v.embedding FROM notes n JOIN vectors v ON v.kind='note' AND v.ref=n.id "
                f"WHERE n.owner IS NULL OR n.owner IN ({marks})", owners)]
            rows += [("chat", r["id"], r["t"], r["user"], r["astra"], r["embedding"]) for r in self.db.execute(
                "SELECT c.*, v.embedding FROM conversations c JOIN vectors v ON v.kind='chat' AND v.ref=c.id "
                f"WHERE c.speaker IN ({marks})", owners)]
            rows += [("memory", r["id"], r["created"], r["text"], "", r["embedding"]) for r in self.db.execute(
                f"SELECT * FROM memories WHERE active=1 AND owner IN ({marks})", owners)]
            rows += [("lesson", r["id"], r["created"], r["text"], "", r["embedding"]) for r in self.db.execute(
                f"SELECT * FROM lessons WHERE active=1 AND owner IN ({marks})", owners)]
        rows = [row for row in rows if _in_range(row[2], start, end)]
        meanings = [float(np.frombuffer(row[-1], dtype=np.float32) @ vec) for row in rows]
        floor = max(SEARCH_MIN_SCORE, max(meanings, default=0.0) - SEARCH_NEAR_BEST)
        found = []
        for (kind, ref, at, text, reply, _), meaning in zip(rows, meanings):
            body = f"{text} {reply}".lower()
            matched = sum(bool(re.search(rf"\b{re.escape(w)}", body)) for w in words) / len(words) if words else 0.0
            if meaning >= floor or matched >= 0.5:
                found.append((meaning + SEARCH_WORD_BONUS * matched, at,
                              {"kind": kind, "id": ref, "at": at, "text": text, "reply": reply}))
        found.sort(key=lambda item: (item[0], item[1]), reverse=True)
        return [item[2] for item in found[:limit]]

    def between(self, owners: list[str], start: datetime, end: datetime, limit: int = 40) -> list[dict]:
        """Everything said, noted or learned from start to end, oldest first
        ("what did we talk about yesterday?"). Only the given people's items."""
        if not owners:
            return []
        marks = ",".join("?" * len(owners))
        with self._lock:
            rows = [{"kind": "chat", "id": r["id"], "at": r["t"], "text": r["user"], "reply": r["astra"]}
                    for r in self.db.execute(f"SELECT * FROM conversations WHERE speaker IN ({marks})", owners)]
            rows += [{"kind": "note", "id": r["id"], "at": r["created"], "text": r["text"], "reply": ""}
                     for r in self.db.execute(
                         f"SELECT * FROM notes WHERE owner IS NULL OR owner IN ({marks})", owners)]
            rows += [{"kind": "memory", "id": r["id"], "at": r["created"], "text": r["text"], "reply": ""}
                     for r in self.db.execute(
                         f"SELECT * FROM memories WHERE active=1 AND owner IN ({marks})", owners)]
        found = sorted((r for r in rows if _in_range(r["at"], start, end)), key=lambda r: r["at"])
        return found[-limit:]

    # --- reminders -------------------------------------------------------------

    def add_reminder(self, owner: str | None, text: str, due: datetime) -> int:
        with self._lock:
            cur = self.db.execute("INSERT INTO reminders (created, owner, text, due) VALUES (?,?,?,?)",
                                  (now().isoformat(timespec="seconds"), owner, text, due.isoformat(timespec="seconds")))
            self.db.commit()
        self._vault_reminders()
        return cur.lastrowid

    def upcoming(self, owners: list[str], limit: int = 10) -> list[Reminder]:
        with self._lock:
            rows = self.db.execute(
                f"SELECT * FROM reminders WHERE delivered IS NULL AND cancelled=0 AND "
                f"(owner IS NULL OR owner IN ({','.join('?' * len(owners))})) ORDER BY due LIMIT ?",
                (*owners, limit)) if owners else []
            return [Reminder(r["id"], r["owner"], r["text"], datetime.fromisoformat(r["due"])) for r in rows]

    def due_reminders(self) -> list[Reminder]:
        with self._lock:
            rows = self.db.execute("SELECT * FROM reminders WHERE delivered IS NULL AND cancelled=0 AND due <= ?",
                                   (now().isoformat(timespec="seconds"),))
            return [Reminder(r["id"], r["owner"], r["text"], datetime.fromisoformat(r["due"])) for r in rows]

    def mark_delivered(self, reminder_id: int) -> None:
        with self._lock:
            self.db.execute("UPDATE reminders SET delivered=? WHERE id=?",
                            (now().isoformat(timespec="seconds"), reminder_id))
            self.db.commit()
        self._vault_reminders()

    def cancel_reminder(self, about: str, owners: list[str]) -> Reminder | None:
        found = self.find_reminder(about, owners)
        if found:
            self.drop_reminder(found)
        return found

    def find_reminder(self, about: str, owners: list[str]) -> Reminder | None:
        pending = self.upcoming(owners, limit=50)
        if not pending:
            return None
        vecs = self.embedder.documents([r.text for r in pending])
        scores = vecs @ self.embedder.query(about)
        i = int(np.argmax(scores))
        return pending[i] if scores[i] >= 0.55 else None

    def drop_reminder(self, found: Reminder) -> None:
        with self._lock:
            self.db.execute("UPDATE reminders SET cancelled=1 WHERE id=?", (found.id,))
            self.db.commit()
        self._vault_reminders()

    # --- the Markdown vault ----------------------------------------------------

    def _append(self, path: Path, header: str, line: str) -> None:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            new = not path.exists()
            with open(path, "a", encoding="utf-8") as f:
                if new:
                    f.write(header)
                f.write(line)
        except OSError as e:
            log.warning("vault write failed: %s", e)

    def _vault_conversation(self, t: datetime, speaker: str | None, user: str, astra: str) -> None:
        who = {"sir": "Sir", "ma'am": "Ma'am"}.get(speaker or "", "Guest")
        self._append(self.vault / "Conversations" / f"{t:%Y}" / f"{t:%Y-%m}" / f"{t:%Y-%m-%d}.md",
                     f"# Conversations, {t:%A %d %B %Y}\n\n",
                     f"**{who}** ({t:%H:%M}): {user}\n**Astra**: {astra}\n\n")

    def _vault_memories(self) -> None:
        try:
            folder = self.vault / "Memories"
            folder.mkdir(parents=True, exist_ok=True)
            for owner, name in (("sir", "Sir"), ("ma'am", "Ma'am"), ("household", "Household")):
                items = self.all_for([owner], limit=1000)
                lines = [f"# What Astra remembers: {name}\n\n"] + [
                    f"- {m.text} _(learned {m.created[:10]}, {'told' if m.source == 'told' else 'from conversation'})_\n"
                    for m in reversed(items)]
                (folder / f"{name}.md").write_text("".join(lines), encoding="utf-8")
        except OSError as e:
            log.warning("vault write failed: %s", e)

    def _vault_lessons(self) -> None:
        try:
            lines = ["# Lessons\n\nHow each of you wants things done, learned from your corrections. "
                     "Written by Astra: to drop one, say \"forget the lesson about …\".\n"]
            for owner, name in (("sir", "Sir"), ("ma'am", "Ma'am"), ("household", "Everyone")):
                items = self.all_lessons([owner])
                if items:
                    lines.append(f"\n## {name}\n\n")
                    lines += [f"- {m.text} _(learned {m.created[:10]}, {m.source})_\n" for m in reversed(items)]
            self.vault.mkdir(parents=True, exist_ok=True)
            (self.vault / "Lessons.md").write_text("".join(lines), encoding="utf-8")
        except OSError as e:
            log.warning("vault write failed: %s", e)

    def _vault_reminders(self) -> None:
        try:
            with self._lock:
                rows = list(self.db.execute("SELECT * FROM reminders ORDER BY due DESC LIMIT 200"))
            lines = ["# Reminders\n\n"]
            for r in rows:
                state = "cancelled" if r["cancelled"] else "done" if r["delivered"] else "upcoming"
                due = datetime.fromisoformat(r["due"])
                lines.append(f"- [{'x' if state != 'upcoming' else ' '}] {due:%Y-%m-%d %H:%M} "
                             f"({r['owner'] or 'everyone'}): {r['text']} _{state}_\n")
            self.vault.mkdir(parents=True, exist_ok=True)
            (self.vault / "Reminders.md").write_text("".join(lines), encoding="utf-8")
        except OSError as e:
            log.warning("vault write failed: %s", e)

    # --- one-time import of the files used before the database -------------------

    def _import_old_files(self) -> None:
        marker = self.data_dir / ".imported-v1"
        if marker.exists():
            return
        old_logs = sorted((self.data_dir / "conversations").glob("*.jsonl"))
        with self._lock:
            for path in old_logs:
                for line in path.read_text(encoding="utf-8").splitlines():
                    try:
                        d = json.loads(line)
                    except ValueError:
                        continue
                    self.db.execute("INSERT INTO conversations (t, client, speaker, user, astra, model) "
                                    "VALUES (?,?,?,?,?,?)", (d.get("t"), d.get("client"), d.get("speaker", "sir"),
                                                             d.get("user", ""), d.get("astra", ""), d.get("model")))
            self.db.commit()
        learned = self.data_dir / "knowledge" / "learned.md"
        if learned.exists():
            for line in learned.read_text(encoding="utf-8").splitlines():
                if line.startswith("- ") and ": " in line:
                    owner = "ma'am" if "(ma'am)" in line else "sir"
                    self.add(owner, line.split(": ", 1)[1], source="told")
            learned.rename(learned.with_suffix(".md.imported"))
        marker.write_text(now().isoformat())
        if old_logs:
            log.info("imported %d old conversation files into brain.db", len(old_logs))


def _in_range(at: str, start: datetime | None, end: datetime | None) -> bool:
    if start is None and end is None:
        return True
    t = parse_when(at)
    if t is None:
        return False
    return (start is None or t >= start) and (end is None or t < end)


def parse_when(iso: str) -> datetime | None:
    try:
        dt = datetime.fromisoformat(iso)
    except (TypeError, ValueError):
        return None
    return dt if dt.tzinfo else dt.astimezone()


def in_future(dt: datetime) -> bool:
    return dt > now() - timedelta(minutes=1)
