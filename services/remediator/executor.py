"""Executor (step 12): the ONLY part of self-healing with Docker access, and it can do exactly one thing.

POST /restart/<service>   unpause (if frozen) and restart that service's container. Nothing else.

Least privilege:
  - Only services on ALLOWED can be restarted; the container name is built here, never taken from the request.
  - It speaks to the Docker socket itself, for two API calls; no Docker CLI or SDK in the image.
  - It sits on a private Docker network that only the remediator joins, and has no published port.
Docker socket access is effectively root on the host, so this file is kept small enough to review in a minute.
"""
import http.client
import json
import logging
import os
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROJECT = os.getenv("COMPOSE_PROJECT", "site-security")
ALLOWED = {"mediamtx", "integration", "frigate", "mosquitto-exporter"}
PORT = int(os.getenv("PORT", "9101"))

log = logging.getLogger("executor")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")


class DockerConnection(http.client.HTTPConnection):
    """HTTP over the Docker unix socket."""

    def __init__(self):
        super().__init__("localhost", timeout=60)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(60)
        self.sock.connect("/var/run/docker.sock")


def docker_post(path: str) -> int:
    conn = DockerConnection()
    try:
        conn.request("POST", path)
        resp = conn.getresponse()
        resp.read()
        return resp.status
    finally:
        conn.close()


class Handler(BaseHTTPRequestHandler):
    def _reply(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        parts = self.path.strip("/").split("/")
        if len(parts) != 2 or parts[0] != "restart" or parts[1] not in ALLOWED:
            self._reply(403, {"error": "only POST /restart/<service> for: " + ", ".join(sorted(ALLOWED))})
            return
        container = f"{PROJECT}-{parts[1]}-1"
        docker_post(f"/containers/{container}/unpause")       # a frozen container must be thawed first; 409/500 if not frozen
        status = docker_post(f"/containers/{container}/restart?t=10")
        log.info("restart %s -> HTTP %d", container, status)
        self._reply(200 if status == 204 else 502, {"service": parts[1], "docker_status": status})

    def do_GET(self):
        self._reply(200 if self.path == "/health" else 404, {"status": "ok"} if self.path == "/health" else {})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    log.info("executor listening on %d; may restart: %s", PORT, ", ".join(sorted(ALLOWED)))
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
