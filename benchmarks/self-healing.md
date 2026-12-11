# Self-Healing Benchmark (AWS)

**Run:** `20261211-150341` on the AWS security host (`m7i.large`, Ubuntu 24.04, Docker Compose).
**Raw data:** [`automated/results/self-healing-aws.csv`](automated/results/self-healing-aws.csv)
**Harness:** [`automated/self-healing-test.py`](automated/self-healing-test.py), started by [`automated/run-self-healing-aws.ps1`](automated/run-self-healing-aws.ps1)

## Result

| | Result |
|---|---|
| Incidents injected | 38 (30 device failures, 8 frozen services) |
| Fixed automatically | **38 of 38** |
| Human interventions | **0** |
| Device recovery, failure to healthy | **95.0 s median** (79.6 to 114.5 s) |
| Service recovery, failure to healthy | **95.6 s median** (92.7 to 109.4 s) |
| Fix time after the alert reached the remediator | 6.1 s median for devices, 4.7 s for services |
| Deliberately escalated to a human | 1 CameraOffline alert (a dark camera may be tampering), left for a person by design |

No manual recovery baseline was measured (BL-03 was skipped by decision), so these are absolute times, not a percentage improvement.

## What was tested

**Devices (10 trials, 3 failures each, 30 total).** Each trial broke 3 different simulated devices at the same moment, one in each way a device fails:

| Failure | How it is detected | Alert fired (median) | Healthy again (median) | Range |
|---|---|---|---|---|
| Crash | MQTT Last Will, immediately | 74.0 s | **80.0 s** | 79.6 to 84.5 s |
| Power or network loss (hang) | Broker keepalive, about 15 s | 88.9 s | **95.0 s** | 94.7 to 99.7 s |
| Frozen sensor (silent) | 3 missed heartbeats, about 30 s | 104.0 s | **110.0 s** | 109.5 to 114.5 s |

The remediator answered each DeviceOffline alert by power-cycling the device through the simulator's control API, then confirmed `integration_device_up == 1` in Prometheus before recording the fix.

**Services (8 trials).** Each trial froze one container with `docker pause`, rotating through the 4 services the executor is allowed to restart:

| Service | Trials | Healthy again (median) | Fix time after alert |
|---|---|---|---|
| mediamtx (camera server) | 2 | 94.3 s | 4.6 s |
| integration | 2 | 97.0 s | 4.8 s |
| mosquitto-exporter | 2 | 93.0 s | 3.3 s |
| frigate | 2 | 108.4 s | 18.7 s (Frigate takes longer to start) |

A paused container is still "running" to Docker, so Docker's own restart policy never notices it. Only the `up == 0` scrape failure and the ServiceDown alert catch it.

## Where the time goes

About 94% of the recovery time is detection plus the alert rule's deliberate `for: 1m` confirmation window, which stops a one-second blip from triggering a fix. Once the alert reaches the remediator, the fix and its verification take about 5 seconds (18.7 s for Frigate). Recovery can be made faster by shortening `for`, at the cost of acting on short blips. It's a trade-off, not a bottleneck.

## Escalation worked as designed

Freezing the camera server (mediamtx) makes the cameras go dark. In the first camera-server trial, the loading_dock camera stayed dark long enough for CameraOffline to fire at the same moment as ServiceDown. The remediator restarted the server for ServiceDown and escalated CameraOffline without touching the camera, because the playbook never auto-fixes a dark camera: it could be tampering, and the evidence must be kept. In the other camera-server trial the server was back before any camera had been dark for the full minute, so no CameraOffline alert fired. The remediator's log has 39 entries: 30 device power-cycles, 8 service restarts, all verified fixed, and that 1 escalation ([raw log](automated/results/raw/self-healing-actions-aws-20261211-150341.jsonl)).

## Method notes

- Times are measured from the moment of injection, on the host itself, by polling Prometheus.
- `fixed_by` is `remediator` only if the remediator's own action log has a verified fix for that target. Otherwise the harness marks it `human`.
- Devices recover only because the remediator power-cycles them; the simulator never recovers a device on its own.
- A local laptop run before this one (5 incidents) is not reported; only the AWS run counts.
