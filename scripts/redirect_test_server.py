#!/usr/bin/env python3
"""Two local HTTP servers for RedirectTests and the upload progress test. Port A redirects, both echo request headers
as JSON, and POST /api/assets reads the body (chunked or not) and answers like Immich's upload endpoint."""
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
        path, _, query = self.path.partition("?")
        if path.endswith("/assets/a5/thumbnail"):
            # Like Immich's fullsize thumbnail that redirects to the original, keeping the query.
            self.send_response(302)
            self.send_header("Location", "original?" + query)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path.endswith("/assets/a5/original"):
            ok = "key=k" in query.split("&") and self.headers.get("If-None-Match") == '"x"'
            body = b"full" if ok else b"lost query or header"
            self.send_response(200 if ok else 400)
            self.send_header("Content-Type", "image/jpeg" if ok else "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        echoed = {k.lower(): v for k, v in self.headers.items()}
        echoed["x-served-by"] = "a" if self.server.server_address[1] == PORT_A else "b"
        body = json.dumps(echoed).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path != "/api/assets":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        received = 0
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            while True:
                line = self.rfile.readline()
                if not line:
                    return  # the client went away
                size = int(line.split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    break
                left = size
                while left:
                    data = self.rfile.read(min(left, 65536))
                    if not data:
                        return
                    left -= len(data)
                received += size
                if self.rfile.readline() != b"\r\n":
                    return
        else:
            left = int(self.headers.get("Content-Length", "0"))
            while left:
                chunk = self.rfile.read(min(left, 65536))
                if not chunk:
                    break
                left -= len(chunk)
                received += len(chunk)
        # Padded past 512 bytes: URLSession on Apple holds a response back until it has that much body or the end.
        reply = {"id": "00000000-0000-4000-8000-000000000001", "status": "created"}
        body = json.dumps(reply).encode().ljust(600, b" ")
        self.send_response(201)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Received-Bytes", str(received))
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
