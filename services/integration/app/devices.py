"""Hand-written: decide whether a device is online, offline or silent."""
HEARTBEAT_SECONDS = 10                       # every device reports in this often
SILENT_AFTER_SECONDS = 3 * HEARTBEAT_SECONDS # 3 missed heartbeats in a row = something is wrong


def device_state(connected: bool, last_seen: float, now: float) -> str:
    """online:  connected and heard from recently.
    offline: the broker says it is gone (its Last Will was published, or it said goodbye).
    silent:  still connected, but no heartbeat for 3 beats (frozen, or its sensor is broken)."""
    if not connected:
        return "offline"
    if now - last_seen > SILENT_AFTER_SECONDS:
        return "silent"
    return "online"