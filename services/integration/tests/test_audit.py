"""Tests for the tamper-evident audit log in app/store.py."""
import sqlite3

from app.store import EventStore


def make_store(tmp_path) -> EventStore:
    store = EventStore(str(tmp_path / "audit.db"), mode="wal")
    store.record_audit("operator", "operator", "cameras:onboard", "parking_lot", "onboarded", "47.9 s", "10.0.0.1")
    store.record_audit("viewer", "viewer", "cameras:onboard", "/cameras", "denied", "403", "10.0.0.2")
    store.record_audit("admin", "admin", "login", "/token", "ok", "", "10.0.0.3")
    return store


def test_entries_are_recorded_newest_first(tmp_path):
    entries = make_store(tmp_path).recent_audit()
    assert [e["user"] for e in entries] == ["admin", "viewer", "operator"]


def test_an_untouched_log_verifies(tmp_path):
    assert make_store(tmp_path).verify_audit() == {"intact": True, "entries": 3}


def test_editing_an_old_entry_is_detected(tmp_path):
    store = make_store(tmp_path)
    db = sqlite3.connect(tmp_path / "audit.db")
    db.execute("UPDATE audit SET result = 'ok' WHERE id = 2")   # hide the denied request
    db.commit()
    assert store.verify_audit() == {"intact": False, "entries": 3, "first_bad_id": 2}


def test_deleting_an_entry_is_detected(tmp_path):
    store = make_store(tmp_path)
    db = sqlite3.connect(tmp_path / "audit.db")
    db.execute("DELETE FROM audit WHERE id = 2")
    db.commit()
    result = store.verify_audit()
    assert result["intact"] is False and result["first_bad_id"] == 3
