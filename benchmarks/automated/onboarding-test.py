"""Camera onboarding benchmark (metric: device onboarding; BL-02 manual baseline = 16 steps, not timed).

Each trial:
  1. Reset: remove parking_lot from Frigate (through Frigate's API, which restarts it) and from the inventory,
     then wait until Frigate is back with only the original cameras live (same starting point every trial).
  2. Log in as the operator and send ONE request: POST /cameras.
  3. Record the HTTP status, the total time measured by the caller, and each step's time from the reply.

Runs in a container on the stack's network with the service's settings (--env-file stack/.env) and the
inventory folder mounted at /inventory.
"""
import argparse
import csv
import json
import os
import re
import time
import urllib.error
import urllib.request
from datetime import datetime

CAMERA = {"name": "parking_lot", "stream": "rtsp://mediamtx:8554/parking_lot", "location": "Parking lot (north-west)"}
BLOCK = re.compile(r"(?m)^  parking_lot:[^\n]*\n(?:(?:    [^\n]*|[ \t]*)\n)*")
STEPS = ["probe_stream", "add_to_frigate", "wait_live", "wait_monitored", "wait_recording", "write_inventory"]


def http(method: str, url: str, body=None, token: str | None = None, text: bool = False, timeout: float = 30):
    headers = {"Content-Type": "text/plain" if text else "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = (body.encode() if text else json.dumps(body).encode()) if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read() or b"{}")
        except ValueError:
            return exc.code, {}


def wait(check, what: str, timeout: float = 300) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if check():
                return
        except (OSError, ValueError, KeyError, TypeError):
            pass
        time.sleep(2)
    raise TimeoutError(what)


def reset(frigate: str, inventory: str) -> None:
    status, raw = http("GET", f"{frigate}/api/config/raw")
    if BLOCK.search(raw):
        status, result = http("POST", f"{frigate}/api/config/save?save_option=restart", BLOCK.sub("", raw), text=True)
        if not result.get("success"):
            raise RuntimeError(f"reset: Frigate refused the config: {result}")
    with open(inventory, newline="") as f:
        lines = [line for line in f if not line.startswith("parking_lot,")]
    with open(inventory, "w", newline="") as f:
        f.writelines(lines)

    def back_to_baseline() -> bool:
        cams = http("GET", f"{frigate}/api/stats")[1]["cameras"]
        return "parking_lot" not in cams and all(c["camera_fps"] > 0 for c in cams.values())
    wait(back_to_baseline, "Frigate did not come back with only the original cameras live")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--trials", type=int, default=10)
    p.add_argument("--api", default="http://integration:8000")
    p.add_argument("--frigate", default="http://frigate:5000")
    p.add_argument("--inventory", default="/inventory/cameras.csv")
    p.add_argument("--settle", type=int, default=30, help="seconds to wait after each reset")
    p.add_argument("--out", default="/results")
    p.add_argument("--run-id", default=datetime.now().strftime("%Y%m%d-%H%M%S"))
    p.add_argument("--environment", default="local")
    args = p.parse_args()
    password = os.environ["AUTH_OPERATOR_PASSWORD"]

    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, f"onboarding-{args.run_id}.csv")
    fields = ["run_id", "environment", "trial", "http_status", "onboarded", "caller_s", "service_s"] + STEPS + ["error"]
    with open(path, "w", newline="") as f:
        csv.DictWriter(f, fieldnames=fields).writeheader()

    for trial in range(1, args.trials + 1):
        reset(args.frigate, args.inventory)
        time.sleep(args.settle)
        status, body = http("POST", f"{args.api}/token", {"username": "operator", "password": password})
        token = body["access_token"]

        start = time.perf_counter()
        status, body = http("POST", f"{args.api}/cameras", CAMERA, token=token, timeout=600)
        caller_s = time.perf_counter() - start

        detail = body.get("detail", body) if status != 201 else body
        steps = {s["step"]: s["seconds"] for s in detail.get("steps", [])} if isinstance(detail, dict) else {}
        row = {"run_id": args.run_id, "environment": args.environment, "trial": trial, "http_status": status,
               "onboarded": status == 201, "caller_s": f"{caller_s:.2f}", "service_s": body.get("total_seconds", ""),
               **{s: steps.get(s, "") for s in STEPS},
               "error": "" if status == 201 else json.dumps(detail)[:300]}
        with open(path, "a", newline="") as f:
            csv.DictWriter(f, fieldnames=fields).writerow(row)
        print(f"TRIAL {trial} status={status} caller_s={caller_s:.2f} "
              + " ".join(f"{s}={steps.get(s, '-')}" for s in STEPS), flush=True)

    reset(args.frigate, args.inventory)   # leave the site as it was found
    print(f"DONE {path}", flush=True)


if __name__ == "__main__":
    main()
