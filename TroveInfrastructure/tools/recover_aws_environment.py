# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Restore, reconcile and repair the databases of a bounded AWS environment.

AWS.md describes the procedures. Every restore moves both databases into a new
archive generation, which the infrastructure stage records first. The server
serves only a database that holds the configured generation, and only
`TroveServer restore reconcile` writes it, so a restored database stays closed
until this tool has finished:

    close            Hold automated sync, stop the server and the artifact cleanup,
                     and configure the new generation. With --repeat, repeat a recovery
                     whose end an earlier generation refused.
    restore          Create the lost databases from the end of their archives and
                     start base backups of both databases in the new generation.
    sign-in-reset    After a restore of keycloak-db, end every session and token and
                     delete and disable the recorded accounts again.
    reconcile        Settle the work that the database holds as open and record the
                     generation. Also the last step of a first setup and of a reset.
                     Its audit event names the operator and the records of the procedure.
    verify           Check the generation, the sessions, the archives, the backups and that
                     each recovery reached the end of its archive, and
                     write the data authority record that an activation requires. Before
                     the first activation it checks that both databases are empty.
    open             Start the server and release automated sync.

side-restore creates a separate cluster at a chosen time for a selective
repair and never changes the serving databases.

Every step can be repeated after an interruption. The records directory is
private to one archive generation. Before a database is deleted, a recovery
is repeated, or one is accepted that left later WAL in its archive, the tool
prints the exact target and requires its confirmation token. It deletes no
archive and no backup. Run it with the provisioning role from aws/account:

    ./kubectl-operator.sh KUBECONFIG python3 ../../tools/recover_aws_environment.py \\
      --environment dev --records RECORDS close --cluster trove-db
"""

import argparse
import copy
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

try:
    import yaml
except ImportError:
    yaml = None

sys.path.insert(0, str(Path(__file__).resolve().parent))
import archive_generation  # noqa: E402
import reset_aws_database as reset  # noqa: E402
import set_aws_revision  # noqa: E402

NAMESPACE = "trove"
SERVER = "trove-server"
CLEANUP = "trove-artifact-cleanup"
DATABASE_OPERATOR = "trove-database-operator"
KEYCLOAK = "keycloak"
CONFIG = "trove-server-config"
VARIABLE = "TROVE_DATABASE_GENERATION"
DATABASES = archive_generation.DATABASES
SIDE = "trove-db-side"
REALMS = ("trove", "trove-researchers")
MAX_ACCOUNTS = 100_000
SKIP_EMPTY_ARCHIVE_CHECK = "cnpg.io/skipEmptyWalArchiveCheck"
# PostgreSQL's end-of-recovery message in the log of the recovery Job.
RECOVERED = re.compile(r"last completed transaction was at log time ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:.]+ ?[A-Za-z0-9:+-]*)")
# The timeline and the history file of the restored database; the file lists every ancestor and where it was left.
RECOVERY_END_QUERY = """SELECT json_build_object('timeline', timeline_id, 'segment_size', bytes_per_wal_segment, 'history',
  pg_read_file('pg_wal/' || lpad(upper(to_hex(timeline_id)), 8, '0') || '.history'))
  FROM pg_control_checkpoint(), pg_control_init()"""
# The one audit event that `restore reconcile` writes for a generation: who ran it, and its counts and operator records.
AUDIT_QUERY = """SELECT json_agg(json_build_object('operator', initiator_subject, 'result', target_version))
  FROM audit_events WHERE action = 'restore.reconciled' AND target_id = '{}'"""
AUDITED = re.compile(r"erased-jobs/([0-9]+)/settled-reservations/([0-9]+)/records/([a-z=0-9,-]+)")
HISTORY_ENTRY = re.compile(r"([1-9][0-9]*)\t([0-9A-F]{1,8})/([0-9A-F]{1,8})\t(.+)")
# PostgreSQL's reason in the history file for a recovery that replayed everything it found.
NO_TARGET = "no recovery target specified"
# The names of the WAL archive below wals/: TIMELINE.history, or a segment, a partial segment or a backup label in the
# directory of its first 16 digits.
ARCHIVED = re.compile(r"(?:(?P<history>[0-9A-F]{8})\.history|"
                      r"(?P<directory>(?P<timeline>[0-9A-F]{8})(?P<log>[0-9A-F]{8}))/(?P=directory)(?P<segment>[0-9A-F]{8})"
                      r"(?P<incomplete>\.partial|\.[0-9A-F]{8}\.backup)?)(?:\.(?:gz|bz2|xz|snappy|zst|lz4))?")
# Signs in to the master realm inside the Keycloak pod with the administrator
# credentials of its own environment, so they never leave the pod. The pod
# listens only on HTTPS with the certificate of the public hostname, so this
# process alone resolves that name to the pod itself and verifies the
# certificate as usual. The token and the hosts file are removed on exit. A
# failed sign-in reports kcadm's reason without the line that names the user.
# The arguments follow the script.
KCADM = """set -eu
umask 077
files="$(mktemp -d)"
trap 'rm -rf "$files"' EXIT
host="${KC_HOSTNAME#https://}"
host="${host%%[:/]*}"
printf '127.0.0.1 %s\\n' "$host" >"$files/hosts"
export KC_OPTS="-Djdk.net.hosts.file=$files/hosts"
kc() { /opt/keycloak/bin/kcadm.sh "$@" --config "$files/config"; }
if ! reason="$(KC_CLI_PASSWORD="$KC_BOOTSTRAP_ADMIN_PASSWORD" kc config credentials --server "https://$host:8443/auth" \\
  --realm master --user "$KC_BOOTSTRAP_ADMIN_USERNAME" 2>&1)"; then
  printf 'The sign-in to Keycloak at https://%s:8443/auth failed: %s\\n' "$host" "$(printf '%s\\n' "$reason" | grep -v '^Logging into ')" >&2
  exit 1
fi
"""


class Refusal(RuntimeError):
    pass


def require(condition, message: str) -> None:
    if not condition:
        raise Refusal(message)


kubectl = set_aws_revision.kubectl


def get(*arguments: str) -> dict | None:
    return reset.get(*arguments, "--namespace", NAMESPACE)


def items(kind: str, selector: str) -> list[dict]:
    return (get(kind, "--selector", selector) or {}).get("items", [])


def cluster(name: str) -> dict | None:
    return get(f"clusters.postgresql.cnpg.io/{name}")


def now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Records:
    """The operator's private directory of one archive generation."""

    def __init__(self, path: Path, environment: str, generation: str | None, operator: str | None = None):
        metadata = path.lstat()
        require(stat.S_ISDIR(metadata.st_mode) and metadata.st_uid == os.getuid() and not metadata.st_mode & 0o077,
                "The records directory must be a private directory owned by the operator.")
        self.path, self.operator = path, operator
        self.identity = {"environment": environment, "archive_generation": generation}

    def read(self, step: str) -> dict | None:
        path = self.path / f"{step}.json"
        if not path.exists() and not path.is_symlink():
            return None
        require(path.is_file() and not path.is_symlink(), f"The record {path.name} is not a regular file.")
        try:
            value = json.loads(path.read_bytes())
        except (OSError, ValueError):
            raise Refusal(f"The record {path.name} cannot be read as JSON.") from None
        require(isinstance(value, dict) and all(value.get(key) == item for key, item in self.identity.items()),
                f"The record {path.name} belongs to another environment or archive generation.")
        return value

    def write(self, step: str, **values) -> dict:
        record = {**values, **self.identity, "operator": self.operator, "recorded_at": now()}
        self.replace(step, record)
        return record

    def replace(self, step: str, record: dict) -> Path:
        return self.save(step, (json.dumps(record, indent=2, sort_keys=True) + "\n").encode())

    def retain(self, name: str, content: bytes) -> str:
        """Keep the record under its digest, because a repeated step replaces the original."""
        digest = hashlib.sha256(content).hexdigest()
        self.save(f"audited-{name}-{digest}", content)
        return digest

    def save(self, step: str, content: bytes) -> Path:
        """Replace the file atomically and durably with mode 0600."""
        descriptor, temporary = tempfile.mkstemp(dir=self.path, prefix=f".{step}.")
        try:
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(content)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, self.path / f"{step}.json")
        except BaseException:
            Path(temporary).unlink(missing_ok=True)
            raise
        directory = os.open(self.path, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
        return self.path / f"{step}.json"


class Context:
    """The verified cluster and the generation that the infrastructure applied."""

    def __init__(self, environment: str, records: Path, step: str):
        self.account, _, operator = reset.require_cluster(environment)
        self.outputs, _ = reset.applied_state(self.account, environment)
        require(self.outputs.get("runtime_enabled") is True and self.outputs.get("runtime_access_fenced") is False,
                "The tool requires the enabled runtime with open access.")
        self.generation = self.outputs.get("archive_generation")
        try:
            archive_generation.require_applied(self.generation, self.outputs)
            require(self.generation is not None or step == "verify", "The environment has disposable recovery and no archives.")
        except ValueError as error:
            raise Refusal(str(error)) from None
        self.names = archive_generation.names(self.generation)
        self.records = Records(records, environment, self.generation, operator)

    def empty(self, prefix: str) -> bool:
        return reset.empty_prefix(self.outputs["backup_bucket"], self.account, prefix)


# The closed state

def configured_generation() -> str | None:
    return (get("configmap", CONFIG) or {}).get("data", {}).get(VARIABLE)


def stored_generation() -> str | None:
    """The generation that the Trove database holds."""
    live = cluster("trove-db")
    require(live is not None, "The Trove database does not exist.")
    return query(live, "SELECT id FROM database_generation").strip() or None


def query(live: dict, statement: str) -> str:
    try:
        return kubectl(*archive_generation.query_arguments(live, DATABASES[live["metadata"]["name"]], statement))
    except ValueError as error:
        raise Refusal(str(error)) from None


def pods(*applications: str) -> list[dict]:
    """The pods of the applications that run or terminate; a finished Job keeps its pods without any process."""
    return [pod for name in applications for pod in items("pods", f"app={name}")
            if pod.get("status", {}).get("phase") not in ("Succeeded", "Failed")]


def wait_for_no_pods(*applications: str, wait_seconds: float = 600) -> None:
    deadline = time.monotonic() + wait_seconds
    while pods(*applications):
        require(time.monotonic() < deadline, f"Pods of {' or '.join(applications)} are still present.")
        time.sleep(5)


def scale(name: str, replicas: int) -> None:
    kubectl("scale", "deployment", name, "--namespace", NAMESPACE, f"--replicas={replicas}")


def replicas(name: str) -> int:
    deployment = get("deployment", name)
    require(deployment is not None, f"The Deployment {name} does not exist.")
    return deployment["spec"].get("replicas", 1)


def held() -> bool:
    return ((reset.automated("root-aws") or {}).get("enabled") is False and
            all(reset.paused(name) for name in reset.APPLICATIONS))


def internal() -> bool:
    """The site runs its consumers without public access and without the server."""
    return "../components/consumers-internal" in root_patch("infrastructure")["spec"]["source"]["kustomize"]["components"]


def root_patch(name: str) -> dict:
    """The site values that the root Application renders into the child Application."""
    for patch in reset.application("root-aws")["spec"]["source"].get("kustomize", {}).get("patches") or []:
        if patch.get("target") == {"kind": "Application", "name": name}:
            return yaml.safe_load(patch["patch"])
    raise Refusal(f"The root Application has no site patch for {name}.")


def running_state() -> dict:
    """What release restores: the root's sync policy and the number of server pods, none without public access."""
    policy = {key: value for key, value in (reset.automated("root-aws") or reset.ROOT_AUTOMATED).items() if key != "enabled"}
    return {"root_policy": policy, "replicas": 0 if internal() else max(replicas(SERVER), 1)}


def stop() -> None:
    """Hold automated sync, also through a cluster stage, and stop every process that writes the Trove database."""
    reset.stop_automated_sync()
    set_aws_revision.Kubectl().patch({"spec": {"syncPolicy": {"automated": {"enabled": False}}}})
    scale(SERVER, 0)
    suspend_cleanup(True)
    wait_for_no_pods(SERVER, CLEANUP)


def suspend_cleanup(suspend: bool) -> None:
    kubectl("patch", "cronjob", CLEANUP, "--namespace", NAMESPACE, "--type", "merge",
            "--patch", json.dumps({"spec": {"suspend": suspend}}))


def release(before: dict, wait_seconds: float = 300) -> None:
    """Start the server and the artifact cleanup, then automated sync. Without public access only the sync starts."""
    if before["replicas"]:
        scale(SERVER, before["replicas"])
        suspend_cleanup(False)
    set_aws_revision.Kubectl().patch({"spec": {"syncPolicy": {"automated": {**before["root_policy"], "enabled": True}}}})
    children = [name for name in reset.APPLICATIONS if name != "root-aws"]
    deadline = time.monotonic() + wait_seconds
    while any(reset.paused(name) for name in children):
        require(time.monotonic() < deadline, "The root did not restore the automated sync of its children; repeat the step.")
        time.sleep(5)
    for name in children:
        application = reset.application(name)
        # Automated sync does not repeat an operation that the hold ended for the same revision.
        if (application.get("status", {}).get("operationState") or {}).get("phase") in ("Failed", "Error"):
            kubectl("patch", "application", name, "--namespace", "argocd", "--type", "merge",
                    f"--field-manager={set_aws_revision.FIELD_MANAGER}",
                    "--patch", json.dumps(set_aws_revision.restart(application)))
    kubectl("rollout", "status", f"deployment/{SERVER}", "--namespace", NAMESPACE, "--timeout=600s")


def require_closed(context: Context) -> dict:
    record = context.records.read("close")
    require(record is not None and record["phase"] == "closed", "Run close first.")
    require(context.records.read("open") is None, "This restore is complete. Another restore needs another new generation.")
    require(held() and not pods(SERVER, CLEANUP) and configured_generation() == context.generation,
            "The environment is not closed any more. Run close again.")
    return record


def previous_records(context: Context, path: Path) -> tuple[Records, dict, dict]:
    """The records of an earlier generation, with the archive names of that generation and its close record."""
    try:
        generation = json.loads((path / "close.json").read_bytes())["archive_generation"]
        names = archive_generation.names(generation)
    except (OSError, ValueError, KeyError, TypeError):
        raise Refusal(f"{path} holds no close record of an archive generation.") from None
    require(generation not in (None, context.generation), f"{path} does not belong to an earlier generation.")
    records = Records(path, context.records.identity["environment"], generation)
    return records, names, records.read("close")


def require_base_backup(context: Context, server: str) -> None:
    """The archive holds a completed base backup. Barman writes backup.info for a failed one as well."""
    # The directories are named after the start of the backup.
    for key in sorted(backup_keys(context, f"databases/{server}/base/"), reverse=True):
        if not key.endswith("/backup.info"):
            continue
        try:
            # The CLI appends the response metadata after the content.
            content = reset.aws("s3api", "get-object", "--bucket", context.outputs["backup_bucket"], "--key", key,
                                "--expected-bucket-owner", context.account, "/dev/stdout")
        except (RuntimeError, ValueError) as error:
            raise Refusal(f"Whether {server} has a completed base backup is unknown, because {key} cannot be read: {error}") from None
        if "status=DONE" in content.splitlines():
            return
    raise Refusal(f"The archive {server} has no completed base backup.")


def has_history(context: Context, name: str, archive: str) -> bool:
    """The archive of a generation holds a timeline history, which a restore leaves and a new database does not have."""
    return archive != name and any(found and found["history"] for found in archived_names(context, archive).values())


def repeated(context: Context, clusters: dict, selected: list[str], arguments) -> dict:
    """Confirm that the recoveries of a refused generation are repeated from their original archives.

    The refused databases already wrote the archives of their generation, so
    those can be neither the source nor the target of the repeat. A database
    that was lost since then is added from its archive of the same source
    generation.
    """
    records, names, closed = previous_records(context, arguments.repeat)
    record = records.read("restore")
    require(closed["phase"] == "closed" and record is not None and
            all(record["databases"].get(name, {}).get("phase") == "restored" for name in closed["databases"]),
            "The earlier generation has no completed recovery of its databases. Repeat its restore instead.")
    require(records.read("open") is None, "The earlier generation was opened. A lost database needs a new restore, not a repeat.")
    require(set(closed["databases"]) <= set(selected),
            f"The repeat covers every database of the earlier generation: {', '.join(closed['databases'])}.")
    require(not closed["rebuilt"], "A rebuilt runtime created these databases. Rebuild it again under a new "
            "generation. Close it for that without --previous-records and confirm the printed token.")
    entries, reset_record = {name: record["databases"][name] for name in closed["databases"]}, records.read("sign-in-reset")
    targets = []
    for name in DATABASES:
        require(context.empty(f"databases/{context.names[name]}"),
                f"The new archive of {name} is not empty. Record another new generation and close again.")
    for name, entry in entries.items():
        live = clusters[name]
        require(live["metadata"]["uid"] == entry["uid"], f"Another {name} replaced the one that the earlier generation restored. "
                f"It cannot be recovered again in place. {reset.REBUILD}")
        require(archive_server(live) == names[name] and origin(live) == entry["source"],
                f"The live {name} is not the database that the earlier generation restored.")
        require_base_backup(context, entry["source"])
        targets.append({"database": name, "action": "repeat", "uid": entry["uid"], "archive_kept_but_not_used": names[name], "source": entry["source"]})
        # An interrupted reset starts Keycloak without leaving a record.
        if name == "keycloak-db" and (reset_record or pods(KEYCLOAK)):
            since = reset_record["recorded_at"] if reset_record else "an interrupted sign-in-reset"
            targets[-1]["discarded"] = f"Every change of accounts, sessions and credentials since {since}"
    sources = {name: entry["source"] for name, entry in entries.items()}
    # The site values name one source generation for both databases.
    (repeated_name, original), *_ = sources.items()
    for name in [name for name in selected if name not in entries]:
        archive, source = archive_server(clusters[name]), name + original.removeprefix(repeated_name)
        require(archive in (archive_server(closed["clusters"][name]), names[name]),
                f"The added {name} does not write an archive that the earlier generation knows.")
        require_base_backup(context, source)
        sources[name] = source
        targets.append({"database": name, "action": "add", "uid": clusters[name]["metadata"]["uid"], "source": source} | (
            {} if archive == source else {"discarded": f"Every change since {name} stopped writing {source}; it now writes {archive}"}))
    signed_in = records.read("sign-in-record") if "keycloak-db" in entries else None
    require("keycloak-db" not in entries or signed_in is not None or arguments.without_sign_in_record,
            "The earlier generation has no sign-in record. Pass --without-sign-in-record; accounts that were deleted or "
            "disabled after the restored time then return.")
    confirm(targets, arguments.confirm, "The restore will replace these databases with another recovery from the source:",
            "Nothing was changed.")
    if signed_in is not None:
        # The account list of the refused database would hide what its recovery lost.
        context.records.write("sign-in-record", **{key: signed_in[key] for key in ("system_identifier", "clock", "realms")})
    return {"before": closed["before"], "sources": sources,
            "repeats": {"generation": records.identity["archive_generation"], "uids": {name: entry["uid"] for name, entry in entries.items()},
                        "archives": {name: names[name] for name in entries}}}


def require_earlier_recoveries(context: Context, clusters: dict, rebuilt: bool, arguments) -> set[str]:
    """A database that was restored finished that recovery before its own archive becomes a source or stays in use.

    A Cluster that was created again without its recovery source still has the archive of the restored one. A rebuilt
    runtime already used an archive as its source, and only the history there shows whether that database was restored.
    Returns the databases whose missing proof the operator accepted.
    """
    used = {name: origin(live) if rebuilt else archive_server(live) for name, live in clusters.items()}
    recovered = {name: archive for name, archive in used.items() if
                 origin(clusters[name]) not in (None, archive) or has_history(context, name, archive)}
    if not recovered:
        return set()
    again = ("rebuild the runtime again under another new generation from the generation of the original archives"
             if rebuilt else "repeat it with close --repeat. To rebuild the runtime instead, close it without --previous-records "
             "and confirm the printed token")
    if arguments.previous_records is None:
        confirm([{"database": name, "archive": archive} | ({} if rebuilt else {"source": origin(clusters[name])})
                 for name, archive in recovered.items()],
                arguments.confirm, "These databases, or earlier ones with their archives, were restored. Without the records of "
                "the generation of these archives, nothing proves that the recovery reached the end of its source:",
                f"Nothing was changed. Pass --previous-records with those records. When the recovery was refused, {again}. "
                "Otherwise accept the missing proof only when the records are lost.")
        return set(recovered)
    records, names, _ = previous_records(context, arguments.previous_records)
    record, end = records.read("restore"), records.read("recovery-end")
    require(all(archive == names[name] for name, archive in recovered.items()),
            f"The records in {arguments.previous_records} belong to another generation than {', '.join(recovered.values())}.")
    require(record is not None and record["complete"] and end is not None and end["passed"],
            "The earlier restore did not complete, or its last check failed. "
            + ("" if rebuilt else "Run its verify again after a temporary failure. ") + f"When the recovery was refused, {again}.")
    return set()


def close(context: Context, arguments) -> None:
    require(context.records.read("open") is None, "This restore is complete. Another restore needs another new generation.")
    record = context.records.read("close")
    if record is None:
        selected = list(DATABASES) if arguments.cluster == "both" else [arguments.cluster]
        clusters = {name: cluster(name) for name in DATABASES}
        require(all(clusters.values()), "A database Cluster does not exist. Argo CD creates it when automated sync is on.")
        # A rebuilt runtime creates the databases from the archives before this tool runs. One of them alone would leave
        # the other one empty, or its accounts and sessions unhandled.
        rebuilt = any(restored(clusters[name], name, context) for name in DATABASES)
        require(not rebuilt or arguments.cluster == "both" and all(restored(clusters[name], name, context) for name in DATABASES),
                "A rebuilt runtime restores both databases. Create both from their archives and run close --cluster both.")
        require(rebuilt or configured_generation() != context.generation,
                "The environment already serves this generation. Record a new one with the infrastructure stage first.")
        for name in DATABASES:
            # An empty replacement of a lost database cannot archive into the archive that its predecessor left.
            require(rebuilt or name in selected or archives(clusters[name]), f"The database {name} does not archive its WAL. "
                    "When it was lost and created again, close both databases; otherwise repair its archiving first.")
        if arguments.repeat is not None:
            require(not rebuilt, "A rebuilt runtime already recovers under this generation.")
            repeat = repeated(context, clusters, selected, arguments)
        else:
            repeat = {}
            unproven = require_earlier_recoveries(context, clusters, rebuilt, arguments)
            # An archive without proof may belong to a runtime that is only closed for its removal. restore checks it again.
            for name in [name for name in selected if not rebuilt and name not in unproven]:
                require_base_backup(context, archive_server(clusters[name]))
        record = context.records.write("close", phase="closing", databases=selected, rebuilt=rebuilt, sign_in_record=None,
                                       clusters={name: specification(live) for name, live in clusters.items()},
                                       uids={name: live["metadata"]["uid"] for name, live in clusters.items()},
                                       **{"before": running_state() | {"keycloak_replicas": max(replicas(KEYCLOAK), 1)}, **repeat})
    require(arguments.repeat is None or record.get("repeats", {}).get("generation") ==
            previous_records(context, arguments.repeat)[0].identity["archive_generation"],
            "The recorded close does not repeat that generation. Another choice needs another new generation.")
    require(arguments.cluster == "both" and record["databases"] == list(DATABASES) or record["databases"] == [arguments.cluster],
            "The recorded close names other databases. Another choice needs another new generation.")
    stop()
    if "keycloak-db" in record["databases"] and context.records.read("restore") is None:
        try:
            if "keycloak-db" not in record.get("repeats", {}).get("uids", {}):
                sign_in_record(context)
        except RuntimeError as error:
            require(context.records.read("sign-in-record") is not None or arguments.without_sign_in_record,
                    f"Could not record the accounts: {error} Run close again when Keycloak answers, or pass "
                    "--without-sign-in-record; accounts that were deleted or disabled after the restored time then return.")
        scale(KEYCLOAK, 0)
        wait_for_no_pods(KEYCLOAK)
    kubectl("patch", "configmap", CONFIG, "--namespace", NAMESPACE, "--type", "merge",
            "--patch", json.dumps({"data": {VARIABLE: context.generation}}))
    require(configured_generation() == context.generation, "The server configuration did not keep the new generation.")
    context.records.write("close", **record | {
        "phase": "closed", "sign_in_record": context.records.read("sign-in-record") is not None})
    print(f"Closed. The server serves only generation {context.generation}, which no database holds.")


# Clusters

def specification(live: dict) -> dict:
    """The Cluster as a document that creates it again."""
    metadata = live["metadata"]
    annotations = {key: value for key, value in (metadata.get("annotations") or {}).items()
                   if key != "kubectl.kubernetes.io/last-applied-configuration"}
    return {"apiVersion": live["apiVersion"], "kind": "Cluster",
            "metadata": {"name": metadata["name"], "namespace": NAMESPACE, "labels": metadata.get("labels") or {},
                         "annotations": annotations}, "spec": copy.deepcopy(live["spec"])}


def archiver(document: dict) -> dict:
    plugins = document["spec"].get("plugins") or []
    require(len(plugins) == 1 and plugins[0].get("name") == reset.BACKUP_PLUGIN,
            f"The database {document['metadata']['name']} must have exactly the archive plugin.")
    return plugins[0]


def archive_server(document: dict) -> str:
    return (archiver(document).get("parameters") or {}).get("serverName") or document["metadata"]["name"]


def origin(document: dict) -> str | None:
    """The archive that the Cluster was created from."""
    spec = document["spec"]
    source = (spec.get("bootstrap", {}).get("recovery") or {}).get("source")
    return next((external["plugin"]["parameters"]["serverName"] for external in spec.get("externalClusters") or []
                 if external["name"] == source), None)


def restored(document: dict | None, name: str, context: Context) -> bool:
    """The Cluster was created from another archive and writes the archive of the new generation."""
    return (document is not None and archive_server(document) == context.names[name] and
            origin(document) not in (None, context.names[name]))


def archives(live: dict) -> bool:
    try:
        archive_generation.require_archiving(live, query(live, archive_generation.ARCHIVING_QUERY))
    except ValueError:
        return False
    return True


def recovery_cluster(document: dict, source: str, *, name: str | None = None, target: str | None = None) -> dict:
    """The Cluster as the recovery components render it: created from the source archive up to its end, or to a time."""
    result = copy.deepcopy(document)
    bootstrap = result["spec"].get("bootstrap") or {}
    initial = bootstrap.get("initdb") or bootstrap.get("recovery") or {}
    require(all(initial.get(key) for key in ("database", "owner", "secret")),
            "The database has no bootstrap with its database, owner and secret.")
    recovery = {"source": "origin", **{key: initial[key] for key in ("database", "owner", "secret")}}
    if target is not None:
        recovery["recoveryTarget"] = {"targetTime": target}
    result["spec"]["bootstrap"] = {"recovery": recovery}
    result["spec"]["externalClusters"] = [{"name": "origin", "plugin": {"name": reset.BACKUP_PLUGIN, "parameters": {
        "barmanObjectName": reset.OBJECT_STORE, "serverName": source}}}]
    if name is not None:
        result["metadata"] = {"name": name, "namespace": NAMESPACE}
    return result


def removal_target(name: str, live: dict | None) -> dict:
    """The Cluster and its claims by UID, and the volumes of every incarnation."""
    claims = {claim["metadata"]["name"]: claim["metadata"]["uid"]
              for claim in items("persistentvolumeclaims", f"cnpg.io/cluster={name}")}
    volumes = {}
    for volume in (reset.get("persistentvolumes") or {}).get("items", []):
        spec = volume.get("spec", {})
        claim = spec.get("claimRef") or {}
        if claim.get("namespace") == NAMESPACE and re.fullmatch(rf"{name}-[0-9]+(-wal)?", claim.get("name", "")):
            volumes[volume["metadata"]["name"]] = {
                "claim": claim["name"], "claim_uid": claim.get("uid"), "ebs_volume": (spec.get("csi") or {}).get("volumeHandle"),
                "reclaim_policy": spec.get("persistentVolumeReclaimPolicy")}
    return {"cluster": name, "uid": (live or {}).get("metadata", {}).get("uid"), "claims": claims, "volumes": volumes}


def confirm(targets: list[dict], token: str | None, effect: str, refusal: str = "Nothing was deleted.") -> None:
    """Print the exact targets and require the token that names them."""
    text = json.dumps(targets, indent=2, sort_keys=True)
    expected = hashlib.sha256(text.encode()).hexdigest()[:16]
    print(f"{effect}\n{text}")
    require(token == expected, f"{refusal} After review, repeat the step with --confirm {expected}.")


def remove_cluster(target: dict, wait_seconds: float = 600) -> None:
    """Delete the confirmed Cluster and claims by UID; a database that took their name is never deleted."""
    name, deadline = target["cluster"], time.monotonic() + wait_seconds
    while True:
        live = cluster(name)
        present = target["uid"] is not None and (live or {}).get("metadata", {}).get("uid") == target["uid"]
        claims = [claim["metadata"]["name"] for claim in items("persistentvolumeclaims", f"cnpg.io/cluster={name}")
                  if claim["metadata"]["uid"] in target["claims"].values()]
        if not present and not claims:
            return
        require(time.monotonic() < deadline, f"The previous {name} or its claims are still present.")
        if present:
            kubectl("delete", f"clusters.postgresql.cnpg.io/{name}", "--namespace", NAMESPACE, "--ignore-not-found",
                    "--wait=true", "--timeout=300s")
        for claim in sorted(claims):
            kubectl("delete", "persistentvolumeclaim", claim, "--namespace", NAMESPACE, "--ignore-not-found",
                    "--wait=true", "--timeout=300s")
        time.sleep(1)


def condition(document: dict, name: str) -> bool:
    return any(item.get("type") == name and item.get("status") == "True"
               for item in document.get("status", {}).get("conditions", []))


def recovery_jobs(live: dict) -> list[dict]:
    """The recovery Jobs of this Cluster; CloudNativePG deletes them once they complete."""
    selector = f"cnpg.io/cluster={live['metadata']['name']},cnpg.io/jobRole=full-recovery"
    return [job for job in items("jobs.batch", selector)
            if any(owner.get("uid") == live["metadata"]["uid"] for owner in job["metadata"].get("ownerReferences", []))]


def recovered_time(job: str, wait_seconds: float) -> str | None:
    """Follow the recovery Job's log for the time of the last transaction that the archive held."""
    try:
        result = subprocess.run(["kubectl", "logs", "--namespace", NAMESPACE, f"job/{job}", "--all-containers", "--follow"],
                                capture_output=True, text=True, timeout=max(wait_seconds, 1))
        found = RECOVERED.findall(result.stdout)
    except subprocess.TimeoutExpired as error:
        found = RECOVERED.findall((error.stdout or b"").decode(errors="replace"))
    return found[-1].strip() if found else None


def wait_until_recovered(name: str, wait_seconds: float, retry: str) -> tuple[dict, str | None]:
    """The ready Cluster and the time that it was recovered to, when its log showed one."""
    deadline, recovered_to = time.monotonic() + wait_seconds, None
    while True:
        live = cluster(name)
        require(live is not None, f"The database {name} disappeared during its recovery.")
        for job in recovery_jobs(live):
            require(not condition(job, "Failed"), f"The recovery of {name} failed ({job['metadata']['name']}). {retry}")
            recovered_to = recovered_time(job["metadata"]["name"], deadline - time.monotonic()) or recovered_to
        if condition(live, "Ready"):
            return live, recovered_to
        require(time.monotonic() < deadline, f"The restored {name} did not become ready in time; repeat the step to resume.")
        time.sleep(5)


def backup_keys(context: Context, prefix: str) -> list[str]:
    return json.loads(reset.aws("s3api", "list-objects-v2", "--bucket", context.outputs["backup_bucket"], "--prefix", prefix,
                                "--expected-bucket-owner", context.account, "--query", "Contents[].Key") or "null") or []


def archived_names(context: Context, server: str) -> dict[str, re.Match | None]:
    """The objects of the WAL archive by key, with the parts of every name that is known."""
    prefix = f"databases/{server}/wals/"
    return {key: ARCHIVED.fullmatch(key.removeprefix(prefix)) for key in backup_keys(context, prefix)}


def archived_wal(context: Context, server: str, segment_size: int) -> tuple[set[int], dict[tuple[int, int], str]]:
    """The timelines with a history file and the complete segments, by timeline and number, that the archive lists."""
    histories, segments, per_log = set(), {}, 2**32 // segment_size
    for key, found in archived_names(context, server).items():
        require(found and (found["history"] or int(found["segment"], 16) < per_log),
                f"The archive holds an object with an unknown name: {key}")
        if found["history"]:
            histories.add(int(found["history"], 16))
        elif not found["incomplete"]:
            segments[int(found["timeline"], 16), int(found["log"], 16) * per_log + int(found["segment"], 16)] = key
    return histories, segments


def recovery_end(context: Context, name: str, source: str, last_transaction: str | None) -> dict:
    """Where the recovery left the source archive, and the complete segments there that it should have replayed.

    PostgreSQL takes a failed restore_command as the end of the archive, so a
    missing segment or a failed download ends a recovery early without an
    error. Partial segments, and what an older timeline holds beyond its
    switch, are never replayed and do not count.
    """
    try:
        answer = json.loads(query(cluster(name), RECOVERY_END_QUERY))
    except (RuntimeError, ValueError) as error:
        raise Refusal(f"The timeline history of {name} cannot be read: {error}") from None
    size, entries = answer["segment_size"], [HISTORY_ENTRY.fullmatch(line) for line in answer["history"].splitlines() if line.strip()]
    timelines = [int(entry[1]) if entry else 0 for entry in entries] + [answer["timeline"]]
    require(entries and all(entries) and timelines == sorted(set(timelines)), f"The timeline history of {name} has an unknown form.")
    ends = {int(entry[1]): (int(entry[2], 16) << 32) + int(entry[3], 16) for entry in entries}
    histories, segments = archived_wal(context, source, size)
    newest = max(histories | {timeline for timeline, _ in segments}, default=None)
    # Without the newest timeline, recovery gives the same number to its own one, and a later failover adds the entry.
    own = min(archived_wal(context, context.names[name], size)[0], default=None)
    require(newest in ends and (own is None or own > newest),
            f"The recovery of {name} did not follow timeline {newest}, the newest one of the archive {source}.")
    entry = entries[timelines.index(newest)]
    require(entry[4] == NO_TARGET, f"The recovery of {name} stopped at a target ({entry[4]}), which this tool never sets.")
    first = -(-ends[newest] // size)
    later = sorted(key for (timeline, number), key in segments.items() if number >= first and
                   (timeline == newest or number * size < ends.get(timeline, 0)))
    return {"timeline": newest, "lsn": f"{entry[2]}/{entry[3]}", "last_transaction": last_transaction,
            "archive_end": "accepted" if later else "verified", "later_files": {
                "count": len(later), "first": later[0], "last": later[-1],
                "sha256": hashlib.sha256("\n".join(later).encode()).hexdigest()} if later else None}


def require_recovery_end(context: Context, entries: dict, token: str | None) -> dict[str, dict]:
    """The recovery ended with the archive, or the operator accepts the printed position before its later files.

    The record recovery-end shows a later close whether the last check passed.
    """
    require(all("last_transaction" in entry for entry in entries.values()), "The restore record has the form of an earlier "
            "version of this tool. Repeat the recovery under another new generation with close --repeat.")
    context.records.write("recovery-end", passed=False)
    ends = {name: recovery_end(context, name, entry["source"], entry["last_transaction"]) for name, entry in entries.items()}
    skipped = [{"database": name, "archive": entries[name]["source"], **{key: end[key] for key in ("timeline", "lsn", "later_files")}}
               for name, end in ends.items() if end["later_files"]]
    if skipped:
        confirm(skipped, token, "The recovery ended before these files of its archive, and the database lacks their changes:",
                "The end of the recovery was not accepted.")
    for name, end in ends.items():
        meaning = (f"an accepted position before {end['later_files']['count']} later files of its archive" if end["later_files"]
                   else "the end of its archive")
        print(f"{name} was recovered to {end['lsn']} on timeline {end['timeline']}, {meaning}. "
              f"Its last transaction: {end['last_transaction'] or 'not observed'}.")
    context.records.write("recovery-end", passed=True, recovered_to=ends)
    return ends


def restore(context: Context, arguments) -> None:
    """Create the closed databases from the end of their archives and move the other one to the new archive name."""
    closed = require_closed(context)
    selected = closed["databases"]
    record = context.records.read("restore")
    entries = record["databases"] if record else {}
    live = {name: cluster(name) for name in DATABASES}
    sources = closed.get("sources") or {name: (origin if archive_server(closed["clusters"][name]) == context.names[name] else archive_server)(
        closed["clusters"][name]) for name in selected}
    require(all(source not in (None, context.names[name]) for name, source in sources.items()),
            "The lost database already archived under the new generation. Record another new one and close again.")
    require("keycloak-db" not in selected or entries.get("keycloak-db", {}).get("phase") == "restored" or not pods(KEYCLOAK),
            "Keycloak runs before its database is restored. Run close again.")
    for name in DATABASES:
        moved = live[name] is not None and archive_server(live[name]) == context.names[name]
        require(moved or name in entries or context.empty(f"databases/{context.names[name]}"),
                f"The new archive of {name} is not empty. Record another new generation and close again.")
        require(name in selected or live[name] is not None and live[name]["metadata"]["uid"] == closed["uids"][name],
                f"The database {name} is lost as well. Record another new generation and close both databases.")
    for name in selected:
        require_base_backup(context, sources[name])

    pending, targets = [], []
    for name in selected:
        entry = entries.get(name, {})
        if entry.get("phase") == "restored":
            require(live[name] is not None and live[name]["metadata"]["uid"] == entry["uid"],
                    f"Another {name} replaced the restored one. It cannot be recovered again in place. {reset.REBUILD}")
            continue
        pending.append(name)
        if restored(live[name], name, context) and origin(live[name]) == sources[name] and not any(
                condition(job, "Failed") for job in recovery_jobs(live[name])):
            continue
        target = removal_target(name, live[name])
        # A confirmed deletion that was interrupted continues without another confirmation.
        if entry.get("phase") == "removing" and target["uid"] in (None, entry["removed"][-1]["uid"]):
            continue
        if target["uid"] is not None or target["claims"]:
            retained = {volume["claim_uid"] for volume in target["volumes"].values() if volume["reclaim_policy"] == "Retain"}
            bound = {volume["claim_uid"] for volume in target["volumes"].values()}
            require(not set(target["claims"].values()) & bound - retained, f"A volume of {name} is not retained.")
            targets.append(target)
    if targets:
        confirm(targets, arguments.confirm, "The restore deletes these Clusters and claims and keeps their volumes and archives:")
    for target in targets:
        entry = entries.setdefault(target["cluster"], {"removed": []})
        entry.update(phase="removing", source=sources[target["cluster"]])
        entry["removed"].append(target)
    context.records.write("restore", databases=entries, complete=False)

    for name in pending:
        entry = entries.setdefault(name, {"removed": [], "source": sources[name]})
        if entry.get("phase") == "removing":
            remove_cluster(entry["removed"][-1])
        if cluster(name) is None:
            require_closed(context)
            document = recovery_cluster(closed["clusters"][name], sources[name])
            archiver(document).setdefault("parameters", {})["serverName"] = context.names[name]
            reset.kubectl_input(document, "create", "-f", "-")
        require(restored(cluster(name), name, context), f"An unexpected {name} exists in place of the restored one.")
        entry["phase"] = "creating"
        context.records.write("restore", databases=entries, complete=False)
        ready, recovered_to = wait_until_recovered(
            name, arguments.wait_seconds, "Repeat the step; it prints the failed attempt for confirmation and starts again.")
        entry.update(phase="restored", uid=ready["metadata"]["uid"], last_transaction=recovered_to)
        context.records.write("restore", databases=entries, complete=False)
    require_recovery_end(context, entries, arguments.confirm)
    if context.records.read("reconcile") is None:
        require(stored_generation() != context.generation,
                "The Trove database already holds the new generation, so reconcile would settle nothing. "
                "Record another new generation and close again.")
    for name in DATABASES:
        if name not in selected and archive_server(cluster(name)) != context.names[name]:
            kubectl("patch", f"clusters.postgresql.cnpg.io/{name}", "--namespace", NAMESPACE, "--type", "json", "--patch",
                    json.dumps([{"op": "add", "path": "/spec/plugins/0/parameters/serverName", "value": context.names[name]}]))
    reset.start_generation(context.generation, arguments.wait_seconds)
    context.records.write("restore", databases=entries, complete=True)


def require_restored(context: Context) -> dict:
    record = context.records.read("restore")
    require(record is not None and record["complete"], "Run restore until it completes first.")
    return record


# Keycloak after a restore of its database

def keycloak(command: str, *arguments: str) -> str:
    """Run kcadm commands as the master realm administrator inside the Keycloak pod."""
    return kubectl("exec", "--namespace", NAMESPACE, f"deployment/{KEYCLOAK}", "-c", KEYCLOAK, "--",
                   "sh", "-c", KCADM + command, "sh", *arguments)


def keycloak_clock() -> int:
    """The time by which Keycloak dates its accounts and tokens."""
    clock = kubectl("exec", "--namespace", NAMESPACE, f"deployment/{KEYCLOAK}", "-c", KEYCLOAK, "--", "date", "+%s").strip()
    require(re.fullmatch(r"[0-9]{10}", clock), "Could not read the Keycloak clock.")
    return int(clock)


def accounts(realm: str) -> dict[str, dict]:
    """Every account of the realm, whether it is enabled and when it was created."""
    users = json.loads(keycloak(f'kc get users -r "$1" --fields id,enabled,createdTimestamp --offset 0 --limit {MAX_ACCOUNTS}', realm))
    require(isinstance(users, list) and len(users) < MAX_ACCOUNTS and
            all(isinstance(user, dict) and type(user.get("enabled")) is bool and
                re.fullmatch(archive_generation.GENERATION_PATTERN, str(user.get("id"))) for user in users),
            f"Could not list the accounts of the realm {realm}.")
    return {user["id"]: user for user in users}


def sessions(realm: str) -> int:
    return sum(int(item.get("active", 0)) for item in json.loads(keycloak('kc get client-session-stats -r "$1"', realm)))


def sign_in_record(context: Context) -> None:
    """Record the accounts of both realms and whether each is enabled, right before close stops Keycloak."""
    live = cluster("keycloak-db")
    require(live is not None, "The Keycloak database does not exist.")
    require(context.records.read("restore") is None and archive_server(live) != context.names["keycloak-db"],
            "Keycloak may already run on the restored database.")
    system, earlier = database_identity("keycloak-db")["system_identifier"], context.records.read("sign-in-record")
    # Argo CD creates a lost database again empty, and Keycloak then answers without the accounts.
    require(earlier is None or earlier["system_identifier"] == system,
            "The Keycloak database is not the one that the earlier sign-in record describes; the record stays.")
    clock = keycloak_clock()
    realms = {realm: {account: user["enabled"] for account, user in accounts(realm).items()} for realm in REALMS}
    context.records.write("sign-in-record", system_identifier=system, clock=clock, realms=realms)
    print("Recorded " + ", ".join(f"{len(found)} accounts of {realm}" for realm, found in realms.items()) + ".")


def sign_in_reset(context: Context, arguments) -> None:
    """End every session and token, and delete and disable the accounts again that the restored database brought back.

    Access tokens issued before the cutoff stay valid until they expire, so
    open waits for the longest accessTokenLifespan of the realms.
    """
    closed = require_closed(context)
    require("keycloak-db" in require_restored(context)["databases"], "The Keycloak database was not restored.")
    recorded, previous = context.records.read("sign-in-record"), context.records.read("sign-in-reset")
    require(recorded is not None or not closed["sign_in_record"], "The sign-in record is missing from the records directory.")
    # A restore keeps the system identifier. A record of an empty replacement would delete every restored account.
    if recorded is not None and recorded["system_identifier"] != database_identity("keycloak-db")["system_identifier"]:
        require(arguments.without_sign_in_record, "The sign-in record describes another database than the restored one, for "
                "example the empty one that replaced it. Pass --without-sign-in-record to handle no account.")
        recorded = None
    scale(KEYCLOAK, closed["before"]["keycloak_replicas"])
    kubectl("rollout", "status", f"deployment/{KEYCLOAK}", "--namespace", NAMESPACE, "--timeout=600s")
    # Keycloak's own clock decides whether a token was issued before the cutoff.
    clock = keycloak_clock()
    results = previous["realms"] if previous else {}
    for realm in REALMS:
        # Accounts that appear after the first reset are new, so a repeated reset only ends the sessions.
        if previous is None and recorded is not None:
            before, after = recorded["realms"][realm], accounts(realm)
            unknown = set(after) - set(before)
            # An account without a known creation before the record may have registered between the record and the stop.
            deleted = sorted(account for account in unknown if type(after[account].get("createdTimestamp")) is int and
                             after[account]["createdTimestamp"] < recorded["clock"] * 1000)
            disabled = sorted(account for account, enabled in before.items() if not enabled)
            for account in deleted:
                keycloak('kc delete "users/$2" -r "$1"', realm, account)
            for account in disabled:
                if after.get(account, {}).get("enabled"):
                    keycloak('kc update "users/$2" -r "$1" -s enabled=false', realm, account)
            remaining = accounts(realm)
            require(not set(deleted) & set(remaining) and
                    not any(remaining.get(account, {}).get("enabled") for account in disabled),
                    f"A deleted or disabled account of the realm {realm} is still active.")
            results[realm] = {"deleted_again": deleted, "kept_as_newer": sorted(unknown - set(deleted)),
                              "disabled_again": [item for item in disabled if after.get(item, {}).get("enabled")],
                              "disabled_but_missing": [item for item in disabled if item not in after]}
        keycloak('kc update "realms/$1" -s "notBefore=$2"', realm, str(clock))
        keycloak('kc create logout-all -r "$1" -b "{}" >/dev/null', realm)
        keycloak('kc create push-revocation -r "$1" -b "{}" >/dev/null', realm)
    lifespan = 0
    for realm in REALMS:
        settings = json.loads(keycloak('kc get "realms/$1" --fields notBefore,accessTokenLifespan', realm))
        require(settings["notBefore"] >= clock, f"The realm {realm} still accepts earlier tokens.")
        require(sessions(realm) == 0, f"The realm {realm} still has sessions; repeat the step.")
        lifespan = max(lifespan, settings["accessTokenLifespan"])
    context.records.write("sign-in-reset", with_record=recorded is not None, cutoff=clock, lifespan=lifespan, realms=results)
    print(f"Ended every session and token of both realms issued before {clock}.")
    missing = [account for result in results.values() for account in result["disabled_but_missing"]]
    kept = sum(len(result["kept_as_newer"]) for result in results.values())
    if kept:
        print(f"Kept {kept} accounts that no record names and that were not created before it. The step's record lists them.")
    if recorded is None:
        print("Without a sign-in record, no deleted or disabled account was handled. Review the accounts by hand.")
    if missing:
        print(f"The restored realms lack {len(missing)} disabled accounts. A sign-in through the identity provider creates such "
              "an account enabled; the record lists them.")


# The generation

def run_job(template: dict, name: str) -> str:
    """Create a Job from a pod template, wait until it finished and return its log."""
    created = json.loads(reset.kubectl_input({
        "apiVersion": "batch/v1", "kind": "Job", "metadata": {"generateName": f"{name}-", "namespace": NAMESPACE},
        "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 900, "ttlSecondsAfterFinished": 86400, "template": template}},
        "create", "-f", "-", "--output", "json"))["metadata"]["name"]
    deadline = time.monotonic() + 960
    while True:
        job = get("job", created) or {}
        if condition(job, "Complete") or condition(job, "Failed"):
            break
        require(time.monotonic() < deadline, f"The Job {created} did not finish.")
        time.sleep(5)
    log = kubectl("logs", "--namespace", NAMESPACE, f"job/{created}", "--all-containers")
    require(condition(job, "Complete"), f"The Job {created} failed:\n{log[-2000:]}")
    return log


def operator_job() -> dict:
    """The last synced database operator Job. It may have failed: while sync is held, reconcile runs it again itself."""
    job = get("job", DATABASE_OPERATOR)
    require(job is not None and (condition(job, "Complete") or condition(job, "Failed")),
            f"The Job {DATABASE_OPERATOR} has not finished.")
    return job


def operator_template() -> dict:
    """The pod template of the last synced database operator Job."""
    template = copy.deepcopy(operator_job()["spec"]["template"])
    labels = template.get("metadata", {}).get("labels", {})
    # The annotations keep the role's credentials from the containers that do not use them.
    template["metadata"] = {"labels": {key: value for key, value in labels.items() if key == "app"},
                            "annotations": template.get("metadata", {}).get("annotations") or {}}
    return template


def reconcile_template(operator: str, records: str) -> dict:
    """The operator Job's schema container, whose login owns the tables, with the reconcile command."""
    template = operator_template()
    spec = template["spec"]
    containers = [container for container in spec.pop("initContainers", []) if container["name"] == "initialize-schema"]
    require(len(containers) == 1, "The database operator Job has no schema container.")
    containers[0].update(name="reconcile", command=[
        "./TroveServer", "restore", "reconcile", "--operator", operator, "--records", records])
    template["metadata"]["annotations"]["eks.amazonaws.com/skip-containers"] = "reconcile"
    containers[0]["env"].append({"name": VARIABLE, "valueFrom": {"configMapKeyRef": {"name": CONFIG, "key": VARIABLE}}})
    spec["containers"] = containers
    return template


def wait_for_no_sessions(wait_seconds: float = 300) -> None:
    """PostgreSQL can keep a session for a moment after its pod is gone, and reconcile refuses while one exists."""
    deadline = time.monotonic() + wait_seconds
    while query(cluster("trove-db"), "SELECT count(*) FROM pg_stat_activity WHERE datname = 'trove' AND "
                "backend_type = 'client backend' AND usename <> 'postgres'").strip() != "0":
        require(time.monotonic() < deadline, "Another login still has a session on the Trove database.")
        time.sleep(5)


def procedure_records(context: Context, closed: dict | None, reset_record: Path | None) -> dict[str, Path]:
    """The records that describe what led to this reconcile: of the restore, of the reset, or of the empty first setup."""
    if closed is not None:
        require(reset_record is None, "A restore has no reset record.")
        steps = [step for step in ("close", "restore", "sign-in-record", "sign-in-reset") if context.records.read(step) is not None]
    elif reset_record is not None:
        reset_uids(context, reset_record)
        return {"reset": reset_record}
    else:
        proof = context.records.read("data-authority")
        require(proof is not None and proof["mode"] == "fresh-empty", "After a reset, pass its inventory record as --reset-record. "
                "In a first setup, use the records directory in which verify proved that the databases are empty.")
        steps = ["data-authority"]
    return {step: context.records.path / f"{step}.json" for step in steps}


def audited(context: Context) -> tuple[str, re.Match]:
    """The operator and the result in the generation's audit event. A repeated run finds the event of the first one."""
    events = json.loads(query(cluster("trove-db"), AUDIT_QUERY.format(context.generation)).strip() or "null") or []
    result = AUDITED.fullmatch(events[0]["result"] or "") if len(events) == 1 else None
    require(result and events[0]["operator"], "The database has no audit event of this reconcile with its operator and records.")
    return events[0]["operator"], result


def reconcile(context: Context, arguments) -> None:
    """Run `TroveServer restore reconcile` while no server and no cleanup has a session on the database."""
    closed, record, databases = context.records.read("close"), context.records.read("reconcile"), {}
    if closed is not None:
        require_closed(context)
        databases = require_restored(context)["databases"]
        require("keycloak-db" not in databases or context.records.read("sign-in-reset") is not None,
                "Run sign-in-reset before reconcile.")
    else:
        # A first setup or a reset: the database is new, and the server waits for its generation.
        require(configured_generation() == context.generation, "Apply the cluster stage with this archive generation first.")
        require(stored_generation() in (None, context.generation),
                "The database holds another generation. Only a restore reconciles it; run close first.")
        if record is None:
            require(not held(), "Automated sync is held without a record of this generation.")
            # Argo CD creates a lost database again empty. It cannot archive into the archive of its predecessor.
            live = cluster("trove-db")
            require(archive_server(live) == context.names["trove-db"] and archives(live) and not restored(live, "trove-db", context),
                    "The database is not a new one that archives under this generation. A lost or restored database needs close and restore.")
            # Sync is not held yet, so a sync runs the corrected Job. After a failed one the server may not even exist.
            require(condition(operator_job(), "Complete"), f"The Job {DATABASE_OPERATOR} has failed. Correct the cause and start a "
                    "sync of apps, for example with argocd app sync apps, because Argo CD does not repeat a failed sync of the same "
                    "source. Repeat reconcile when the Job has completed.")
    unsettled = record is None or record["phase"] == "stopped"
    paths = procedure_records(context, closed, arguments.reset_record) if unsettled else {}
    if closed is None and unsettled:
        if record is None:
            record = context.records.write("reconcile", phase="stopped", before=running_state())
        stop()
    if unsettled:
        require(not pods(SERVER, CLEANUP), "The server or the artifact cleanup still runs.")
        # A restored database needs the grants and secrets of this deployment. The held sync does not repeat a failed Job, for
        # example of a restore of only the Keycloak database, whose Trove database may lack its schema.
        if "trove-db" in databases or not condition(operator_job(), "Complete"):
            require(held(), "Automated sync is not held, so Argo CD could run the database operator Job at the same time. "
                    "Repeat reconcile.")
            run_job(operator_template(), DATABASE_OPERATOR + "-restore")
        wait_for_no_sessions()
        digests = {name: context.records.retain(name, path.read_bytes()) for name, path in paths.items()}
        records = ",".join(f"{name}={digest}" for name, digest in sorted(digests.items()))
        run_job(reconcile_template(context.records.operator, records), "trove-restore-reconcile")
        require(stored_generation() == context.generation, "The database does not hold the configured generation.")
        operator, result = audited(context)
        before = record["before"] if record else None
        print(f"Restore reconciled: database generation {context.generation}, {result[1]} authoring jobs erased, {result[2]} "
              f"inference reservations settled. The audit event names {operator} and the records {result[3]}.")
        record = context.records.write("reconcile", phase="reconciled", released=False, before=before, erased_jobs=int(result[1]),
                                       settled_reservations=int(result[2]), audit={"operator": operator, "records": result[3]})
    require(stored_generation() == context.generation, "The database lost its reconciled generation.")
    if closed is None and not record["released"]:
        release(record["before"])
        context.records.write("reconcile", **record | {"released": True})


# Verification and opening

def rendered_cluster_values(name: str) -> tuple[bool, list]:
    """Whether the root's site patch includes the database's recovery component, and the archive names it sets."""
    kustomize = root_patch("infrastructure")["spec"]["source"]["kustomize"]
    values = [operation["value"] for item in kustomize["patches"] if item.get("target") == {"kind": "Cluster", "name": name}
              for operation in yaml.safe_load(item["patch"]) if operation["path"].endswith("/serverName")]
    return f"../components/{name}-recovery" in kustomize["components"], values


def database_identity(name: str) -> dict:
    """The identity in the Cluster's status, confirmed by PostgreSQL."""
    live = cluster(name)
    require(live is not None, f"The database {name} does not exist.")
    try:
        identity = archive_generation.database_identity(live)
    except ValueError as error:
        raise Refusal(str(error)) from None
    require(query(live, "SELECT system_identifier FROM pg_control_system()").strip() == identity["system_identifier"],
            f"The status of {name} names another PostgreSQL system than the one that runs.")
    return identity


def require_base_backups(context: Context, step: str, wait_seconds: float | None = None) -> None:
    """Each database has a completed base backup that the reset or restore started under the generation, and its base
    backups pass archive_generation.backup_state: one ended within the age limit, and none of the newest failed.

    Both databases are judged by one inventory of the Backups. While a backup runs, reads them again every 15 seconds for
    up to `wait_seconds`; without it, refuses at once. A failed backup is not repeated here.
    """
    deadline = None if wait_seconds is None else time.monotonic() + wait_seconds
    while True:
        backups = (get("backups.postgresql.cnpg.io") or {}).get("items", [])
        now = datetime.fromtimestamp(time.time(), timezone.utc)
        waiting = []
        for name in DATABASES:
            live = cluster(name)
            require(live is not None, f"The database {name} does not exist.")
            try:
                own = [backup for _, backup in archive_generation.cluster_backups(live, backups, context.generation, now)
                       if archive_generation.labelled(backup, context.generation)]
                phases = {backup["metadata"]["name"]: archive_generation.backup_phase(backup) for backup in own}
                found = ", ".join(f"{backup['metadata']['name']} {backup.get('status', {}).get('phase') or 'pending'}"
                                  for backup in own) or "none"
                require(any(phase != "failed" for phase in phases.values()), f"No base backup of {name} runs or has completed in "
                        f"the new generation: {found}. Repeat the finishing reset or restore, which starts one.")
                if "completed" not in phases.values():
                    waiting.append(f"{name}: {found}")
                elif archive_generation.backup_state(live, backups, context.generation, now, boundary=True) != "current":
                    waiting.append(f"{name}: no recent completed base backup while a newer one runs ({found} in the new generation)")
            except ValueError as error:
                raise Refusal(str(error)) from None
        if not waiting:
            return
        late = f"No base backup has completed in the new generation in time: {'; '.join(waiting)}. Repeat {step}."
        require(deadline is not None and time.monotonic() < deadline, late)
        print(f"Waiting for the base backups: {'; '.join(waiting)}.", flush=True)
        time.sleep(max(0, min(15, deadline - time.monotonic())))
        # The requests of a round have no limit of their own, so only a round that starts before the deadline counts.
        require(time.monotonic() < deadline, late)


def require_verified_databases(context: Context) -> None:
    """The databases are those that verify recorded in the data authority record."""
    record = context.records.read("data-authority")
    require(record is not None, "Run verify first.")
    for name in DATABASES:
        expected = {key: record["databases"][name][key] for key in ("uid", "system_identifier")}
        require(database_identity(name) == expected, f"Another {name} replaced the one that verify checked. It needs a restore.")


def write_data_authority(context: Context, mode: str, identities: dict, recovered: dict, reconciled: dict | None) -> None:
    """The proof of the activation record: the only one that check_aws_environment_runtime.py accepts."""
    record = {"schema_version": 1, "account": context.account, "environment": context.records.identity["environment"],
              "region": context.outputs["region"], "hostname": context.outputs["hostname"],
              "archive_generation": context.generation, "mode": mode, "reconciled": reconciled, "databases": {
                  name: {**identity, **dict(zip(("recovered_from", "recovered_to"), recovered.get(name, (None, None))))}
                  for name, identity in identities.items()}}
    path = context.records.replace("data-authority", record)
    print(f"Data authority record ({mode}): {path}\nSHA-256: {hashlib.sha256(path.read_bytes()).hexdigest()}")


def verify_empty(context: Context) -> None:
    """Before the first activation, neither database holds a table of its application and the artifact bucket is empty."""
    require(not pods(SERVER, CLEANUP, KEYCLOAK), "The server, the artifact cleanup or Keycloak runs.")
    identities = {name: database_identity(name) for name in DATABASES}
    for name in DATABASES:
        live = cluster(name)
        require(origin(live) is None, f"{name} was created from an archive. Run close and restore for both databases.")
        require(context.generation is None or archive_server(live) == context.names[name],
                f"{name} does not write the archive of this generation.")
        require(query(live, "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'").strip() == "0",
                f"The database {name} is not empty.")
    require(reset.empty_prefix(context.outputs["artifact_bucket"], context.account, ""), "The artifact bucket is not empty.")
    write_data_authority(context, "fresh-empty", identities, {}, None)


def reset_uids(context: Context, path: Path | None) -> dict:
    """The Keycloak database that the reset kept, from the record of reset_aws_database.py."""
    require(path is not None, "After a reset, pass its inventory record as --reset-record.")
    try:
        record = json.loads(path.read_bytes())
    except (OSError, ValueError):
        raise Refusal("The reset record cannot be read as JSON.") from None
    require(isinstance(record, dict) and record.get("kind") == "new-generation" and record.get("deleted") and
            record.get("account") == context.account and record.get("environment") == context.records.identity["environment"] and
            record.get("archive_generation") == context.generation and record.get("keycloak_db_uid"),
            "The reset record belongs to another reset or shows no completed deletion.")
    return {"keycloak-db": record["keycloak_db_uid"]}


def verify(context: Context, arguments) -> None:
    closed, reconciled = context.records.read("close"), context.records.read("reconcile")
    if closed is None and reconciled is None:
        verify_empty(context)
        return
    restored_databases = require_restored(context)["databases"] if closed else {}
    uids = closed["uids"] | {name: entry["uid"] for name, entry in restored_databases.items()} if closed else reset_uids(
        context, arguments.reset_record)
    require(reconciled is not None and reconciled["phase"] == "reconciled" and
            stored_generation() == configured_generation() == context.generation, "Run reconcile first.")
    reset_record = context.records.read("sign-in-reset")
    if "keycloak-db" in restored_databases:
        require(reset_record is not None and not any(sessions(realm) for realm in REALMS),
                "A realm has sessions after the restore; repeat sign-in-reset.")
    identities = {name: database_identity(name) for name in DATABASES}
    for name in DATABASES:
        live = cluster(name)
        require(uids.get(name, identities[name]["uid"]) == identities[name]["uid"],
                f"Another {name} replaced the one that the procedure restored or kept. It needs a restore.")
        require(archive_server(live) == context.names[name], f"{name} does not write its new archive.")
        require(archives(live), f"The database {name} does not archive its WAL.")
        # Without the check, a lost database would come back from its old recovery point, with the accounts and sessions of then.
        require(SKIP_EMPTY_ARCHIVE_CHECK not in (live["metadata"].get("annotations") or {}),
                f"{name} turns off the check that a new database starts with an empty archive.")
        source = restored_databases.get(name, {}).get("source")
        component, values = rendered_cluster_values(name)
        require(context.names[name] in values and (source is None or component and source in values),
                "The root does not render the restored databases. Apply the cluster stage with this archive generation and "
                "recovery bootstrap while sync is held.")
    require_base_backups(context, "verify", arguments.wait_seconds)
    recovered = require_recovery_end(context, restored_databases, arguments.confirm)
    context.records.write("verify", recovered_to=recovered, cutoff=(reset_record or {}).get("cutoff"))
    write_data_authority(context, "retained-restored", identities, {
        name: (entry["source"], recovered[name]) for name, entry in restored_databases.items()},
        {key: reconciled[key] for key in ("erased_jobs", "settled_reservations")})
    print("Verified the generation, the sessions, the archives and the base backups.")


def open_environment(context: Context, _arguments) -> None:
    record = context.records.read("open")
    if record is None:
        closed = require_closed(context)
        databases = require_restored(context)["databases"]
        verified, reset_record = context.records.read("verify"), context.records.read("sign-in-reset")
        require(context.records.read("reconcile") is not None, "Run reconcile first.")
        require("keycloak-db" not in databases or reset_record is not None, "Run sign-in-reset first.")
        require(verified is not None and verified["cutoff"] == (reset_record or {}).get("cutoff"), "Run verify first.")
        end = context.records.read("recovery-end")
        require(end is not None and end["passed"] and end["recovered_to"] == verified["recovered_to"],
                "The end of the recovery was checked again after verify. Run verify again.")
        require(stored_generation() == context.generation, "The database does not hold the configured generation.")
        if reset_record is not None:
            remaining = reset_record["cutoff"] + reset_record["lifespan"] - time.time()
            if remaining > 0:
                print(f"Waiting {int(remaining) + 1} seconds until every earlier access token has expired.")
                time.sleep(remaining + 1)
        # Right before the consumers start and after every wait, because a database can be replaced, or a backup fail or
        # age, while the environment is closed.
        require_verified_databases(context)
        require_base_backups(context, "open")
        # From here on the environment is not closed any more, so an interrupted release only continues.
        record = context.records.write("open", phase="opening", before=closed["before"], recovered_to=verified["recovered_to"])
    elif record["phase"] == "opening":
        require_verified_databases(context)
        require_base_backups(context, "open")
    if record["phase"] == "opening":
        release(record["before"])
        context.records.write("open", phase="open", before=record["before"], recovered_to=record["recovered_to"])
    print("The environment is open." if record["before"]["replicas"] else
          "The databases are ready. Add the activation evidence and run the cluster stage, which starts the server and opens public access.")


# The side cluster of a selective repair

def side_restore(context: Context, arguments) -> None:
    live = cluster(SIDE)
    if arguments.remove:
        target = removal_target(SIDE, live)
        volumes = target["volumes"].values()
        require(all(re.fullmatch(r"vol-[0-9a-f]+", volume["ebs_volume"] or "") for volume in volumes),
                "A volume of the side cluster is not an EBS volume.")
        if live is None and not target["claims"] and not target["volumes"]:
            print("No side cluster exists.")
            return
        confirm([target], arguments.confirm, "This deletes the side cluster, its claims and its volumes:")
        remove_cluster(target)
        for name, volume in target["volumes"].items():
            if reset.ebs_volume_exists(volume["ebs_volume"], volume["claim"]):
                reset.delete_ebs_volume(volume["ebs_volume"])
            kubectl("delete", "persistentvolume", name, "--ignore-not-found", "--wait=true", "--timeout=300s")
        print("Removed the side cluster.")
        return
    source = archive_generation.names(arguments.archive_generation or context.generation)["trove-db"]
    if live is None:
        serving = cluster("trove-db")
        require(serving is not None, "The serving Trove database, whose settings the side cluster takes, does not exist.")
        require_base_backup(context, source)
        document = recovery_cluster(specification(serving), source, name=SIDE, target=arguments.target)
        document["spec"].pop("plugins")
        document["spec"]["inheritedMetadata"] = {"labels": {"troveplatform.org/backup": "true"}}
        document["spec"]["serviceAccountTemplate"] = {"metadata": {"annotations": {
            "eks.amazonaws.com/role-arn": context.outputs["trove_db_side_restore_role_arn"],
            "eks.amazonaws.com/sts-regional-endpoints": "true"}}}
        reset.kubectl_input(document, "create", "-f", "-")
        live = cluster(SIDE)
    require(live is not None and origin(live) == source and
            live["spec"]["bootstrap"]["recovery"].get("recoveryTarget", {}).get("targetTime") == arguments.target,
            "A side cluster with another source or target exists. Remove it first.")
    _, recovered_to = wait_until_recovered(SIDE, arguments.wait_seconds, "Remove the side cluster with --remove and repeat the step.")
    print(f"The side cluster holds {source} at {arguments.target}. Its last transaction: {recovered_to or 'not observed'}. "
          "It archives nothing and serves nothing. Remove it with side-restore --remove after the repair.")


def past_time(value: str) -> str:
    """A time with an offset, as RFC 3339 in UTC."""
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError:
        raise argparse.ArgumentTypeError("expected an RFC 3339 time") from None
    if parsed.tzinfo is None or parsed >= datetime.now(timezone.utc):
        raise argparse.ArgumentTypeError("expected a past time with its offset, such as 2026-01-31T12:00:00Z")
    return parsed.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def generation_argument(value: str) -> str:
    try:
        archive_generation.names(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError(str(error)) from None
    return value


STEPS = {"close": close, "restore": restore, "sign-in-reset": sign_in_reset, "reconcile": reconcile, "verify": verify,
         "open": open_environment, "side-restore": side_restore}


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], allow_abbrev=False)
    parser.add_argument("--environment", required=True)
    parser.add_argument("--records", required=True, type=Path, help="the private records directory of the applied generation")
    steps = parser.add_subparsers(dest="step", required=True)
    step = {name: steps.add_parser(name, allow_abbrev=False) for name in STEPS}
    step["close"].add_argument("--cluster", required=True, choices=(*DATABASES, "both"), help="the lost databases")
    earlier = step["close"].add_mutually_exclusive_group()
    earlier.add_argument("--repeat", type=Path, metavar="RECORDS", help="repeat the refused recovery of the generation with these records")
    earlier.add_argument("--previous-records", type=Path, metavar="RECORDS",
                         help="the records of the generation that restored the databases before")
    step["close"].add_argument("--confirm", metavar="TOKEN", help="the token of the printed repeat or missing proof")
    for name in ("close", "sign-in-reset"):
        step[name].add_argument("--without-sign-in-record", action="store_true",
                                help="continue without usable accounts; deletions and disables after the restored time are lost")
    for name in ("reconcile", "verify"):
        step[name].add_argument("--reset-record", type=Path, help="after a reset, the inventory record of reset_aws_database.py")
    step["verify"].add_argument("--wait-seconds", type=int, default=1800,
                                help="how long the base backups may take (default 1800)")
    step["verify"].add_argument("--confirm", metavar="TOKEN", help="the token of the printed end of a recovery")
    step["restore"].add_argument("--confirm", metavar="TOKEN", help="the token of the printed deletion or end of a recovery")
    step["side-restore"].add_argument("--confirm", metavar="TOKEN", help="the token of the printed deletion")
    for name in ("restore", "side-restore"):
        step[name].add_argument("--wait-seconds", type=int, default=7200, help="how long a recovery may take (default 7200)")
    action = step["side-restore"].add_mutually_exclusive_group(required=True)
    action.add_argument("--target", type=past_time, help="the time to restore, with its offset")
    action.add_argument("--remove", action="store_true", help="delete the side cluster and its volume")
    step["side-restore"].add_argument("--archive-generation", type=generation_argument,
                                      help="the archive to read (default: the applied generation)")
    arguments = parser.parse_args(argv)
    if arguments.environment != "dev" and getattr(arguments, "confirm", None) and not sys.stdin.isatty():
        print(f"{arguments.step} stopped: Outside dev, enter the confirmation token at a terminal.", file=sys.stderr)
        return 1
    try:
        require(yaml is not None, "The Python environment has no PyYAML, which verify reads the root Application with.")
        STEPS[arguments.step](Context(arguments.environment, arguments.records, arguments.step), arguments)
    except (RuntimeError, OSError) as error:
        print(f"{arguments.step} stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
