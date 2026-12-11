"""The remediation playbook: which alerts are fixed automatically, how, and when a human is needed.

Kept separate from the web plumbing (remediator.py) so the decisions can be tested on their own.
"""
import time

# Prometheus job name -> the compose service the executor may restart for it.
SERVICE_FOR_JOB = {
    "cameras": "mediamtx",
    "integration": "integration",
    "frigate": "frigate",
    "mqtt": "mosquitto-exporter",
}

PLAYBOOK = {
    # One device down: power-cycle it (the simulator's control API stands in for a PoE switch port).
    "DeviceOffline": {"action": "power_cycle_device", "label": "device",
                      "verify": 'integration_device_up{{device="{target}"}} == 1'},
    # A service stopped answering: restart its container through the executor.
    "ServiceDown": {"action": "restart_service", "label": "job",
                    "verify": 'up{{job="{target}"}} == 1'},
}

# Alerts a human must handle, and why. Escalated, never auto-fixed.
ESCALATE = {
    "CameraOffline": "a dark camera may be tampering: keep the evidence, send a person",
    "ManyDevicesOffline": "many devices down at once is a network or power fault; power-cycling devices can't fix it",
    "DiskAlmostFull": "deleting data automatically could destroy evidence",
}

MAX_ATTEMPTS = 3          # automatic fixes per target per window...
WINDOW_SECONDS = 1800     # ...after that a human is needed: a fix that keeps being needed hides a real problem
COOLDOWN_SECONDS = 120    # ignore repeat notifications for a target this soon after acting on it


def plan(alert: dict) -> tuple[str, str, str]:
    """Decide what to do with one firing alert. Returns (action, target, reason).

    action is a PLAYBOOK action, or "escalate".
    """
    labels = alert.get("labels", {})
    name = labels.get("alertname", "")
    if name in ESCALATE:
        return "escalate", labels.get("device") or labels.get("camera_name") or labels.get("job") or name, ESCALATE[name]
    rule = PLAYBOOK.get(name)
    if rule is None:
        return "escalate", name, "no automatic fix is defined for this alert"
    target = labels.get(rule["label"], "")
    if not target:
        return "escalate", name, f"alert has no {rule['label']} label"
    if rule["action"] == "restart_service" and target not in SERVICE_FOR_JOB:
        return "escalate", target, "this service is not on the restart allowlist"
    return rule["action"], target, ""


class Guard:
    """Remembers recent actions per target: one at a time, a cooldown, and a cap per window."""

    def __init__(self, clock=time.time):
        self.clock = clock
        self.history: dict[str, list[float]] = {}
        self.running: set[str] = set()

    def check(self, target: str) -> str:
        """'' if an action may start now, otherwise the reason it may not."""
        now = self.clock()
        recent = [t for t in self.history.get(target, []) if now - t < WINDOW_SECONDS]
        self.history[target] = recent
        if target in self.running:
            return "skip: a fix is already running"
        if recent and now - recent[-1] < COOLDOWN_SECONDS:
            return "skip: fixed moments ago, waiting to see if it holds"
        if len(recent) >= MAX_ATTEMPTS:
            return f"escalate: {MAX_ATTEMPTS} automatic fixes in {WINDOW_SECONDS // 60} minutes"
        return ""

    def start(self, target: str) -> None:
        self.running.add(target)
        self.history.setdefault(target, []).append(self.clock())

    def finish(self, target: str) -> None:
        self.running.discard(target)
