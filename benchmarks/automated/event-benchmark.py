"""Event pipeline benchmark (metrics: security event processing latency p95, event delivery success).

Plays the role of a busy Frigate: publishes synthetic Frigate-shaped events to MQTT, then reads the
integration service's database to see what was stored and how long each record took.

Per detection: a "new" message (person appeared) and an "end" message (person left) = 2 unique records.
Mixed in, like a real network: deliberate duplicate redeliveries and "update" noise messages.

Measured:
  delivery success = unique records stored / unique records sent        (target >= 99.9%)
  duplicates       = benchmark records in the database must equal unique records sent (none twice)
  latency          = publish -> stored, per record; p50 / p95 / p99 / max (target p95 < 1 s)

Runs in a container on the stack's network, reading the service's SQLite volume (see run-event-benchmark.ps1).
Both clocks are the same machine's clock (containers share the host kernel), so latencies are comparable.
"""
import argparse
import csv
import json
import os
import random
import sqlite3
import statistics
import time
import urllib.request
from datetime import datetime

import paho.mqtt.client as mqtt


def metric(url: str, name: str) -> float:
    """Sum a Prometheus counter from the service's /metrics page."""
    text = urllib.request.urlopen(url, timeout=10).read().decode()
    return sum(float(line.rsplit(" ", 1)[1]) for line in text.splitlines()
               if line.startswith(name) and not line.startswith("#"))


def message(kind: str, event_id: str, start: float) -> dict:
    return {
        "type": kind,
        "before": {},
        "after": {
            "id": event_id,
            "camera": "bench_cam",
            "label": "person",
            "top_score": round(random.uniform(0.6, 0.95), 3),
            "start_time": start,
            "end_time": time.time() if kind == "end" else None,
        },
    }


def percentile(values: list[float], pct: float) -> float:
    ordered = sorted(values)
    index = max(0, min(len(ordered) - 1, round(pct / 100 * len(ordered)) - 1))
    return ordered[index]


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--detections", type=int, default=5000, help="each detection = 2 unique records")
    p.add_argument("--rate", type=int, default=200, help="messages per second")
    p.add_argument("--mqtt-host", default="mosquitto")
    p.add_argument("--db", default="/data/events.db")
    p.add_argument("--metrics-url", default="http://integration:8000/metrics/")
    p.add_argument("--out", default="/results")
    p.add_argument("--run-id", default=datetime.now().strftime("%Y%m%d-%H%M%S"))
    p.add_argument("--mode", default="wal-bg", help="the service's SQLITE_MODE, recorded with the result")
    args = p.parse_args()

    dup_before = metric(args.metrics_url, "integration_duplicates_dropped_total")

    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"benchmark-{args.run_id}")
    client.connect(args.mqtt_host, 1883)
    client.loop_start()

    sent_at: dict[tuple[str, str], float] = {}   # (event_id, phase) -> first publish time
    pending = []
    counts = {"unique": 0, "duplicate": 0, "update": 0}
    interval = 1.0 / args.rate
    next_send = time.perf_counter()

    def publish(kind: str, event_id: str, start: float, label: str) -> None:
        nonlocal next_send
        delay = next_send - time.perf_counter()
        if delay > 0:
            time.sleep(delay)
        next_send += interval
        if label == "unique":
            sent_at[(event_id, kind)] = time.time()
        pending.append(client.publish("frigate/events", json.dumps(message(kind, event_id, start)), qos=1))
        counts[label] += 1

    print(f"Run {args.run_id}: publishing {args.detections * 2} unique records at {args.rate} msg/s ...", flush=True)
    for i in range(args.detections):
        event_id = f"bench-{args.run_id}-{i:05d}"
        start = time.time()
        publish("new", event_id, start, "unique")
        if i % 10 == 0:
            publish("new", event_id, start, "duplicate")   # redelivery of "person appeared"
        if i % 5 == 0:
            publish("update", event_id, start, "update")   # noise the service should skip
        publish("end", event_id, start, "unique")
        if i % 10 == 5:
            publish("end", event_id, start, "duplicate")   # redelivery of "person left"

    for info in pending:
        info.wait_for_publish(timeout=30)
    client.loop_stop()
    client.disconnect()
    total = sum(counts.values())
    print(f"Published {total} messages: {counts['unique']} unique, {counts['duplicate']} duplicates, "
          f"{counts['update']} updates", flush=True)

    # Wait until every record is stored, or nothing new arrives for 15 s.
    db = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True, timeout=10)

    def read(sql: str, params: tuple) -> list:
        # In "default" mode the writer locks the whole file while saving, so a read can be refused. Retry.
        for _ in range(60):
            try:
                return db.execute(sql, params).fetchall()
            except sqlite3.OperationalError as exc:
                if "locked" not in str(exc):
                    raise
                time.sleep(0.5)
        raise RuntimeError("database stayed locked for 30 s")
    query = "SELECT event_id, phase, received_utc FROM events WHERE event_id LIKE ?"
    pattern = f"bench-{args.run_id}-%"
    last, still_since = -1, time.time()
    while True:
        stored = read("SELECT COUNT(*) FROM events WHERE event_id LIKE ?", (pattern,))[0][0]
        if stored >= counts["unique"]:
            break
        if stored != last:
            last, still_since = stored, time.time()
        elif time.time() - still_since > 15:
            break
        time.sleep(0.5)

    rows = read(query, (pattern,))
    dup_after = metric(args.metrics_url, "integration_duplicates_dropped_total")

    latencies = []
    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, f"event-latency-{args.run_id}.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["event_id", "phase", "latency_ms"])
        for event_id, phase, received in rows:
            ms = (datetime.fromisoformat(received).timestamp() - sent_at[(event_id, phase)]) * 1000
            latencies.append(ms)
            w.writerow([event_id, phase, f"{ms:.2f}"])

    stored = len(rows)
    delivery = 100.0 * stored / counts["unique"]
    summary = {
        "run_id": args.run_id,
        "mode": args.mode,
        "messages_sent": total,
        "unique_sent": counts["unique"],
        "duplicates_sent": counts["duplicate"],
        "updates_sent": counts["update"],
        "unique_stored": stored,
        "delivery_pct": round(delivery, 3),
        "duplicates_dropped": int(dup_after - dup_before),
        "rate_msg_s": args.rate,
        "p50_ms": round(statistics.median(latencies), 2),
        "p95_ms": round(percentile(latencies, 95), 2),
        "p99_ms": round(percentile(latencies, 99), 2),
        "max_ms": round(max(latencies), 2),
    }
    path = os.path.join(args.out, "event-benchmark.csv")
    new_file = not os.path.exists(path)
    with open(path, "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(summary))
        if new_file:
            w.writeheader()
        w.writerow(summary)

    print("RESULT " + " ".join(f"{k}={v}" for k, v in summary.items()), flush=True)


if __name__ == "__main__":
    main()
