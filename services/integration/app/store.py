"""Event storage in SQLite (one file, no server to run).

The primary key (event_id, phase) is a second safety net against duplicates: even if one slips past
the de-duplicator (for example after a service restart, when its memory is empty), the database
refuses to store it twice.
"""
import sqlite3
import threading
from datetime import datetime, timezone

SCHEMA = """
CREATE TABLE IF NOT EXISTS events (
    event_id     TEXT NOT NULL,
    phase        TEXT NOT NULL,
    source       TEXT NOT NULL,
    camera       TEXT NOT NULL,
    label        TEXT NOT NULL,
    score        REAL NOT NULL,
    started_utc  TEXT NOT NULL,
    received_utc TEXT NOT NULL,
    PRIMARY KEY (event_id, phase)
)
"""

COLUMNS = ["event_id", "phase", "source", "camera", "label", "score", "started_utc", "received_utc"]


class EventStore:
    def __init__(self, path: str):
        # The MQTT listener and the API run on different threads, so share one connection behind a lock.
        self._db = sqlite3.connect(path, check_same_thread=False)
        self._lock = threading.Lock()
        with self._lock:
            self._db.execute(SCHEMA)
            self._db.commit()

    def save(self, event: dict) -> bool:
        """Store an event. Returns False if the database already had it."""
        row = dict(event, received_utc=datetime.now(timezone.utc).isoformat())
        with self._lock:
            cur = self._db.execute(
                f"INSERT OR IGNORE INTO events ({','.join(COLUMNS)}) "
                f"VALUES ({','.join('?' for _ in COLUMNS)})",
                [row[c] for c in COLUMNS],
            )
            self._db.commit()
            return cur.rowcount == 1

    def recent(self, limit: int = 50, camera: str | None = None) -> list[dict]:
        sql = f"SELECT {','.join(COLUMNS)} FROM events"
        params: list = []
        if camera:
            sql += " WHERE camera = ?"
            params.append(camera)
        sql += " ORDER BY received_utc DESC LIMIT ?"
        params.append(limit)
        with self._lock:
            rows = self._db.execute(sql, params).fetchall()
        return [dict(zip(COLUMNS, r)) for r in rows]
