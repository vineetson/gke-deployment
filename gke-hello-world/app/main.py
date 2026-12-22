"""Minimal hello-world HTTP server (standard library only)."""

import os
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

PORT = int(os.environ.get("PORT", "8080"))
VERSION = os.environ.get("APP_VERSION", "development")


class Handler(BaseHTTPRequestHandler):

    def do_GET(self):
        path = urlsplit(self.path).path
        status = 200

        if path == "/":
            body = (
                f"Hello from GKE!\n"
                f"Version: {VERSION}\n"
                f"Served by pod: {socket.gethostname()}\n"
            )

        elif path == "/healthz":
            body = "OK\n"

        elif path == "/readyz":
            body = "Ready\n"

        elif path == "/version":
            body = f"Version: {VERSION}\n"

        else:
            status = 404
            body = "Not found\n"

        payload = body.encode("utf-8")

        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


if __name__ == "__main__":
    print(f"Listening on port {PORT}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
