"""Tests for the config edit in app/onboarding.py (the part that replaces copy-paste in the runbook)."""
from app.onboarding import CAMERA_BLOCK, insert_camera_block

CONFIG = """\
# comment at the top is kept
mqtt:
  host: mosquitto

cameras:
  front_gate:
    ffmpeg:
      inputs:
        - path: rtsp://mediamtx:8554/front_gate   # inline comment kept
    detect:
      fps: 2
version: 0.17-0
"""


def test_block_goes_at_the_end_of_cameras_before_version():
    block = CAMERA_BLOCK.format(name="parking_lot", stream="rtsp://mediamtx:8554/parking_lot")
    new = insert_camera_block(CONFIG, block)
    assert new.index("front_gate:") < new.index("parking_lot:") < new.index("version: 0.17-0")
    assert "  parking_lot:\n" in new


def test_everything_else_is_unchanged_including_comments():
    block = CAMERA_BLOCK.format(name="parking_lot", stream="rtsp://mediamtx:8554/parking_lot")
    new = insert_camera_block(CONFIG, block)
    assert new.replace(block, "") == CONFIG


def test_works_when_cameras_is_the_last_section():
    config = CONFIG.replace("version: 0.17-0\n", "").rstrip("\n")   # no version line, no final newline
    new = insert_camera_block(config, "  x:\n    y: 1\n")
    assert new.endswith("      fps: 2\n  x:\n    y: 1\n")


def test_refuses_a_config_without_cameras():
    try:
        insert_camera_block("mqtt:\n  host: x\n", "  x:\n")
    except ValueError:
        return
    raise AssertionError("expected ValueError")
