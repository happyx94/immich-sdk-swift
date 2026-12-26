#!/usr/bin/env python3
"""Two local HTTP servers for RedirectTests. Port A redirects, both echo request headers as JSON."""
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_A = int(sys.argv[1]) if len(sys.argv) > 1 else 8091
PORT_B = int(sys.argv[2]) if len(sys.argv) > 2 else 8092


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/cross":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{PORT_B}/echo")
            self.end_headers()
            return
        if self.path == "/cross-host":
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{PORT_B}/echo")
            self.end_headers()
            return
        if self.path == "/same":
            self.send_response(302)
            self.send_header("Location", "/echo")
            self.end_headers()
            return
        echoed = {k.lower(): v for k, v in self.headers.items()}
        echoed["x-served-by"] = "a" if self.server.server_address[1] == PORT_A else "b"
        body = json.dumps(echoed).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class DualStackServer(ThreadingHTTPServer):
    allow_reuse_address = True


# Port B also answers on localhost, which may resolve to ::1.
servers = [DualStackServer(("127.0.0.1", PORT_A), Handler), DualStackServer(("127.0.0.1", PORT_B), Handler)]
try:
    import socket

    class V6Server(DualStackServer):
        address_family = socket.AF_INET6

    servers.append(V6Server(("::1", PORT_B), Handler))
except OSError:
    pass
for s in servers[1:]:
    threading.Thread(target=s.serve_forever, daemon=True).start()
servers[0].serve_forever()
