"""Hand-written: turn raw Frigate messages into one standard event shape, and drop repeats."""
from collections import OrderedDict
from datetime import datetime, timezone

def normalize(message: dict) -> dict:
    """Convert a Frigate MQTT message into the platform's standard event."""
    after = message["after"]
    return {
        "event_id": after["id"],
        "source": "frigate",
        "camera": after["camera"],
        "label": after["label"],
        "score": round(after["top_score"], 2),
        "phase": message["type"],
        "started_utc": datetime.fromtimestamp(after["start_time"], tz=timezone.utc).isoformat(),
    }

class Deduplicator:
    """Remembers recent events so the same one is never stored twice"""

    def __init__(self, max_size: int = 10000):
        self.max_size = max_size
        self.seen = OrderedDict()

    def is_duplicate(self, event: dict) -> bool:
        key = (event["event_id"], event["phase"])
        if key in self.seen:
            return True
        self.seen[key] = True
        if len(self.seen) > self.max_size:
            self.seen.popitem(last=False)
        return False