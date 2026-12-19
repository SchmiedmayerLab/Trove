# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Loopback-only streaming fixture; all content and credentials are synthetic."""

import http.server
import json
from pathlib import Path
import signal
import socket
import sys
import time


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        mode = self.path.split("/")[1]
        with open(sys.argv[1], "a", encoding="utf-8") as log:
            log.write(json.dumps({
                "path": self.path,
                "authorized": self.headers.get("Authorization") == "Bearer synthetic-test-credential",
                "identity_encoding": self.headers.get("Accept-Encoding") == "identity",
            }) + "\n")
        if mode == "redirect":
            self.send_response(302)
            self.send_header("Location", "/forbidden")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        chunk = b"1,2\n" * (64 * 1024 // 4)
        size = {"large": 128 * 1024 * 1024, "cancel": 8 * 1024 * 1024}.get(mode, 1024)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Recording-Content-Type", "text/csv")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Disposition", "attachment; filename=ignored.csv")
        if mode != "unknown":
            self.send_header("Content-Length", str(size))
        else:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        if mode == "large":
            self.write_large_body(size, memoryview(chunk))
            return
        if mode == "cancel":
            self.write_cancellable_body(chunk)
            return
        try:
            if mode == "unknown":
                # One byte above the client's 64 KiB cap, with no Content-Length.
                for data in (chunk, chunk[:1]):
                    self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
            else:
                self.wfile.write(chunk[:size])
        except (BrokenPipeError, ConnectionResetError):
            pass

    def transfer_log(self):
        return Path(sys.argv[1]).with_name("transfer.jsonl").open("a", buffering=1, encoding="utf-8")

    @staticmethod
    def report_transfer(events, state, sent, resume_offsets=()):
        events.write(json.dumps({"state": state, "sent": sent, "resumeOffsets": resume_offsets}) + "\n")

    def write_large_body(self, size, chunk):
        sent = 0
        resume_offsets = []
        directory = Path(sys.argv[1]).parent
        terminal = "failed"
        deadline = time.monotonic() + 90
        original_timeout = self.connection.gettimeout()
        with self.transfer_log() as events:
            self.connection.settimeout(0.15)
            try:
                while sent < size:
                    if time.monotonic() >= deadline:
                        raise TimeoutError("Recording fixture exceeded its transfer deadline")
                    # Observe the consumer without gating socket writes on its marker.
                    if (directory / f"consumer-resumed-{len(resume_offsets) + 1}").exists():
                        resume_offsets.append(sent)
                    # A short send can stop in the middle of a CSV row.
                    data = chunk[sent % len(chunk):][:size - sent]
                    try:
                        written = self.connection.send(data)
                    except socket.timeout:
                        self.report_transfer(events, "blocked", sent, resume_offsets)
                        continue
                    if written == 0:
                        raise ConnectionResetError("Peer closed during send")
                    sent += written
                terminal = "completed"
            except (BrokenPipeError, ConnectionResetError):
                terminal = "peerClosed"
            finally:
                self.report_transfer(events, terminal, sent, resume_offsets)
                self.connection.settimeout(original_timeout)

    def write_cancellable_body(self, prefix):
        sent = 0
        terminal = "failed"
        self.close_connection = True
        with self.transfer_log() as events:
            try:
                self.wfile.write(prefix)
                sent = len(prefix)
                # Hold the incomplete response open until the client closes its socket.
                self.connection.settimeout(90)
                if self.connection.recv(1) == b"":
                    terminal = "peerClosed"
            except (BrokenPipeError, ConnectionResetError):
                terminal = "peerClosed"
            finally:
                self.report_transfer(events, terminal, sent)


# Swift Testing can launch subprocesses with termination signals blocked on Linux.
# This owned fixture must remain terminable by Foundation.Process during teardown.
signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
