"""Single-owner local SQLite database."""

import fcntl
import json
import os
import sqlite3
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS conversations (
    id TEXT PRIMARY KEY, title TEXT NOT NULL, engine TEXT NOT NULL,
    created REAL NOT NULL, draft TEXT NOT NULL DEFAULT '',
    draft_rev INTEGER NOT NULL DEFAULT 0, imported INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS runs (
    id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations ON DELETE CASCADE,
    engine TEXT NOT NULL, status TEXT NOT NULL, created REAL NOT NULL,
    updated REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS runs_conversation ON runs(conversation_id, created);
CREATE TABLE IF NOT EXISTS herdr_agent_tasks (
    run_id TEXT PRIMARY KEY REFERENCES runs ON DELETE CASCADE,
    binding TEXT NOT NULL UNIQUE,
    owner TEXT NOT NULL,
    endpoint TEXT NOT NULL DEFAULT '',
    core TEXT NOT NULL DEFAULT '',
    terminal TEXT NOT NULL DEFAULT '',
    created_ms TEXT NOT NULL DEFAULT '',
    phase TEXT NOT NULL,
    reported_status TEXT NOT NULL DEFAULT '',
    detail TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL REFERENCES runs ON DELETE CASCADE,
    kind TEXT NOT NULL, text TEXT NOT NULL, created REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS events_run ON events(run_id);
CREATE TABLE IF NOT EXISTS requests (
    id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES runs ON DELETE CASCADE,
    conversation_id TEXT NOT NULL REFERENCES conversations ON DELETE CASCADE,
    provider_id TEXT NOT NULL, kind TEXT NOT NULL, text TEXT NOT NULL,
    target TEXT NOT NULL, scope TEXT NOT NULL, digest TEXT NOT NULL,
    status TEXT NOT NULL, response TEXT, expires REAL NOT NULL, created REAL NOT NULL,
    approvable INTEGER NOT NULL, options TEXT NOT NULL DEFAULT '[]',
    allow_other INTEGER NOT NULL DEFAULT 1, UNIQUE (run_id, provider_id)
);
CREATE INDEX IF NOT EXISTS requests_run ON requests(run_id);
CREATE TABLE IF NOT EXISTS receipts (
    id TEXT PRIMARY KEY, run_id TEXT NOT NULL REFERENCES runs ON DELETE CASCADE,
    status TEXT NOT NULL, text TEXT NOT NULL, kind TEXT NOT NULL,
    request_id TEXT REFERENCES requests ON DELETE CASCADE, created REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS queue (
    id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL REFERENCES conversations ON DELETE CASCADE,
    text TEXT NOT NULL, position INTEGER NOT NULL, status TEXT NOT NULL,
    run_id TEXT REFERENCES runs ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS queue_conversation ON queue(conversation_id, position);
CREATE TABLE IF NOT EXISTS operations (
    id TEXT PRIMARY KEY, digest TEXT NOT NULL,
    conversation_id TEXT REFERENCES conversations ON DELETE CASCADE, result TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS imported_artifacts (
    path TEXT PRIMARY KEY,
    conversation_id TEXT NOT NULL REFERENCES conversations ON DELETE CASCADE,
    body TEXT NOT NULL
);
"""


class Database:
    """Hold an exclusive process lock for the database's entire lifetime."""

    def __init__(self, path: Path, root: Path):
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.lock = self._open_private(path.with_suffix(path.suffix + ".lock"))
        self.connection = None
        try:
            try:
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("Another Interleave host already owns this database.") from exc
            self._open_private(path).close()
            self.connection = sqlite3.connect(path, check_same_thread=False)
            self.connection.row_factory = sqlite3.Row
            self.connection.execute("PRAGMA foreign_keys = ON")
            self.connection.execute("PRAGMA secure_delete = ON")
            self.connection.execute("PRAGMA journal_mode = WAL")
            self.connection.execute("PRAGMA synchronous = FULL")
            self.connection.executescript(SCHEMA)
            root_stat = root.stat()
            identity = json.dumps([str(root), root_stat.st_dev, root_stat.st_ino])
            with self.connection:
                self.connection.execute("BEGIN IMMEDIATE")
                self.connection.execute(
                    "INSERT OR IGNORE INTO metadata VALUES ('project_root', ?)", (identity,)
                )
                stored = self.connection.execute(
                    "SELECT value FROM metadata WHERE key = 'project_root'"
                ).fetchone()
                if stored["value"] != identity:
                    raise RuntimeError("This database belongs to a different project directory.")
                self._migrate_decisions()
        except BaseException:
            self.close()
            raise

    def _migrate_decisions(self):
        columns = {row["name"] for row in self.connection.execute("PRAGMA table_info(requests)")}
        if "options" in columns:
            return
        self.connection.execute("ALTER TABLE requests ADD COLUMN options TEXT NOT NULL DEFAULT '[]'")
        self.connection.execute("ALTER TABLE requests ADD COLUMN allow_other INTEGER NOT NULL DEFAULT 1")
        # Earlier hosts recorded adapter handoff as acceptance without a transport receipt.
        self.connection.execute(
            """UPDATE requests SET status = 'uncertain'
               WHERE status IN ('answered', 'approved', 'denied')"""
        )
        self.connection.execute(
            """UPDATE receipts SET text = 'The adapter took the decision. Transport delivery is unconfirmed.'
               WHERE kind = 'decision' AND status = 'accepted'"""
        )

    @staticmethod
    def _open_private(path):
        flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW
        fd = os.open(path, flags, 0o600)
        try:
            os.fchmod(fd, 0o600)
            return os.fdopen(fd, "r+b")
        except BaseException:
            os.close(fd)
            raise

    def close(self):
        if self.connection is not None:
            self.connection.close()
            self.connection = None
        self.lock.close()
