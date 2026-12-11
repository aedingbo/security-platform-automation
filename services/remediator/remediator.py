"""Self-healing (step 12): Alertmanager sends alerts here, and known problems are fixed automatically.

Flow: Prometheus alert -> Alertmanager webhook (POST /alerts) -> playbook.plan() -> action -> verify -> record

  power_cycle_device  POST iot-simulator:8080/devices/<id>/recover (stands in for a PoE switch port power cycle)
  restart_service     POST executor:9101/restart/<service> (the executor is the only part with Docker access)
  verify              ask Prometheus until the problem's query is true again (the platform's own view)

Every decision (fixed, failed, escalated, skipped) goes to /data/actions.jsonl and to Prometheus metrics.
GET /actions lists recent ones. No published port: reachable only inside the stack's network.
"""
import json
import logging
import os
import threading
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

from playbook import PLAYBOOK, SERVICE_FOR_JOB, Guard, plan

PROMETHEUS_URL = os.getenv("PROMETHEUS_URL", "http://prometheus:9090")
SIMULATOR_URL = os.getenv("SIMULATOR_URL", "http://iot-simulator:8080")
EXECUTOR_URL = os.getenv("EXECUTOR_URL", "http://executor:9101")
ACTIONS_PATH = os.getenv("ACTIONS_PATH", "/data/actions.jsonl")
VERIFY_TIMEOUT = float(os.getenv("VERIFY_TIMEOUT_SECONDS", "120"))
PORT = int(os.getenv("PORT", "9000"))

log = logging.getLogger("remediator")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

ACTIONS = Counter("remediation_actions_total", "Remediation decisions", ["alertname", "action", "result"])
FIX_SECONDS = Histogram("remediation_fix_seconds", "Alert received to fix verified",
                        buckets=(5, 10, 20, 30, 45, 60, 90, 120, 180))

guard = Guard()
guard_lock = threading.Lock()
file_lock = threading.Lock()


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def record(entry: dict) -> None:
    entry = {"time_utc": utc_now(), "unix": round(time.time(), 3), **entry}
    with file_lock, open(ACTIONS_PATH, "a") as f:
        f.write(json.dumps(entry) + "\n")
    ACTIONS.labels(alertname=entry["alertname"], action=entry["action"], result=entry["result"]).inc()
    log.info("%s %s %s: %s %s", entry["alertname"], entry["action"], entry["target"], entry["result"], entry.get("detail", ""))


def post(url: str, timeout: float = 60) -> int:
    req = urllib.request.Request(url, data=b"", method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status


def prometheus_true(query: str) -> bool:
    url = f"{PROMETHEUS_URL}/api/v1/query?{urllib.parse.urlencode({'query': query})}"
    with urllib.request.urlopen(url, timeout=10) as resp:
        return bool(json.loads(resp.read())["data"]["result"])


def remediate(alertname: str, action: str, target: str, started_at: str) -> None:
    t0 = time.monotonic()
    base = {"alertname": alertname, "action": action, "target": target, "alert_started_utc": started_at}
    try:
        if action == "power_cycle_device":
            post(f"{SIMULATOR_URL}/devices/{urllib.parse.quote(target)}/recover")
        else:
            # The alert names the Prometheus job (e.g. "cameras"); the executor restarts the service behind it.
            post(f"{EXECUTOR_URL}/restart/{urllib.parse.quote(SERVICE_FOR_JOB[target])}", timeout=90)
        acted = time.monotonic() - t0
        query = PLAYBOOK[alertname]["verify"].format(target=target)
        deadline = time.monotonic() + VERIFY_TIMEOUT
        while time.monotonic() < deadline:
            if prometheus_true(query):
                total = time.monotonic() - t0
                FIX_SECONDS.observe(total)
                record({**base, "result": "fixed", "action_seconds": round(acted, 2), "fix_seconds": round(total, 2)})
                return
            time.sleep(2)
        record({**base, "result": "failed", "detail": f"not healthy {VERIFY_TIMEOUT:.0f} s after the fix: human needed"})
    except Exception as exc:  # any failure to act is a human's problem, and must be visible
        record({**base, "result": "failed", "detail": f"{type(exc).__name__}: {exc}"[:200]})
    finally:
        with guard_lock:
            guard.finish(target)


def handle_alert(alert: dict) -> None:
    if alert.get("status") != "firing":
        return
    labels = alert.get("labels", {})
    alertname = labels.get("alertname", "unknown")
    action, target, reason = plan(alert)
    base = {"alertname": alertname, "action": action, "target": target, "alert_started_utc": alert.get("startsAt", "")}
    if action == "escalate":
        with guard_lock:
            if guard.check(f"escalated:{alertname}:{target}").startswith("skip"):
                return                                   # already escalated moments ago
            guard.start(f"escalated:{alertname}:{target}")
            guard.finish(f"escalated:{alertname}:{target}")
        record({**base, "result": "escalated", "detail": reason})
        return
    with guard_lock:
        verdict = guard.check(target)
        if verdict.startswith("skip"):
            return                                       # repeat notification while fixing: nothing to record
        if verdict:
            record({**base, "action": "escalate", "result": "escalated", "detail": verdict})
            return
        guard.start(target)
    threading.Thread(target=remediate, args=(alertname, action, target, base["alert_started_utc"]), daemon=True).start()


def recent_actions(limit: int) -> list[dict]:
    try:
        with file_lock, open(ACTIONS_PATH) as f:
            lines = f.readlines()[-limit:]
    except FileNotFoundError:
        return []
    return [json.loads(line) for line in reversed(lines)]


class Handler(BaseHTTPRequestHandler):
    def _reply(self, status: int, body: bytes, content_type: str = "application/json") -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path != "/alerts":
            self._reply(404, b'{"error": "not found"}')
            return
        try:
            payload = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
            for alert in payload.get("alerts", []):
                handle_alert(alert)
        except (ValueError, AttributeError) as exc:
            self._reply(400, json.dumps({"error": str(exc)}).encode())
            return
        self._reply(200, b'{"status": "ok"}')

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/actions":
            limit = min(int(urllib.parse.parse_qs(parsed.query).get("limit", ["100"])[0]), 1000)
            self._reply(200, json.dumps(recent_actions(limit)).encode())
        elif parsed.path == "/metrics":
            self._reply(200, generate_latest(), CONTENT_TYPE_LATEST)
        elif parsed.path == "/health":
            self._reply(200, b'{"status": "ok"}')
        else:
            self._reply(404, b'{"error": "not found"}')

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    os.makedirs(os.path.dirname(ACTIONS_PATH), exist_ok=True)
    log.info("remediator listening on %d", PORT)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
