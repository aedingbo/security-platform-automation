"""Device outage benchmark (step 11): how fast does the platform notice a broken device, and alert?

Runs in a container on the stack's network, with the service's settings from stack/.env (--env-file).

1. Quiet period (--soak-seconds): all 100 devices must stay online, with no false state changes and no
   device alert firing.
2. Trials: each trial breaks 3 devices at once, one per failure mode, through the simulator's control API:
     crash   connection drops, the broker publishes the Last Will            (expected: about 1 s)
     hang    power/network cut, no goodbye; broker gives up after 1.5 x keepalive (expected: about 15 s)
     silent  connected, but heartbeats stop; only the service can notice   (expected: about 30 s)
   For each device it times:
     detect_s   failure -> the integration service reports it not online (GET /devices)
     alert_s    failure -> Prometheus has the DeviceOffline alert firing for it
     recover_s  restart  -> reported online again
   then waits until the alert has cleared before the next trial.
3. Mass outage (once): 15% of devices crash at once -> ManyDevicesOffline must fire.
"""
import argparse
import csv
import json
import os
import statistics
import time
import urllib.error
import urllib.request
from datetime import datetime

MODES = ("crash", "hang", "silent")
POLL = 0.25


def call(url: str, method: str = "GET", body: dict | None = None, token: str | None = None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read() or b"null")


class Site:
    def __init__(self, api: str, sim: str, prom: str):
        self.api, self.sim, self.prom = api, sim, prom
        self.password = os.environ["AUTH_VIEWER_PASSWORD"]
        self.token, self.token_at = None, 0.0

    def states(self) -> dict[str, str]:
        if time.time() - self.token_at > 600:     # tokens last 15 minutes
            self.token = call(self.api + "/token", "POST", {"username": "viewer", "password": self.password})["access_token"]
            self.token_at = time.time()
        return {d["device"]: d["state"] for d in call(self.api + "/devices", token=self.token)}

    def firing(self, alertname: str) -> set[str]:
        alerts = call(self.prom + "/api/v1/alerts")["data"]["alerts"]
        return {a["labels"].get("device", "*") for a in alerts
                if a["labels"].get("alertname") == alertname and a["state"] == "firing"}

    def fail(self, device: str, mode: str) -> None:
        call(f"{self.sim}/devices/{device}/fail?mode={mode}", "POST")

    def recover(self, device: str) -> None:
        call(f"{self.sim}/devices/{device}/recover", "POST")


def wait_until(check, timeout: float, poll: float = POLL) -> float | None:
    """Seconds until check() is true, or None on timeout."""
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        if check():
            return time.monotonic() - start
        time.sleep(poll)
    return None


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--api", default="http://integration:8000")
    p.add_argument("--sim", default="http://iot-simulator:8080")
    p.add_argument("--prom", default="http://prometheus:9090")
    p.add_argument("--trials", type=int, default=10)
    p.add_argument("--soak-seconds", type=int, default=300)
    p.add_argument("--out", default="/results")
    p.add_argument("--run-id", default=datetime.now().strftime("%Y%m%d-%H%M%S"))
    p.add_argument("--environment", default="local")
    args = p.parse_args()
    site = Site(args.api, args.sim, args.prom)
    devices = sorted(site.states())
    os.makedirs(args.out, exist_ok=True)

    # 1. Quiet period.
    print(f"SOAK {args.soak_seconds} s with {len(devices)} devices", flush=True)
    lowest_online, false_alerts, end = len(devices), 0, time.monotonic() + args.soak_seconds
    while time.monotonic() < end:
        online = sum(1 for s in site.states().values() if s == "online")
        lowest_online = min(lowest_online, online)
        false_alerts = max(false_alerts, len(site.firing("DeviceOffline")))
        time.sleep(5)
    print(f"SOAK lowest_online={lowest_online}/{len(devices)} device_alerts_firing_max={false_alerts}", flush=True)

    # 2. Trials. Rotate through the devices so every type and zone gets broken over the run.
    rows = []
    for trial in range(1, args.trials + 1):
        picked = {mode: devices[(trial * 7 + i * 31) % len(devices)] for i, mode in enumerate(MODES)}
        t0 = time.monotonic()
        for mode, dev in picked.items():
            site.fail(dev, mode)
        result = {dev: {"trial": trial, "mode": mode, "device": dev} for mode, dev in picked.items()}
        pending_detect, pending_alert = set(picked.values()), set(picked.values())
        while (pending_detect or pending_alert) and time.monotonic() - t0 < 240:
            states = site.states()
            for dev in list(pending_detect):
                if states[dev] != "online":
                    result[dev].update(detect_s=round(time.monotonic() - t0, 2), detected_state=states[dev])
                    pending_detect.discard(dev)
            if pending_alert:
                firing = site.firing("DeviceOffline")
                for dev in list(pending_alert & firing):
                    result[dev]["alert_s"] = round(time.monotonic() - t0, 2)
                    pending_alert.discard(dev)
            time.sleep(POLL)
        for dev in picked.values():
            r = result[dev]
            t1 = time.monotonic()
            site.recover(dev)
            back = wait_until(lambda: site.states()[dev] == "online", 120)
            # From the restart request (which includes the simulator's 1 s power-cycle pause) to online.
            r["recover_s"] = round(time.monotonic() - t1, 2) if back is not None else ""
        cleared = wait_until(lambda: not (site.firing("DeviceOffline") & set(picked.values())), 180, poll=2)
        for dev in picked.values():
            r = result[dev]
            r.setdefault("detect_s", "")
            r.setdefault("detected_state", "")
            r.setdefault("alert_s", "")
            r["alert_cleared"] = cleared is not None
            r["environment"], r["run_id"] = args.environment, args.run_id
            rows.append(r)
            print(f"TRIAL {trial} {r['mode']:<6} {dev:<9} detect={r['detect_s']} ({r['detected_state']}) "
                  f"alert={r['alert_s']} recover={r['recover_s']} cleared={r['alert_cleared']}", flush=True)

    # 3. Mass outage: 15% of devices in one zone-spread batch crash at once.
    batch = devices[::7][:15]
    t0 = time.monotonic()
    for dev in batch:
        site.fail(dev, "crash")
    mass_alert = wait_until(lambda: bool(site.firing("ManyDevicesOffline")), 240, poll=1)
    for dev in batch:
        site.recover(dev)
    mass_back = wait_until(lambda: all(site.states()[d] == "online" for d in batch), 120)
    print(f"MASS devices={len(batch)} alert_s={round(mass_alert, 1) if mass_alert else 'none'} "
          f"all_back_s={round(mass_back, 1) if mass_back else 'none'}", flush=True)

    fields = ["environment", "run_id", "trial", "mode", "device", "detect_s", "detected_state", "alert_s",
              "recover_s", "alert_cleared"]
    with open(os.path.join(args.out, f"device-outage-{args.run_id}.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)

    summary = [f"run_id={args.run_id}", f"soak_lowest_online={lowest_online}/{len(devices)}",
               f"soak_false_alerts={false_alerts}"]
    for mode in MODES:
        m = [r for r in rows if r["mode"] == mode]
        det = [r["detect_s"] for r in m if r["detect_s"] != ""]
        alr = [r["alert_s"] for r in m if r["alert_s"] != ""]
        rec = [r["recover_s"] for r in m if r["recover_s"] != ""]
        summary += [f"{mode}_detected={len(det)}/{len(m)}",
                    f"{mode}_detect_median_s={statistics.median(det) if det else 'none'}",
                    f"{mode}_detect_max_s={max(det) if det else 'none'}",
                    f"{mode}_alert_median_s={statistics.median(alr) if alr else 'none'}",
                    f"{mode}_recover_median_s={statistics.median(rec) if rec else 'none'}"]
    summary += [f"mass_outage_alert_s={round(mass_alert, 1) if mass_alert else 'none'}"]
    print("RESULT " + " ".join(summary), flush=True)


if __name__ == "__main__":
    main()
