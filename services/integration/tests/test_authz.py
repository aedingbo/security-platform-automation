"""Tests for the hand-written check_access() in app/authz.py (role-based access control)."""
from app.authz import ROLE_PERMISSIONS, check_access


def claims(role: str, user: str = "someone") -> dict:
    return {"sub": user, "role": role}


def test_no_valid_token_is_401():
    status, _ = check_access(None, "events:read")
    assert status == 401


def test_viewer_can_read_but_not_onboard_or_audit():
    assert check_access(claims("viewer"), "events:read")[0] == 200
    assert check_access(claims("viewer"), "cameras:read")[0] == 200
    assert check_access(claims("viewer"), "cameras:onboard")[0] == 403
    assert check_access(claims("viewer"), "audit:read")[0] == 403


def test_operator_can_onboard_but_not_read_the_audit_log():
    assert check_access(claims("operator"), "cameras:onboard")[0] == 200
    assert check_access(claims("operator"), "audit:read")[0] == 403


def test_every_role_can_read_devices():
    for role in ["viewer", "operator", "admin"]:
        assert check_access(claims(role), "devices:read")[0] == 200, role


def test_admin_can_do_everything_defined():
    for permission in ["events:read", "cameras:read", "cameras:onboard", "audit:read"]:
        assert check_access(claims("admin"), permission)[0] == 200, permission


def test_unknown_role_is_denied_deny_by_default():
    for role in ["superuser", "", "ADMIN", None]:
        assert check_access(claims(role), "events:read")[0] == 403, role


def test_unknown_permission_is_denied_for_everyone_deny_by_default():
    for role in ROLE_PERMISSIONS:
        assert check_access(claims(role), "cameras:delete")[0] == 403, role


def test_token_without_a_role_is_denied():
    assert check_access({"sub": "x"}, "events:read")[0] == 403


def test_refusals_explain_why():
    status, reason = check_access(claims("viewer"), "cameras:onboard")
    assert status == 403 and "viewer" in reason and "cameras:onboard" in reason


def test_roles_are_least_privilege_each_role_adds_to_the_one_below():
    assert ROLE_PERMISSIONS["viewer"] < ROLE_PERMISSIONS["operator"] < ROLE_PERMISSIONS["admin"]
