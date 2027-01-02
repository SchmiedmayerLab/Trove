# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Names, applied binding and health of the two Barman archives."""

import datetime
import re


# The PostgreSQL database that each Cluster holds.
DATABASES = {"trove-db": "trove", "keycloak-db": "keycloak"}
GENERATION_PATTERN = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
# The plugin that archives the WAL and takes the base backups, and the label of the base backups that the reset and the
# restore start under a new generation.
PLUGIN = "barman-cloud.cloudnative-pg.io"
GENERATION_LABEL = "troveplatform.org/archive-generation"
TRANSITION_REQUIRED = "Apply the descriptor's archive generation to the infrastructure before the cluster configuration."


def names(generation):
    if generation is not None and (type(generation) is not str or not re.fullmatch(GENERATION_PATTERN, generation) or
                                   not generation.strip("0-")):
        raise ValueError("Archive generation must be a canonical lowercase UUID other than the all-zero one.")
    return {database: database if generation is None else f"{database}-{generation}" for database in DATABASES}


def plugins(generation, database):
    """The plugins of a live Cluster, where the CRD adds `enabled` to the manifest's entry."""
    name = names(generation)[database]
    parameters = {"barmanObjectName": "trove-backup"}
    if generation is not None:
        parameters["serverName"] = name
    return [{"name": PLUGIN, "enabled": True, "isWALArchiver": True, "parameters": parameters}]


def validate(generation, policy):
    """Bounded recovery always names its generation, which the server compares with its database; disposable never does."""
    names(generation)
    bounded = (type(policy) is dict and set(policy) == {"mode", "window_days"} and policy["mode"] == "bounded" and
               type(policy["window_days"]) is int and policy["window_days"] > 0)
    if bounded != (generation is not None):
        raise ValueError("Bounded recovery requires a named archive generation, and only bounded recovery has one.")


def require_applied(generation, outputs):
    validate(generation, outputs.get("recovery_policy", {}))
    if generation != outputs.get("archive_generation"):
        raise ValueError(TRANSITION_REQUIRED)


def site_generation(values):
    """Legacy site values have no generation field; new values use an empty string for legacy."""
    if not isinstance(values, dict):
        raise ValueError("Unknown applied site values for the archive generation.")
    generation = values.get("archive_generation", "")
    if generation == "":
        return None
    if generation is None:
        raise ValueError("Unknown applied site archive generation.")
    names(generation)
    return generation


def require_existing_root(site):
    """The applied site values may move to a new generation. The reset or restore checks that its prefixes are empty."""
    if site is not None:
        if type(site) is not dict or type(site.get("input")) is not dict or type(site.get("output")) is not dict:
            raise ValueError("Unknown applied site archive generation marker.")
        if site_generation(site["output"]) != site_generation(site["input"]):
            raise ValueError("Unknown applied site archive generation marker.")


# A failure that no later success follows means that WAL is waiting on the volume. The age of the last archived WAL
# says nothing: a database without writes archives none.
ARCHIVING_QUERY = "SELECT last_failed_time IS NULL OR coalesce(last_archived_time >= last_failed_time, false) FROM pg_stat_archiver"


def exec_arguments(cluster, *command):
    """kubectl arguments that run a command in the postgres container of the cluster's primary."""
    name = cluster["metadata"]["name"]
    primary = cluster.get("status", {}).get("currentPrimary")
    if type(primary) is not str or not re.fullmatch(rf"{name}-[0-9]+", primary):
        raise ValueError(f"The database {name} has no known primary.")
    return ("exec", "--namespace", "trove", f"pod/{primary}", "-c", "postgres", "--", *command)


def query_arguments(cluster, database, query):
    """kubectl arguments that run a query as the local superuser in the cluster's primary."""
    return exec_arguments(cluster, "psql", "--no-psqlrc", "--tuples-only", "--no-align", "--set", "ON_ERROR_STOP=1",
                          "--dbname", database, "--command", query)


def require_archiving(cluster, answer):
    """The Cluster reports continuous archiving, and the answer to ARCHIVING_QUERY shows no unresolved failure."""
    reported = [condition.get("status") for condition in cluster.get("status", {}).get("conditions", [])
                if condition.get("type") == "ContinuousArchiving"]
    if reported != ["True"] or answer.strip() != "t":
        raise ValueError(f"The database {cluster['metadata']['name']} does not archive its WAL.")


# The data volume, which also holds the WAL. Unarchived WAL stays there until the volume is full and PostgreSQL stops.
VOLUME_COMMAND = ("df", "-P", "-k", "/var/lib/postgresql/data")
VOLUME_LIMIT_PERCENT = 80


def require_volume_space(cluster, answer):
    """The data volume, as VOLUME_COMMAND reports it, is used below VOLUME_LIMIT_PERCENT."""
    name = cluster["metadata"]["name"]
    lines = answer.strip().splitlines()
    fields = lines[-1].split() if len(lines) == 2 else []
    if len(fields) != 6 or not all(field.isdigit() for field in fields[2:4]) or int(fields[2]) + int(fields[3]) == 0:
        raise ValueError(f"The volume of the database {name} reports no usage.")
    used, available = int(fields[2]), int(fields[3])
    percent = 100 * used / (used + available)
    if percent >= VOLUME_LIMIT_PERCENT:
        raise ValueError(f"The volume of the database {name} is {percent:.0f} percent full. Grow it and check its WAL archiving.")


# The daily base backup with two hours for it to finish.
BACKUP_AGE_LIMIT = datetime.timedelta(hours=26)
# How far the clocks of the operator and of the cluster may differ.
CLOCK_SKEW = datetime.timedelta(minutes=5)
# The phases of a Backup that has not ended yet. Every phase but these and `completed` counts as a failure, also one such as
# `walArchivingFailing` that the operator can still leave.
UNFINISHED_BACKUP_PHASES = (None, "pending", "started", "running", "finalizing")


# The phases after which a Backup does nothing any more. A destructive step waits for every other phase, also a failure
# that the operator can still leave and a phase that it does not know.
ENDED_BACKUP_PHASES = ("completed", "failed")


def backup_phase(backup):
    """`completed`, `running` while the backup has not ended, or `failed` for every other phase."""
    phase = (backup.get("status") or {}).get("phase")
    return "completed" if phase == "completed" else "running" if phase in UNFINISHED_BACKUP_PHASES else "failed"


def labelled(backup, generation):
    """The backup carries the label of the generation, which the reset and the restore set on the backups they start."""
    return (backup["metadata"].get("labels") or {}).get(GENERATION_LABEL) == generation


def barman_backup(backup, cluster, generation=None):
    """A Backup of the Cluster that the Barman Cloud plugin takes into the archive, with the label of the generation if one
    is given. A backup with another method or with other plugin parameters does not reach the archive."""
    spec = backup.get("spec") or {}
    return (spec.get("cluster") == {"name": cluster} and spec.get("method") == "plugin" and
            spec.get("pluginConfiguration") == {"name": PLUGIN} and (generation is None or labelled(backup, generation)))


def instant(value, now, what):
    parsed = datetime.datetime.fromisoformat(value) if type(value) is str else None
    if parsed is None or parsed.tzinfo is None or parsed > now + CLOCK_SKEW:
        raise ValueError(f"The {what} reports no valid time or one more than five minutes in the future.")
    return parsed


def cluster_backups(cluster, backups, generation, now):
    """The Barman plugin backups that count for the live Cluster in the generation, oldest first, with their creation time.

    Backups outlive a deleted Cluster, so only those created after the live one count, without a label or with the label
    of the generation. Once one with the label exists, only it and later ones count, because a kept Cluster wrote the
    earlier ones to the archive of its earlier generation.
    """
    name = cluster["metadata"]["name"]
    created = instant(cluster["metadata"].get("creationTimestamp"), now, f"database {name}")
    own = sorted(((instant(backup["metadata"].get("creationTimestamp"), now, f"base backup {backup['metadata']['name']} of the "
                           f"database {name}"), backup) for backup in backups
                  if barman_backup(backup, name) and (labelled(backup, None) or labelled(backup, generation))),
                 key=lambda entry: entry[0])
    own = [(started, backup) for started, backup in own if started >= created]
    first = [started for started, backup in own if labelled(backup, generation)][:1]
    return [(started, backup) for started, backup in own if started >= max([created, *first])]


def required_backup_state(activation, cluster, backups, generation, now):
    """The state of the base backups of a database, as backup_state returns it, or None where none is required yet.

    Only the databases of an activated site must have a base backup. A first setup, a reset or a rebuild reaches the
    internal state before the first base backup of the generation can have ended, and `recover_aws_environment.py verify`
    waits for it after a reset or restore. The databases of a reset or restore, whose data authority mode is
    `retained-restored`, can be ones that wrote to an earlier generation, so they need the base backup that the reset or
    restore started under the generation.
    """
    if activation is None:
        return None
    return backup_state(cluster, backups, generation, now, boundary=activation["data_authority"]["mode"] == "retained-restored")


def backup_state(cluster, backups, generation, now, *, boundary=False):
    """`current` when the cluster has a base backup that ended within BACKUP_AGE_LIMIT and none of its newest backups failed,
    `running` when it has no recent one but a backup started within BACKUP_AGE_LIMIT runs. Raises otherwise.

    Only the backups that cluster_backups returns count. With `boundary`, one with the label of the generation is required.
    """
    name = cluster["metadata"]["name"]
    limit = f"{BACKUP_AGE_LIMIT.total_seconds() / 3600:.0f} hours"
    own = cluster_backups(cluster, backups, generation, now)
    if boundary and not any(labelled(backup, generation) for _, backup in own):
        raise ValueError(f"The database {name} has no base backup that the reset or restore started under its archive generation.")
    # Backups created at the same time have no order, so a failure among them counts.
    newest = [backup for started, backup in own if started == own[-1][0]] if own else []
    failed = [backup["metadata"]["name"] for backup in newest if backup_phase(backup) == "failed"]
    if failed:
        raise ValueError(f"The last base backup of the database {name}, {', '.join(failed)}, failed.")
    ended = []
    for started, backup in own:
        if backup_phase(backup) == "completed" and backup["status"].get("stoppedAt"):
            ended.append(instant(backup["status"]["stoppedAt"], now, f"base backup {backup['metadata']['name']} of the database {name}"))
            if ended[-1] < started - CLOCK_SKEW:
                raise ValueError(f"The base backup {backup['metadata']['name']} of the database {name} ended before it was created.")
    if ended and now - max(ended) <= BACKUP_AGE_LIMIT:
        return "current"
    running = [backup["metadata"]["name"] for backup in newest if backup_phase(backup) == "running"]
    if running:
        if now - own[-1][0] <= BACKUP_AGE_LIMIT:
            return "running"
        raise ValueError(f"The last base backup of the database {name}, {', '.join(running)}, has not ended in {limit}.")
    raise ValueError(f"The database {name} has no base backup from the last {limit}. Start one as AWS.md describes under Backups.")


SITE = ("account", "environment", "region", "hostname")
SYSTEM_IDENTIFIER_PATTERN = r"[1-9][0-9]{17,19}"


def database_identity(cluster):
    """The Kubernetes object and the PostgreSQL system that it runs. A recreated database changes both."""
    identity = {"uid": cluster["metadata"]["uid"], "system_identifier": cluster.get("status", {}).get("systemID")}
    if type(identity["system_identifier"]) is not str or not re.fullmatch(SYSTEM_IDENTIFIER_PATTERN, identity["system_identifier"]):
        raise ValueError(f"The database {cluster['metadata']['name']} reports no PostgreSQL system identifier.")
    return identity


def recovery_position(value):
    """The recovered_to of a restored database: where its recovery ended and how that compares with its archive.

    `verified` means that the archive held nothing later, `accepted` that the operator accepted the later files as lost.
    The digest covers the sorted object names of all of them.
    """
    if type(value) is not dict or set(value) != {"timeline", "lsn", "last_transaction", "archive_end", "later_files"}:
        return False
    files = value["later_files"]
    return (type(value["timeline"]) is int and value["timeline"] > 0 and
            type(value["lsn"]) is str and re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", value["lsn"]) is not None and
            (value["last_transaction"] is None or type(value["last_transaction"]) is str) and
            (value["archive_end"] == "verified" and files is None or value["archive_end"] == "accepted" and
             type(files) is dict and set(files) == {"count", "first", "last", "sha256"} and
             type(files["count"]) is int and files["count"] > 0 and
             all(type(files[key]) is str and files[key] for key in ("first", "last")) and
             type(files["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", files["sha256"]) is not None))


def require_data_authority(record, site, generation, mode, clusters):
    """The record that `recover_aws_environment.py verify` wrote describes the live databases of this site.

    An empty database has no recovery point and no reconcile result. In the other mode the reconcile result is
    required, and a restored database names the archive and the position that it was recovered to.
    """
    def exact(value, names):
        if type(value) is not dict or set(value) != set(names):
            raise ValueError("The data authority record has missing or unknown fields.")

    exact(record, {"schema_version", *SITE, "archive_generation", "mode", "databases", "reconciled"})
    if (type(record["schema_version"]) is not int or record["schema_version"] != 1 or
            any(record[name] != site[name] for name in SITE) or mode not in ("fresh-empty", "retained-restored") or
            record["mode"] != mode):
        raise ValueError("The data authority record belongs to another site or mode.")
    if record["archive_generation"] != generation or generation is None and mode != "fresh-empty":
        raise ValueError("The data authority record belongs to another archive generation.")
    exact(record["databases"], DATABASES)
    for name, database in record["databases"].items():
        exact(database, {"uid", "system_identifier", "recovered_from", "recovered_to"})
        recovery = (database["recovered_from"], database["recovered_to"])
        if recovery != (None, None) and (mode == "fresh-empty" or type(recovery[0]) is not str or not recovery[0] or
                                         not recovery_position(recovery[1])):
            raise ValueError(f"The data authority record has an invalid recovery point of {name}.")
        if name not in clusters or {key: database[key] for key in ("uid", "system_identifier")} != database_identity(clusters[name]):
            raise ValueError(f"The live {name} is not the database that the data authority record describes.")
    if mode == "fresh-empty":
        if record["reconciled"] is not None:
            raise ValueError("An empty database has no reconcile result.")
        return
    exact(record["reconciled"], {"erased_jobs", "settled_reservations"})
    if any(type(value) is not int or value < 0 for value in record["reconciled"].values()):
        raise ValueError("The data authority record has an invalid reconcile result.")
