# IoT Device Failure Detection

How fast does the platform notice a broken site device and alert on it? One run of `benchmarks/automated/run-device-tests-aws.ps1` measures this on the AWS site, with 100 simulated devices reporting over MQTT: 30 door sensors, 20 badge readers, 30 motion sensors and 20 temperature sensors.

## Results (AWS, run 20261211-132346, m7i.large, 2026-12-11)

| Failure injected (10 each) | Real-world cause | Detected | Detection time, median (range) | Alert fired, median (range) |
|---|---|---|---|---|
| Crash | Device software dies; the connection drops | 10 of 10 | **1.0 s** (0.7 to 1.6 s) | 74.7 s (73.4 to 76.5 s) |
| Hang | Power or network cut; no goodbye | 10 of 10 | **15.1 s** (10.0 to 17.1 s) | 89.7 s (88.3 to 91.7 s) |
| Silent | Still connected, but the sensor froze | 10 of 10 | **27.5 s** (22.9 to 31.5 s) | 104.7 s (103.3 to 106.6 s) |

| Check | Result |
|---|---|
| Quiet period (5 minutes, nothing broken) | 100 of 100 devices online throughout; 0 false alerts |
| Mass outage (15 devices crash at once) | ManyDevicesOffline fired at 81.2 s |
| Alerts cleared after the device came back | 30 of 30 |

## How detection works

Each failure type is caught by a different layer:

| Layer | Catches | Why the time is what it is |
|---|---|---|
| **MQTT Last Will**: the broker publishes the device's pre-registered "offline" message when its connection drops unexpectedly | Crash | Immediate. The remaining time is message delivery and the test's 0.25 s polling. |
| **MQTT keepalive**: a device must send something every 10 s; the broker gives up after 15 s of silence and publishes the Last Will | Hang | The 15 s count starts at the device's last message, not at the failure, so detection lands between about 5 and 15 s, plus the broker's own check interval. |
| **Application heartbeat check** (`device_state()`, hand-written): connected, but no heartbeat for 3 x 10 s | Silent | 30 s after the last heartbeat, judged by a sweep every second. Only the integration service can catch this; the broker sees a healthy connection. |

**Detection vs alert.** Both alert rules wait `for: 1m` before firing, so a short blip doesn't page anyone. After that, Prometheus adds up to 15 s for its next collection and up to 15 s for its next rule check. That is why each alert lands about 75 s after detection. Detection time is the figure to compare across failure types. Alert time is detection plus that deliberate confirmation window.

**One alert vs many.** DeviceOffline (warning) is one device down. ManyDevicesOffline (critical) fires when more than 10% are down at once, which points to a network switch or power circuit rather than to the devices themselves.

## Method

1. A 5-minute quiet period with nothing broken: all 100 devices must stay online, with no device alert firing.
2. 10 trials. Each breaks 3 devices at once, one per failure type, through the simulator's internal control API. The devices rotate, so every type and zone is covered. For each device the test times:
   - failure until `GET /devices` reports it not online;
   - failure until Prometheus has DeviceOffline firing for it.

   It then restarts the device and waits for the alert to clear before the next trial.
3. One mass outage: 15 devices crash at once.

**Recovery time is not reported as a result.** The restart is simulated, and "recovered in 1.0 s" mostly measures the simulator's built-in 1-second power-cycle pause. Real recovery times come from step 12 (self-healing), measured against a manual baseline (BL-03).

## Raw data

- `benchmarks/automated/results/device-outage-aws.csv`: one row per broken device.
- `benchmarks/automated/results/raw/device-outage-aws-20261211-132346.log`: the full output.
