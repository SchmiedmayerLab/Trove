# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Opt in with TROVE_TEST_KEY_EVIDENCE_POSTGRES=1 and the pinned Compose image already local."""

import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

import test_recovery_key_evidence as fixture

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "validator"))
from verify_process_restart import POSTGRES_IMAGE as _IMAGE  # noqa: E402


evidence = fixture.evidence
_RUN = """
    dir=$(mktemp -d)
    initdb -D "$dir/data" --auth-local=peer --auth-host=scram-sha-256 --encoding=UTF8 --locale=C >/dev/null
    pg_ctl -D "$dir/data" -l "$dir/postgres.log" \
        -o "-k $dir -c unix_socket_permissions=0700 -c listen_addresses=''" -w -t 15 start >/dev/null
    trap 'pg_ctl -D "$dir/data" -m fast -w stop >/dev/null' EXIT
    psql -X -qAt -h "$dir" -U postgres -d postgres -v ON_ERROR_STOP=1
"""


def local_docker():
    env = dict(os.environ)
    host = env.get("DOCKER_HOST")
    context = env.get("DOCKER_CONTEXT")
    if host is not None and not host.startswith("unix:///"):
        raise RuntimeError("Key evidence fixture requires a local Unix Docker socket")
    if context or host is None:
        if not context:
            context = subprocess.run(["docker", "context", "show"], env=env, capture_output=True, text=True,
                                     timeout=15, check=True).stdout.strip()
        selected = subprocess.run(["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}", context],
                                  env=env, capture_output=True, text=True, timeout=15, check=True).stdout.strip()
        if host is not None and host != selected:
            raise RuntimeError("Conflicting Docker host and context")
        host = selected
    if not host.startswith("unix:///"):
        raise RuntimeError("Key evidence fixture requires a local Unix Docker socket")
    socket = Path(host.removeprefix("unix://"))
    if not stat.S_ISSOCK(socket.stat().st_mode):
        raise RuntimeError("Docker endpoint is not a local socket")
    for variable in ("DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "DOCKER_CONFIG"):
        env.pop(variable, None)
    return ["docker", "--host", host], env


def container_command(docker, name):
    return [*docker, "run", "--rm", "--init", "--name", name, "--label", f"org.trove.fixture={name}",
            "--pull=never", "--network=none", "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=256m,mode=1777",
            "--user", "postgres", "-i", "--entrypoint", "/bin/sh", _IMAGE,
            "-ec", 'exec timeout -s KILL 75 /bin/sh -ec "$1"', "key-evidence", _RUN]


def cleanup_container(docker, env, name):
    inspected = subprocess.run([*docker, "container", "inspect", "--format",
                                '{{index .Config.Labels "org.trove.fixture"}} {{.Id}}', name],
                               env=env, capture_output=True, text=True, timeout=15)
    if inspected.returncode:
        if inspected.stderr.strip() not in (f"Error: No such object: {name}", f"Error: No such container: {name}",
                                            f"Error response from daemon: No such container: {name}"):
            raise RuntimeError("Could not confirm recovery key fixture cleanup")
        return
    fields = inspected.stdout.split()
    if len(fields) != 2 or fields[0] != name or not re.fullmatch(r"[0-9a-f]{64}", fields[1]):
        raise RuntimeError("Refusing cleanup without exact fixture container identity")
    removed = subprocess.run([*docker, "container", "rm", "--force", "--volumes", fields[1]],
                             env=env, capture_output=True, text=True, timeout=15)
    if removed.returncode and removed.stderr.strip() not in (
            f"Error: No such container: {fields[1]}", f"Error response from daemon: No such container: {fields[1]}"):
        raise RuntimeError("Could not remove recovery key fixture")


def run_fixture(sql):
    docker, env = local_docker()
    name = f"trove-key-evidence-{uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="trove-key-docker-") as config:
        env["DOCKER_CONFIG"] = config
        try:
            return subprocess.run(container_command(docker, name), input=sql, env=env, text=True,
                                  capture_output=True, timeout=100, check=False)
        finally:
            cleanup_container(docker, env, name)


class PostgresFixtureCommandTests(unittest.TestCase):
    def test_pinned_isolated_container_and_private_socket(self):
        command = container_command(["docker", "--host", "unix:///fixture/docker.sock"], "fixture")
        self.assertIn(_IMAGE, command)
        compose = Path(__file__).resolve().parents[2] / "docker" / "docker-compose.yml"
        self.assertIn(_IMAGE, compose.read_text())
        self.assertIn("--pull=never", command)
        self.assertIn("--network=none", command)
        self.assertIn("--rm", command)
        self.assertIn("--init", command)
        self.assertIn("--read-only", command)
        self.assertIn("org.trove.fixture=fixture", command)
        self.assertIn("exec timeout -s KILL 75", command[-3])
        self.assertIn("listen_addresses=''", _RUN)
        self.assertIn("unix_socket_permissions=0700", _RUN)
        for argument in ("--privileged", "--volume", "--mount", "-v", "-p", "--publish"):
            self.assertNotIn(argument, command)

    def test_remote_endpoint_refused_and_local_endpoint_explicit(self):
        with patch.dict(os.environ, {"DOCKER_HOST": "ssh://remote.example", "DOCKER_CONTEXT": "local"}, clear=True), \
                patch.object(subprocess, "run") as run:
            with self.assertRaisesRegex(RuntimeError, "local Unix Docker socket"):
                local_docker()
            run.assert_not_called()
        with patch.dict(os.environ, {"DOCKER_CONTEXT": "remote"}, clear=True), \
                patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "tcp://remote.example", "")):
            with self.assertRaisesRegex(RuntimeError, "local Unix Docker socket"):
                local_docker()
        with patch.dict(os.environ, {"DOCKER_HOST": "unix:///fixture/docker.sock", "DOCKER_TLS_VERIFY": "1"}, clear=True), \
                patch.object(Path, "stat", return_value=os.stat_result((stat.S_IFSOCK,) + (0,) * 9)):
            docker, env = local_docker()
            self.assertEqual(docker, ["docker", "--host", "unix:///fixture/docker.sock"])
            self.assertNotIn("DOCKER_HOST", env)
            self.assertNotIn("DOCKER_TLS_VERIFY", env)

    def test_timeout_cleans_up_only_exact_owned_container(self):
        docker = ["docker", "--host", "unix:///fixture/docker.sock"]
        calls = []
        container_id = "f" * 64

        def execute(command, **kwargs):
            calls.append(command)
            if command[3] == "run":
                raise subprocess.TimeoutExpired(command, kwargs["timeout"])
            if command[4] == "inspect":
                return subprocess.CompletedProcess(command, 0, f"{command[-1]} {container_id}", "")
            return subprocess.CompletedProcess(command, 0, "", "")

        with patch(__name__ + ".local_docker", return_value=(docker, {})), patch.object(subprocess, "run", side_effect=execute):
            with self.assertRaises(subprocess.TimeoutExpired):
                run_fixture("synthetic fixture")
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[1][-1], calls[0][calls[0].index("--name") + 1])
        self.assertEqual(calls[2][-4:], ["rm", "--force", "--volumes", container_id])
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, f"foreign {container_id}", "")) as run:
            with self.assertRaisesRegex(RuntimeError, "exact fixture container identity"):
                cleanup_container(docker, {}, "fixture")
            self.assertEqual(run.call_count, 1)


@unittest.skipUnless(os.environ.get("TROVE_TEST_KEY_EVIDENCE_POSTGRES") == "1", "requires isolated PostgreSQL 18.7")
class PostgresKeyQueries(unittest.TestCase):
    def test_snapshot_projections(self):
        # Local constants only. Project counts and IDs so the receipt stays inside PostgreSQL.
        settings = ";\n".join(evidence._SETTINGS)
        sql = f"""
            SHOW server_version_num;
            CREATE TABLE recovery_environment(environment_id uuid, generation uuid);
            INSERT INTO recovery_environment VALUES ('{fixture.ENV}', '{fixture.GEN}');
            CREATE TABLE source_bindings(id uuid, participant_id uuid, key_id uuid, key_epoch text,
                                         identifier_root text, repository_kind text);
            INSERT INTO source_bindings VALUES ('{fixture.OLD}', '{fixture.GROUP}', '{fixture.NEW}',
                                                '1', 'https://example.org/source', 'healthkit');
            CREATE TABLE source_identity_keys AS
                SELECT id AS source_id, participant_id, key_id, key_epoch AS epoch, identifier_root,
                       identifier_root || '/repository' AS repository_system, repository_kind AS repository_value
                FROM source_bindings;
            CREATE TABLE source_identity_key_envelopes(source_id uuid, encryption_key_id text, version integer, sequence bigint);
            INSERT INTO source_identity_key_envelopes VALUES ('{fixture.OLD}', 'wrap-old', 1, 1);
            CREATE TABLE inference_connections(id uuid, group_id uuid, route_id text, label text);
            INSERT INTO inference_connections VALUES ('{fixture.TEAM}', '{fixture.GROUP}', 'fixture-route', 'Fixture');
            CREATE TABLE inference_route_registrations(route_id text, generation bigint, route_revision text, evidence_sha256 text);
            INSERT INTO inference_route_registrations VALUES ('fixture-route', 1, 'review-1', repeat('a', 64));
            CREATE TABLE inference_credential_commands(connection_id uuid, revision_id uuid, group_id uuid, key_id text, receipt text);
            INSERT INTO inference_credential_commands VALUES ('{fixture.TEAM}', '{fixture.OLD}', '{fixture.GROUP}',
                                                             'rotation.v2', $receipt${json.dumps(fixture.RECEIPT)}$receipt$);
            CREATE TABLE inference_credential_versions(id uuid, connection_id uuid, state text, secret_resource text,
                                                      aws_secret_arn text, aws_secret_version text, secret_version bigint);
            INSERT INTO inference_credential_versions VALUES ('{fixture.OLD}', '{fixture.TEAM}', 'retired',
                'aws-secrets-manager/us-west-2/{fixture.TEAM_NAME}', '{fixture.TEAM_OLD.ref.secret_id}', '{fixture.OLD}', NULL);
            CREATE TABLE integration_credentials(id uuid, owner_group_id uuid, adapter text, operation text,
                                                  target text, target_revision text);
            INSERT INTO integration_credentials VALUES ('{fixture.PLATFORM}', NULL, 'inference', 'questionnaire-authoring',
                                                        '{fixture.PLATFORM_TARGET}', '{fixture.PLATFORM_TARGET_REVISION}');
            CREATE TABLE integration_credential_versions(id uuid, credential_id uuid, state text, secret_resource text,
                                                        secret_arn text, secret_version text, key_id text);
            INSERT INTO integration_credential_versions VALUES ('{fixture.ROTATION}', '{fixture.PLATFORM}', 'active',
                'aws-secrets-manager/us-west-2/{fixture.PLATFORM_NAME}', '{fixture.PLATFORM_NEW.ref.secret_id}',
                '{fixture.ROTATION}', 'rotation.v2');
            BEGIN;
            {settings};
            {evidence._SCOPE};
            SELECT key_id FROM ({evidence._SOURCES} LIMIT 10) s;
            SELECT key_id FROM ({evidence._COMMANDS} LIMIT 10) c WHERE metadata IS NOT NULL;
            SELECT count(*) FROM ({evidence._CREDENTIALS} LIMIT 10) v;
            SELECT target, target_revision, route_generation FROM ({evidence._CREDENTIALS} LIMIT 10) v
                WHERE target IS NOT NULL;
            ROLLBACK;
            UPDATE source_identity_keys SET repository_value = 'sensorkit';
            BEGIN;
            {settings};
            SELECT count(*) FROM ({evidence._SOURCES} LIMIT 10) s WHERE key_id IS NULL;
            ROLLBACK;
        """
        result = run_fixture(sql)
        self.assertEqual(result.returncode, 0, "Isolated PostgreSQL query fixture failed")
        self.assertEqual(result.stdout.splitlines(), [
            "180007", f"{fixture.ENV}|{fixture.GEN}|repeatable read|on", "wrap-old", "rotation.v2", "2",
            f"{fixture.PLATFORM_TARGET}|{fixture.PLATFORM_TARGET_REVISION}|1", "1",
        ])
