"""Tests for the hand-written validate_camera() in app/validation.py.

Each test is one way a request could be unsafe. Run inside the container:  docker compose exec integration pytest -q
"""
from app.validation import validate_camera

EXISTING = {"front_gate", "loading_dock"}
ALLOWED = {"mediamtx"}


def request(**changes) -> dict:
    good = {
        "name": "parking_lot",
        "stream": "rtsp://mediamtx:8554/parking_lot",
        "location": "Parking lot (north-west)",
        "added_by": "AE",
    }
    return good | changes


def problems(**changes) -> list[str]:
    return validate_camera(request(**changes), EXISTING, ALLOWED)


def test_a_good_request_has_no_problems():
    assert problems() == []


# --- name: it is written into Frigate's config file -------------------------------------------
def test_name_rejects_uppercase_spaces_and_symbols():
    for bad in ["Parking_Lot", "parking lot", "parking-lot", "lot!", "1parking"]:
        assert problems(name=bad), bad


def test_name_rejects_too_short_and_too_long():
    assert problems(name="pk")
    assert problems(name="p" * 33)


def test_name_rejects_config_injection():
    # A newline would let a "name" add its own settings to Frigate's config.
    assert problems(name="evil:\n    ffmpeg")
    assert problems(name="parking_lot\n")   # a trailing newline must not slip through


def test_name_rejects_a_camera_that_already_exists():
    assert problems(name="front_gate")


# --- stream: the platform will connect to it ------------------------------------------------
def test_stream_must_be_rtsp():
    assert problems(stream="http://mediamtx:8554/parking_lot")
    assert problems(stream="file:///etc/passwd")


def test_stream_host_must_be_allowed_ssrf():
    # Pointing a "camera" at another internal machine (SSRF) must be refused.
    for bad in ["rtsp://10.0.0.5:8554/cam", "rtsp://frigate:5000/api", "rtsp://169.254.169.254/latest",
                "rtsp://mediamtx.evil.com:8554/cam"]:
        assert problems(stream=bad), bad


def test_stream_rejects_logins_parameters_and_injection():
    for bad in ["rtsp://user:pass@mediamtx:8554/parking_lot",
                "rtsp://mediamtx:8554/parking_lot?x=1",
                "rtsp://mediamtx:8554/parking_lot\n          roles: [record]",
                "rtsp://mediamtx:8554/parking_lot\n"]:
        assert problems(stream=bad), bad


# --- location and added_by: written to a CSV that people open in Excel ---------------------
def test_text_rejects_commas_quotes_and_line_breaks():
    for bad in ["Lot, north", 'Lot "A"', "Lot\nnorth"]:
        assert problems(location=bad), bad


def test_text_rejects_spreadsheet_formulas_csv_injection():
    for bad in ["=HYPERLINK(\"http://evil\")", "+1", "-1", "@SUM(A1)"]:
        assert problems(location=bad), bad
        assert problems(added_by=bad), bad


def test_text_rejects_empty_and_too_long():
    assert problems(location="")
    assert problems(location="x" * 65)


def test_every_problem_is_reported_at_once():
    # An operator should see everything wrong in one reply, not one problem per attempt.
    assert len(problems(name="Bad Name", stream="http://x/y", location="=1")) >= 3
