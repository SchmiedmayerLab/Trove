"""Offline unit checks for the paired physical fixture's evidence and fence."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
from pathlib import Path
import stat
import subprocess
import unittest
from unittest.mock import patch

from verify_paired_physical_restore import CLUSTERS, cleanup_container, container_command, local_docker, main, read_states, verify_authority
from verify_backup_restore import require_current_state
from verify_process_restart import POSTGRES_IMAGE


def fixture_output():
    digests = {"application": {"base": "a", "target": "b", "current": "c", "restored": "b"},
               "realm": {"base": "d", "target": "e", "current": "f", "restored": "e"}}
    return "\n".join(f"STATE {cluster} {phase} {digit * 64}"
                     for cluster in CLUSTERS for phase, digit in digests[cluster].items())


class PairedPhysicalRestoreTests(unittest.TestCase):
    def test_complete_evidence_and_restriction_refusal(self):
        verify_authority(read_states(fixture_output()))

    def test_incomplete_duplicate_or_malformed_evidence_fails(self):
        lines = fixture_output().splitlines()
        for output in ("\n".join(lines[:-1]), "\n".join(lines + lines[:1]),
                       fixture_output().replace("STATE realm", "STATE unknown"),
                       fixture_output().replace("a" * 64, "bad")):
            with self.subTest(output=output), self.assertRaises(RuntimeError):
                read_states(output)

    def test_unchanged_base_or_restriction_and_wrong_replay_fail(self):
        for cluster in CLUSTERS:
            for phase in ("base", "current", "restored"):
                with self.subTest(cluster=cluster, phase=phase), self.assertRaises(RuntimeError):
                    states = read_states(fixture_output())
                    states[phase][cluster] = ("0" * 64 if phase == "restored" else states["target"][cluster])
                    verify_authority(states)

    def test_a_gate_that_accepts_unknown_or_stale_authority_fails_the_fixture(self):
        states = read_states(fixture_output())
        for accepted in (None, states["current"], {**states["target"], "realm": states["current"]["realm"]}):
            def broken_gate(restored, current):
                if current != accepted:
                    require_current_state(restored, current)

            with self.subTest(accepted=accepted), \
                 patch("verify_paired_physical_restore.require_current_state", side_effect=broken_gate), \
                 self.assertRaisesRegex(RuntimeError, "authority was accepted"):
                verify_authority(states)

    def test_invocation_uses_only_pinned_offline_disposable_container(self):
        docker = ["docker", "--host", "unix:///fixture/docker.sock"]
        command = container_command(docker, "trove-paired-restore-fixture")
        self.assertEqual(command[:5], [*docker, "run", "--rm"])
        self.assertEqual(command[command.index("--network") + 1], "none")
        self.assertEqual(command[command.index("--pull") + 1], "never")
        self.assertIn("--read-only", command)
        self.assertEqual(command[-2:], [POSTGRES_IMAGE, "-s"])
        for argument in ("--privileged", "--volume", "--mount", "-v", "-p", "--publish"):
            self.assertNotIn(argument, command)

    def test_local_endpoint_is_explicit_and_remote_is_refused(self):
        with patch.dict(os.environ, {"DOCKER_HOST": "ssh://remote.example"}, clear=True):
            with self.assertRaisesRegex(RuntimeError, "local Unix Docker socket"):
                local_docker()
        with patch.dict(os.environ, {"DOCKER_HOST": "unix:///fixture/docker.sock", "DOCKER_TLS_VERIFY": "1",
                                     "DOCKER_TLS": "1", "DOCKER_CONFIG": "/fixture/private"}, clear=True), \
                patch("verify_paired_physical_restore.Path.stat", return_value=os.stat_result((stat.S_IFSOCK,) + (0,) * 9)):
            command, env = local_docker()
            self.assertEqual(command, ["docker", "--host", "unix:///fixture/docker.sock"])
            self.assertNotIn("DOCKER_HOST", env)
            self.assertNotIn("DOCKER_TLS_VERIFY", env)
            self.assertNotIn("DOCKER_TLS", env)
            self.assertNotIn("DOCKER_CONFIG", env)

    def test_cleanup_accepts_only_owned_container_or_confirmed_absence(self):
        command = ["docker", "--host", "unix:///fixture/docker.sock"]
        name = "trove-paired-restore-fixture"
        container_id = "f" * 64
        absent = subprocess.CompletedProcess([], 1, "", f"Error: No such container: {name}")
        owned = subprocess.CompletedProcess([], 0, f"{name} {container_id}\n", "")
        removed = subprocess.CompletedProcess([], 0, container_id, "")
        with patch("verify_paired_physical_restore.subprocess.run", return_value=absent) as call:
            cleanup_container(command, {}, name)
            self.assertEqual(call.call_count, 1)
        daemon_absent = subprocess.CompletedProcess([], 1, "", f"Error response from daemon: No such container: {name}")
        with patch("verify_paired_physical_restore.subprocess.run", return_value=daemon_absent) as call:
            cleanup_container(command, {}, name)
            self.assertEqual(call.call_count, 1)
        with patch("verify_paired_physical_restore.subprocess.run", side_effect=[owned, removed]) as call:
            cleanup_container(command, {}, name)
            self.assertEqual(call.call_args.args[0][-3:], ["rm", "--force", container_id])
        with patch("verify_paired_physical_restore.subprocess.run", return_value=subprocess.CompletedProcess([], 0, f"other {container_id}", "")) as call:
            with self.assertRaisesRegex(RuntimeError, "exact fixture container identity"):
                cleanup_container(command, {}, name)
            self.assertEqual(call.call_count, 1)

    def test_execution_timeout_attempts_owned_cleanup_with_empty_config(self):
        calls = []
        docker = ["docker", "--host", "unix:///fixture/docker.sock"]

        def execute(command, **kwargs):
            config = Path(kwargs["env"]["DOCKER_CONFIG"])
            self.assertTrue(config.is_dir())
            self.assertEqual(list(config.iterdir()), [])
            calls.append((command, kwargs["timeout"], config))
            if command[3] == "run":
                raise subprocess.TimeoutExpired(command, kwargs["timeout"])
            name = command[-1]
            return subprocess.CompletedProcess(command, 1, "", f"Error: No such container: {name}")

        with patch("verify_paired_physical_restore.local_docker", return_value=(docker, {})), \
                patch("verify_paired_physical_restore.subprocess.run", side_effect=execute), \
                patch("builtins.print"):
            with self.assertRaises(subprocess.TimeoutExpired):
                main()
        self.assertEqual([call[1] for call in calls], [900, 15])
        self.assertEqual(calls[0][2], calls[1][2])
        self.assertFalse(calls[0][2].exists())


if __name__ == "__main__":
    unittest.main()
