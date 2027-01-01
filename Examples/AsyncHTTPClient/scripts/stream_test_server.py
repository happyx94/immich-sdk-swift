#!/usr/bin/env python3
"""Local HTTP server for the ImmichAsyncHTTPClient tests. Usage: stream_test_server.py PORT_A PORT_B

Port A redirects; both ports echo request headers as JSON on /echo. Under /s/api it fakes the few Immich endpoints the
streaming tests use:

  GET  /s/api/assets/<id>/original   4 MiB of known bytes with an ETag, honouring Range and If-Range.
       id "slow": pauses 2 s after the first 1 MiB.  id "cut": without a Range, stops after 1 MiB and drops the
       connection.
  POST /s/api/assets                 reads the body (chunked or not), pausing 3 s after the first 1 MiB, and answers
       like Immich's upload endpoint with X-Received-Bytes.
  POST /s/api/sync/stream            needs "Authorization: Bearer t"; sends three JSON lines, pausing 2 s after the
       first.
"""
import json
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_A = int(sys.argv[1]) if len(sys.argv) > 1 else 8093
PORT_B = int(sys.argv[2]) if len(sys.argv) > 2 else 8094
SIZE = 4 << 20
MIB = 1 << 20
DATA = bytes(i % 251 for i in range(SIZE))
ETAG = '"test-etag-1"'


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/cross":
            return self.reply(302, headers=[("Location", f"http://127.0.0.1:{PORT_B}/echo")])
        if path == "/same":
            return self.reply(302, headers=[("Location", "/echo")])
        if path == "/loop":
            return self.reply(302, headers=[("Location", "/loop")])
        if path == "/echo":
            echoed = {k.lower(): v for k, v in self.headers.items()}
            echoed["x-served-by"] = "a" if self.server.server_address[1] == PORT_A else "b"
            echoed["x-method"] = "GET"
            return self.reply(200, json.dumps(echoed).encode(), [("Content-Type", "application/json")])
        parts = path.split("/")
        if len(parts) == 6 and parts[1:4] == ["s", "api", "assets"] and parts[5] == "original":
            return self.download(parts[4])
        self.reply(404)

    def download(self, asset):
        start = 0
        rng = self.headers.get("Range")
        if rng and (self.headers.get("If-Range") in (None, ETAG)) and rng.startswith("bytes=") and rng.endswith("-"):
            start = int(rng[6:-1])
            if start >= SIZE:
                return self.reply(416, headers=[("Content-Range", f"bytes */{SIZE}")])
        status = 206 if start else 200
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("ETag", ETAG)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(SIZE - start))
        if start:
            self.send_header("Content-Range", f"bytes {start}-{SIZE - 1}/{SIZE}")
        self.end_headers()
        offset = start
        while offset < SIZE:
            if asset == "slow" and offset == MIB:
                self.wfile.flush()
                time.sleep(2)
            if asset == "cut" and start == 0 and offset == MIB:
                self.wfile.flush()
                self.connection.shutdown(socket.SHUT_RDWR)
                self.close_connection = True
                return
            end = min(SIZE, offset + 64 * 1024)
            if offset < MIB < end:
                end = MIB
            self.wfile.write(DATA[offset:end])
            offset = end
        self.wfile.flush()

    def do_POST(self):
        path = self.path.split("?")[0]
        if path in ("/cross", "/same", "/see-other"):
            self.drain()
            if path == "/see-other":
                return self.reply(303, headers=[("Location", "/echo")])
            target = f"http://127.0.0.1:{PORT_B}/echo-post" if path == "/cross" else "/echo-post"
            return self.reply(307, headers=[("Location", target)])
        if path == "/echo-post":
            received = self.drain()
            echoed = {k.lower(): v for k, v in self.headers.items()}
            echoed["x-method"] = "POST"
            echoed["x-received-bytes"] = str(received)
            return self.reply(200, json.dumps(echoed).encode(), [("Content-Type", "application/json")])
        if path == "/s/api/sync/stream":
            return self.sync_stream()
        if path != "/s/api/assets":
            self.drain()
            return self.reply(404)
        received = self.drain(pause_after=MIB, pause=3)
        if received is None:
            return
        reply = {"id": "00000000-0000-4000-8000-000000000001", "status": "created"}
        self.reply(201, json.dumps(reply).encode(), [("Content-Type", "application/json"),
                                                     ("X-Received-Bytes", str(received))])

    def sync_stream(self):
        if self.drain() is None:
            return
        if self.headers.get("Authorization") != "Bearer t":
            return self.reply(401)
        lines = [
            {"type": "AuthUserV1", "data": {}, "ack": "AuthUserV1|1"},
            {"type": "AssetV2", "data": {}, "ack": "AssetV2|2"},
            {"type": "SyncCompleteV1", "data": {}, "ack": "SyncCompleteV1|3"},
        ]
        chunks = [(json.dumps(line) + "\n").encode() for line in lines]
        self.send_response(200)
        self.send_header("Content-Type", "application/jsonlines+json")
        self.send_header("Content-Length", str(sum(len(c) for c in chunks)))
        self.end_headers()
        self.wfile.write(chunks[0])
        self.wfile.flush()
        time.sleep(2)
        for chunk in chunks[1:]:
            self.wfile.write(chunk)
        self.wfile.flush()

    def drain(self, pause_after=None, pause=0):
        """Reads the request body and returns its size, or None if the client went away."""
        received = 0
        paused = False

        def note(n):
            nonlocal received, paused
            received += n
            if pause_after is not None and not paused and received >= pause_after:
                paused = True
                time.sleep(pause)

        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            while True:
                line = self.rfile.readline()
                if not line:
                    return None
                size = int(line.split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return received
                left = size
                while left:
                    data = self.rfile.read(min(left, 65536))
                    if not data:
                        return None
                    left -= len(data)
                    note(len(data))
                if self.rfile.readline() != b"\r\n":
                    return None
        left = int(self.headers.get("Content-Length", "0"))
        while left:
            data = self.rfile.read(min(left, 65536))
            if not data:
                return None
            left -= len(data)
            note(len(data))
        return received

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def get_request(self):
        conn, addr = super().get_request()
        # A small receive buffer keeps the bytes in flight close to what the handler has read.
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 64 * 1024)
        return conn, addr


servers = [Server(("127.0.0.1", PORT_A), Handler), Server(("127.0.0.1", PORT_B), Handler)]
threading.Thread(target=servers[1].serve_forever, daemon=True).start()
servers[0].serve_forever()
