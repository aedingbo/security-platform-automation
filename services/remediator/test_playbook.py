"""Tests for the remediation playbook's decisions and safety guard."""
from playbook import COOLDOWN_SECONDS, MAX_ATTEMPTS, WINDOW_SECONDS, Guard, plan


def alert(name, **labels):
    return {"status": "firing", "labels": {"alertname": name, **labels}}


def test_offline_device_is_power_cycled():
    assert plan(alert("DeviceOffline", device="door-001")) == ("power_cycle_device", "door-001", "")


def test_down_service_on_the_allowlist_is_restarted():
    assert plan(alert("ServiceDown", job="cameras")) == ("restart_service", "cameras", "")


def test_every_restartable_job_maps_to_a_service_the_executor_allows():
    # The bug the first smoke test found: the job name was sent to the executor instead of the service name.
    from executor import ALLOWED
    from playbook import SERVICE_FOR_JOB
    assert set(SERVICE_FOR_JOB.values()) <= ALLOWED


def test_service_not_on_the_allowlist_is_escalated():
    action, target, reason = plan(alert("ServiceDown", job="prometheus"))
    assert action == "escalate" and "allowlist" in reason


def test_dark_camera_is_escalated_not_restarted():
    action, _, reason = plan(alert("CameraOffline", camera_name="front_gate"))
    assert action == "escalate" and "tampering" in reason


def test_mass_outage_is_escalated():
    assert plan(alert("ManyDevicesOffline"))[0] == "escalate"


def test_unknown_alert_is_escalated():
    assert plan(alert("SomethingNew"))[0] == "escalate"


def test_alert_without_its_target_label_is_escalated():
    assert plan(alert("DeviceOffline"))[0] == "escalate"


class Clock:
    t = 1_000_000.0

    def __call__(self):
        return self.t


def test_guard_allows_one_fix_at_a_time_then_a_cooldown():
    clock = Clock()
    g = Guard(clock)
    assert g.check("door-001") == ""
    g.start("door-001")
    assert g.check("door-001").startswith("skip")
    g.finish("door-001")
    assert g.check("door-001").startswith("skip")       # cooldown
    clock.t += COOLDOWN_SECONDS + 1
    assert g.check("door-001") == ""


def test_guard_escalates_after_too_many_fixes_then_resets():
    clock = Clock()
    g = Guard(clock)
    for _ in range(MAX_ATTEMPTS):
        g.start("door-001")
        g.finish("door-001")
        clock.t += COOLDOWN_SECONDS + 1
    assert g.check("door-001").startswith("escalate")
    clock.t += WINDOW_SECONDS
    assert g.check("door-001") == ""
