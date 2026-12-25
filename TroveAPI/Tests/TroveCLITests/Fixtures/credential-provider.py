# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""One loopback provider per test. Only readiness and request counts leave the process outside HTTP."""

import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import signal
from socketserver import TCPServer
import sys
import time
from urllib.parse import parse_qs
from uuid import uuid4


directory = Path(sys.argv[1])
rotation = str(uuid4())
refreshes = 0
revocations = 0


class LoopbackHTTPServer(HTTPServer):
    def server_bind(self):
        # Readiness depends only on the bound loopback socket, not a reverse hostname lookup.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        global refreshes, revocations
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 4096:
            return self.reply(400, {})
        form = parse_qs(self.rfile.read(size).decode())
        if self.path == "/token":
            refreshes += 1
            if refreshes != 1 or form.get("grant_type") != ["refresh_token"] or not form.get("refresh_token"):
                return self.reply(400, {"error": "invalid_grant"})
            (directory / "refreshing").touch()
            deadline = time.monotonic() + 15
            while not (directory / "observed").exists():
                if time.monotonic() >= deadline:
                    return self.reply(503, {})
                time.sleep(0.01)
            return self.reply(200, {"token_type": "Bearer", "access_token": str(uuid4()),
                                    "refresh_token": rotation, "expires_in": 300})
        if self.path == "/revoke":
            revocations += 1
            return self.reply(200 if form.get("token") == [rotation] else 400, {})
        self.reply(404, {})

    def do_GET(self):
        if self.path == "/counts":
            return self.reply(200, {"refreshes": refreshes, "revocations": revocations})
        self.reply(404, {})


signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
with LoopbackHTTPServer(("127.0.0.1", 0), Handler) as server:
    (directory / "starting").write_text(str(server.server_port))
    (directory / "starting").replace(directory / "port")
    server.serve_forever()
