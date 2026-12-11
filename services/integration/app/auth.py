"""Authentication: who is calling? (Authorization, what they may do, is in authz.py.)

Login (POST /token) checks a username and password and returns a short-lived signed token (JWT).
Every protected request sends it back as "Authorization: Bearer <token>"; verify() checks it.

Lab accounts: viewer, operator and admin, one per role. Their passwords and the token signing key come
from environment variables (stack/.env locally, generated on the host at boot in AWS), never from code.
In a company, login would come from the single sign-on provider (OIDC: Entra ID, Okta); the token check
and the role check stay the same.
"""
import hashlib
import hmac
import secrets
import time

import jwt

ALGORITHM = "HS256"            # pinned: a token claiming another algorithm (for example "none") is refused
ISSUER = "site-security-integration"
TOKEN_MINUTES = 15             # short-lived: a stolen token stops working soon
LAB_ACCOUNTS = {"viewer": "viewer", "operator": "operator", "admin": "admin"}   # username -> role


def _hash(password: str, salt: bytes) -> bytes:
    # scrypt is deliberately slow and memory-hard, so guessing passwords from a stolen hash is expensive.
    return hashlib.scrypt(password.encode(), salt=salt, n=2**14, r=8, p=1, dklen=32)


class Auth:
    def __init__(self, signing_key: str, passwords: dict[str, str]):
        # Fail closed: refuse to start with a missing or weak key rather than run with weak security.
        if len(signing_key or "") < 32:
            raise RuntimeError("AUTH_JWT_SECRET must be at least 32 characters")
        missing = [u for u in LAB_ACCOUNTS if len(passwords.get(u) or "") < 12]
        if missing:
            raise RuntimeError(f"passwords missing or shorter than 12 characters for: {', '.join(missing)}")
        self._key = signing_key
        self._salt = secrets.token_bytes(16)
        # Only hashes are kept in memory, not the passwords themselves.
        self._hashes = {user: _hash(passwords[user], self._salt) for user in LAB_ACCOUNTS}

    def check_password(self, username: str, password: str) -> bool:
        # Hash even for unknown users, so the reply takes the same time either way (no username guessing).
        expected = self._hashes.get(username, b"\0" * 32)
        given = _hash(password or "", self._salt)
        return hmac.compare_digest(expected, given) and username in self._hashes

    def issue_token(self, username: str) -> dict:
        now = int(time.time())
        claims = {"sub": username, "role": LAB_ACCOUNTS[username], "iss": ISSUER,
                  "iat": now, "exp": now + TOKEN_MINUTES * 60}
        return {"access_token": jwt.encode(claims, self._key, algorithm=ALGORITHM),
                "token_type": "bearer", "expires_in": TOKEN_MINUTES * 60}

    def verify(self, token: str) -> dict | None:
        """The token's claims if its signature, issuer and expiry are valid; otherwise None."""
        try:
            return jwt.decode(token, self._key, algorithms=[ALGORITHM], issuer=ISSUER,
                              options={"require": ["sub", "role", "iat", "exp", "iss"]})
        except jwt.PyJWTError:
            return None
