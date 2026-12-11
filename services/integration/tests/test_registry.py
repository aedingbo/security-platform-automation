"""Tests for the device registry (MQTT messages in, device states out)."""
import json

import pytest

from app.registry import STARTUP_GRACE_SECONDS, DeviceRegistry

INVENTORY = """device,type,zone,location,added_utc,added_by
door-001,door_sensor,data_hall_a,Data hall A door 1,2026-12-11 00:00:00Z,initial build
temp-001,temperature_sensor,perimeter,Perimeter temperature sensor 1,2026-12-11 00:00:00Z,initial build
"""


class Clock:
    def __init__(self):
        self.t = 1_000_000.0

    def __call__(self):
        return self.t


@pytest.fixture
def setup(tmp_path):
    path = tmp_path / "devices.csv"
    path.write_text(INVENTORY)
    clock, changes = Clock(), []
    reg = DeviceRegistry(str(path), on_change=lambda dev, d, old, new: changes.append((dev, old, new)), clock=clock)
    return reg, clock, changes


def status(reg, device, value, reason=""):
    return reg.handle(f"site/devices/{device}/status", json.dumps({"status": value, "reason": reason}).encode())


def beat(reg, device):
    return reg.handle(f"site/devices/{device}/telemetry", b'{"celsius": 22.0}')


def test_inventory_devices_start_unknown(setup):
    reg, _, _ = setup
    assert reg.counts() == {"online": 0, "offline": 0, "silent": 0, "unknown": 2}


def test_online_status_makes_a_device_online(setup):
    reg, _, changes = setup
    assert status(reg, "door-001", "online")
    assert changes == [("door-001", "unknown", "online")]


def test_last_will_makes_it_offline_with_the_reason(setup):
    reg, _, changes = setup
    status(reg, "door-001", "online")
    status(reg, "door-001", "offline", "connection lost")
    assert changes[-1] == ("door-001", "online", "offline")
    assert reg.snapshot("offline")[0]["reason"] == "connection lost"


def test_missing_heartbeats_make_it_silent_then_a_heartbeat_brings_it_back(setup):
    reg, clock, changes = setup
    status(reg, "door-001", "online")
    clock.t += 31
    reg.sweep()
    door = [c for c in changes if c[0] == "door-001"]
    assert door[-1] == ("door-001", "online", "silent")
    beat(reg, "door-001")
    assert changes[-1] == ("door-001", "silent", "online")


def test_regular_heartbeats_keep_it_online(setup):
    reg, clock, changes = setup
    status(reg, "door-001", "online")
    for _ in range(10):
        clock.t += 10
        beat(reg, "door-001")
        reg.sweep()
    assert [c for c in changes if c[0] == "door-001"] == [("door-001", "unknown", "online")]


def test_no_judgement_during_startup_grace(setup):
    reg, clock, changes = setup
    clock.t += STARTUP_GRACE_SECONDS - 1
    reg.sweep()
    assert changes == []
    clock.t += 2
    reg.sweep()
    assert ("temp-001", "unknown", "offline") in changes   # never reported: offline


def test_devices_not_in_the_inventory_are_ignored(setup):
    reg, _, changes = setup
    assert not status(reg, "intruder-999", "online")
    assert reg.unknown_messages == 1
    assert "intruder-999" not in reg.devices and changes == []


def test_other_topics_and_bad_payloads_are_ignored(setup):
    reg, _, _ = setup
    assert not reg.handle("site/devices/door-001/firmware", b"{}")
    assert not reg.handle("frigate/events", b"{}")
    assert not reg.handle("site/devices/door-001/status", b"not json")
