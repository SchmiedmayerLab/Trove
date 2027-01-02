# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import configure_aws_github  # noqa: E402
import recovery_inventory  # noqa: E402
import repeated_reads  # noqa: E402
import sync_aws_external_credentials  # noqa: E402

AWS = ("aws", "--region", "us-west-2", "--output", "json")
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
HANG = subprocess.TimeoutExpired(("aws", "secret marker"), 1, output="secret marker", stderr="secret marker")


def ended(status=0, stdout="{}", stderr=""):
    return subprocess.CompletedProcess([], status, stdout, stderr)


class RepeatedReadTests(unittest.TestCase):
    def test_only_listed_reads_have_a_name(self):
        for command, name in (
                ((*AWS, "sts", "get-caller-identity"), "aws sts get-caller-identity"),
                ((*AWS, "--no-cli-pager", "--no-cli-auto-prompt", "--no-paginate", "s3api", "list-object-versions", "--cli-input-json", "file"),
                 "aws s3api list-object-versions"),
                (("kubectl", "--kubeconfig", "path", "--request-timeout=30s", "get", "secret", "name"), "kubectl get"),
                ((*AWS, "secretsmanager", "put-secret-value", "--secret-id", "get-secret-value"), None),
                ((*AWS, "s3api", "put-object"), None), ((*AWS, "ssm", "start-session"), None),
                # The first can create an identity and the second writes a file.
                ((*AWS, "cognito-identity", "get-id"), None), ((*AWS, "s3api", "get-object"), None),
                (("aws", "s3", "rm", "s3://bucket"), None), (("aws", "ec2", "wait", "volume-available"), None),
                (("aws", "--unknown", "sts", "get-caller-identity"), None), (("aws",), None), (("aws", "sts"), None),
                (("kubectl", "--kubeconfig", "path", "logs", "job/name", "--tail=300"), "kubectl logs"),
                (("kubectl", "logs", "job/name", "--follow"), None), (("kubectl", "logs", "-f", "job/name"), None),
                (("kubectl", "patch", "secret", "get"), None), (("kubectl", "--kubeconfig", "get", "delete", "pod"), None),
                (("kubectl", "exec", "pod", "--", "get"), None), (("kubectl", "--unknown", "get"), None), (("kubectl",), None),
                (("gh", "sts", "get-caller-identity"), None), ((sys.executable, "get"), None)):
            with self.subTest(command=command):
                self.assertEqual(repeated_reads.read_name(command), name)

    def test_a_timeout_followed_by_an_answer_passes_with_the_limit_of_the_caller(self):
        with patch("subprocess.run", side_effect=[HANG, HANG, ended()]) as run:
            self.assertEqual(repeated_reads.run((*AWS, "sts", "get-caller-identity"), timeout=45, check=False).returncode, 0)
        self.assertEqual([call.kwargs for call in run.call_args_list], [{"timeout": 45, "check": False}] * 3)

    def test_repeated_timeouts_name_the_command_without_its_arguments(self):
        with patch("subprocess.run", side_effect=HANG) as run, self.assertRaises(repeated_reads.Unanswered) as refusal:
            repeated_reads.run((*AWS, "secretsmanager", "get-secret-value", "--secret-id", "secret marker"), timeout=1)
        self.assertEqual(run.call_count, repeated_reads.ATTEMPTS)
        self.assertEqual(str(refusal.exception), "aws secretsmanager get-secret-value did not answer in 3 attempts.")

    def test_only_a_time_limit_of_kubectl_itself_counts_as_no_answer(self):
        failed = "Unable to connect to the server: "
        for error, attempts in (
                (failed + "context deadline exceeded (Client.Timeout exceeded while awaiting headers)", 3),
                ("E1226 memcache.go:265] warning\n" + failed + "net/http: request canceled (Client.Timeout exceeded while awaiting headers)", 3),
                (failed + "dial tcp 192.0.2.1:443: i/o timeout", 3), (failed + "net/http: TLS handshake timeout", 3),
                ("error: context deadline exceeded (Client.Timeout or context cancellation while reading body)", 3),
                ("Error from server (Forbidden): no\nerror: context deadline exceeded (Client.Timeout or context cancellation while reading body)", 1),
                (failed + "x509: certificate signed by unknown authority", 1),
                ("The connection to the server 127.0.0.1:8443 was refused", 1),
                ("Error from server (Forbidden): no\n" + failed + "net/http: TLS handshake timeout", 1),
                (failed + "net/http: TLS handshake timeout\nerror: You must be logged in to the server (Unauthorized)", 1),
                ("Error from server (Forbidden): i/o timeout", 1), ("Error from server (Timeout): i/o timeout", 1), ("", 1)):
            for text in (error, error.encode()):
                with self.subTest(text=text), patch("subprocess.run", side_effect=[ended(1, stderr=text)] * 2 + [ended()]) as run:
                    self.assertEqual(repeated_reads.run(("kubectl", "get", "pods")).returncode, 0 if attempts == 3 else 1)
                    self.assertEqual(run.call_count, attempts)

    def test_an_answer_before_the_limit_of_the_caller_is_not_repeated(self):
        for error, attempts in ((b"Error from server (Forbidden): no\n", 1), ("error: You must be logged in to the server (Unauthorized)", 1),
                                (b"An error occurred (ExpiredToken) when calling the GetCallerIdentity operation: no\n", 1),
                                ("\naws: [ERROR]: An error occurred (AccessDenied) when calling the GetCallerIdentity operation: no", 1),
                                (b"warning\n", 3), (None, 3)):
            expired = subprocess.TimeoutExpired((), 1, stderr=error)
            for command in (("kubectl", "get", "pods"), (*AWS, "sts", "get-caller-identity")):
                with self.subTest(error=error, command=command), patch("subprocess.run", side_effect=expired) as run, \
                        self.assertRaises(subprocess.TimeoutExpired if attempts == 1 else repeated_reads.Unanswered):
                    repeated_reads.run(command, timeout=1)
                self.assertEqual(run.call_count, attempts)

    def test_a_change_and_a_refusal_are_not_repeated(self):
        for command in ((*AWS, "secretsmanager", "put-secret-value"), ("kubectl", "patch", "secret", "name")):
            with self.subTest(command=command), patch("subprocess.run", side_effect=HANG) as run, \
                 self.assertRaises(subprocess.TimeoutExpired):
                repeated_reads.run(command, timeout=45)
            self.assertEqual(run.call_count, 1)
        with patch("subprocess.run", return_value=ended(254)) as run:
            self.assertEqual(repeated_reads.run((*AWS, "sts", "get-caller-identity")).returncode, 254)
        self.assertEqual(run.call_count, 1)

    def test_a_hanging_process_is_ended_and_started_again(self):
        with tempfile.TemporaryDirectory() as directory:
            started = Path(directory) / "started"
            (Path(directory) / "aws").write_text(f"#!/bin/sh\n[ -e '{started}' ] && echo answer && exit\n: > '{started}'\nexec sleep 30\n")
            (Path(directory) / "aws").chmod(0o755)
            with patch.dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}"):
                result = repeated_reads.run(("aws", "sts", "get-caller-identity"), timeout=2, capture_output=True, text=True)
        self.assertEqual(result.stdout, "answer\n")

    def hanging(self):
        """A kubectl that hangs with a child once and then answers, and the file with the process IDs of both."""
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        pids = directory / "pids"
        (directory / "kubectl").write_text(
            f"#!/bin/sh\n[ -e '{pids}' ] && cat <&\"$DESCRIPTOR\" && exit\nsleep 60 &\necho \"$$ $!\" > '{pids}.new'\nmv '{pids}.new' '{pids}'\nwait\n")
        (directory / "kubectl").chmod(0o755)
        self.enterContext(patch.dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}"))
        return pids

    def assert_ended(self, pids):
        started = [int(pid) for pid in pids.read_text().split()]
        self.assertEqual(len(started), 2)
        for pid in started:
            # The system collects an ended child of an ended process a moment later.
            deadline = time.monotonic() + 5
            with self.subTest(pid=pid), self.assertRaises(ProcessLookupError):
                while time.monotonic() < deadline:
                    os.kill(pid, 0)
                    time.sleep(0.05)

    def test_the_children_of_a_hanging_read_are_ended(self):
        pids, command = self.hanging(), ("kubectl", "get", "pods")
        before = [signal.getsignal(number) for number in SIGNALS]
        with tempfile.TemporaryFile() as file:
            file.write(b"answer")
            file.seek(0)
            with patch.dict(os.environ, DESCRIPTOR=str(file.fileno())):
                result = repeated_reads.repeat(command, lambda: repeated_reads.limited(command, timeout=2, pass_fds=(file.fileno(),)))
        self.assertEqual((result.returncode, result.stdout), (0, b"answer"))
        self.assert_ended(pids)
        self.assertEqual([signal.getsignal(number) for number in SIGNALS], before)
        self.assertEqual(repeated_reads.limited(("cat",), input=b"input", timeout=5).stdout, b"input")

    def test_a_signal_ends_the_read_with_its_children(self):
        for number in SIGNALS:
            with self.subTest(signal=number):
                pids = self.hanging()
                with subprocess.Popen([sys.executable, "-B", repeated_reads.__file__, "kubectl", "get", "pods"], stderr=subprocess.DEVNULL) as helper:
                    deadline = time.monotonic() + 20
                    while not pids.exists() and time.monotonic() < deadline:
                        time.sleep(0.05)
                    helper.send_signal(number)
                    self.assertEqual(helper.wait(timeout=10), -number)
                self.assert_ended(pids)

    def test_the_tools_with_a_limit_repeat_their_reads_and_not_their_changes(self):
        store = sync_aws_external_credentials.Store.__new__(sync_aws_external_credentials.Store)
        store.region = "us-west-2"
        target = recovery_inventory._Target("dev", "111122223333", "us-west-2", "bucket")
        for read, refusal, limit in (
                (lambda: store.aws("secretsmanager", "describe-secret"), sync_aws_external_credentials.Refused, 60),
                (lambda: configure_aws_github.command([*AWS, "--no-cli-pager", "iam", "get-role"]), configure_aws_github.Refused, 60),
                (lambda: recovery_inventory._aws("us-west-2", "eks", "list-clusters"), recovery_inventory.Refusal, 120),
                (lambda: target.s3("list-object-versions"), recovery_inventory.Refusal, 120)):
            with patch("subprocess.run", side_effect=[HANG, ended()]) as run:
                self.assertEqual(read(), {})
            self.assertEqual([call.kwargs["timeout"] for call in run.call_args_list], [limit] * 2)
            with patch("subprocess.run", side_effect=HANG), self.assertRaisesRegex(refusal, "did not answer in 3 attempts") as raised:
                read()
            self.assertNotIn("marker", str(raised.exception))
        for change in (lambda: store.aws("secretsmanager", "put-secret-value"),
                       lambda: configure_aws_github.command(["gh", "secret", "set", "name"], read=False)):
            with patch("subprocess.run", side_effect=HANG) as run, \
                 self.assertRaises((sync_aws_external_credentials.Refused, configure_aws_github.Refused)):
                change()
            self.assertEqual(run.call_count, 1)


if __name__ == "__main__":
    unittest.main()
