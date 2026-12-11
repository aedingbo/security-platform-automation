# Event Latency Investigation (integration service, 2026-12-11)

How a latency problem in the event pipeline was found, narrowed down layer by layer, and fixed where it was in the service's control.

## Result (published, AWS)

Measured on the AWS security host (m7i.large, gp3 disk, Ubuntu 24.04), 2026-12-11. Every run: 10,000 unique records + 1,000 duplicate redeliveries + 1,000 "update" noise messages at 200 messages/s. 3 runs per setting, same workload, same machine.

| Write-path setting | Delivered | Duplicates dropped | p50 | p95 | p99 | Max |
|---|---|---|---|---|---|---|
| `default` (SQLite out of the box) | 100% | 1,000 / 1,000 | 388.06 ms | **710.69 ms** | 748.98 ms | 762.47 ms |
| `wal` | 100% | 1,000 / 1,000 | 0.42 ms | **1.92 ms** | 3.37 ms | 31.25 ms |
| `wal-bg` (production) | 100% | 1,000 / 1,000 | 0.41 ms | **1.85 ms** | 3.27 ms | 31.64 ms |

Medians of 3 runs. Per-run rows: [`automated/results/event-benchmark-aws.csv`](automated/results/event-benchmark-aws.csv); every record's latency: `automated/results/raw/event-latency-aws-<run>.csv`.

- **p95 latency: 710.69 ms to 1.85 ms, a 99.7% reduction.** Target (< 1 s) met.
- **Delivery: 100% in 9 of 9 runs** (90,000 of 90,000 records), every duplicate dropped.
- **What did the work on AWS: WAL.** With the default journal, every commit waited for the disk, and at 200 messages/s the service fell behind: latency grew through each run as messages queued (p95 538.91, 925.98 and 710.69 ms in the three runs). WAL removed that wait.
- **Background checkpoints made no meaningful difference on AWS** (1.92 vs 1.85 ms p95, within run-to-run noise). They mattered on the laptop, whose disk stalls during flushes; EBS does not. The setting is kept because it costs nothing and protects against slow disks.

## How it was found (laptop, exploratory)

The numbers in this section were measured on a Windows laptop running Docker Desktop. They explain how each fix was found; they are not the published result above.

### The pipeline

Frigate -> MQTT (Mosquitto) -> integration service (normalize, de-duplicate) -> SQLite -> `GET /events`

The benchmark ([`automated/event-benchmark.py`](automated/event-benchmark.py)) publishes Frigate-shaped events at 200 messages per second, including deliberate duplicates and "update" noise, records the exact send time of each unique record, and reads the database to compute publish-to-stored latency for every record.

### What was measured, in order

| Stage | Write-path setting | Workload | Result |
|---|---|---|---|
| 0 | SQLite out of the box (rollback journal, disk flush on every commit) | 100 records | p50 111.9 ms, p95 135.0 ms. Service timer: 55 of 708 saves over 1 s |
| 0 | Same | 1,000 records | Benchmark failed: `database is locked` (readers and the writer block each other) |
| 1 | WAL + `synchronous=NORMAL` | 1,000 records | p50 0.93 ms, p95 932.8 ms, p99 1,114 ms, max 1,173 ms; 100% delivered, 100/100 duplicates dropped |
| 2 | WAL + checkpoints on a background thread (`wal-bg`) | 1,000 records, 2 runs | p50 0.75 ms; p95 251.6 and 249.6 ms; max 495 and 389 ms; 100% delivered, all duplicates dropped |

Stages 1 and 2 used the same workload, so they compare directly: moving checkpoints off the writer cut p95 from 932.8 ms to about 250 ms. Stage 0 used a smaller workload (the 1,000-record run could not finish), so it is not compared by a ratio here; the AWS run will measure all three settings on one workload. The remaining slow records all came from short stalls, described below.

### How the cause was narrowed down

Each step ruled one layer in or out with a direct measurement, not a guess.

1. **Message broker: ruled out.** A raw publish-subscribe round trip through Mosquitto: p50 0.4 ms, max 0.9 ms (100 messages).
2. **Where in the service: the database write.** The service's own timer (`integration_processing_seconds`) showed most saves under 1 ms and a few taking 0.1 to 1+ s. One slow save holds up every message queued behind it, which is why the benchmark saw latencies counting down in steps after each stall.
3. **Readers blocking the writer: fixed (stage 1).** SQLite's default journal locks the whole file during a write. WAL lets readers and the writer work at the same time, and `synchronous=NORMAL` stops waiting for the disk after every event. Trade-off: safe if the service crashes; a power loss could lose the last moments of events.
4. **Checkpoints stalling the writer: fixed (stage 2).** In WAL mode, SQLite periodically copies the log into the main file and flushes it to disk ("checkpoint"), and by default the event writer does this itself. The three stall clusters in a 1,000-record run matched the expected checkpoint count. Checkpoints were moved to a background thread with its own connection (`PRAGMA wal_checkpoint(PASSIVE)` every second), so the writer never waits for them.
5. **CPU contention: ruled out.** Frigate uses about 1.3 CPUs, but the Docker VM has 12. A loop that should wake every 5 ms was never more than 1.9 ms late over 10 s, with or without Frigate running.
6. **The remaining stalls: the laptop's disk.** Slow-save logging added to the service showed every slow save spent all its time in `commit`, with 0 ms waiting for the lock. A 20-second test that wrote to SQLite with **no service involved** froze for up to **4.4 s, about every 4 s**. Docker Desktop on Windows keeps its Linux disk inside a virtual disk file, and its periodic flushes stall any write that lands during them. A Linux server writing to its own disk (the AWS security host, EBS) does not work this way.

### A warning about laptop numbers

Later in the same session, stage 0 measured an average of **2.6 s per save** (single saves up to 6.9 s), against about 112 ms that morning. The same code and setting varied more than 20 times with the laptop's disk. That is why the published comparison ran on AWS.

## Reproduce it

The three settings are switchable with `SQLITE_MODE` (`default`, `wal`, `wal-bg`; see [`services/integration/app/store.py`](../services/integration/app/store.py)). Production is `wal-bg`.

```powershell
# Published numbers: on the AWS security host (after terraform apply in infra/terraform/site)
.\benchmarks\automated\run-event-benchmark-aws.ps1

# Same comparison on a local stack (numbers depend on the machine's disk)
.\benchmarks\automated\run-event-benchmark.ps1 -Modes default,wal,wal-bg -Runs 3
```

Raw results: `benchmarks/automated/results/event-benchmark.csv` (one row per run) and `results/raw/event-latency-<run>.csv` (one row per record).

## Changes kept in the service

- `SQLITE_MODE=wal-bg` by default: WAL, `synchronous=NORMAL`, background checkpoints.
- A warning log for any save over 50 ms, split into lock wait, insert and commit time, so a regression shows where the time goes.
- The benchmark retries reads when the database is locked, so the `default` setting can be measured instead of crashing the run.
