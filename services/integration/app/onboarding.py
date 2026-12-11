"""Camera onboarding: the automated version of the BL-02 runbook (16 manual steps).

Ends in the same state as the manual runbook (equivalence rule): the camera is in Frigate with detection
and recording, it is live, Prometheus sees it, and it is in the site's camera inventory.
Every step is timed and returned, so the API response is also the measurement.

Frigate is changed only through its own API: it validates the new config before saving and restarts
itself. The service never gets access to Docker (that would be root on the host).
Request checks (name, stream, location) happen before this runs: see validation.py.
"""
import csv
import json
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

# Same settings as the existing cameras in stack/frigate/config.yml (what the runbook copies by hand).
CAMERA_BLOCK = """\
  {name}:
    ffmpeg:
      inputs:
        - path: {stream}
          roles: [detect, record]   # same stream for both; recording copies it without re-encoding
    detect:
      enabled: true   # off by default in Frigate 0.14 and later
      width: 640    # analyze at 640x360: fewer regions to check per frame, people here are still large
      height: 360
      fps: 2   # 2 checks per second per camera: enough to catch a person walking past; keeps CPU within a small host
"""


class OnboardingError(Exception):
    """A step failed. Carries the step name and the steps completed so far, for the API response."""

    def __init__(self, step: str, message: str, steps: list | None = None):
        super().__init__(message)
        self.step, self.message, self.steps = step, message, steps or []

    def to_dict(self) -> dict:
        return {"status": "failed", "failed_step": self.step, "error": self.message, "steps": self.steps}


def insert_camera_block(config_text: str, block: str) -> str:
    """Insert a camera block at the end of the `cameras:` section, keeping every comment in the file."""
    lines = config_text.splitlines(keepends=True)
    try:
        start = next(i for i, line in enumerate(lines) if line.rstrip() == "cameras:")
    except StopIteration:
        raise ValueError("Frigate config has no 'cameras:' section") from None
    end = start + 1
    # The section ends at the next line that is not indented (for example `version:`), or at the end of the file.
    while end < len(lines) and (lines[end].startswith((" ", "\t")) or not lines[end].strip()):
        end += 1
    if end > 0 and not lines[end - 1].endswith("\n"):
        lines[end - 1] += "\n"
    return "".join(lines[:end]) + block + "".join(lines[end:])


class Onboarder:
    def __init__(self, frigate_url: str, prometheus_url: str, inventory_path: str, timeout_s: float = 180):
        self.frigate = frigate_url.rstrip("/")
        self.prometheus = prometheus_url.rstrip("/")
        self.inventory_path = inventory_path
        self.timeout_s = timeout_s
        self._lock = threading.Lock()  # one onboarding at a time: each one rewrites Frigate's config

    # --- small HTTP helpers (standard library only) -------------------------------------------
    def _get_json(self, url: str, timeout: float = 10):
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return json.loads(resp.read())

    def _post_text(self, url: str, body: str, timeout: float = 30) -> dict:
        req = urllib.request.Request(url, data=body.encode(), method="POST", headers={"Content-Type": "text/plain"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read())
        except urllib.error.HTTPError as exc:
            return json.loads(exc.read() or b"{}") | {"success": False, "http_status": exc.code}

    def _wait_until(self, check, what: str) -> None:
        """Poll check() every second until it returns True. Errors while a service restarts count as 'not yet'."""
        deadline = time.monotonic() + self.timeout_s
        while time.monotonic() < deadline:
            try:
                if check():
                    return
            except (OSError, ValueError, KeyError, IndexError, TypeError):
                pass
            time.sleep(1)
        raise TimeoutError(f"{what} (waited {self.timeout_s:.0f} s)")

    # --- what exists ---------------------------------------------------------------------------
    def existing_cameras(self) -> set[str]:
        return set(self._get_json(f"{self.frigate}/api/config")["cameras"])

    # --- the steps -----------------------------------------------------------------------------
    def _probe(self, stream: str) -> dict:
        """Runbook step 1: confirm the stream works (Frigate runs ffprobe for us)."""
        url = f"{self.frigate}/api/ffprobe?" + urllib.parse.urlencode({"paths": stream})
        result = self._get_json(url, timeout=30)
        probe = result[0] if isinstance(result, list) else result
        streams = (probe.get("stdout") or {}).get("streams") or []
        if probe.get("return_code") != 0 or not streams:
            raise RuntimeError(f"stream did not answer: {probe.get('stderr')}")
        video = streams[0]
        return {"width": video.get("width"), "height": video.get("height"), "codec": video.get("codec_long_name")}

    def _add_to_frigate(self, name: str, stream: str) -> None:
        """Runbook steps 2 to 7: add the camera block, save, restart. Frigate rejects an invalid config."""
        raw = self._get_json(f"{self.frigate}/api/config/raw")
        new_config = insert_camera_block(raw, CAMERA_BLOCK.format(name=name, stream=stream))
        result = self._post_text(f"{self.frigate}/api/config/save?save_option=restart", new_config)
        if not result.get("success"):
            raise RuntimeError(f"Frigate refused the new config: {str(result.get('message'))[:300]}")
        # The restart happens after the reply; wait for the new Frigate to be up with the camera loaded.
        self._wait_until(lambda: name in self.existing_cameras(), "Frigate did not come back with the camera")

    def _is_live(self, name: str) -> bool:
        """Runbook step 8: video is flowing and detection is on."""
        cam = self._get_json(f"{self.frigate}/api/stats")["cameras"][name]
        return cam["camera_fps"] > 0 and bool(cam["detection_enabled"])

    def _is_monitored(self, name: str) -> bool:
        """Runbook step 9: the same Prometheus query the operator types."""
        query = urllib.parse.quote(f'frigate_camera_fps{{camera_name="{name}"}}')
        result = self._get_json(f"{self.prometheus}/api/v1/query?query={query}")["data"]["result"]
        return bool(result) and float(result[0]["value"][1]) > 0

    def _is_recording(self, name: str, since: float) -> bool:
        """Runbook step 10: at least one recording segment that started after onboarding began."""
        now = time.time()
        segments = self._get_json(f"{self.frigate}/api/{name}/recordings?after={since:.0f}&before={now + 60:.0f}")
        return len(segments) > 0

    def _write_inventory(self, name: str, location: str, stream: str, added_by: str) -> str:
        """Runbook steps 11 to 16: one line in the camera inventory, time in UTC."""
        added = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")
        with open(self.inventory_path, "a", newline="") as f:
            csv.writer(f, lineterminator="\n").writerow([name, location, stream, added, added_by])
        return added

    # --- the whole onboarding --------------------------------------------------------------------
    def onboard(self, name: str, stream: str, location: str, added_by: str) -> dict:
        with self._lock:
            started = time.time()
            t0 = time.perf_counter()
            steps: list[dict] = []

            def run(step: str, fn):
                s = time.perf_counter()
                try:
                    result = fn()
                except Exception as exc:  # report which step failed and everything done before it
                    steps.append({"step": step, "ok": False, "seconds": round(time.perf_counter() - s, 2)})
                    raise OnboardingError(step, str(exc), steps) from exc
                steps.append({"step": step, "ok": True, "seconds": round(time.perf_counter() - s, 2)})
                return result

            stream_info = run("probe_stream", lambda: self._probe(stream))
            run("add_to_frigate", lambda: self._add_to_frigate(name, stream))
            run("wait_live", lambda: self._wait_until(lambda: self._is_live(name), "camera is not live"))
            run("wait_monitored", lambda: self._wait_until(lambda: self._is_monitored(name), "Prometheus does not see the camera"))
            run("wait_recording", lambda: self._wait_until(lambda: self._is_recording(name, started), "no recording yet"))
            added = run("write_inventory", lambda: self._write_inventory(name, location, stream, added_by))

            return {
                "status": "onboarded",
                "camera": name,
                "stream": stream_info,
                "inventory": {"location": location, "added_utc": added, "added_by": added_by},
                "total_seconds": round(time.perf_counter() - t0, 2),
                "steps": steps,
            }
