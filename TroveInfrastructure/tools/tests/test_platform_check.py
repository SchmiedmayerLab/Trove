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


# Stand in for the commands of tls-check.sh. FAKE_PHASE is the probe pods' phase,
# and FAKE_FORWARD=fail makes every port forward exit with an error.
FAKE_KUBECTL = """#!/bin/sh
case "$1" in
  get)
    if [ "$2" = certificate ]; then echo "$5"; fi
    if [ "$2" = pod ]; then printf '%s' "${FAKE_PHASE:-Running}"; else printf 'revision=2 ready=True'; fi ;;
  exec)
    printf '200 verify=0 address=192.0.2.10\\nCertificate:\\n  Subject:CN = trove.example.org\\n'
    printf '  Serial Number:0A:0B\\nCertificate:\\n  Serial Number:0C:0D\\n' ;;
  port-forward)
    if [ "$FAKE_FORWARD" = fail ]; then echo "error: unable to forward" >&2; exit 1; fi
    case "$5" in :8443) port=4443 ;; *) port=4080 ;; esac
    echo "Forwarding from 127.0.0.1:$port -> ${5#:}"
    echo "Forwarding from [::1]:$port -> ${5#:}"
    exec sleep 30 ;;
esac
"""
FAKE_ROUTE_CURL = """#!/bin/sh
printf '200 verify=0 address=198.51.100.1'
"""
# s_client names the address it reached; x509 turns that into the printed fields.
FAKE_OPENSSL = """#!/bin/sh
case "$1" in
  s_client) echo "$3" ;;
  x509) read -r address; echo "serial=$address"; echo "notAfter=Mar 17 00:00:00 2027 GMT" ;;
esac
"""


class TLSCheckTests(unittest.TestCase):
    def run_check(self, **environment):
        with tempfile.TemporaryDirectory() as directory:
            for name, script in (("kubectl", FAKE_KUBECTL), ("curl", FAKE_ROUTE_CURL), ("openssl", FAKE_OPENSSL)):
                path = Path(directory) / name
                path.write_text(script)
                path.chmod(0o755)
            result = subprocess.run(
                ["bash", str(CHECKS / "tls-check.sh"), "trove.example.org"], capture_output=True, text=True, timeout=60,
                env={**os.environ, **environment, "PATH": directory + os.pathsep + os.environ["PATH"]},
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def test_staging_probes_the_trusted_certificate(self):
        lines = self.run_check(TROVE_ENVIRONMENT="staging", FAKE_PHASE="Done", FAKE_FORWARD="fail")
        self.assertIn("Certificate: trove-main-tls-cert", lines)
        self.assertNotIn("trove-rehearsal-tls-cert", " ".join(lines))

    def test_rehearsal_probes_only_its_certificate(self):
        lines = self.run_check(TROVE_ENVIRONMENT="tlsrehearsal", FAKE_PHASE="Done", FAKE_FORWARD="fail")
        self.assertIn("Certificate: trove-rehearsal-tls-cert", lines)
        self.assertNotIn("trove-main-tls-cert", " ".join(lines))

    def test_reports_the_answer_and_first_serial_from_each_reachable_probe_pod(self):
        lines = self.run_check()
        inside = [line for line in lines if line.startswith("Inside ")]
        self.assertEqual(len(inside), 8)
        self.assertEqual(
            inside[0], "Inside default/trove-network-check-outside /: 200 verify=0 address=192.0.2.10   Serial Number:0A:0B",
        )
        self.assertTrue(any(line.startswith("Inside trove/trove-network-check-server-label /auth/realms/trove-researchers/")
                            for line in inside))
        self.assertFalse(any("unlisted" in line for line in lines))

    def test_skips_probe_pods_that_do_not_run(self):
        lines = self.run_check(FAKE_PHASE="Succeeded")
        self.assertFalse(any(line.startswith("Inside ") for line in lines))

    def test_reads_each_backend_through_the_port_that_kubectl_chose(self):
        lines = self.run_check()
        self.assertIn("Backend deploy/trove-server:8080: serial=127.0.0.1:4080 notAfter=Mar 17 00:00:00 2027 GMT", lines)
        self.assertIn("Backend deploy/trove-web:8080: serial=127.0.0.1:4080 notAfter=Mar 17 00:00:00 2027 GMT", lines)
        self.assertIn("Backend deploy/keycloak:8443: serial=127.0.0.1:4443 notAfter=Mar 17 00:00:00 2027 GMT", lines)

    def test_reports_a_failed_port_forward_without_waiting_for_the_limit(self):
        lines = self.run_check(FAKE_FORWARD="fail")
        self.assertEqual([line for line in lines if line.startswith("Backend ")], [
            "Backend deploy/trove-server:8080: no port forward",
            "Backend deploy/trove-web:8080: no port forward",
            "Backend deploy/keycloak:8443: no port forward",
        ])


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
