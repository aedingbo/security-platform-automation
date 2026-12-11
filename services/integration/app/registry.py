"""Device registry (step 11): the live state of every site device, built from MQTT.

Inputs:
  - The device inventory (stack/inventory/devices.csv): which devices should exist. Messages from devices
    not in the inventory are counted and ignored, so a stray or malicious client can't add itself.
  - site/devices/<id>/status     retained "online"/"offline". "offline" is also the device's Last Will,
                                 which the broker publishes when the device disappears.
  - site/devices/<id>/telemetry  heartbeat every 10 s.

The decision online / offline / silent is device_state() in devices.py (hand-written). A sweep runs every
second because "silent" means NO message arrived, so no message can trigger that check.
"""
import csv
import json
import threading
import time
from datetime import datetime, timezone
from typing import Callable

from .devices import device_state

# How long after startup before devices that haven't reported are judged. Retained status messages
# arrive within a second of subscribing; this avoids a burst of false "offline" while they do.
STARTUP_GRACE_SECONDS = 15


def _utc(ts: float) -> str:
    return datetime.fromtimestamp(ts, tz=timezone.utc).isoformat()


class DeviceRegistry:
    def __init__(self, inventory_path: str, on_change: Callable[[str, dict, str, str], None] | None = None,
                 clock: Callable[[], float] = time.time):
        self._clock = clock
        self._on_change = on_change
        self._lock = threading.Lock()
        self.started = clock()
        self.unknown_messages = 0
        self.devices: dict[str, dict] = {}
        with open(inventory_path, newline="") as f:
            for row in csv.DictReader(f):
                self.devices[row["device"]] = {
                    "device": row["device"], "type": row["type"], "zone": row["zone"], "location": row["location"],
                    "connected": False, "last_seen": self.started, "state": "unknown", "state_since": self.started,
                    "reason": "",
                }

    def handle(self, topic: str, payload: bytes) -> bool:
        """Process one message on site/devices/<id>/<kind>. Returns False if it was ignored."""
        parts = topic.split("/")
        if len(parts) != 4 or parts[:2] != ["site", "devices"] or parts[3] not in ("status", "telemetry"):
            return False
        device_id, kind = parts[2], parts[3]
        now = self._clock()
        with self._lock:
            d = self.devices.get(device_id)
            if d is None:
                self.unknown_messages += 1
                return False
            if kind == "status":
                try:
                    body = json.loads(payload)
                    status = body["status"]
                except (ValueError, KeyError, TypeError):
                    return False
                d["connected"] = status == "online"
                d["reason"] = str(body.get("reason", ""))[:64]
                if d["connected"]:
                    d["last_seen"] = now
            else:
                d["last_seen"] = now
            self._evaluate(d, now)
        return True

    def sweep(self) -> None:
        """Re-judge every device (catches silent devices). Called every second."""
        now = self._clock()
        if now - self.started < STARTUP_GRACE_SECONDS:
            return
        with self._lock:
            for d in self.devices.values():
                self._evaluate(d, now)

    def _evaluate(self, d: dict, now: float) -> None:
        new = device_state(d["connected"], d["last_seen"], now)
        if new == d["state"]:
            return
        old = d["state"]
        d["state"], d["state_since"] = new, now
        if self._on_change:
            self._on_change(d["device"], d, old, new)

    def snapshot(self, state: str | None = None) -> list[dict]:
        now = self._clock()
        with self._lock:
            rows = [d for d in self.devices.values() if state is None or d["state"] == state]
            return [{
                "device": d["device"], "type": d["type"], "zone": d["zone"], "location": d["location"],
                "state": d["state"], "reason": d["reason"] if d["state"] == "offline" else "",
                "seconds_since_seen": round(now - d["last_seen"], 1), "state_since_utc": _utc(d["state_since"]),
            } for d in rows]

    def counts(self) -> dict[str, int]:
        with self._lock:
            out = {"online": 0, "offline": 0, "silent": 0, "unknown": 0}
            for d in self.devices.values():
                out[d["state"]] += 1
            return out
