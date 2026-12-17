# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Check the probes and probe pods used for the platform checks in AWS.md."""

import importlib.util
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import yaml


CHECKS = Path(__file__).resolve().parents[1] / "platform-check"
SPEC = importlib.util.spec_from_file_location("socket_probe", CHECKS / "socket_probe.py")
socket_probe = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(socket_probe)

# Stands in for curl: the host name selects the outcome.
FAKE_CURL = """#!/bin/sh
for argument in "$@"; do target=$argument; done
case "$target" in
  telnet://open:*) echo "* Connected to open (192.0.2.1) port 443" >&2; exit 28 ;;
  telnet://established:*) echo "* Established connection to established (192.0.2.2 port 443)" >&2; exit 0 ;;
  telnet://dropped:*) echo "* Connection timed out after 5002 milliseconds" >&2; exit 28 ;;
  telnet://refused:*) echo "* Failed to connect to refused port 443" >&2; exit 7 ;;
  telnet://unknown:*) echo "* Could not resolve host: unknown" >&2; exit 6 ;;
  *) exit 35 ;;
esac
"""


class ConnectionProbeTests(unittest.TestCase):
    def test_shell_probe_reports_established_connections_from_curl_output(self):
        with tempfile.TemporaryDirectory() as directory:
            curl = Path(directory) / "curl"
            curl.write_text(FAKE_CURL)
            curl.chmod(0o755)
            result = subprocess.run(
                ["sh", str(CHECKS / "probe.sh"), "open:443", "established:443", "dropped:443", "refused:443",
                 "unknown:443", "other:443"],
                capture_output=True, text=True, check=True, timeout=30,
                env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"]},
            )
        self.assertEqual(result.stdout.splitlines(), [
            "open:443 -> connected",
            "established:443 -> connected",
            "dropped:443 -> blocked (no connection within 5 s)",
            "refused:443 -> blocked (connection refused)",
            "unknown:443 -> name not resolved",
            "other:443 -> error (curl exit 35)",
        ])

    def test_socket_probe_reports_a_listening_port_as_connected(self):
        with socket.create_server(("127.0.0.1", 0)) as server:
            port = server.getsockname()[1]
            self.assertEqual(socket_probe.probe(f"127.0.0.1:{port}"), "connected")

    def test_socket_probe_names_each_failure_like_the_shell_probe(self):
        for error, result in (
            (TimeoutError(), "blocked (no connection within 5 s)"),
            (ConnectionRefusedError(), "blocked (connection refused)"),
            (socket.gaierror(), "name not resolved"),
            (OSError(), "error (OSError)"),
        ):
            with self.subTest(result=result), patch.object(socket_probe.socket, "create_connection", side_effect=error):
                self.assertEqual(socket_probe.probe("trove-db-rw.trove.svc:5432"), result)


class ProbePodTests(unittest.TestCase):
    def setUp(self):
        self.pods = {pod["metadata"]["name"]: pod for pod in yaml.safe_load_all((CHECKS / "probe-pods.yaml").read_text())}

    def test_pods_cover_another_namespace_an_unlisted_label_and_the_server_label(self):
        placement = {name: (pod["metadata"]["namespace"], pod["metadata"]["labels"]["app"]) for name, pod in self.pods.items()}
        self.assertEqual(placement, {
            "trove-network-check-outside": ("default", "trove-server"),
            "trove-network-check-unlisted": ("trove", "trove-network-check"),
            "trove-network-check-server-label": ("trove", "trove-server"),
        })
        for pod in self.pods.values():
            self.assertEqual(pod["metadata"]["labels"]["troveplatform.org/check"], "network")

    def test_pods_hold_no_credentials_and_run_restricted(self):
        for name, pod in self.pods.items():
            with self.subTest(pod=name):
                spec = pod["spec"]
                self.assertFalse(spec["automountServiceAccountToken"])
                self.assertTrue(spec["securityContext"]["runAsNonRoot"])
                (container,) = spec["containers"]
                self.assertRegex(container["image"], r"^docker\.io/curlimages/curl:[0-9.]+@sha256:[0-9a-f]{64}$")
                self.assertFalse(container["securityContext"]["allowPrivilegeEscalation"])
                self.assertTrue(container["securityContext"]["readOnlyRootFilesystem"])
                self.assertEqual(container["securityContext"]["capabilities"]["drop"], ["ALL"])

    def test_the_server_label_pod_never_joins_the_server_service(self):
        (container,) = self.pods["trove-network-check-server-label"]["spec"]["containers"]
        self.assertEqual(container["readinessProbe"]["exec"]["command"], ["false"])
