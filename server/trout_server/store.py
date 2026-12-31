"""State and the event log, in one SQLite file.

Every record is a JSON document. Changing one writes the document and its event in the same
transaction, so the log can never disagree with the state, and a window that replays the log
arrives at exactly the state a snapshot would have given it.
"""

import json
import os
import sqlite3
import time
import uuid
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

from . import names
from .errors import Refused

Record = dict[str, Any]
Event = dict[str, Any]

KINDS = ("agent", "group", "message", "approval")
# The team boards: always shown.
BOARD_KINDS = ("note", "claim")
# The organizer's: shown to windows only while it is switched on, so without it nothing looks different.
ORGANIZER_KINDS = ("task", "fact", "watch", "news", "desk", "reply")
# Those of the actions. "app" is what the app reported, which no window needs back.
ACTION_KINDS = ("page", "schedule", "app")
# Closed agents: asked for when wanted, never sent along.
PAST_KINDS = ("closed",)
_PLURALS = {"watch": "watches", "news": "news", "reply": "replies"}
SCHEMA = 1
# Stands in for the answer of a command that began and hasn't ended.
UNFINISHED: Record = {"unfinished": True}
KEEP_DAYS = 30
KEEP_EVENTS = 100_000

_TABLES = """
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE events (seq INTEGER PRIMARY KEY, at REAL NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL);
CREATE TABLE records (kind TEXT NOT NULL, id TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY (kind, id)) WITHOUT ROWID;
CREATE TABLE requests (caller TEXT NOT NULL, request_id TEXT NOT NULL, call TEXT NOT NULL, answer TEXT NOT NULL,
                       at REAL NOT NULL, PRIMARY KEY (caller, request_id)) WITHOUT ROWID;
CREATE TABLE signals (id TEXT PRIMARY KEY, at REAL NOT NULL) WITHOUT ROWID;
CREATE TABLE clients (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, token_hash TEXT NOT NULL UNIQUE,
                      created_at REAL NOT NULL, last_seen REAL) WITHOUT ROWID;
"""


def _dump(value: object) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True)


class Store:
    """One writer: the service's event loop. Records are replaced, never edited in place."""

    def __init__(self, path: Path) -> None:
        self._db = _open(path)
        self._records: dict[str, dict[str, Record]] = {kind: {} for kind in (*KINDS, *BOARD_KINDS, *ORGANIZER_KINDS, *ACTION_KINDS, *PAST_KINDS)}
        self.shown: tuple[str, ...] = (*KINDS, *BOARD_KINDS)
        for kind, record_id, data in self._db.execute("SELECT kind, id, data FROM records"):
            self._records.setdefault(kind, {})[record_id] = json.loads(data)
        self.epoch: str = self._meta("epoch") or ""
        self.head: int = self._db.execute("SELECT coalesce(max(seq), 0) FROM events").fetchone()[0]
        self._undo: list[tuple[str, str, Record | None]] | None = None
        self._pending: list[Event] = []
        self._folded: dict[tuple[str, str], Record] | None = None
        self.on_events: Callable[[list[Event]], None] = lambda events: None

    def close(self) -> None:
        self._db.close()

    # Reading

    def get(self, kind: str, record_id: str) -> Record | None:
        return self._records[kind].get(record_id)

    def all(self, kind: str) -> list[Record]:
        return list(self._records[kind].values())

    def _meta(self, key: str) -> str | None:
        row = self._db.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None

    def snapshot(self) -> Record:
        return {"epoch": self.epoch, "seq": self.head, **{_PLURALS.get(kind, kind + "s"): self.all(kind) for kind in self.shown}}

    def events_after(self, seq: int, limit: int = 500) -> list[Event]:
        rows = self._db.execute("SELECT seq, at, type, data FROM events WHERE seq > ? ORDER BY seq LIMIT ?", (seq, limit))
        return [{"seq": s, "at": at, "type": kind, "data": json.loads(data)} for s, at, kind, data in rows]

    def events_of(self, event_type: str, since: float) -> list[Event]:
        rows = self._db.execute("SELECT seq, at, type, data FROM events WHERE type = ? AND at >= ? ORDER BY seq", (event_type, since))
        return [{"seq": s, "at": at, "type": kind, "data": json.loads(data)} for s, at, kind, data in rows]

    def check_cursor(self, epoch: str, after: int) -> None:
        """Raises `resync` when replaying from `after` would leave a hole."""
        oldest = self._db.execute("SELECT coalesce(min(seq), 0) FROM events").fetchone()[0]
        if epoch != self.epoch:
            raise Refused("resync", "the brain's database was replaced; take a new snapshot", epoch=self.epoch)
        if after > self.head or after < oldest - 1:
            raise Refused("resync", "the log no longer reaches back that far; take a new snapshot", epoch=self.epoch)

    # Writing

    @contextmanager
    def change(self) -> Iterator[None]:
        """One all-or-nothing change. Inside another one it joins that."""
        if self._undo is not None:
            yield
            return
        head = self.head
        self._db.execute("BEGIN IMMEDIATE")  # may fail when another program holds the file; nothing has begun then
        self._undo, self._pending = [], []
        try:
            yield
            self._db.execute("COMMIT")
        except BaseException:
            for kind, record_id, before in reversed(self._undo):
                self._set(kind, record_id, before)
            self.head = head
            self._undo, self._pending, self._folded = None, [], None
            if self._db.in_transaction:
                self._db.execute("ROLLBACK")
            raise
        events, self._undo, self._pending = self._pending, None, []
        if events:
            self.on_events(events)

    @contextmanager
    def folded(self) -> Iterator[None]:
        """Inside a change: a record that changes several times gets one event, with its last state."""
        if self._folded is not None:
            yield
            return
        with self.change():
            self._folded = {}
            yield
            folded, self._folded = self._folded, None
            for (event_type, _), data in folded.items():
                self._log(event_type, data)

    def _set(self, kind: str, record_id: str, record: Record | None) -> None:
        if record is None:
            self._records[kind].pop(record_id, None)
        else:
            self._records[kind][record_id] = record

    def put(self, kind: str, record: Record, why: str | None = None) -> Record:
        with self.change():
            before = self._records[kind].get(record["id"])
            if before == record and why is None:
                return record
            self._remember(kind, record["id"], before)
            self._db.execute("INSERT OR REPLACE INTO records VALUES (?, ?, ?)", (kind, record["id"], _dump(record)))
            self._set(kind, record["id"], record)
            self._log(f"{kind}.changed", record if why is None else {**record, "why": why})
        return record

    def update(self, kind: str, record_id: str, why: str | None = None, **fields: object) -> Record:
        current = self.get(kind, record_id)
        if current is None:
            raise Refused("not_found", f"no such {kind}")
        return self.put(kind, {**current, **fields}, why)

    def remove(self, kind: str, record_id: str, why: str | None = None) -> None:
        with self.change():
            self._remember(kind, record_id, self._records[kind].get(record_id))
            self._db.execute("DELETE FROM records WHERE kind = ? AND id = ?", (kind, record_id))
            self._set(kind, record_id, None)
            self._log(f"{kind}.removed", {"id": record_id, "why": why})

    def note(self, event_type: str, data: Record) -> None:
        """An event that is history only: no record changes."""
        with self.change():
            self._log(event_type, data)

    def _remember(self, kind: str, record_id: str, before: Record | None) -> None:
        assert self._undo is not None
        self._undo.append((kind, record_id, before))

    def _log(self, event_type: str, data: Record) -> None:
        if self._folded is not None:
            # Taken out first, so the events keep the order of the last changes.
            self._folded.pop((event_type, str(data.get("id"))), None)
            self._folded[event_type, str(data.get("id"))] = data
            return
        self.head += 1
        event = {"seq": self.head, "at": time.time(), "type": event_type, "data": data}
        self._db.execute("INSERT INTO events VALUES (?, ?, ?, ?)", (event["seq"], event["at"], event_type, _dump(data)))
        self._pending.append(event)

    def next_number(self, name: str) -> int:
        with self.change():
            number = int(self._meta(name) or "0") + 1
            self._db.execute("INSERT OR REPLACE INTO meta VALUES (?, ?)", (name, str(number)))
        return number

    def first_sight(self, signal_id: str) -> bool:
        """Whether this hook signal is new. Its id is kept with whatever it changes."""
        with self.change():
            added = self._db.execute("INSERT OR IGNORE INTO signals VALUES (?, ?)", (signal_id, time.time()))
        return added.rowcount == 1

    # Commands sent twice

    def answered(self, caller: str, request_id: str, call: object) -> Record | None:
        row = self._db.execute("SELECT call, answer FROM requests WHERE caller = ? AND request_id = ?", (caller, request_id)).fetchone()
        if row is None:
            return None
        if row[0] != _dump(call):
            raise Refused("request_id_reused", "this request_id was already used for a different command")
        if json.loads(row[1]) == UNFINISHED:
            raise Refused("uncertain", "it broke off the first time, so look whether it worked before asking for it again")
        return json.loads(row[1])

    def begin_answer(self, caller: str, request_id: str, call: object) -> None:
        """Before something that can't be undone or done twice: if the brain is stopped now, a repeat is told so."""
        self.remember_answer(caller, request_id, call, UNFINISHED)

    def forget_begun(self, caller: str, request_id: str) -> None:
        with self.change():
            self._db.execute("DELETE FROM requests WHERE caller = ? AND request_id = ? AND answer = ?", (caller, request_id, _dump(UNFINISHED)))

    def remember_answer(self, caller: str, request_id: str, call: object, answer: Record) -> None:
        with self.change():
            self._db.execute("INSERT INTO requests VALUES (?, ?, ?, ?, ?)", (caller, request_id, _dump(call), _dump(answer), time.time()))

    # Windows

    def add_client(self, client_id: str, name: str, token_hash: str) -> None:
        with self.change():
            if self._db.execute("SELECT 1 FROM clients WHERE name = ?", (name,)).fetchone():
                raise Refused("name_taken", f"there already is a client named {name}")
            self._db.execute("INSERT INTO clients VALUES (?, ?, ?, ?, NULL)", (client_id, name, token_hash, time.time()))

    def client_by_hash(self, token_hash: str) -> tuple[str, str] | None:
        return self._db.execute("SELECT id, name FROM clients WHERE token_hash = ?", (token_hash,)).fetchone()

    def client_seen(self, client_id: str) -> None:
        with self.change():
            self._db.execute("UPDATE clients SET last_seen = ? WHERE id = ?", (time.time(), client_id))

    def clients(self) -> list[Record]:
        rows = self._db.execute("SELECT id, name, created_at, last_seen FROM clients ORDER BY created_at")
        return [{"id": i, "name": n, "created_at": c, "last_seen": s} for i, n, c, s in rows]

    def remove_client(self, name: str) -> str:
        with self.change():
            row = self._db.execute("SELECT id FROM clients WHERE name = ?", (name,)).fetchone()
            if row is None:
                raise Refused("not_found", f"no client named {name}")
            self._db.execute("DELETE FROM clients WHERE id = ?", (row[0],))
        return row[0]

    # Upkeep

    def trim(self, now: float, days: float = KEEP_DAYS, most: int = KEEP_EVENTS) -> None:
        """Forgets old history. The newest event always stays: it carries the number to go on from."""
        before = now - days * 86_400
        with self.change():
            self._db.execute("DELETE FROM events WHERE seq < ? AND (at < ? OR seq <= ?)", (self.head, before, self.head - most))
            self._db.execute("DELETE FROM requests WHERE at < ?", (before,))
            self._db.execute("DELETE FROM signals WHERE at < ?", (before,))


def copy_database(source: Path, target: Path) -> None:
    """A consistent copy, also of a database in use. It leaves out the old events: a restored copy starts a
    new epoch, so no window would ask for them. Raises when `source` isn't a database of the brain."""
    fresh = target.with_name(target.name + ".new")
    fresh.unlink(missing_ok=True)
    os.close(os.open(fresh, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    original, copy = sqlite3.connect(f"{source.resolve().as_uri()}?mode=ro", uri=True), sqlite3.connect(fresh, isolation_level=None)
    try:
        original.backup(copy)
        version = copy.execute("PRAGMA user_version").fetchone()[0]
        if not 1 <= version <= SCHEMA or copy.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise ValueError(f"{source} is damaged, or not a database this version can read")
        copy.execute("DELETE FROM events WHERE seq < (SELECT max(seq) FROM events)")
        copy.execute("VACUUM")
        copy.execute("PRAGMA journal_mode=DELETE")
        copy.close()
        os.replace(fresh, target)
    finally:
        original.close()
        copy.close()
        fresh.unlink(missing_ok=True)


def _open(path: Path) -> sqlite3.Connection:
    fresh = not path.exists()
    if fresh:
        os.close(os.open(path, os.O_CREAT | os.O_WRONLY, 0o600))
    db = sqlite3.connect(path, isolation_level=None, timeout=5)
    db.execute("PRAGMA journal_mode=WAL")
    # FULL: a command that was confirmed must still be there after a power cut.
    db.execute("PRAGMA synchronous=FULL")
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version > SCHEMA:
        db.close()
        raise SystemExit(f"{names.spoken()}: the database is from a newer version ({version}); this one reads up to {SCHEMA}")
    if version == 0:
        db.executescript(f"BEGIN;{_TABLES}INSERT INTO meta VALUES ('epoch', '{uuid.uuid4()}');PRAGMA user_version={SCHEMA};COMMIT;")
    return db


def new_epoch(path: Path) -> None:
    """After restoring a copy: numbers may repeat with other contents, so every window must start over."""
    db = sqlite3.connect(path)
    with db:
        db.execute("UPDATE meta SET value = ? WHERE key = 'epoch'", (str(uuid.uuid4()),))
    db.close()
