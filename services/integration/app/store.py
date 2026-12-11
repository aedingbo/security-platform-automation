"""Event storage in SQLite (one file, no server to run).

The primary key (event_id, phase) is a second safety net against duplicates: even if one slips past
the de-duplicator (for example after a service restart, when its memory is empty), the database
refuses to store it twice.
"""
import logging
import sqlite3
import threading
import time
from datetime import datetime, timezone

log = logging.getLogger("integration.store")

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


# Write-path settings, kept switchable so the latency investigation can be reproduced
# (benchmarks/event-latency-investigation.md). "wal-bg" is the production setting.
#   default : SQLite out of the box. Rollback journal, every commit waits for the disk (fsync),
#             readers block the writer.
#   wal     : write-ahead log. Readers no longer block the writer; synchronous=NORMAL flushes the disk
#             at checkpoints instead of every commit. Safe if the service crashes; a power loss could
#             lose the last moments of events.
#   wal-bg  : wal, plus checkpoints moved off the event writer onto a background thread with its own
#             connection, so saving an event never waits for a checkpoint's disk flush.
MODES = ("default", "wal", "wal-bg")


class EventStore:
    def __init__(self, path: str, mode: str = "wal-bg"):
        if mode not in MODES:
            raise ValueError(f"SQLITE_MODE must be one of {MODES}, got {mode!r}")
        self.mode = mode
        # The MQTT listener and the API run on different threads, so share one connection behind a lock.
        self._db = sqlite3.connect(path, check_same_thread=False)
        self._lock = threading.Lock()
        with self._lock:
            if mode == "default":
                self._db.execute("PRAGMA journal_mode=DELETE")  # undo WAL left in the file by an earlier mode
                self._db.execute("PRAGMA synchronous=FULL")
            else:
                self._db.execute("PRAGMA journal_mode=WAL")
                self._db.execute("PRAGMA synchronous=NORMAL")
                self._db.execute(f"PRAGMA wal_autocheckpoint={0 if mode == 'wal-bg' else 1000}")
            self._db.execute(SCHEMA)
            self._db.commit()
        log.info("event store ready: %s (mode %s)", path, mode)
        if mode == "wal-bg":
            threading.Thread(target=self._checkpoint_loop, args=(path,), daemon=True).start()

    @staticmethod
    def _checkpoint_loop(path: str, every_s: float = 1.0) -> None:
        conn = sqlite3.connect(path, check_same_thread=False)
        while True:
            time.sleep(every_s)
            try:
                conn.execute("PRAGMA wal_checkpoint(PASSIVE)")  # PASSIVE: never blocks the writer
            except sqlite3.Error as exc:
                log.warning("checkpoint failed: %s", exc)

    def save(self, event: dict) -> bool:
        """Store an event. Returns False if the database already had it."""
        row = dict(event, received_utc=datetime.now(timezone.utc).isoformat())
        t0 = time.perf_counter()
        with self._lock:
            t1 = time.perf_counter()
            cur = self._db.execute(
                f"INSERT OR IGNORE INTO events ({','.join(COLUMNS)}) "
                f"VALUES ({','.join('?' for _ in COLUMNS)})",
                [row[c] for c in COLUMNS],
            )
            t2 = time.perf_counter()
            self._db.commit()
            t3 = time.perf_counter()
        if t3 - t0 > 0.05:  # a slow save holds up every event queued behind it, so report where the time went
            log.warning("slow save %.0f ms (lock wait %.0f, insert %.0f, commit %.0f)",
                        (t3 - t0) * 1000, (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000)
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
