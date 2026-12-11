"""Integration service entry point.

Flow:  Frigate -> MQTT topic frigate/events -> on_message() -> normalize() -> Deduplicator -> SQLite
API:   GET /health, GET /events, GET /metrics (Prometheus)

normalize() and Deduplicator live in events.py (hand-written); this file is the plumbing around them.
"""
import json
import logging
import os
import time
from contextlib import asynccontextmanager

import paho.mqtt.client as mqtt
from fastapi import FastAPI, HTTPException, Query
from prometheus_client import Counter, Histogram, make_asgi_app
from pydantic import BaseModel

from .events import Deduplicator, normalize
from .onboarding import Onboarder, OnboardingError
from .store import EventStore
from .validation import validate_camera

MQTT_HOST = os.getenv("MQTT_HOST", "mosquitto")
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
MQTT_TOPIC = os.getenv("MQTT_TOPIC", "frigate/events")
DB_PATH = os.getenv("DB_PATH", "/data/events.db")
SQLITE_MODE = os.getenv("SQLITE_MODE", "wal-bg")  # see store.py; switchable to reproduce the latency investigation
FRIGATE_URL = os.getenv("FRIGATE_URL", "http://frigate:5000")
PROMETHEUS_URL = os.getenv("PROMETHEUS_URL", "http://prometheus:9090")
INVENTORY_PATH = os.getenv("INVENTORY_PATH", "/inventory/cameras.csv")
# Hosts a camera stream may point at. Anything else is refused, so the API can't be used to make the
# platform connect to arbitrary machines on the network (SSRF).
ALLOWED_STREAM_HOSTS = set(os.getenv("ALLOWED_STREAM_HOSTS", "mediamtx").split(","))

log = logging.getLogger("integration")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

# Metrics Prometheus collects from /metrics (the dashboards and the latency benchmark use these).
RECEIVED = Counter("integration_events_received_total", "MQTT messages received", ["type"])
STORED = Counter("integration_events_stored_total", "Events stored after normalizing and de-duplicating")
DUPLICATES = Counter("integration_duplicates_dropped_total", "Events dropped as duplicates")
INVALID = Counter("integration_events_invalid_total", "Messages that could not be parsed")
LATENCY = Histogram(
    "integration_processing_seconds",
    "Time from message received to event stored",
    buckets=(0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0),
)

store = EventStore(DB_PATH, SQLITE_MODE)
dedup = Deduplicator()
onboarder = Onboarder(FRIGATE_URL, PROMETHEUS_URL, INVENTORY_PATH)

ONBOARDED = Counter("integration_cameras_onboarded_total", "Camera onboarding requests", ["result"])
ONBOARD_SECONDS = Histogram(
    "integration_onboarding_seconds", "Time to onboard a camera, request to inventory written",
    buckets=(10, 20, 30, 45, 60, 90, 120, 180, 300),
)


def handle(payload: bytes) -> None:
    """Process one MQTT message. Separate from the MQTT callback so it can be tested without a broker."""
    start = time.perf_counter()
    try:
        message = json.loads(payload)
        RECEIVED.labels(type=message.get("type", "unknown")).inc()
        # Frigate sends many "update" messages while a person is in view. The record we keep is
        # when they appeared ("new") and when they left ("end"), so updates are skipped.
        if message.get("type") == "update":
            return
        event = normalize(message)
    except (ValueError, KeyError, TypeError) as exc:
        INVALID.inc()
        log.warning("invalid message skipped: %s", exc)
        return

    if dedup.is_duplicate(event) or not store.save(event):
        DUPLICATES.inc()
        return
    STORED.inc()
    LATENCY.observe(time.perf_counter() - start)


def on_connect(client, userdata, flags, reason_code, properties):
    log.info("connected to MQTT %s:%s (%s), subscribing to %s", MQTT_HOST, MQTT_PORT, reason_code, MQTT_TOPIC)
    client.subscribe(MQTT_TOPIC, qos=1)  # subscribe here so it is renewed after every reconnect


def on_message(client, userdata, msg):
    handle(msg.payload)


@asynccontextmanager
async def lifespan(app: FastAPI):
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="integration-service")
    client.on_connect = on_connect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=1, max_delay=30)  # retry with backoff if the broker restarts
    client.connect_async(MQTT_HOST, MQTT_PORT)
    client.loop_start()  # MQTT runs on its own background thread
    yield
    client.loop_stop()
    client.disconnect()


app = FastAPI(title="Site security integration service", lifespan=lifespan)
app.mount("/metrics", make_asgi_app())


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/events")
def events(limit: int = Query(50, ge=1, le=500), camera: str | None = None):
    return store.recent(limit=limit, camera=camera)


class CameraRequest(BaseModel):
    name: str
    stream: str
    location: str
    added_by: str = "api"   # part C replaces this with the logged-in user


@app.post("/cameras", status_code=201)
def onboard_camera(req: CameraRequest):
    """Onboard a camera: the automated version of the 16-step BL-02 runbook.

    Takes 30 to 90 seconds because it waits for Frigate to restart and for the first recording, so the
    reply proves the camera is really working, not just configured.
    """
    try:
        existing = onboarder.existing_cameras()
    except OSError as exc:
        raise HTTPException(503, detail=f"Frigate is not reachable: {exc}") from exc

    errors = validate_camera(req.model_dump(), existing, ALLOWED_STREAM_HOSTS)
    if errors:
        ONBOARDED.labels(result="rejected").inc()
        raise HTTPException(422, detail={"status": "rejected", "errors": errors})

    try:
        result = onboarder.onboard(req.name, req.stream, req.location, req.added_by)
    except OnboardingError as exc:
        ONBOARDED.labels(result="failed").inc()
        log.warning("onboarding %s failed at %s: %s", req.name, exc.step, exc.message)
        raise HTTPException(502, detail=exc.to_dict()) from exc
    ONBOARDED.labels(result="onboarded").inc()
    ONBOARD_SECONDS.observe(result["total_seconds"])
    log.info("onboarded %s in %.1f s", req.name, result["total_seconds"])
    return result
