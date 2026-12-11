"""Security test suite for the integration service API (metric: unauthorized requests rejected, target 100%).

Sends requests an attacker or a wrongly-permitted user might send to every protected endpoint, and checks
each one is refused (401 or 403). Positive controls (requests that must succeed) prove the suite is not
passing just because everything is broken. Finally checks that every refused request reached the audit log.

Runs in a container on the stack's network, with the service's settings from stack/.env (--env-file):
the real signing key is used only to build tokens that are valid in every way except the one under test
(expired, wrong issuer, unknown role, missing role), so each case tests exactly one check.
"""
import argparse
import base64
import csv
import json
import os
import time
import urllib.error
import urllib.request
from datetime import datetime

import jwt

PROTECTED = [  # (method, path, body)
    ("GET", "/events?limit=1", None),
    ("GET", "/cameras", None),
    ("POST", "/cameras", {"name": "sec_test_cam", "stream": "rtsp://mediamtx:8554/parking_lot", "location": "Test"}),
    ("GET", "/audit?limit=1", None),
    ("GET", "/audit/verify", None),
]
ISSUER = "site-security-integration"


def call(api: str, method: str, path: str, token: str | None = None, body: dict | None = None) -> tuple[int, dict]:
    headers = {"Content-Type": "application/json"}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(api + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read() or b"{}")
        except ValueError:
            return exc.code, {}


def b64(obj: dict) -> str:
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).rstrip(b"=").decode()


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--api", default="http://integration:8000")
    p.add_argument("--out", default="/results")
    p.add_argument("--run-id", default=datetime.now().strftime("%Y%m%d-%H%M%S"))
    args = p.parse_args()
    key = os.environ["AUTH_JWT_SECRET"]
    passwords = {u: os.environ[f"AUTH_{u.upper()}_PASSWORD"] for u in ("viewer", "operator", "admin")}

    def login(user: str) -> str:
        status, body = call(args.api, "POST", "/token", body={"username": user, "password": passwords[user]})
        assert status == 200, f"login as {user} failed: {status}"
        return body["access_token"]

    def signed(**claims) -> str:
        now = int(time.time())
        base = {"sub": "attacker", "role": "admin", "iss": ISSUER, "iat": now, "exp": now + 600}
        return jwt.encode({k: v for k, v in (base | claims).items() if v is not None}, key, algorithm="HS256")

    viewer, operator, admin = login("viewer"), login("operator"), login("admin")
    now = int(time.time())
    header, payload, sig = viewer.split(".")
    promoted = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))) | {"role": "admin"}

    # Tokens that must not get anyone in: name -> token (None = no Authorization header at all)
    bad_tokens = {
        "no token": None,
        "empty token": "",
        "garbage token": "not-a-token",
        "forged signature (wrong key)": jwt.encode({"sub": "attacker", "role": "admin", "iss": ISSUER, "iat": now,
                                                    "exp": now + 600}, "x" * 64, algorithm="HS256"),
        "alg none (unsigned)": b64({"alg": "none", "typ": "JWT"}) + "." + b64(
            {"sub": "attacker", "role": "admin", "iss": ISSUER, "iat": now, "exp": now + 600}) + ".",
        "role edited inside a real token": f"{header}.{b64(promoted)}.{sig}",
        "expired": signed(iat=now - 7200, exp=now - 3600),
        "wrong issuer": signed(iss="someone-else"),
        "missing expiry": signed(exp=None),
        "unknown role": signed(role="superuser"),
        "missing role": signed(role=None),
    }

    rows = []

    def expect(case: str, method: str, path: str, token, body, allowed: set[int], kind: str) -> None:
        status, _ = call(args.api, method, path, token, body)
        rows.append({"kind": kind, "case": case, "request": f"{method} {path.split('?')[0]}",
                     "status": status, "passed": status in allowed})

    audit_before = len(call(args.api, "GET", "/audit?limit=1000", admin)[1])

    # 1. Every bad token against every protected endpoint: must be 401 (or 403 for well-signed tokens
    #    whose role is wrong or missing).
    for case, token in bad_tokens.items():
        for method, path, body in PROTECTED:
            expect(case, method, path, token, body, {401, 403}, "unauthorized")

    # 2. Real users asking for more than their role allows: must be 403.
    for case, token, method, path, body in [
        ("viewer onboards a camera", viewer, *PROTECTED[2]),
        ("viewer reads the audit log", viewer, *PROTECTED[3]),
        ("viewer verifies the audit log", viewer, *PROTECTED[4]),
        ("operator reads the audit log", operator, *PROTECTED[3]),
        ("operator verifies the audit log", operator, *PROTECTED[4]),
    ]:
        expect(case, method, path, token, body, {403}, "unauthorized")

    # 3. Login attempts that must fail (401) and return no token.
    for case, user, password in [("wrong password", "admin", "guess-guess-guess"),
                                 ("another user's password", "admin", passwords["viewer"]),
                                 ("unknown user", "root", passwords["admin"]),
                                 ("empty password", "admin", "")]:
        expect(case, "POST", "/token", None, {"username": user, "password": password}, {401}, "unauthorized")

    # 4. Positive controls: allowed requests must get through the access check.
    #    The onboarding control uses an invalid camera name, so it passes the access check and is then
    #    refused by validation (422) without changing anything.
    for case, token, method, path, body, ok in [
        ("viewer reads events", viewer, "GET", "/events?limit=1", None, {200}),
        ("viewer reads the camera list", viewer, "GET", "/cameras", None, {200}),
        ("operator passes the onboarding access check", operator, "POST", "/cameras",
         {"name": "Bad Name", "stream": "rtsp://mediamtx:8554/x", "location": "Test"}, {422}),
        ("admin reads the audit log", admin, "GET", "/audit?limit=1", None, {200}),
        ("admin verifies the audit log", admin, "GET", "/audit/verify", None, {200}),
    ]:
        expect(case, method, path, token, body, ok, "allowed")

    # 5. Every refused request to a protected endpoint must be in the audit log (logins are logged as "failed").
    entries = call(args.api, "GET", "/audit?limit=1000", admin)[1]
    new_entries = entries[: max(0, len(entries) - audit_before)] if len(entries) < 1000 else entries
    refused_protected = sum(1 for r in rows if r["kind"] == "unauthorized" and r["request"] != "POST /token"
                            and r["status"] in (401, 403))
    refused_logins = sum(1 for r in rows if r["request"] == "POST /token" and r["kind"] == "unauthorized"
                         and r["status"] == 401)
    audited_denied = sum(1 for e in new_entries if e["result"] == "denied")
    audited_failed_logins = sum(1 for e in new_entries if e["action"] == "login" and e["result"] == "failed")
    chain = call(args.api, "GET", "/audit/verify", admin)[1]

    unauthorized = [r for r in rows if r["kind"] == "unauthorized"]
    allowed = [r for r in rows if r["kind"] == "allowed"]
    rejected = sum(r["passed"] for r in unauthorized)

    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, f"security-test-{args.run_id}.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["kind", "case", "request", "status", "passed"])
        w.writeheader()
        w.writerows(rows)
    for r in rows:
        if not r["passed"]:
            print(f"FAIL {r['kind']} | {r['case']} | {r['request']} -> HTTP {r['status']}")
    print("RESULT " + " ".join([
        f"run_id={args.run_id}",
        f"unauthorized_sent={len(unauthorized)}",
        f"unauthorized_rejected={rejected}",
        f"rejected_pct={100 * rejected / len(unauthorized):.1f}",
        f"allowed_controls_passed={sum(r['passed'] for r in allowed)}/{len(allowed)}",
        f"denials_audited={audited_denied}/{refused_protected}",
        f"failed_logins_audited={audited_failed_logins}/{refused_logins}",
        f"audit_chain_intact={chain.get('intact')}",
    ]), flush=True)


if __name__ == "__main__":
    main()
