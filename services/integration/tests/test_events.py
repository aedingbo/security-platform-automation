"""Tests for the hand-written normalize() and Deduplicator in app/events.py.

Run inside the container:  docker compose exec integration pytest -q
"""
from app.events import Deduplicator, normalize

# A real-shaped Frigate MQTT message (trimmed to the fields that matter).
FRIGATE_MESSAGE = {
    "type": "new",
    "before": {},
    "after": {
        "id": "1765400000.123456-abc123",
        "camera": "front_gate",
        "label": "person",
        "top_score": 0.83671875,
        "start_time": 1765400000.123456,
        "end_time": None,
    },
}


def test_normalize_produces_the_standard_shape():
    event = normalize(FRIGATE_MESSAGE)
    assert event == {
        "event_id": "1765400000.123456-abc123",
        "source": "frigate",
        "camera": "front_gate",
        "label": "person",
        "score": 0.84,
        "phase": "new",
        "started_utc": "2025-12-10T20:53:20.123456+00:00",
    }


def test_normalize_rejects_a_message_without_after():
    try:
        normalize({"type": "new"})
    except KeyError:
        return
    raise AssertionError("expected KeyError for a message with no 'after' section")


def test_first_event_is_not_a_duplicate_but_the_repeat_is():
    dedup = Deduplicator()
    event = normalize(FRIGATE_MESSAGE)
    assert dedup.is_duplicate(event) is False
    assert dedup.is_duplicate(event) is True


def test_same_event_in_a_different_phase_is_not_a_duplicate():
    dedup = Deduplicator()
    new = normalize(FRIGATE_MESSAGE)
    end = dict(new, phase="end")
    assert dedup.is_duplicate(new) is False
    assert dedup.is_duplicate(end) is False


def test_memory_is_bounded():
    dedup = Deduplicator(max_size=3)
    for i in range(5):
        dedup.is_duplicate({"event_id": str(i), "phase": "new"})
    assert len(dedup.seen) == 3
    # The oldest ids were forgotten, the newest are still remembered.
    assert dedup.is_duplicate({"event_id": "4", "phase": "new"}) is True
