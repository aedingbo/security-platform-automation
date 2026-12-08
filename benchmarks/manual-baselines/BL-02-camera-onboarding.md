# BL-02: Onboard a New Camera

> **Status:** runbook written and its tooling tested; **not timed** (decision, 2026-12-07). The baseline is the step count, **16 manual steps**. The automated onboarding (integration service) reports its own measured time. No manual-vs-automated time reduction is claimed.

## Task

A new camera, `parking_lot`, has been installed at the site and is already streaming. By hand, make the platform use it:

1. Confirm the camera's stream works.
2. Add the camera to Frigate (detection and recording).
3. Confirm the camera is live, detecting people, recording, and visible to monitoring.
4. Record the camera in the site's camera inventory.

**Clock starts:** when you run the first command (step 1).
**Clock stops:** when the inventory file is saved (step 16), with every check before it passed.

## Scope

| In scope | Out of scope (same for the automated version) |
|---|---|
| Stream check, Frigate configuration, restart, live/detection/recording/monitoring checks, inventory record | Installing the physical camera and its network (the stream already exists), zones and masks, dashboards |

**Equivalence:** the automated onboarding (integration service, step 10) must end in the same state: camera in Frigate with detection and recording, live, visible to Prometheus, and recorded in the inventory.

## Setup (before every run, not timed)

1. Docker Desktop is running and the stack is up: in a terminal in the `stack` folder, `docker compose up -d`.
2. Reset the camera so it is not onboarded yet: from the project folder, run
   `.\benchmarks\manual-baselines\reset-bl02.ps1`
   Wait for `Reset done`.
3. Open in VS Code: `stack/frigate/config.yml` and `stack/inventory/cameras.csv`.
4. Open in the browser: Frigate (http://127.0.0.1:5000) and Prometheus (http://127.0.0.1:9090).
5. Open a terminal in the `stack` folder.
6. Stopwatch at zero.

## Runbook

Based on the Frigate documentation (camera configuration: https://docs.frigate.video/configuration/cameras) and the Prometheus documentation (expression browser). Each **numbered** line is one step as defined in the [README](README.md). "Check" lines are visual confirmations and are not counted. Copying an existing camera's settings is allowed, because that is what an experienced operator would do; it makes the baseline faster, not slower.

### Stopwatch

| Moment | Button |
|---|---|
| Step 1 | **Start** |
| Step 7 (Frigate restart command entered) | **Lap** (waiting starts) |
| Frigate page loads again | **Lap** (working resumes) |
| Step 16 (inventory saved) | **Stop** |

Touch time = the working laps added together. Wall-clock time = total. If you wait more than 30 seconds anywhere else (for example, for a person to appear), take a Lap at the start and end of that wait too.

### A. Check the camera's stream

1. In the terminal, run: **[Start]**
   `docker compose exec mediamtx ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height -of csv=p=0 rtsp://localhost:8554/parking_lot`
   - Check: the output is `h264,1280,720`.

### B. Add the camera to Frigate

In `stack/frigate/config.yml`:

2. Select the whole `front_gate:` camera block (from `  front_gate:` down to its `fps:` line) and copy it (Ctrl + C).
3. Click at the start of the `version:` line at the bottom of the file and paste (Ctrl + V), so the new block sits after `loading_dock` and before `version:`.
4. In the pasted block, change the camera name `front_gate` to `parking_lot`.
5. In the pasted block, change the stream path to `rtsp://mediamtx:8554/parking_lot`.
6. Save (Ctrl + S).
   - Check: the new block's indentation matches the other cameras (`parking_lot:` has 2 spaces in front).
7. In the terminal, run: `docker compose restart frigate` **[Lap: waiting]**
   - Check: the Frigate page loads again when refreshed (F5). **[Lap: working]**

### C. Verify

8. Check the camera is live: refresh the Frigate page.
   - Check: a third tile, `parking_lot`, shows moving video.
9. Check monitoring sees it: in Prometheus, type this query and click **Execute**:
   `frigate_camera_fps{camera_name="parking_lot"}`
   - Check: one result with a value above 0. If "Empty query result", click Execute again after 15 seconds (Prometheus collects every 15 seconds).
10. Check recording: in the terminal, run:
    `docker compose exec frigate sh -c "find /media/frigate/recordings -path '*parking_lot*' -name '*.mp4' -mmin -3 | head -3"`
    - Check: at least one `.mp4` file is listed. If none, run it again after 15 seconds.
    - Check (detection): the `parking_lot` tile in Frigate shows a red border or a person icon at least once. Watch up to 60 seconds.

### D. Record it in the inventory

11. In the terminal, get the time in UTC: `(Get-Date).ToUniversalTime().ToString("u")`
In `stack/inventory/cameras.csv`, add a new line at the bottom, with commas between the values:
12. Camera: `parking_lot`
13. Location: `Parking lot (north-west)`
14. Stream: `rtsp://mediamtx:8554/parking_lot`
15. Added (UTC): the time from step 11. Added by: your initials.
16. Save (Ctrl + S). **[Stop]**

Example finished line:
`parking_lot,Parking lot (north-west),rtsp://mediamtx:8554/parking_lot,2026-12-07 21:15:00Z,AE`

## After the run

Record it in [`results.csv`](results.csv) right away (wall-clock, touch time, steps, errors, laps in the notes). Then run `reset-bl02.ps1` before the next run.
