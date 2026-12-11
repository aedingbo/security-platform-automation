"""Hand-written: who may do what (role-based access control). Deny by default."""

# Each role lists exactly what it may do. Anything not listed is refused.
ROLE_PERMISSIONS = {
    "viewer": {"events:read", "cameras:read", "devices:read"},
    "operator": {"events:read", "cameras:read", "cameras:onboard", "devices:read"},
    "admin": {"events:read", "cameras:read", "cameras:onboard", "audit:read", "devices:read"},
}


def check_access(claims: dict | None, permission: str) -> tuple[int, str]:
    """Decide one request. claims = the verified token's contents, or None if there was no valid token.

    Returns (200, "allowed"), (401, reason) or (403, reason).
    401 = we don't know who you are. 403 = we know who you are, and you may not do this.
    """
    if claims is None:
        return 401, "login required: send a valid token"

    role = claims.get("role")
    if role not in ROLE_PERMISSIONS:
        return 403, f"unknown role {role!r}"

    if permission not in ROLE_PERMISSIONS[role]:
        return 403, f"role {role} may not {permission}"

    return 200, "allowed"