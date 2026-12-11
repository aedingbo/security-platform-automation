"""Integration service entry point.

Flow:  Frigate -> MQTT topic frigate/events -> on_message() -> normalize() -> Deduplicator -> SQLite
       Devices -> MQTT site/devices/<id>/status|telemetry -> DeviceRegistry -> device_state() (step 11)
API:   POST /token (login), GET /events, GET /cameras, POST /cameras (onboard), GET /devices,
       GET /devices/changes, GET /audit, GET /audit/verify
       GET /health and GET /metrics/ (Prometheus) stay open: they reveal no site data.

Hand-written parts: normalize() and Deduplicator (events.py), validate_camera() (validation.py),
check_access() (authz.py) and device_state() (devices.py). This file is the plumbing around them.
"""
import csv
import json
import logging
import os
import threading
import time
from contextlib import asynccontextmanager

import paho.mqtt.client as mqtt
import urllib.request
from pathlib import Path

from fastapi import Depends, FastAPI, HTTPException, Query, Request, Response
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from fastapi.staticfiles import StaticFiles
from prometheus_client import Counter, Gauge, Histogram, make_asgi_app
from pydantic import BaseModel

from .auth import Auth
from .authz import check_access
from .events import Deduplicator, normalize
from .onboarding import Onboarder, OnboardingError
from .registry import DeviceRegistry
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
DEVICE_INVENTORY_PATH = os.getenv("DEVICE_INVENTORY_PATH", "/inventory/devices.csv")
DEVICE_TOPICS = ["site/devices/+/status", "site/devices/+/telemetry"]
REMEDIATOR_URL = os.getenv("REMEDIATOR_URL", "http://remediator:9000")
PORTAL_DIR = Path(__file__).parent / "portal"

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
# Fails at startup (service won't run) if the signing key or any password is missing or too short.
auth = Auth(os.getenv("AUTH_JWT_SECRET", ""), {
    "viewer": os.getenv("AUTH_VIEWER_PASSWORD", ""),
    "operator": os.getenv("AUTH_OPERATOR_PASSWORD", ""),
    "admin": os.getenv("AUTH_ADMIN_PASSWORD", ""),
})

LOGINS = Counter("integration_logins_total", "Login attempts", ["result"])
DENIED = Counter("integration_requests_denied_total", "Requests refused by the access check", ["status"])

ONBOARDED = Counter("integration_cameras_onboarded_total", "Camera onboarding requests", ["result"])
ONBOARD_SECONDS = Histogram(
    "integration_onboarding_seconds", "Time to onboard a camera, request to inventory written",
    buckets=(10, 20, 30, 45, 60, 90, 120, 180, 300),
)

# Devices (step 11). One series per device (100) for the per-device alert, plus totals per state.
DEVICE_UP = Gauge("integration_device_up", "1 if the device is online, 0 if offline or silent",
                  ["device", "type", "zone"])
DEVICES = Gauge("integration_devices", "Devices in each state", ["state"])
DEVICE_CHANGES = Counter("integration_device_state_changes_total", "Device state changes", ["state"])
DEVICE_UNKNOWN = Counter("integration_device_messages_unknown_total",
                         "Messages from devices that are not in the inventory (ignored)")


def on_device_change(device_id: str, d: dict, old: str, new: str) -> None:
    DEVICE_UP.labels(device=device_id, type=d["type"], zone=d["zone"]).set(1 if new == "online" else 0)
    DEVICE_CHANGES.labels(state=new).inc()
    store.record_device_change(device_id, old, new, d["reason"] if new == "offline" else "")
    if old != "unknown":
        log.info("device %s: %s -> %s %s", device_id, old, new, d["reason"] if new == "offline" else "")


registry = DeviceRegistry(DEVICE_INVENTORY_PATH, on_change=on_device_change)


def device_sweep_loop() -> None:
    while True:
        time.sleep(1)
        before = registry.unknown_messages
        registry.sweep()
        for state, n in registry.counts().items():
            DEVICES.labels(state=state).set(n)
        DEVICE_UNKNOWN.inc(registry.unknown_messages - before)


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
    log.info("connected to MQTT %s:%s (%s), subscribing to %s and device topics",
             MQTT_HOST, MQTT_PORT, reason_code, MQTT_TOPIC)
    # Subscribe here so it is renewed after every reconnect.
    client.subscribe([(MQTT_TOPIC, 1)] + [(t, 1) for t in DEVICE_TOPICS])


def on_message(client, userdata, msg):
    if msg.topic.startswith("site/devices/"):
        registry.handle(msg.topic, msg.payload)
    else:
        handle(msg.payload)


@asynccontextmanager
async def lifespan(app: FastAPI):
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="integration-service")
    client.on_connect = on_connect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=1, max_delay=30)  # retry with backoff if the broker restarts
    client.connect_async(MQTT_HOST, MQTT_PORT)
    client.loop_start()  # MQTT runs on its own background thread
    threading.Thread(target=device_sweep_loop, daemon=True).start()
    yield
    client.loop_stop()
    client.disconnect()


app = FastAPI(title="Site security integration service", lifespan=lifespan)
app.mount("/metrics", make_asgi_app())


@app.middleware("http")
async def portal_security_headers(request: Request, call_next):
    """The operator portal (step 16) runs only its own code: no inline scripts, no other sites, no framing."""
    response = await call_next(request)
    if request.url.path.startswith("/portal"):
        response.headers["Content-Security-Policy"] = (
            "default-src 'self'; img-src 'self' data: blob:; style-src 'self'; script-src 'self'; "
            "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
    return response


@app.get("/health")
def health():
    return {"status": "ok"}


# --- login and access control -------------------------------------------------------------------
bearer = HTTPBearer(auto_error=False)   # reads "Authorization: Bearer <token>"; missing is handled below


def client_of(request: Request) -> str:
    return request.client.host if request.client else "-"


def require(permission: str):
    """Route dependency: verify the token, then ask check_access() (hand-written) for the decision.
    Every refusal is written to the audit log."""
    def dependency(request: Request, creds: HTTPAuthorizationCredentials | None = Depends(bearer)) -> dict:
        claims = auth.verify(creds.credentials) if creds else None
        status, reason = check_access(claims, permission)
        if status != 200:
            DENIED.labels(status=str(status)).inc()
            store.record_audit((claims or {}).get("sub"), (claims or {}).get("role"), permission,
                               request.url.path, "denied", f"{status} {reason}", client_of(request))
            headers = {"WWW-Authenticate": "Bearer"} if status == 401 else None
            raise HTTPException(status, detail=reason, headers=headers)
        return claims
    return dependency


class LoginRequest(BaseModel):
    username: str
    password: str


@app.post("/token")
def login(req: LoginRequest, request: Request):
    if not auth.check_password(req.username, req.password):
        LOGINS.labels(result="failed").inc()
        store.record_audit(req.username[:64], None, "login", "/token", "failed", "wrong username or password",
                           client_of(request))
        # Same message whether the user exists or not, so the reply can't be used to discover usernames.
        raise HTTPException(401, detail="wrong username or password", headers={"WWW-Authenticate": "Bearer"})
    LOGINS.labels(result="ok").inc()
    token = auth.issue_token(req.username)
    store.record_audit(req.username, req.username, "login", "/token", "ok", "", client_of(request))
    return token


# --- site data ----------------------------------------------------------------------------------
@app.get("/events")
def events(limit: int = Query(50, ge=1, le=500), camera: str | None = None,
           user: dict = Depends(require("events:read"))):
    return store.recent(limit=limit, camera=camera)


@app.get("/cameras")
def cameras(user: dict = Depends(require("cameras:read"))):
    """The site's camera inventory."""
    with open(INVENTORY_PATH, newline="") as f:
        return list(csv.DictReader(f))


class CameraRequest(BaseModel):
    name: str
    stream: str
    location: str
    # No "added_by" field: the inventory records the logged-in user, not what the request claims.


@app.post("/cameras", status_code=201)
def onboard_camera(req: CameraRequest, request: Request, user: dict = Depends(require("cameras:onboard"))):
    """Onboard a camera: the automated version of the 16-step BL-02 runbook.

    Takes 30 to 90 seconds because it waits for Frigate to restart and for the first recording, so the
    reply proves the camera is really working, not just configured.
    """
    try:
        existing = onboarder.existing_cameras()
    except OSError as exc:
        raise HTTPException(503, detail=f"Frigate is not reachable: {exc}") from exc

    def audit(result: str, detail: str) -> None:
        store.record_audit(user["sub"], user["role"], "cameras:onboard", req.name[:64], result, detail,
                           client_of(request))

    request_fields = req.model_dump() | {"added_by": user["sub"]}
    errors = validate_camera(request_fields, existing, ALLOWED_STREAM_HOSTS)
    if errors:
        ONBOARDED.labels(result="rejected").inc()
        audit("rejected", "; ".join(errors))
        raise HTTPException(422, detail={"status": "rejected", "errors": errors})

    audit("started", req.stream)
    try:
        result = onboarder.onboard(req.name, req.stream, req.location, user["sub"])
    except OnboardingError as exc:
        ONBOARDED.labels(result="failed").inc()
        audit("failed", f"{exc.step}: {exc.message}")
        log.warning("onboarding %s failed at %s: %s", req.name, exc.step, exc.message)
        raise HTTPException(502, detail=exc.to_dict()) from exc
    ONBOARDED.labels(result="onboarded").inc()
    ONBOARD_SECONDS.observe(result["total_seconds"])
    audit("onboarded", f"{result['total_seconds']} s")
    log.info("onboarded %s in %.1f s by %s", req.name, result["total_seconds"], user["sub"])
    return result


# --- devices (step 11) ---------------------------------------------------------------------------
@app.get("/devices")
def devices(state: str | None = Query(None, pattern="^(online|offline|silent|unknown)$"),
            user: dict = Depends(require("devices:read"))):
    """Every site device and its current state (online, offline or silent)."""
    return registry.snapshot(state)


@app.get("/devices/changes")
def device_changes(limit: int = Query(100, ge=1, le=1000), device: str | None = None,
                   user: dict = Depends(require("devices:read"))):
    """Recent device state changes, newest first."""
    return store.recent_device_changes(limit, device)


@app.get("/remediation")
def remediation(limit: int = Query(50, ge=1, le=500), user: dict = Depends(require("devices:read"))):
    """Recent self-healing decisions (fixed, failed, escalated), read from the remediator (step 12)."""
    try:
        with urllib.request.urlopen(f"{REMEDIATOR_URL}/actions?limit={limit}", timeout=5) as resp:
            return json.loads(resp.read())
    except OSError as exc:
        raise HTTPException(503, detail=f"remediator not reachable: {exc}") from exc


@app.get("/cameras/{name}/snapshot")
def camera_snapshot(name: str, user: dict = Depends(require("cameras:read"))):
    """The camera's latest frame, for the "what caused this alert" evidence panel. Only inventory cameras."""
    with open(INVENTORY_PATH, newline="") as f:
        if name not in {row["camera"] for row in csv.DictReader(f)}:
            raise HTTPException(404, detail="no such camera")
    try:
        with urllib.request.urlopen(f"{FRIGATE_URL}/api/{name}/latest.jpg?h=360", timeout=10) as resp:
            return Response(resp.read(), media_type="image/jpeg", headers={"Cache-Control": "no-store"})
    except OSError as exc:
        raise HTTPException(503, detail=f"camera image not available: {exc}") from exc


# --- audit ----------------------------------------------------------------------------------------
@app.get("/audit")
def audit_log(limit: int = Query(100, ge=1, le=1000), user: dict = Depends(require("audit:read"))):
    return store.recent_audit(limit)


@app.get("/audit/verify")
def audit_verify(user: dict = Depends(require("audit:read"))):
    """Recompute the audit hash chain: proves no entry was edited or deleted."""
    return store.verify_audit()


# --- operator portal (step 16) -------------------------------------------------------------------
# Static page; it calls the API above with the user's token, so it can do nothing the user's role can't.
app.mount("/portal", StaticFiles(directory=PORTAL_DIR, html=True), name="portal")
