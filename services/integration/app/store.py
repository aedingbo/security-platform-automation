"""Event storage in SQLite (one file, no server to run).

The primary key (event_id, phase) is a second safety net against duplicates: even if one slips past
the de-duplicator (for example after a service restart, when its memory is empty), the database
refuses to store it twice.
"""
import hashlib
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

AUDIT_SCHEMA = """
CREATE TABLE IF NOT EXISTS audit (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    time_utc    TEXT NOT NULL,
    user        TEXT NOT NULL,
    role        TEXT NOT NULL,
    action      TEXT NOT NULL,
    target      TEXT NOT NULL,
    result      TEXT NOT NULL,
    detail      TEXT NOT NULL,
    client      TEXT NOT NULL,
    prev_hash   TEXT NOT NULL,
    entry_hash  TEXT NOT NULL
)
"""
AUDIT_COLUMNS = ["time_utc", "user", "role", "action", "target", "result", "detail", "client"]

# Every device state change (step 11): the history behind availability and recovery-time figures.
DEVICE_CHANGES_SCHEMA = """
CREATE TABLE IF NOT EXISTS device_changes (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    time_utc    TEXT NOT NULL,
    device      TEXT NOT NULL,
    old_state   TEXT NOT NULL,
    new_state   TEXT NOT NULL,
    reason      TEXT NOT NULL
)
"""
DEVICE_CHANGE_COLUMNS = ["time_utc", "device", "old_state", "new_state", "reason"]
GENESIS_HASH = "0" * 64   # the "previous hash" of the very first entry


def _audit_hash(prev_hash: str, values: list) -> str:
    # \x1f (unit separator) between fields, so "ab"+"c" and "a"+"bc" can't produce the same hash.
    return hashlib.sha256("\x1f".join([prev_hash, *map(str, values)]).encode()).hexdigest()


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
            self._db.execute(AUDIT_SCHEMA)
            self._db.execute(DEVICE_CHANGES_SCHEMA)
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

    # --- audit log ------------------------------------------------------------------------------
    # Append-only: the API can add entries and read them, never change or delete them.
    # Tamper-evident: each entry stores a hash of its own content plus the previous entry's hash (a hash
    # chain). Editing or deleting an old entry breaks every hash after it, and verify_audit() reports where.

    def record_audit(self, user: str | None, role: str | None, action: str, target: str,
                     result: str, detail: str = "", client: str | None = None) -> None:
        time_utc = datetime.now(timezone.utc).isoformat()
        with self._lock:
            last = self._db.execute("SELECT entry_hash FROM audit ORDER BY id DESC LIMIT 1").fetchone()
            prev_hash = last[0] if last else GENESIS_HASH
            values = [time_utc, user or "-", role or "-", action, target, result, detail[:500], client or "-"]
            entry_hash = _audit_hash(prev_hash, values)
            self._db.execute(
                f"INSERT INTO audit ({','.join(AUDIT_COLUMNS)}, prev_hash, entry_hash) "
                f"VALUES ({','.join('?' for _ in AUDIT_COLUMNS)}, ?, ?)",
                values + [prev_hash, entry_hash],
            )
            self._db.commit()

    def recent_audit(self, limit: int = 100) -> list[dict]:
        # Hashes included, so anyone with audit access can re-check the chain themselves (the portal does).
        cols = ["id"] + AUDIT_COLUMNS + ["prev_hash", "entry_hash"]
        with self._lock:
            rows = self._db.execute(f"SELECT {','.join(cols)} FROM audit ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
        return [dict(zip(cols, r)) for r in rows]

    def verify_audit(self) -> dict:
        """Recompute the whole chain. Reports the first entry that doesn't match, if any."""
        with self._lock:
            rows = self._db.execute(
                f"SELECT id, {','.join(AUDIT_COLUMNS)}, prev_hash, entry_hash FROM audit ORDER BY id").fetchall()
        expected_prev = GENESIS_HASH
        for row in rows:
            entry_id, values, prev_hash, entry_hash = row[0], list(row[1:-2]), row[-2], row[-1]
            if prev_hash != expected_prev or _audit_hash(prev_hash, values) != entry_hash:
                return {"intact": False, "entries": len(rows), "first_bad_id": entry_id}
            expected_prev = entry_hash
        return {"intact": True, "entries": len(rows)}

    # --- device state changes (step 11) -------------------------------------------------------------
    def record_device_change(self, device: str, old_state: str, new_state: str, reason: str = "") -> None:
        values = [datetime.now(timezone.utc).isoformat(), device, old_state, new_state, reason]
        with self._lock:
            self._db.execute(
                f"INSERT INTO device_changes ({','.join(DEVICE_CHANGE_COLUMNS)}) VALUES (?, ?, ?, ?, ?)", values)
            self._db.commit()

    def recent_device_changes(self, limit: int = 100, device: str | None = None) -> list[dict]:
        sql = f"SELECT {','.join(DEVICE_CHANGE_COLUMNS)} FROM device_changes"
        params: list = []
        if device:
            sql += " WHERE device = ?"
            params.append(device)
        sql += " ORDER BY id DESC LIMIT ?"
        params.append(limit)
        with self._lock:
            rows = self._db.execute(sql, params).fetchall()
        return [dict(zip(DEVICE_CHANGE_COLUMNS, r)) for r in rows]

    def recent(self, limit: int = 50, camera: str | None = None) -> list[dict]:
        sql = f"SELECT {','.join(COLUMNS)} FROM events"
        params: list = []
        if camera:
            sql += " WHERE camera = ?"
            params.append(camera)
        sql += " ORDER BY recieved_utc DESC LIMIT ?"  # deliberate bug for the rollback test
        params.append(limit)
        with self._lock:
            rows = self._db.execute(sql, params).fetchall()
        return [dict(zip(COLUMNS, r)) for r in rows]
