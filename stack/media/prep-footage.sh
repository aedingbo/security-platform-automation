#!/bin/sh
# Runs once inside the footage-prep container. Turns the source clip into three "camera" videos:
# different cropped corners of the same crossing, 1280x720, 10 fps, H.264 (what Frigate expects),
# keyframe every second so streams start quickly. Skips work that is already done.
set -e
cd /media
SRC=source.webm
if [ ! -f "$SRC" ]; then
  echo "Missing /media/$SRC. Run stack/media/get-footage.ps1 (laptop) or get-footage.sh (Linux host) first." >&2
  exit 1
fi
# Two things make a looped clip behave like a real camera for Frigate:
#  1. A 4 s still frame at the start of each loop. Frigate starts every camera in "calibration" and only
#     detects objects once it sees a quiet scene (under 5% of the picture moving, 4 or fewer moving areas;
#     frigate/motion/improved_motion.py). A busy crossing is never that quiet; a real camera regularly is.
#  2. Ping-pong: 30 s forward, then the same 30 s backward, so the loop never jumps from the last frame to
#     the first (a jump looks like a sudden lighting change and forces recalibration).
make_cam() {   # name, video filter
  if [ ! -f "$1.mp4" ]; then
    echo "Preparing camera $1"
    ffmpeg -hide_banner -loglevel error -y -t 30 -i "$SRC" \
      -filter_complex "[0:v]$2,fps=10,split[f][b];[b]reverse[r];[f][r]concat=n=2:v=1,tpad=start_mode=clone:start_duration=4[out]" -map "[out]" \
      -c:v libx264 -preset veryfast -g 10 -pix_fmt yuv420p -an "$1.mp4"
  fi
}
# The source is one fixed tripod shot (like a real security camera). Three views of it:
make_cam front_gate "scale=1280:720"                      # the whole intersection
make_cam loading_dock "crop=1280:720:640:180,scale=1280:720" # a fixed crop of the right side
make_cam parking_lot "crop=1280:720:0:300,scale=1280:720"    # a fixed crop of the lower left (the "new" camera for BL-02 and onboarding)
echo "Footage ready"
