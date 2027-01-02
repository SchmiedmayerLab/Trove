"""Verify a synthetic physical PostgreSQL pair offline, then reconcile a restored server database."""

# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import argparse
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import tempfile
import uuid

from verify_backup_restore import DATABASE_EVIDENCE, RestoreCheckpoint
from verify_process_restart import POSTGRES_IMAGE, require

CLUSTERS = ("application", "realm")
PHASES = ("base", "target", "current", "restored")
SCRIPT = Path(__file__).with_name("paired_physical_restore.sh")
RECONCILED_TABLES = {"audit_events", "authoring_jobs", "database_generation", "hosted_authoring_attempts",
                     "inference_connection_check_attempts"}

# Rows in the state that a running server leaves behind: three jobs in work, one applied job with its measured
# request, one open request and one open connection check. Replica mode skips the admission triggers, which
# require a live connection and its approvals.
SEED = """
BEGIN;
SET LOCAL session_replication_role = 'replica';
INSERT INTO groups (id, name, icon, created_at) VALUES (gen_random_uuid(), 'Fixture Team', 'heart', now());
INSERT INTO studies (id, draft_revision, locales, icon, details, participation_criterion, consent, visibility,
        enrollment_condition, collection_configuration, group_id, created_at)
    SELECT gen_random_uuid(), gen_random_uuid(), '{en}', 'heart', '{}', '{}', '{}', 'unlisted', 'none', '{}', id, now()
    FROM groups WHERE name = 'Fixture Team';
INSERT INTO authoring_jobs (id, study_id, owner_key, request_id, base_revision, format, source_digest, source_bytes,
        work_until, status, passages, candidate, applied_revision, attempt, lease_until)
    SELECT gen_random_uuid(), studies.id, repeat('a', 64), gen_random_uuid(), draft_revision, 'text', repeat('b', 64),
        'Synthetic source'::bytea, now() + interval '1 day', job.status,
        CASE WHEN job.status = 'extracted' THEN '{}'::bytea END, CASE WHEN applied THEN '{}'::bytea END,
        CASE WHEN applied THEN draft_revision END, CASE WHEN job.status = 'extracting' THEN gen_random_uuid() END,
        CASE WHEN job.status = 'extracting' THEN now() + interval '1 minute' END
    FROM studies, (VALUES ('queued', false), ('extracting', false), ('extracted', false), ('extracted', true)) job(status, applied);
INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output) VALUES ('restore-pool', 10000, 10000);
INSERT INTO hosted_authoring_attempts (audit_id, job_id, request_id, component_id, source_digest, passages_digest,
        questionnaire_digest, approval_id, credential_id, route_id, route_generation, allowance_id, reserved_at, reserved_input,
        reserved_output, settlement_digest, settled_at, outcome, measured_input, measured_output)
    SELECT gen_random_uuid(), id, gen_random_uuid(), gen_random_uuid(), repeat('b', 64), repeat('c', 64), repeat('d', 64),
        gen_random_uuid(), gen_random_uuid(), 'restored', 1, 'restore-pool', 1700000000, 1000, 100, repeat('e', 64),
        CASE WHEN applied THEN 1700000001 END, CASE WHEN applied THEN 'measured' END,
        CASE WHEN applied THEN 5 END, CASE WHEN applied THEN 3 END
    FROM (SELECT id, applied_revision IS NOT NULL AS applied FROM authoring_jobs WHERE status = 'extracted') job;
INSERT INTO inference_connection_check_attempts (audit_id, credential_id, route_id, route_generation, route_revision,
        evidence_sha256, upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
    VALUES (gen_random_uuid(), gen_random_uuid(), 'restored', 1, 'reviewed', repeat('a', 64), 'restore-pool', 1700000000,
        128, 8, repeat('e', 64));
INSERT INTO database_generation (id) VALUES (:'replaced');
INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action, scope_kind, target_id, target_version,
        outcome, correlation_id)
    VALUES (gen_random_uuid(), now(), 'urn:trove:system', 'replaced-reconciliation', 'restore.reconciled', 'platform',
        :'replaced', 'erased-jobs/0/settled-reservations/0', 'succeeded', gen_random_uuid());
COMMIT;
"""
# The operator session and the record digests that the recovery tool passes, with synthetic values.
OPERATOR = "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/operator"
RECORDS = f"close={'a' * 64},restore={'b' * 64}"
# The applied job, its measured request and the audit history of the replaced database.
KEPT = """
SELECT to_jsonb(job) FROM authoring_jobs job WHERE applied_revision IS NOT NULL
UNION ALL SELECT to_jsonb(attempt) FROM hosted_authoring_attempts attempt WHERE outcome = 'measured'
UNION ALL SELECT to_jsonb(event) FROM audit_events event WHERE actor_subject <> 'restore-reconciliation'
ORDER BY 1;
"""
# One transaction wrote every row, and `cmin` numbers its commands, so the generation has the highest number.
RECONCILED = """
WITH audits AS (SELECT xmin, cmin, * FROM audit_events WHERE actor_subject = 'restore-reconciliation'),
written AS (
    SELECT xmin, cmin FROM authoring_jobs WHERE status = 'cancelled'
        AND num_nonnulls(source_bytes, passages, candidate, attempt, lease_until) = 0
    UNION ALL SELECT xmin, cmin FROM hosted_authoring_attempts WHERE outcome = 'uncertain' AND settled_at IS NOT NULL
        AND reserved_input = 1000 AND num_nonnulls(measured_input, measured_output) = 0
    UNION ALL SELECT xmin, cmin FROM inference_connection_check_attempts WHERE result = 'uncertain' AND settled_at IS NOT NULL
        AND num_nonnulls(measured_input, measured_output) = 0
    UNION ALL SELECT xmin, cmin FROM audits WHERE action = 'authoring.job.cancelled'
    UNION ALL SELECT xmin, cmin FROM audits WHERE action = 'restore.reconciled' AND target_id = :'generation'
        AND initiator_issuer = 'urn:trove:aws' AND initiator_subject = :'operator'
        AND target_version = 'erased-jobs/3/settled-reservations/2/records/' || :'records')
SELECT (SELECT count(*) FROM audits WHERE action = 'authoring.job.cancelled'),
    (SELECT count(*) FROM audits), (SELECT count(*) FROM written),
    (SELECT count(*) = 1 AND bool_and(id = :'generation') FROM database_generation),
    (SELECT bool_and(written.xmin = stored.xmin AND written.cmin::text::bigint < stored.cmin::text::bigint)
        FROM written, database_generation stored);
"""


def fixture_script():
    script = SCRIPT.read_text()
    marker = "# DATABASE_EVIDENCE_SQL"
    require(script.count(marker) == 1, "Missing shared database observation")
    return script.replace(marker, DATABASE_EVIDENCE.read_text())


def container_command(docker, name, options=("--network", "none", "-i"), command=("-s",)):
    return [*docker, "run", "--rm", "--name", name, "--label", f"org.trove.fixture={name}", *options, "--pull", "never",
            "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=768m,mode=1777",
            "--user", "postgres", "--entrypoint", "/bin/sh", POSTGRES_IMAGE, *command]


def local_docker():
    env = dict(os.environ)
    host = env.get("DOCKER_HOST") if not env.get("DOCKER_CONTEXT") else None
    if host is None:
        context = subprocess.run(["docker", "context", "show"], env=env, capture_output=True, text=True,
                                 timeout=15, check=True).stdout.strip()
        host = subprocess.run(["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}", context],
                              env=env, capture_output=True, text=True, timeout=15, check=True).stdout.strip()
    require(host.startswith("unix:///"), "Physical recovery fixture requires a local Unix Docker socket")
    socket = Path(host.removeprefix("unix://"))
    require(socket.is_absolute() and stat.S_ISSOCK(socket.stat().st_mode), "Docker endpoint is not a local socket")
    for variable in ("DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH", "DOCKER_CONFIG"):
        env.pop(variable, None)
    return ["docker", "--host", f"unix://{socket}"], env


def cleanup_container(docker, env, name):
    inspected = subprocess.run([*docker, "container", "inspect", "--format",
                              '{{index .Config.Labels "org.trove.fixture"}} {{.Id}}', name],
                               env=env, capture_output=True, text=True, timeout=15)
    if inspected.returncode:
        require(inspected.stderr.strip() in (f"Error: No such object: {name}", f"Error: No such container: {name}",
                                             f"Error response from daemon: No such container: {name}"),
                "Could not confirm paired restore fixture container cleanup")
        return
    fields = inspected.stdout.split()
    require(len(fields) == 2 and fields[0] == name and re.fullmatch(r"[0-9a-f]{64}", fields[1]) is not None,
            "Refusing cleanup without exact fixture container identity")
    removed = subprocess.run([*docker, "container", "rm", "--force", fields[1]],
                             env=env, capture_output=True, text=True, timeout=30)
    require(removed.returncode == 0 or removed.stderr.strip() in (
                f"Error: No such container: {fields[1]}", f"Error response from daemon: No such container: {fields[1]}"),
            "Could not remove the exact paired restore fixture container")


def read_states(output: str) -> dict[str, dict[str, str]]:
    states = {phase: {} for phase in PHASES}
    for line in output.splitlines():
        if not line.startswith("STATE "):
            continue
        match = re.fullmatch(r"STATE (application|realm) (base|target|current|restored) ([0-9a-f]{64})", line)
        require(match is not None, "Malformed physical fixture state")
        cluster, phase, digest = match.groups()
        require(cluster not in states[phase], "Duplicate physical fixture state")
        states[phase][cluster] = digest
    for state in states.values():
        require(set(state) == set(CLUSTERS), "Incomplete physical recovery pair")
    return states


def verify_states(states: dict[str, dict[str, str]]) -> None:
    target = states["target"]
    require(states["restored"] == target, "Restored pair does not match the target")
    for cluster in CLUSTERS:
        require(states["base"][cluster] != target[cluster], f"{cluster} target did not advance beyond base")
        # The restored pair lacks this change, because it matches the target.
        require(states["current"][cluster] != target[cluster], f"{cluster} did not change after the target")


class ReconciledRestore:
    """Restores a seeded server database to the end of its archive and runs the operator's commands against it."""

    table_digests = RestoreCheckpoint.table_digests

    def __init__(self, docker, env, binary):
        self.docker, self.binary = docker, binary
        self.container = f"trove-reconcile-restore-{uuid.uuid4().hex}"
        self.name = "trove_restart_" + uuid.uuid4().hex[:12]
        self.env = {**env, "DATABASE_NAME": self.name, "DATABASE_PASSWORD": secrets.token_hex(32)}
        self.summary, self.database_identity = {}, None
        self.use_cluster("source")

    def use_cluster(self, cluster):
        self.socket = f"/tmp/trove-reconcile/{self.name}/{cluster}-sock"

    def run(self, command, *, data=None, env=None):
        completed = subprocess.run(command, input=data, text=True, stdout=subprocess.PIPE, env=env or self.env, cwd="/",
                                   timeout=180, check=False)
        if completed.returncode:
            print(completed.stdout, end="", flush=True)
        completed.check_returncode()
        return completed.stdout.strip()

    def physical(self, step):
        print(self.run([*self.docker, "exec", "-i", "--env", "DATABASE_NAME", "--env", "DATABASE_PASSWORD", self.container,
                        "/bin/sh", "-s", step], data=fixture_script()), flush=True)

    def sql(self, statement):
        return self.run([*self.docker, "exec", "-i", self.container, "psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1",
                         "-h", self.socket, "-U", "postgres", "-d", self.name], data=statement)

    def server(self, *arguments, generation=None):
        """Runs a server command with the login that owns the tables."""
        env = {"PATH": os.environ["PATH"], "APP_ENVIRONMENT": "development", "LOG_LEVEL": "warning",
               "DATABASE_HOST": "127.0.0.1", "DATABASE_PORT": self.port, "DATABASE_NAME": self.name,
               "DATABASE_USERNAME": "trove_operator", "DATABASE_PASSWORD": self.env["DATABASE_PASSWORD"]}
        if generation:
            env["TROVE_DATABASE_GENERATION"] = generation
        return self.run([str(self.binary), *arguments], env=env)

    def reconcile(self, generation, *, jobs, reservations):
        output = self.server("restore", "reconcile", "--operator", OPERATOR, "--records", RECORDS, generation=generation)
        require(output.splitlines()[-1:] == [f"Restore reconciled: database generation {generation}, {jobs} authoring jobs "
                                             f"erased, {reservations} inference reservations settled."],
                "Unexpected reconcile result")
        print(output, flush=True)

    def verify(self):
        self.run(container_command(self.docker, self.container, ("--detach", "--publish", "127.0.0.1::5432"), ("-c", "sleep 900")))
        endpoint = re.fullmatch(r"127\.0\.0\.1:([0-9]{1,5})", self.run([*self.docker, "port", self.container, "5432/tcp"]))
        require(endpoint is not None, "Expected one loopback port")
        self.port = endpoint[1]
        self.physical("init")
        self.system_id = self.sql("SELECT system_identifier FROM pg_control_system();")
        self.server("migrate", "--yes")
        self.physical("base")
        replaced, generation = str(uuid.uuid4()), str(uuid.uuid4())
        self.sql(f"\\set replaced {replaced}\n{SEED}")
        seeded, kept = self.table_digests(), self.sql(KEPT)
        require(len(kept.splitlines()) == 3, "Incomplete synthetic rows")

        self.physical("restore")
        self.use_cluster("clone")
        require(self.table_digests() == seeded, "Restored rows differ from the end of the archive")
        self.server("migrate", "--yes", generation=generation)
        require(self.table_digests() == seeded, "Migration changed the restored rows")

        self.reconcile(generation, jobs=3, reservations=2)
        reconciled = self.table_digests()
        require({table for table in seeded | reconciled if seeded.get(table) != reconciled.get(table)} == RECONCILED_TABLES,
                "Reconcile changed other tables")
        require(self.sql(KEPT) == kept, "Reconcile changed finished work")
        require(self.sql(f"\\set generation {generation}\n\\set operator {OPERATOR}\n\\set records {RECORDS}\n{RECONCILED}") == "3|4|9|t|t",
                "Reconcile did not settle the restored work before it recorded the generation")
        self.reconcile(generation, jobs=0, reservations=0)
        require(self.table_digests() == reconciled, "A repeated reconcile changed the database")
        self.require_index_evidence()

    def require_index_evidence(self):
        """Drops an index that no constraint owns. The schema comparison of every restore check must notice it."""
        self.sql("DROP INDEX database_generation_single_row;")
        try:
            self.table_digests()
        except RuntimeError as error:
            require(str(error) == "Database schema changed", "Unexpected observation without the index")
        else:
            raise RuntimeError("A dropped index went undetected")


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True, help="Native TroveServer build of this source")
    binary = parser.parse_args(arguments).binary.resolve(strict=True)
    docker, env = local_docker()
    name = f"trove-paired-restore-{uuid.uuid4().hex}"
    print(f"Pinned image: {POSTGRES_IMAGE}", flush=True)
    with tempfile.TemporaryDirectory(prefix="trove-paired-docker-") as config:
        env["DOCKER_CONFIG"] = config
        try:
            completed = subprocess.run(container_command(docker, name), input=fixture_script(), text=True,
                                       stdout=subprocess.PIPE, env=env, timeout=900, check=False)
            print(completed.stdout, end="", flush=True)
        finally:
            cleanup_container(docker, env, name)
        completed.check_returncode()
        verify_states(read_states(completed.stdout))
        print("PASS: paired named physical targets verified; changes after the target absent; no promotion.", flush=True)
        restore = ReconciledRestore(docker, env, binary)
        try:
            restore.verify()
        finally:
            cleanup_container(docker, env, restore.container)
    print("PASS: server database restored to the end of its archive and reconciled; a repeated reconcile changed nothing.")


if __name__ == "__main__":
    main()
