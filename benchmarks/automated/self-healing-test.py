"""Self-healing benchmark (step 12): break things on purpose, and time the platform fixing them with no human.

Runs in a container on the stack's network, with stack/.env (--env-file) and the Docker socket mounted
(only this test harness gets the socket, to freeze containers; the platform's executor has its own, limited one).

Device incidents: --device-trials x 3 devices at once (crash, hang, silent), through the simulator's control API.
Service incidents: --service-trials x 1 service frozen with `docker pause` (running but not answering, so
  Docker's own restart policy can't see it), rotating through services on the remediation allowlist.

For each incident:
  alert_s      failure -> its alert is firing in Prometheus
  recovered_s  failure -> healthy again (device: online in GET /devices; service: answering its health URL)
  fixed_by     "remediator" if the remediator recorded a verified fix, "human" if the test had to fix it
               after --timeout seconds (counted as a manual intervention).
"""
import argparse
import csv
import http.client
import json
import os
import socket
import statistics
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime

DEVICE_MODES = ("crash", "hang", "silent")
# service -> (Prometheus job, health URL)
SERVICES = {
    "mediamtx": ("cameras", "http://mediamtx:9998/metrics"),
    "integration": ("integration", "http://integration:8000/health"),
    "mosquitto-exporter": ("mqtt", "http://mosquitto-exporter:9234/metrics"),
    "frigate": ("frigate", "http://frigate:5000/api/version"),
}


def call(url, method="GET", body=None, token=None, timeout=10):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else (b"" if method == "POST" else None)
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read() or b"null")


def healthy(url: str) -> bool:
    try:
        with urllib.request.urlopen(url, timeout=2) as resp:
            return resp.status == 200
    except (OSError, urllib.error.URLError):
        return False


class Docker(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("localhost", timeout=30)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect("/var/run/docker.sock")


def docker_post(path: str) -> int:
    conn = Docker()
    conn.request("POST", path)
    status = conn.getresponse().status
    conn.close()
    return status


class Site:
    def __init__(self, args):
        self.a = args
        self.token, self.token_at = None, 0.0

    def states(self) -> dict[str, str]:
        if time.time() - self.token_at > 600:
            self.token = call(self.a.api + "/token", "POST",
                              {"username": "viewer", "password": os.environ["AUTH_VIEWER_PASSWORD"]})["access_token"]
            self.token_at = time.time()
        return {d["device"]: d["state"] for d in call(self.a.api + "/devices", token=self.token)}

    def firing(self, alertname: str, label: str) -> set[str]:
        alerts = call(self.a.prom + "/api/v1/alerts")["data"]["alerts"]
        return {x["labels"].get(label, "") for x in alerts
                if x["labels"].get("alertname") == alertname and x["state"] == "firing"}

    def actions_since(self, t0: float) -> list[dict]:
        return [x for x in call(self.a.remediator + "/actions?limit=500") if x.get("unix", 0) >= t0]

    def fixes(self, t0: float, targets: set[str], wait: float = 60) -> dict[str, dict]:
        """The remediator's verified fixes for these targets. It records a fix only after Prometheus confirms
        it (up to one 15 s scrape after recovery), so wait a little for the records."""
        end = time.time() + wait
        while True:
            found = {x["target"]: x for x in self.actions_since(t0) if x["target"] in targets and x["result"] == "fixed"}
            if set(found) == targets or time.time() > end:
                return found
            time.sleep(2)


def run_device_trial(site: Site, trial: int, devices: list[str], timeout: float) -> list[dict]:
    picked = {mode: devices[(trial * 11 + i * 37) % len(devices)] for i, mode in enumerate(DEVICE_MODES)}
    t0 = time.time()
    for mode, dev in picked.items():
        call(f"{site.a.sim}/devices/{dev}/fail?mode={mode}", "POST")
    rows = {dev: {"kind": "device", "trial": trial, "failure": mode, "target": dev, "went_down": False}
            for mode, dev in picked.items()}
    while time.time() - t0 < timeout:
        states = site.states()
        firing = site.firing("DeviceOffline", "device")
        for dev, r in rows.items():
            if states[dev] != "online":
                r["went_down"] = True
            if "alert_s" not in r and dev in firing:
                r["alert_s"] = round(time.time() - t0, 2)
            if "recovered_s" not in r and r["went_down"] and states[dev] == "online":
                r["recovered_s"] = round(time.time() - t0, 2)
        if all("recovered_s" in r for r in rows.values()):
            break
        time.sleep(0.5)
    fixes = site.fixes(t0, {dev for dev, r in rows.items() if "recovered_s" in r})
    for dev, r in rows.items():
        fix = fixes.get(dev)
        r["remediator_fix_s"] = fix.get("fix_seconds", "") if fix else ""
        r["fixed_by"] = "remediator" if ("recovered_s" in r and fix) else "human"
        if r["fixed_by"] == "human":                     # the platform didn't fix it: the test does, as a person would
            call(f"{site.a.sim}/devices/{dev}/recover", "POST")
    return list(rows.values())


def run_service_trial(site: Site, trial: int, service: str, timeout: float) -> dict:
    job, url = SERVICES[service]
    container = f"site-security-{service}-1"
    t0 = time.time()
    docker_post(f"/containers/{container}/pause")
    r = {"kind": "service", "trial": trial, "failure": "frozen", "target": service}
    went_down = False
    while time.time() - t0 < timeout:
        ok = healthy(url)
        went_down = went_down or not ok
        if "alert_s" not in r and job in site.firing("ServiceDown", "job"):
            r["alert_s"] = round(time.time() - t0, 2)
        if went_down and ok:
            r["recovered_s"] = round(time.time() - t0, 2)
            break
        time.sleep(0.5)
    fix = site.fixes(t0, {job}).get(job) if "recovered_s" in r else None
    r["remediator_fix_s"] = fix.get("fix_seconds", "") if fix else ""
    r["fixed_by"] = "remediator" if ("recovered_s" in r and fix) else "human"
    if r["fixed_by"] == "human":
        docker_post(f"/containers/{container}/unpause")
    return r


def settle(site: Site, seconds: float = 240) -> None:
    """Wait until no DeviceOffline/ServiceDown alert is firing, so trials don't overlap."""
    end = time.time() + seconds
    while time.time() < end:
        if not site.firing("DeviceOffline", "device") and not site.firing("ServiceDown", "job"):
            return
        time.sleep(3)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--api", default="http://integration:8000")
    p.add_argument("--sim", default="http://iot-simulator:8080")
    p.add_argument("--prom", default="http://prometheus:9090")
    p.add_argument("--remediator", default="http://remediator:9000")
    p.add_argument("--device-trials", type=int, default=10)
    p.add_argument("--service-trials", type=int, default=8)
    p.add_argument("--timeout", type=float, default=300)
    p.add_argument("--out", default="/results")
    p.add_argument("--run-id", default=datetime.now().strftime("%Y%m%d-%H%M%S"))
    p.add_argument("--environment", default="local")
    args = p.parse_args()
    site = Site(args)
    devices = sorted(site.states())
    os.makedirs(args.out, exist_ok=True)
    rows = []

    for trial in range(1, args.device_trials + 1):
        settle(site)
        for r in run_device_trial(site, trial, devices, args.timeout):
            rows.append(r)
            print(f"DEVICE {trial} {r['failure']:<6} {r['target']:<10} alert={r.get('alert_s', '')} "
                  f"recovered={r.get('recovered_s', '')} fixed_by={r['fixed_by']}", flush=True)

    order = list(SERVICES)
    for trial in range(1, args.service_trials + 1):
        settle(site)
        service = order[(trial - 1) % len(order)]
        r = run_service_trial(site, trial, service, args.timeout)
        rows.append(r)
        print(f"SERVICE {trial} {service:<18} alert={r.get('alert_s', '')} recovered={r.get('recovered_s', '')} "
              f"fixed_by={r['fixed_by']}", flush=True)
        if service == "integration":
            site.token_at = 0                            # restarted service: log in again (same key, but be safe)

    settle(site)
    escalations = [x for x in call(args.remediator + "/actions?limit=1000") if x["result"] == "escalated"]
    fields = ["environment", "run_id", "kind", "trial", "failure", "target", "alert_s", "recovered_s",
              "remediator_fix_s", "fixed_by"]
    with open(os.path.join(args.out, f"self-healing-{args.run_id}.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow({"environment": args.environment, "run_id": args.run_id, **r})

    auto = [r for r in rows if r["fixed_by"] == "remediator"]
    summary = [f"run_id={args.run_id}", f"incidents={len(rows)}", f"fixed_automatically={len(auto)}",
               f"human_interventions={len(rows) - len(auto)}"]
    for kind in ("device", "service"):
        rec = [r["recovered_s"] for r in rows if r["kind"] == kind and r["fixed_by"] == "remediator"]
        summary += [f"{kind}_mttr_median_s={round(statistics.median(rec), 1) if rec else 'none'}",
                    f"{kind}_mttr_max_s={max(rec) if rec else 'none'}"]
    summary += [f"escalations_recorded={len(escalations)}",
                "escalated_alerts=" + ",".join(sorted({x['alertname'] for x in escalations})) if escalations else "escalated_alerts=none"]
    print("RESULT " + " ".join(summary), flush=True)


if __name__ == "__main__":
    main()
