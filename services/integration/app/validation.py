"""Hand-written: decide whether a camera onboarding request is safe before anything is changed."""
import re

# fullmatch (not match): a "$" at the end of a pattern still allows a trailing newline, which would let a
# value inject an extra line into Frigate's config. fullmatch requires the whole value to match.
NAME_PATTERN = re.compile(r"[a-z][a-z0-9_]{2,31}")
STREAM_PATTERN = re.compile(r"rtsp://([a-z0-9.-]+)(:[0-9]{1,5})?/[a-z0-9_]+")
CSV_FORMULA_START = ("=", "+", "-", "@")


def check_text(field: str, value: str, errors: list[str]) -> None:
    """Free text that will be written to the camera inventory (a CSV people open in Excel)."""
    if not 1 <= len(value) <= 64:
        errors.append(f"{field} must be 1 to 64 characters")
    if any(ch in value for ch in ',"\r\n'):
        errors.append(f"{field} must not contain commas, quotes or line breaks")
    if value.startswith(CSV_FORMULA_START):
        errors.append(f"{field} must not start with = + - or @")


def validate_camera(request: dict, existing: set[str], allowed_hosts: set[str]) -> list[str]:
    """Return every problem with the request. An empty list means it is safe to onboard."""
    errors = []

    name = request["name"]
    if not NAME_PATTERN.fullmatch(name):
        errors.append("name must be 3 to 32 characters: lowercase letters, digits and _, starting with a letter")
    elif name in existing:
        errors.append(f"camera {name} already exists")

    stream = STREAM_PATTERN.fullmatch(request["stream"])
    if not stream:
        errors.append("stream must look like rtsp://host:port/name, with no login or extra parameters")
    elif stream.group(1) not in allowed_hosts:
        errors.append(f"stream host must be one of: {', '.join(sorted(allowed_hosts))}")

    check_text("location", request["location"], errors)
    check_text("added_by", request["added_by"], errors)
    return errors