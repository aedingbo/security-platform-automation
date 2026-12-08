#!/bin/sh
# Runs ON the Linux security host (sent by run-stack-test.ps1 through Systems Manager).
# 1. Health: all Prometheus targets up, Frigate has seen people, recordings exist.
# 2. Camera outage trials: stop the camera server, time until Alertmanager has CameraOffline for
#    both cameras, start it again, time until every alert clears.
# Timing runs here on the host, so Systems Manager delays don't affect the numbers.
# Output lines start with HEALTH or TRIAL so the laptop script can pick them out.

TRIALS=__TRIALS__
cd /opt/site-security || exit 1

now() { date +%s.%N; }
elapsed() { echo "$1 $2" | awk '{printf "%.1f", $2 - $1}'; }

# Number of active alerts named $1 (or all active alerts if $1 is empty).
active_alerts() {
  curl -s "http://127.0.0.1:9093/api/v2/alerts?active=true&silenced=false&inhibited=false" |
    python3 -c "import sys,json; a=json.load(sys.stdin); n='$1'; print(len([x for x in a if x['status']['state']=='active' and (not n or x['labels'].get('alertname')==n)]))"
}

targets_up=$(curl -s http://127.0.0.1:9090/api/v1/targets | python3 -c "import sys,json; t=json.load(sys.stdin)['data']['activeTargets']; print(sum(1 for x in t if x['health']=='up'), len(t))")
people=$(curl -s "http://127.0.0.1:5000/api/events?label=person&limit=10000" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))")
recordings=$(docker compose exec -T frigate sh -c "find /media/frigate/recordings -name '*.mp4' | wc -l")
echo "HEALTH targets_up=$(echo $targets_up | cut -d' ' -f1) targets_total=$(echo $targets_up | cut -d' ' -f2) person_events=$people recording_files=$recordings"

i=1
while [ "$i" -le "$TRIALS" ]; do
  # Start each trial from a clean state: no alerts active.
  while [ "$(active_alerts '')" -gt 0 ]; do sleep 2; done

  docker compose stop mediamtx >/dev/null 2>&1
  t0=$(now)
  detect=""
  while [ "$(elapsed "$t0" "$(now)" | cut -d. -f1)" -lt 300 ]; do
    if [ "$(active_alerts CameraOffline)" -ge 2 ]; then detect=$(elapsed "$t0" "$(now)"); break; fi
    sleep 1
  done

  docker compose start mediamtx >/dev/null 2>&1
  t1=$(now)
  clear=""
  while [ "$(elapsed "$t1" "$(now)" | cut -d. -f1)" -lt 300 ]; do
    if [ "$(active_alerts '')" -eq 0 ]; then clear=$(elapsed "$t1" "$(now)"); break; fi
    sleep 1
  done

  echo "TRIAL $i detect_s=${detect:-timeout} clear_s=${clear:-timeout}"
  i=$((i + 1))
  sleep 20   # let the cameras settle before the next outage
done
