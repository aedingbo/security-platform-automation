"""Tests for the hand-written device_state() in app/devices.py."""
from app.devices import SILENT_AFTER_SECONDS, device_state

NOW = 1_000_000.0


def test_connected_and_recent_is_online():
    assert device_state(True, NOW - 5, NOW) == "online"


def test_disconnected_is_offline_even_if_it_was_just_heard_from():
    assert device_state(False, NOW, NOW) == "offline"


def test_connected_but_no_heartbeat_for_three_beats_is_silent():
    assert device_state(True, NOW - SILENT_AFTER_SECONDS - 1, NOW) == "silent"


def test_exactly_at_the_limit_is_still_online():
    # One heartbeat a little late must not raise an alarm.
    assert device_state(True, NOW - SILENT_AFTER_SECONDS, NOW) == "online"


def test_silent_limit_is_three_heartbeats():
    from app.devices import HEARTBEAT_SECONDS
    assert SILENT_AFTER_SECONDS == 3 * HEARTBEAT_SECONDS
