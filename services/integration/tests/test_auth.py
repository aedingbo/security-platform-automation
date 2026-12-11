"""Tests for login and token checks in app/auth.py, including common token attacks."""
import base64
import json
import time

import jwt
import pytest

from app.auth import ALGORITHM, ISSUER, Auth

KEY = "k" * 40
PASSWORDS = {"viewer": "viewer-pass-123", "operator": "operator-pass-123", "admin": "admin-pass-1234"}


@pytest.fixture(scope="module")
def auth() -> Auth:
    return Auth(KEY, PASSWORDS)


def test_refuses_to_start_with_a_weak_key_or_missing_password():
    with pytest.raises(RuntimeError):
        Auth("short", PASSWORDS)
    with pytest.raises(RuntimeError):
        Auth(KEY, {"viewer": "viewer-pass-123", "operator": "operator-pass-123"})


def test_password_check(auth):
    assert auth.check_password("operator", "operator-pass-123")
    assert not auth.check_password("operator", "wrong")
    assert not auth.check_password("operator", "viewer-pass-123")   # another account's password
    assert not auth.check_password("nobody", "operator-pass-123")


def test_a_fresh_token_verifies_and_carries_the_role(auth):
    claims = auth.verify(auth.issue_token("operator")["access_token"])
    assert claims["sub"] == "operator" and claims["role"] == "operator"


def test_token_signed_with_another_key_is_refused(auth):
    forged = jwt.encode({"sub": "admin", "role": "admin", "iss": ISSUER, "iat": int(time.time()),
                         "exp": int(time.time()) + 600}, "x" * 40, algorithm=ALGORITHM)
    assert auth.verify(forged) is None


def test_expired_token_is_refused(auth):
    old = jwt.encode({"sub": "admin", "role": "admin", "iss": ISSUER, "iat": 1, "exp": 2}, KEY, algorithm=ALGORITHM)
    assert auth.verify(old) is None


def test_alg_none_token_is_refused(auth):
    # Classic attack: an unsigned token that says "alg: none".
    def b64(obj) -> str:
        return base64.urlsafe_b64encode(json.dumps(obj).encode()).rstrip(b"=").decode()
    unsigned = b64({"alg": "none", "typ": "JWT"}) + "." + b64(
        {"sub": "admin", "role": "admin", "iss": ISSUER, "iat": int(time.time()), "exp": int(time.time()) + 600}) + "."
    assert auth.verify(unsigned) is None


def test_editing_the_role_inside_a_real_token_is_refused(auth):
    header, payload, signature = auth.issue_token("viewer")["access_token"].split(".")
    data = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    data["role"] = "admin"   # promote myself
    tampered = base64.urlsafe_b64encode(json.dumps(data).encode()).rstrip(b"=").decode()
    assert auth.verify(f"{header}.{tampered}.{signature}") is None


def test_garbage_is_refused(auth):
    for junk in ["", "abc", "a.b.c", "Bearer x"]:
        assert auth.verify(junk) is None
