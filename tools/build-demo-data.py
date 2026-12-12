"""Build the portal's demo data (services/integration/app/portal/demo/data.js) from recorded and measured data only.

Inputs (all in the repository):
  services/integration/app/portal/demo/snapshot.json   recorded from the lab stack (tools/capture-demo-snapshot.ps1)
  stack/inventory/devices.csv                          the 100 devices
  benchmarks/results.json                              measured results (every figure the tour quotes)
  benchmarks/automated/results/self-healing-aws.csv    self-healing incidents (step 12), per incident
  benchmarks/automated/results/deploy-rollback-aws.csv deploys and rollbacks (step 14), per deploy
The demo replays these numbers; nothing is estimated. Run: python tools/build-demo-data.py
"""
import csv
import json
import statistics
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PORTAL = ROOT / "services/integration/app/portal"
RESULTS = ROOT / "benchmarks/automated/results"
REPO = "https://github.com/aedingbo/security-platform-automation"


def med(values):
    values = [float(v) for v in values if v not in ("", None)]
    return round(statistics.median(values), 2) if values else None


def rows(path: Path) -> list[dict]:
    if not path.exists():          # not measured yet: the demo hides that replay rather than invent numbers
        print(f"note: {path.name} not found; its replay is left out")
        return []
    with open(path, newline="", encoding="utf-8-sig") as f:
        return list(csv.DictReader(f))


def main() -> None:
    snapshot = json.loads((PORTAL / "demo/snapshot.json").read_text(encoding="utf-8-sig"))
    metrics = {m["id"]: m for m in json.loads((ROOT / "benchmarks/results.json").read_text(encoding="utf-8-sig"))["metrics"]}
    devices = [{k: r[k] for k in ("device", "type", "zone", "location")} for r in rows(ROOT / "stack/inventory/devices.csv")]

    det = metrics["iot_device_failure_detection"]
    detection = {mode: {"detect": det["detect_s"][mode]["median"], "alert": det["alert_s_median"][mode]} for mode in ("crash", "hang", "silent")}

    heal = rows(RESULTS / "self-healing-aws.csv")
    fixed = [r for r in heal if r["fixed_by"] == "remediator"]
    self_healing = {
        "device": {mode: {"alert": med(r["alert_s"] for r in fixed if r["kind"] == "device" and r["failure"] == mode),
                          "recovered": med(r["recovered_s"] for r in fixed if r["kind"] == "device" and r["failure"] == mode)}
                   for mode in ("crash", "hang", "silent")},
        "service": {"alert": med(r["alert_s"] for r in fixed if r["target"] == "mediamtx"),
                    "recovered": med(r["recovered_s"] for r in fixed if r["target"] == "mediamtx")},
    } if fixed else None

    deploys = rows(RESULTS / "deploy-rollback-aws.csv")
    good = [d for d in deploys if d["result"] == "deployed"]
    bad = [d for d in deploys if d["result"] == "rolled_back"]
    deploy_data = None if not deploys else {
        "deploy_s_median": med(d["deploy_s"] for d in good),
        "bad_live_s_median": med(d["bad_version_live_s"] for d in bad),
        "smoke_failure": bad[0]["smoke_failure"] if bad else "",
        "recent": [{"version": d["version"], "ref": d.get("ref", ""), "result": d["result"], "deploy_s": d["deploy_s"] or None,
                    "bad_version_live_s": d["bad_version_live_s"] or None, "smoke_failure": d["smoke_failure"]} for d in deploys[-6:]],
    }

    onb = metrics["camera_onboarding"]
    lat = metrics["security_event_latency_p95"]
    sec = metrics["unauthorized_requests_rejected"]
    cam = metrics["camera_outage_alerting"]
    heal_m = metrics.get("self_healing", {})
    roll_m = metrics.get("failed_deployment_recovery", {})
    results = [
        {"what": "Windows Server build and hardening (per server)", "result": "14.66 min manual -> 2.38 min automated (83.8% faster); 45 steps -> 1",
         "evidence": "benchmarks/automated/results/bl01-automated.csv"},
        {"what": "Configuration drift detected and auto-fixed (10 trials)", "result": "6.2 s median to detect, 9.6 s to fix",
         "evidence": "benchmarks/automated/results/drift-detection.csv"},
        {"what": "Broken patch contained at the canary (10 trials)", "result": "1 of 3 servers affected in 10/10; rolled back in 58.0 s median",
         "evidence": "benchmarks/automated/results/patch-rollout.csv"},
        {"what": "Camera outage alerting (10 feed cuts)",
         "result": f"Alerted {cam['alerted']}, {cam['detect_s']['median']} s median (includes a deliberate 1-minute check); cleared {cam['clear_s']['median']} s after the feed returned",
         "evidence": "benchmarks/automated/results/stack-alerts.csv"},
        {"what": "Security event latency, p95 (10,000 events at 200/s)", "result": f"{lat['baseline_ms']} ms -> {lat['result_ms']} ms (99.7% lower); 100% delivered",
         "evidence": "benchmarks/automated/results/event-benchmark-aws.csv"},
        {"what": "Camera onboarding", "result": f"16 manual steps -> 1 API call; {onb['automated']['median_s']} s median, 10/10",
         "evidence": "benchmarks/automated/results/onboarding-aws.csv"},
        {"what": "Unauthorized requests rejected (security test suite)", "result": f"{sec['result']}; every refusal audited",
         "evidence": "benchmarks/automated/results/security-tests-aws.csv"},
        {"what": "IoT device failures detected (30 injected)", "result": "30/30: crash 1.0 s, power cut 15.1 s, frozen sensor 27.5 s; 0 false alerts",
         "evidence": "benchmarks/automated/results/device-outage-aws.csv"},
    ]
    if heal_m:
        results.append({"what": f"Incidents fixed without a human ({heal_m['incidents']} injected)", "result": heal_m["summary"],
                        "evidence": "benchmarks/automated/results/self-healing-aws.csv"})
    if roll_m:
        results.append({"what": "Failed deployment recovery (automatic rollback)", "result": roll_m["summary"],
                        "evidence": "benchmarks/automated/results/deploy-rollback-aws.csv"})

    data = {
        "repo": REPO,
        "captured": snapshot["captured_utc"],
        "devices": devices,
        "snapshot": {k: snapshot[k] for k in ("events", "audit", "device_changes", "remediation", "cameras")},
        "measured": {
            "detection": detection,
            "selfHealing": self_healing,
            "onboarding": {"median_s": onb["automated"]["median_s"], "steps": onb["step_median_s"]},
            # Camera feed cut: alert time and time to clear after the feed returns (step 7 benchmark, 10 trials on AWS).
            "cameraOutage": {"alert": metrics["camera_outage_alerting"]["detect_s"]["median"],
                             "clear": metrics["camera_outage_alerting"]["clear_s"]["median"]},
        },
        "deploys": deploy_data,
        "windows": {
            "controls": 10,
            "servers": [{"name": "SITE01-MGMT01", "role": "Management", "ring": "Canary"},
                        {"name": "SITE01-VMS01", "role": "Video management", "ring": "Ring 1"},
                        {"name": "SITE01-DC01", "role": "Domain controller", "ring": "Ring 2"}],
            "note": "From the step 5 and 6 benchmark runs on AWS (the Windows servers are not part of this replay's live data).",
        },
        "results": results,
    }
    out = PORTAL / "demo/data.js"
    out.write_text("// Generated by tools/build-demo-data.py from recorded and measured data. Do not edit.\n"
                   f"window.DEMO_DATA = {json.dumps(data, indent=1)};\n", encoding="utf-8")
    print(f"wrote {out.relative_to(ROOT)}: {len(devices)} devices, {len(data['snapshot']['events'])} events, "
          f"{len(data['snapshot']['audit'])} audit entries, {len(results)} result rows")


if __name__ == "__main__":
    main()
