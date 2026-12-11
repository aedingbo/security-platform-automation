"""IoT device simulator (step 11): the site's 100 devices, reporting over MQTT the way real ones do.

Every device in stack/inventory/devices.csv is its own MQTT client, like a real device:
  - On connect it publishes a retained "online" status on site/devices/<id>/status.
  - It leaves a Last Will with the broker: a retained "offline" status that the broker publishes for it
    if it disappears without saying goodbye.
  - Every HEARTBEAT_SECONDS it sends a heartbeat with a sensor reading on site/devices/<id>/telemetry.
  - MQTT keepalive: if the broker hears nothing (not even a ping) for 1.5 x KEEPALIVE_SECONDS, it drops
    the device and publishes its Last Will.

Control API (port 8080, reachable only inside the stack's Docker network, never published). It breaks
devices on purpose for the benchmark, and step 12's self-healing uses /recover like a power cycle:
  GET  /devices                          every device and its simulated condition
  POST /devices/<id>/fail?mode=<mode>    crash | hang | silent | graceful (see FAILURE_MODES)
  POST /devices/<id>/recover             restart the device (like power-cycling it)
"""
import csv
import json
import logging
import os
import random
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import paho.mqtt.client as mqtt

MQTT_HOST = os.getenv("MQTT_HOST", "mosquitto")
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
INVENTORY_PATH = os.getenv("DEVICE_INVENTORY_PATH", "/inventory/devices.csv")
HEARTBEAT_SECONDS = float(os.getenv("HEARTBEAT_SECONDS", "10"))
KEEPALIVE_SECONDS = int(os.getenv("KEEPALIVE_SECONDS", "10"))
CONTROL_PORT = int(os.getenv("CONTROL_PORT", "8080"))

FAILURE_MODES = {
    "crash": "software crash: the connection drops at once, the broker publishes the Last Will",
    "hang": "power or network cut: no goodbye and no pings; the broker gives up after 1.5 x keepalive",
    "silent": "frozen sensor: still connected and answering pings, but heartbeats stop",
    "graceful": "planned shutdown: the device says goodbye (publishes offline itself, then disconnects)",
}

log = logging.getLogger("iot-simulator")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")


def reading(device_type: str) -> dict:
    """A plausible sensor reading for the heartbeat."""
    if device_type == "door_sensor":
        return {"door": random.choice(["closed"] * 9 + ["open"])}
    if device_type == "badge_reader":
        return {"badge_reads": random.randint(0, 5)}
    if device_type == "motion_sensor":
        return {"motion": random.random() < 0.2}
    return {"celsius": round(random.gauss(22.0, 0.4), 1)}


class Device:
    def __init__(self, row: dict):
        self.id = row["device"]
        self.type = row["type"]
        self.zone = row["zone"]
        self.status_topic = f"site/devices/{self.id}/status"
        self.telemetry_topic = f"site/devices/{self.id}/telemetry"
        self.condition = "ok"            # ok, or the failure mode it was given
        self.client: mqtt.Client | None = None
        self.lock = threading.Lock()
        self.next_beat = time.monotonic() + random.uniform(0, HEARTBEAT_SECONDS)  # spread devices out

    def _status(self, status: str, reason: str) -> str:
        return json.dumps({"status": status, "reason": reason, "type": self.type, "zone": self.zone})

    def _on_connect(self, client, userdata, flags, reason_code, properties):
        if reason_code.is_failure:
            log.warning("%s: connect refused (%s)", self.id, reason_code)
            return
        client.publish(self.status_topic, self._status("online", "connected"), qos=1, retain=True)

    def start(self) -> None:
        c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"device-{self.id}")
        c.will_set(self.status_topic, self._status("offline", "connection lost"), qos=1, retain=True)
        c.on_connect = self._on_connect
        c.reconnect_delay_set(min_delay=1, max_delay=30)
        c.connect_async(MQTT_HOST, MQTT_PORT, keepalive=KEEPALIVE_SECONDS)
        c.loop_start()
        self.client = c

    def _drop_connection(self) -> None:
        """Close the network connection without an MQTT goodbye (the broker sees an unexpected drop)."""
        c, self.client = self.client, None
        if c is None:
            return
        c.loop_stop()
        sock = c.socket()
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass

    def fail(self, mode: str) -> None:
        with self.lock:
            if mode == "crash":
                self._drop_connection()
            elif mode == "hang":
                # Stop the network loop but leave the connection open: nothing is sent or answered,
                # exactly like a device that lost power behind a switch that keeps the link up.
                if self.client is not None:
                    self.client.loop_stop()
            elif mode == "graceful":
                c, self.client = self.client, None
                if c is not None:
                    c.publish(self.status_topic, self._status("offline", "shut down"), qos=1, retain=True).wait_for_publish(5)
                    c.disconnect()
                    c.loop_stop()
            # "silent" needs nothing here: heartbeat() checks the condition.
            self.condition = mode
        log.info("%s: failed on purpose (%s)", self.id, mode)

    def recover(self) -> None:
        """Restart the device, like power-cycling it."""
        with self.lock:
            if self.client is not None:
                if self.condition == "hang":
                    self._drop_connection()          # the hung connection is dead; just close it
                else:
                    self.client.disconnect()
                    self.client.loop_stop()
                    self.client = None
            time.sleep(1)                            # let the broker finish with the old connection
            self.condition = "ok"
            self.next_beat = time.monotonic() + 1
            self.start()
        log.info("%s: restarted", self.id)

    def heartbeat(self) -> None:
        with self.lock:
            if self.condition != "ok" or self.client is None or not self.client.is_connected():
                return
            payload = {"type": self.type, "zone": self.zone, **reading(self.type)}
            self.client.publish(self.telemetry_topic, json.dumps(payload), qos=0)


def load_devices(path: str) -> dict[str, Device]:
    with open(path, newline="") as f:
        return {row["device"]: Device(row) for row in csv.DictReader(f)}


def heartbeat_loop(devices: dict[str, Device]) -> None:
    while True:
        now = time.monotonic()
        for d in devices.values():
            if now >= d.next_beat:
                d.next_beat += HEARTBEAT_SECONDS
                d.heartbeat()
        time.sleep(0.1)


def make_handler(devices: dict[str, Device]):
    path_re = re.compile(r"^/devices/([a-z0-9-]{1,32})/(fail|recover)(?:\?mode=([a-z]+))?$")

    class Handler(BaseHTTPRequestHandler):
        def _reply(self, status: int, body) -> None:
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/devices":
                self._reply(200, [{"device": d.id, "type": d.type, "zone": d.zone, "condition": d.condition,
                                   "connected": bool(d.client and d.client.is_connected())}
                                  for d in devices.values()])
            elif self.path == "/health":
                self._reply(200, {"status": "ok", "devices": len(devices)})
            else:
                self._reply(404, {"error": "not found"})

        def do_POST(self):
            m = path_re.match(self.path)
            if not m or m.group(1) not in devices:
                self._reply(404, {"error": "unknown device or action"})
                return
            device, action, mode = devices[m.group(1)], m.group(2), m.group(3)
            if action == "fail":
                if mode not in FAILURE_MODES:
                    self._reply(400, {"error": f"mode must be one of {sorted(FAILURE_MODES)}"})
                    return
                device.fail(mode)
            else:
                device.recover()
            self._reply(200, {"device": device.id, "condition": device.condition})

        def log_message(self, fmt, *args):  # keep the container log to our own lines
            pass

    return Handler


def main() -> None:
    devices = load_devices(INVENTORY_PATH)
    for d in devices.values():
        d.start()
    log.info("%d devices started (heartbeat %.0f s, keepalive %d s)", len(devices), HEARTBEAT_SECONDS, KEEPALIVE_SECONDS)
    threading.Thread(target=heartbeat_loop, args=(devices,), daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", CONTROL_PORT), make_handler(devices)).serve_forever()


if __name__ == "__main__":
    main()
