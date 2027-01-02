"""Offline unit checks for the paired physical fixture's evidence and fence."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import os
from pathlib import Path
import re
import stat
import subprocess
import unittest
from unittest.mock import patch

from verify_paired_physical_restore import (
    CLUSTERS, KEPT, RECONCILED, RECONCILED_TABLES, SEED, ReconciledRestore, cleanup_container, container_command,
    local_docker, main, read_states, verify_states,
)
from verify_process_restart import POSTGRES_IMAGE


SERVER = Path(__file__).resolve().parents[2] / "TroveServer/Sources/TroveServer"


def arguments(text):
    """Splits the text after an opening parenthesis at its top-level commas, up to the closing parenthesis."""
    depth, items = 0, [""]
    for character in text:
        depth += {"(": 1, ")": -1}.get(character, 0)
        if depth < 0:
            break
        if character == "," and depth == 0:
            items.append("")
        else:
            items[-1] += character
    return [item.strip() for item in items]


def declared_columns(table):
    """Returns the columns that the migrations declare for a table, each with whether an insert must name it."""
    timestamps = (SERVER / "Core/Extensions/SchemaBuilder+Timestamps.swift").read_text()
    source = "\n".join(path.read_text() for path in sorted((SERVER / "Migrations").rglob("*.swift")))
    columns = {}
    for chain, action in re.findall(rf'schema\("{table}"\)(.*?)\.(create|update|delete)\(\)', source, re.DOTALL):
        if action == "delete":
            continue
        chain = chain.replace(".id()", '.field("id", .uuid, .required)').replace(".timestamps()", timestamps)
        for field in re.finditer(r"\bfield\(", chain):
            name, *options = arguments(chain[field.end():])
            columns[name.strip('"')] = ".required" in options
    definitions = [item for created in re.finditer(rf"CREATE TABLE {table} \(", source) for item in arguments(source[created.end():])]
    definitions += re.findall(rf"ALTER TABLE {table} ADD COLUMN (.*)", source)
    for definition in definitions:
        if name := re.match(r"[a-z_0-9]+\b", definition):
            columns[name[0]] = re.search(r"(?<!IS )NOT NULL|PRIMARY KEY", definition) is not None and "DEFAULT" not in definition
    return columns


def fixture_output():
    digests = {"application": {"base": "a", "target": "b", "current": "c", "restored": "b"},
               "realm": {"base": "d", "target": "e", "current": "f", "restored": "e"}}
    return "\n".join(f"STATE {cluster} {phase} {digit * 64}"
                     for cluster in CLUSTERS for phase, digit in digests[cluster].items())


class PairedPhysicalRestoreTests(unittest.TestCase):
    def test_complete_evidence_passes(self):
        verify_states(read_states(fixture_output()))

    def test_incomplete_duplicate_or_malformed_evidence_fails(self):
        lines = fixture_output().splitlines()
        for output in ("\n".join(lines[:-1]), "\n".join(lines + lines[:1]),
                       fixture_output().replace("STATE realm", "STATE unknown"),
                       fixture_output().replace("a" * 64, "bad")):
            with self.subTest(output=output), self.assertRaises(RuntimeError):
                read_states(output)

    def test_unchanged_target_or_later_state_and_wrong_replay_fail(self):
        for cluster in CLUSTERS:
            for phase in ("base", "current", "restored"):
                with self.subTest(cluster=cluster, phase=phase), self.assertRaises(RuntimeError):
                    states = read_states(fixture_output())
                    states[phase][cluster] = ("0" * 64 if phase == "restored" else states["target"][cluster])
                    verify_states(states)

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
                main(["--binary", __file__])
        self.assertEqual([call[1] for call in calls], [900, 15])
        self.assertEqual(calls[0][2], calls[1][2])
        self.assertFalse(calls[0][2].exists())


class SeedTests(unittest.TestCase):
    def test_every_insert_names_the_columns_that_the_migrations_require(self):
        inserts = re.findall(r"INSERT INTO (\w+) \(([^)]*)\)", SEED)
        self.assertEqual(len(inserts), SEED.count("INSERT INTO"), "An insert does not name its columns")
        for table, names in inserts:
            with self.subTest(table=table):
                declared, named = declared_columns(table), set(re.split(r",\s*", names))
                self.assertTrue(declared, "No migration declares this table")
                self.assertEqual(named - declared.keys(), set(), "Unknown columns")
                self.assertEqual({name for name, required in declared.items() if required} - named, set(), "Missing columns")


class ReconciledRestoreTests(unittest.TestCase):
    """Runs the fixture's order against recorded answers. The changes name the observation that they replace."""

    def rehearse(self, *, digests=None, kept=("a\nb\nc", "a\nb\nc"), state="3|4|9|t|t", outcomes=("3|2", "0|0"), port="127.0.0.1:49153",
                 noticed="Database schema changed"):
        fixture = ReconciledRestore(["docker"], {}, Path("/fixture/TroveServer"))
        steps, commands = [], []
        seeded = {table: "seeded" for table in RECONCILED_TABLES | {"studies"}}
        reconciled = seeded | {table: "reconciled" for table in RECONCILED_TABLES}
        observed = iter([(digests or {}).get(index, value)
                         for index, value in enumerate((seeded, seeded, seeded, reconciled, reconciled))])
        kept, outcomes = iter(kept), iter(outcomes)

        def observe():
            if "drop" in steps and noticed:
                raise RuntimeError(noticed)
            return next(observed, reconciled)

        def run(command, *, data=None, env=None):
            commands.append((command, env))
            if command[0] == "/fixture/TroveServer":
                steps.append(command[1])
                if command[1] == "restore":
                    jobs, reservations = next(outcomes).split("|")
                    return (f"Restore reconciled: database generation {env['TROVE_DATABASE_GENERATION']}, {jobs} authoring jobs "
                            f"erased, {reservations} inference reservations settled.")
            elif command[1] == "port":
                return port
            elif command[-2] == "-s":
                steps.append(command[-1])
            elif data == KEPT:
                return next(kept)
            elif data and RECONCILED in data:
                steps.append("state")
                return state
            elif data and "DROP INDEX database_generation_single_row" in data:
                steps.append("drop")
            elif data and "INSERT INTO authoring_jobs" in data:
                steps.append("seed")
            return ""

        with patch.object(fixture, "run", side_effect=run), patch("builtins.print"), \
                patch.object(fixture, "table_digests", side_effect=observe):
            fixture.verify()
        return fixture, steps, commands

    def test_the_seeded_database_is_restored_migrated_and_reconciled_twice(self):
        fixture, steps, commands = self.rehearse()
        self.assertEqual(steps, ["init", "migrate", "base", "seed", "restore", "migrate", "restore", "state", "restore", "drop"])
        self.assertTrue(fixture.socket.endswith("/clone-sock"))
        environments = [env for command, env in commands if command[0] == "/fixture/TroveServer"]
        self.assertEqual({env["DATABASE_USERNAME"] for env in environments}, {"trove_operator"})
        generations = [env.get("TROVE_DATABASE_GENERATION") for env in environments]
        self.assertIsNone(generations[0])
        self.assertEqual(len(set(generations[1:])), 1)
        self.assertRegex(generations[1], r"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
        password = fixture.env["DATABASE_PASSWORD"]
        self.assertFalse(any(password in argument for command, _ in commands for argument in command))

    def test_the_database_listens_only_on_the_local_host(self):
        _, _, commands = self.rehearse()
        command = commands[0][0]
        self.assertEqual(command[command.index("--publish") + 1], "127.0.0.1::5432")
        self.assertEqual(command[command.index("--pull") + 1], "never")
        self.assertIn("--read-only", command)
        for argument in ("--privileged", "--volume", "--mount", "-v", "-p"):
            self.assertNotIn(argument, command)
        with self.assertRaisesRegex(RuntimeError, "one loopback port"):
            self.rehearse(port="0.0.0.0:49153")

    def test_every_deviation_fails(self):
        seeded = {table: "seeded" for table in RECONCILED_TABLES | {"studies"}}
        for message, changes in {
            "Incomplete synthetic rows": {"kept": ("a\nb", "a\nb")},
            "end of the archive": {"digests": {1: seeded | {"studies": "older"}}},
            "Migration changed": {"digests": {2: seeded | {"studies": "changed"}}},
            "Unexpected reconcile result": {"outcomes": ("2|2", "0|0")},
            "changed other tables": {"digests": {3: {table: "reconciled" for table in seeded}}},
            "changed finished work": {"kept": ("a\nb\nc", "a\nb\nd")},
            "before it recorded the generation": {"state": "3|4|9|t|f"},
            "repeated reconcile changed": {"digests": {4: seeded}},
            "dropped index went undetected": {"noticed": None},
            "Unexpected observation": {"noticed": "Incomplete or misdirected database observation"},
        }.items():
            with self.subTest(message=message), self.assertRaisesRegex(RuntimeError, message):
                self.rehearse(**changes)
        with self.assertRaisesRegex(RuntimeError, "Unexpected reconcile result"):
            self.rehearse(outcomes=("3|2", "3|2"))


if __name__ == "__main__":
    unittest.main()
