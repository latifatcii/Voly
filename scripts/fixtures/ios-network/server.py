"""HTTP fixture for the iOS simulator. Only binds to the local machine."""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if urlsplit(self.path).path != "/orders":
            self.send_error(404)
            return
        self.rfile.read(min(16384, int(self.headers.get("Content-Length", "0"))))
        print("POST /orders", flush=True)
        self.send_response(201)
        body = b'{"items":[{"name":"notebook"}],"access_token":"dummy-private"}'
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.send_header("X-Demo-Response", "from-fixture")
        self.send_header("Set-Cookie", "demo=dummy-private")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path not in {"/early", "/launch", "/temporary", "/async", "/ready", "/orders"}:
            self.send_error(404)
            return
        print("GET", path, flush=True)
        body = b'{"test":"ok"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass  # Never echo query parameters or headers.


if __name__ == "__main__":
    port = int(os.environ.get("VOLY_TEST_PORT", "53173"))
    with ThreadingHTTPServer(("127.0.0.1", port), Handler) as server:
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
