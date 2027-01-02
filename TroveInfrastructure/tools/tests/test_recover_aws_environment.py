# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the steps of a restore against a stand-in for the cluster, the archives and Keycloak."""

import contextlib
import copy
from datetime import datetime, timezone
import functools
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import archive_generation  # noqa: E402
import recover_aws_environment as recover  # noqa: E402
from test_archive_generation import archive_site  # noqa: E402
from test_deployment import ROOT, render  # noqa: E402
import verify_aws_runtime_plan  # noqa: E402

ACCOUNT = "111122223333"
SOURCE = "11111111-1111-4111-8111-111111111111"
TARGET = "22222222-2222-4222-8222-222222222222"
SITE = {"account": ACCOUNT, "environment": "dev", "region": "us-west-2", "hostname": "trove.example.org"}
OTHER = "33333333-3333-4333-8333-333333333333"
OPERATOR, COLLEAGUE = (f"arn:aws:sts::{ACCOUNT}:assumed-role/trove-dev-deployer/{name}" for name in ("operator", "colleague"))
ROLE = f"arn:aws:iam::{ACCOUNT}:role/trove-dev-db-side-restore"
KEPT, DISABLED, DELETED, NEW = (f"{digit * 8}-aaaa-4aaa-8aaa-{digit * 12}" for digit in "cdef")
CLOCK = 1766400000
TABLES = "SELECT count(*) FROM pg_tables"
SESSIONS = "SELECT count(*) FROM pg_stat_activity"
SEGMENT = 2**24
TRANSACTION = "2026-12-20 10:11:12.5+00"
HOUR = 3600
REACHED = {"timeline": 1, "lsn": "0/6000000", "last_transaction": TRANSACTION, "archive_end": "verified", "later_files": None}


def segment(timeline, number, suffix=".gz"):
    """The key of a segment of 16 MiB below wals/."""
    directory = f"{timeline:08X}{number // 256:08X}"
    return f"{directory}/{directory}{number % 256:08X}{suffix}"


def history(*entries, reason=recover.NO_TARGET):
    """A history file as PostgreSQL 18 writes it, with an empty line between the entries."""
    return "\n".join(f"{timeline}\t{lsn}\t{reason}\n" for timeline, lsn in entries)


def instant(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def base_backup(name, cluster, created, phase="completed", generation=TARGET):
    """A Barman plugin backup of the cluster, labelled with the generation unless it is None, as the schedule takes them."""
    labels = {} if generation is None else {archive_generation.GENERATION_LABEL: generation}
    return {"metadata": {"name": name, "labels": labels, "creationTimestamp": instant(created)},
            "spec": {"cluster": {"name": cluster}, "method": "plugin", "pluginConfiguration": {"name": archive_generation.PLUGIN}},
            "status": {"phase": phase} | ({"stoppedAt": instant(created + 60)} if phase == "completed" else {})}


def database(name, server, uid, system):
    return {"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster", "metadata": {
        "name": name, "namespace": "trove", "uid": uid, "labels": {"app": name}, "resourceVersion": "7",
        "creationTimestamp": instant(CLOCK - 30 * 24 * HOUR),
        "annotations": {"kubectl.kubernetes.io/last-applied-configuration": "{}", "kept": "yes"}},
        "spec": {"instances": 1, "bootstrap": {"initdb": {
            "database": archive_generation.DATABASES.get(name, "trove"), "owner": "owner", "secret": {"name": "credentials"}}},
            "plugins": [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
                         "parameters": {"barmanObjectName": "trove-backup", "serverName": server}}]},
        "status": status(name, system)}


def status(name, system):
    return {"currentPrimary": f"{name}-1", "systemID": system, "conditions": [
        {"type": "Ready", "status": "True"}, {"type": "ContinuousArchiving", "status": "True"}]}


def complete(job="Complete"):
    return {"conditions": [{"type": job, "status": "True"}]}


@functools.lru_cache
def rendered(site):
    """The site patches of the committed template."""
    return verify_aws_runtime_plan.canonical_site_patches(json.loads(site), "bounded")


class World:
    """The objects that the tool reads and how its commands change them. Every change is an event."""

    def __init__(self):
        self.events = []
        self.clusters = {name: database(name, f"{name}-{SOURCE}", f"uid-{name}", system) for name, system in
                         (("trove-db", "7" * 19), ("keycloak-db", "8" * 19))}
        self.claims = {name: {f"{name}-1": f"claim-{name}"} for name in self.clusters}
        self.volumes = {f"pv-{name}": (f"{name}-1", f"claim-{name}", "Retain") for name in self.clusters}
        self.archives = {f"databases/{name}-{SOURCE}" for name in self.clusters}
        # The status of the base backups that every archive holds, by name; None is unreadable.
        self.base = {"20261220T030000": "DONE"}
        self.row = SOURCE
        self.config = {"TROVE_DATABASE_GENERATION": SOURCE}
        self.replicas = {"trove-server": 2, "keycloak": 1}
        self.suspended = False
        self.pods = {"trove-server": ["Running"], "trove-artifact-cleanup": ["Succeeded"], "keycloak": ["Running"]}
        self.lingering = {}
        self.enabled = True
        self.children_paused = False
        self.phase = "Succeeded"
        self.recovery_jobs = {}
        self.recovery_fails = False
        self.recovery_log = f"last completed transaction was at log time {TRANSACTION}"
        # The sources archived the segments 1 to 5, and the recovery replayed all of them.
        self.wal = {f"{name}-{SOURCE}": [segment(1, number) for number in range(1, 6)] + [segment(1, 2, ".00000028.backup.gz")]
                    for name in self.clusters} | {f"{name}-{TARGET}": ["00000002.history.gz", segment(2, 6)] for name in self.clusters}
        self.histories = {name: {"timeline": 2, "segment_size": SEGMENT, "history": history((1, "0/6000000"))} for name in self.clusters}
        self.jobs = {recover.DATABASE_OPERATOR: {"status": complete(), "spec": {"template": {
            "metadata": {"labels": {"app": recover.DATABASE_OPERATOR, "controller-uid": "x"},
                         "annotations": {"eks.amazonaws.com/skip-containers": "initialize-schema,grants"}}, "spec": {
                "initContainers": [{"name": "initialize-schema", "command": ["./TroveServer", "migrate"], "env": []}],
                "containers": [{"name": "grants"}]}}}}}
        self.job_fails = False
        # The operator and result of the audit event that the reconcile of a generation wrote.
        self.audits = {}
        self.answers = {TABLES: "0", SESSIONS: "0", "SELECT last_failed_time": "t"}
        # The databases whose generation's base backup the reset or restore started, with its phase, and the other backups.
        self.backup_phase, self.backup_phases, self.backup_reads = "completed", {}, 0
        self.backups = []
        self.other_backups = []
        self.now, self.started, self.generation = lambda: CLOCK, CLOCK, TARGET
        self.realms = {realm: {"users": {KEPT: True, DISABLED: False}, "sessions": 3, "not_before": 0} for realm in recover.REALMS}
        self.keycloak_answers = True
        self.created = {}
        self.logout_works = True
        self.bootstraps = {}
        self.internal = False
        self.root_generation = TARGET

    # Reads

    def get(self, *arguments):
        kind, name = arguments[0], arguments[1] if len(arguments) > 1 else ""
        selector = arguments[arguments.index("--selector") + 1] if "--selector" in arguments else ""
        if kind.startswith("clusters."):
            return copy.deepcopy(self.clusters.get(kind.split("/")[1]))
        if kind == "configmap":
            return {"data": dict(self.config)}
        if kind == "deployment":
            return {"spec": {"replicas": self.replicas[name]}}
        if kind == "pods":
            application = selector.removeprefix("app=")
            found = [{"status": {"phase": phase}} for phase in self.pods[application]]
            if self.lingering.get(application):
                self.lingering[application] -= 1
                found.append({"metadata": {"deletionTimestamp": "now"}, "status": {"phase": "Running"}})
            return {"items": found}
        if kind == "persistentvolumeclaims":
            return {"items": [{"metadata": {"name": claim, "uid": uid}}
                              for claim, uid in self.claims.get(selector.split("=")[1], {}).items()]}
        if kind == "persistentvolumes":
            return {"items": [{"metadata": {"name": volume}, "spec": {
                "claimRef": {"namespace": "trove", "name": claim, "uid": uid}, "persistentVolumeReclaimPolicy": policy,
                "csi": {"volumeHandle": "vol-0abc"}}} for volume, (claim, uid, policy) in self.volumes.items()]}
        if kind == "backups.postgresql.cnpg.io":
            self.backup_reads += 1
            found = [base_backup(f"{name}-backup", name, self.started, self.backup_phases.get(name, self.backup_phase),
                                 self.generation)
                     for name in self.backups] + self.other_backups
            label = selector.removeprefix(f"{archive_generation.GENERATION_LABEL}=")
            return {"items": copy.deepcopy([item for item in found if not selector or
                                            item["metadata"]["labels"].get(archive_generation.GENERATION_LABEL) == label])}
        if kind == "jobs.batch":
            return {"items": self.recovery_jobs.get(re.search("cluster=([a-z-]+)", selector)[1], [])}
        if kind == "job":
            return copy.deepcopy(self.jobs.get(name))
        raise AssertionError(f"unexpected read {arguments}")

    # Changes

    def kubectl(self, *arguments):
        command = arguments[0]
        if command == "scale":
            name, count = arguments[2], int(arguments[-1].split("=")[1])
            self.replicas[name] = count
            self.pods[name] = ["Running"] * count
            self.events.append(f"scale {name} {count}")
        elif command == "patch" and arguments[1] == "cronjob":
            self.suspended = json.loads(arguments[-1])["spec"]["suspend"]
            self.events.append(f"cleanup suspended {self.suspended}")
        elif command == "patch" and arguments[1] == "configmap":
            self.config.update(json.loads(arguments[-1])["data"])
            self.events.append("configure")
        elif command == "patch" and arguments[1].startswith("clusters."):
            name, (change,) = arguments[1].split("/")[1], json.loads(arguments[-1])
            assert change["path"] == "/spec/plugins/0/parameters/serverName"
            self.clusters[name]["spec"]["plugins"][0]["parameters"]["serverName"] = change["value"]
            self.events.append(f"move {name}")
        elif command == "patch" and arguments[1] == "application":
            self.events.append(f"restart {arguments[2]}")
        elif command == "delete" and arguments[1].startswith("clusters."):
            name = arguments[1].split("/")[1]
            self.clusters.pop(name, None)
            self.recovery_jobs.pop(name, None)
            self.events.append(f"delete {name}")
        elif command == "delete" and arguments[1] == "persistentvolumeclaim":
            for claims in self.claims.values():
                claims.pop(arguments[2], None)
            self.events.append(f"delete claim {arguments[2]}")
        elif command == "delete" and arguments[1] == "persistentvolume":
            self.volumes.pop(arguments[2], None)
            self.events.append(f"delete volume {arguments[2]}")
        elif command == "rollout":
            pass
        elif command == "logs":
            return self.jobs[arguments[3].removeprefix("job/")]["log"]
        elif command == "exec":
            return self.query(arguments) if "psql" in arguments else self.keycloak(arguments)
        else:
            raise AssertionError(f"unexpected command {arguments}")
        return ""

    def create(self, document, *arguments):
        if document["kind"] == "Cluster":
            name = document["metadata"]["name"]
            assert name not in self.clusters
            attempt = sum(event == f"create {name}" for event in self.events) + 1
            live = copy.deepcopy(document)
            live["metadata"].update(uid=f"restored-{name}-{attempt}", creationTimestamp=instant(self.now()))
            live["status"] = status(name, "7" * 19 if name != "keycloak-db" else "8" * 19)
            self.clusters[name] = live
            self.claims[name] = {f"{name}-1": f"restored-claim-{name}-{attempt}"}
            self.volumes[f"pv-{name}-{attempt}"] = (f"{name}-1", f"restored-claim-{name}-{attempt}", "Retain")
            self.recovery_jobs[name] = [{"metadata": {"name": f"{name}-1-full-recovery", "ownerReferences": [
                {"uid": live["metadata"]["uid"]}]}, "status": complete("Failed") if self.recovery_fails else {}}]
            self.events.append(f"create {name}")
            return ""
        assert document["kind"] == "Job"
        name = document["metadata"]["generateName"] + "x"
        container = document["spec"]["template"]["spec"]["containers"][0]
        log = "done"
        if name.startswith("trove-restore-reconcile"):
            *command, operator, option, records = container["command"]
            assert command == ["./TroveServer", "restore", "reconcile", "--operator"] and option == "--records"
            assert container["env"][-1]["name"] == "TROVE_DATABASE_GENERATION"
            assert not self.replicas["trove-server"]
            generation = self.config["TROVE_DATABASE_GENERATION"]
            if not self.job_fails and self.row != generation:
                self.row = generation
                self.audits[generation] = {"operator": operator, "result": f"erased-jobs/2/settled-reservations/3/records/{records}"}
        self.jobs[name] = {"log": log, "status": complete("Failed" if self.job_fails else "Complete")}
        self.events.append(f"job {name.removesuffix('-x')}")
        return json.dumps({"metadata": {"name": name}})

    def query(self, arguments):
        statement, name = arguments[-1], arguments[3].removeprefix("pod/").removesuffix("-1")
        if statement == "SELECT id FROM database_generation":
            return f"{self.row or ''}\n"
        if generation := next((item for item in self.audits if statement == recover.AUDIT_QUERY.format(item)), None):
            return json.dumps([self.audits[generation]]) + "\n"
        if statement.startswith("SELECT json_agg"):
            return "\n"
        if statement == "SELECT system_identifier FROM pg_control_system()":
            return self.answers.get("system", self.clusters[name]["status"]["systemID"]) + "\n"
        if statement == recover.RECOVERY_END_QUERY:
            if name not in self.histories:
                raise RuntimeError("kubectl exec failed")
            return json.dumps(self.histories[name])
        return next(answer for prefix, answer in self.answers.items() if statement.startswith(prefix)) + "\n"

    def keycloak(self, arguments):
        if not self.keycloak_answers or not self.pods["keycloak"]:
            raise RuntimeError("kubectl exec failed")
        if arguments[-2:] == ("date", "+%s"):
            return f"{CLOCK}\n"
        script, _, realm, *rest = arguments[arguments.index("-c", 5) + 1:]
        command, state = script.removeprefix(recover.KCADM), self.realms[realm]
        if command.startswith("kc get users "):
            return json.dumps([{"id": user, "enabled": enabled, "createdTimestamp": self.created.get(user, (CLOCK - 60) * 1000)}
                               for user, enabled in state["users"].items()])
        if command.startswith("kc get client-session-stats"):
            return json.dumps([{"active": str(state["sessions"])}] if state["sessions"] else [])
        if command.startswith('kc get "realms'):
            return json.dumps({"notBefore": state["not_before"], "accessTokenLifespan": 300})
        if command.startswith("kc delete"):
            state["users"].pop(rest[0])
        elif command.startswith('kc update "users'):
            state["users"][rest[0]] = False
        elif command.startswith('kc update "realms'):
            state["not_before"] = int(rest[0])
        elif command.startswith("kc create logout-all"):
            state["sessions"] = 0 if self.logout_works else state["sessions"]
        self.events.append(f"keycloak {command.split()[1]}")
        return ""

    def aws(self, *arguments):
        assert ACCOUNT in arguments and arguments[2:4] == ("--bucket", "backups")
        if arguments[1] == "get-object":
            status = self.base[arguments[arguments.index("--key") + 1].split("/")[-2]]
            if status is None:
                raise RuntimeError("aws s3api get-object failed: AccessDenied")
            return f"begin_wal=status=DONE\nstatus={status}\nversion=180007\n" + json.dumps({"ContentLength": 1})
        prefix = arguments[arguments.index("--prefix") + 1]
        assert arguments[:2] == ("s3api", "list-objects-v2")
        if prefix.endswith("/base/"):
            found = self.base if prefix.removesuffix("/base/") in self.archives else ()
            return json.dumps([f"{prefix}{name}/{file}" for name in found for file in ("backup.info", "data.tar.gz")] or None)
        return json.dumps([prefix + key for key in self.wal[prefix.removeprefix("databases/").removesuffix("/wals/")]] or None)

    def patch_root(self, body):
        policy = body["spec"]["syncPolicy"]["automated"]
        self.enabled = policy["enabled"]
        if self.enabled:
            assert policy == {"prune": True, "selfHeal": True, "enabled": True}
            self.children_paused = False
        self.events.append("release sync" if self.enabled else "hold sync")

    def stop_sync(self):
        self.children_paused = True

    def application(self, name):
        site = archive_site(self.root_generation)
        site["infrastructure_components"] = json.dumps(["../components/consumers-internal"] * self.internal +
                                                       [f"../components/{item}-recovery" for item in self.bootstraps])
        for item in archive_generation.DATABASES:
            site[item.replace("-", "_") + "_recovery_source"] = self.bootstraps.get(item, "")
        return {"status": {"operationState": {"phase": self.phase}}, "spec": {"source": {"kustomize": {
            "patches": rendered(json.dumps(site))}}}}

    def start_generation(self, generation, _wait):
        self.events.append("base backups")
        self.backups = [name for name in archive_generation.DATABASES]
        self.started, self.generation = self.now(), generation
        self.archives |= {f"databases/{name}-{generation}" for name in self.backups}

    def logs(self, *_arguments, **_options):
        for name, jobs in self.recovery_jobs.items():
            self.recovery_jobs[name] = [job for job in jobs if job["status"]]
        return subprocess.CompletedProcess([], 0, stdout=self.recovery_log, stderr="")


class RecoverTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.records = Path(directory.name)
        self.world = world = World()
        self.outputs = {
            "runtime_enabled": True, "runtime_access_fenced": False, "archive_generation": TARGET, "region": SITE["region"],
            "hostname": SITE["hostname"], "recovery_policy": {"mode": "bounded", "window_days": 14},
            "backup_bucket": "backups", "artifact_bucket": "artifacts", "trove_db_side_restore_role_arn": ROLE}
        self.clock, self.operator = float(CLOCK), OPERATOR
        world.now = lambda: int(self.clock)

        def sleep(seconds):
            self.clock += seconds

        root = type("Root", (), {"patch": lambda _self, body: world.patch_root(body)})
        for target, name, value in (
                (recover, "kubectl", world.kubectl), (recover.reset, "get", world.get), (recover.reset, "kubectl_input", world.create),
                (recover.reset, "stop_automated_sync", world.stop_sync), (recover.reset, "application", world.application),
                (recover.reset, "automated", lambda _name: {"prune": True, "selfHeal": True} | ({} if world.enabled else {"enabled": False})),
                (recover.reset, "paused", lambda name: not world.enabled if name == "root-aws" else world.children_paused),
                (recover.reset, "start_generation", world.start_generation),
                (recover.reset, "empty_prefix", lambda _bucket, _account, prefix: not any(
                    archive.startswith(prefix) for archive in world.archives)),
                (recover.reset, "aws", world.aws), (recover.reset, "ebs_volume_exists", lambda *_: True),
                (recover.reset, "delete_ebs_volume", lambda volume: world.events.append(f"delete {volume}")),
                (recover.reset, "require_cluster", lambda _environment: (ACCOUNT, "https://eks.example", self.operator)),
                (recover.reset, "applied_state", lambda *_: (self.outputs, {})),
                (recover.set_aws_revision, "Kubectl", root), (recover.set_aws_revision, "restart", lambda _application: {}),
                (recover, "subprocess", SimpleNamespace(run=world.logs, TimeoutExpired=subprocess.TimeoutExpired)), (recover.time, "sleep", sleep),
                (recover.time, "monotonic", lambda: self.clock), (recover.time, "time", lambda: self.clock)):
            patcher = patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def step(self, *arguments, fails=None):
        output, errors = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = recover.main(["--environment", "dev", "--records", str(self.records), *arguments])
        if fails is None:
            self.assertEqual(code, 0, errors.getvalue())
        else:
            self.assertEqual(code, 1, output.getvalue())
            self.assertRegex(errors.getvalue(), fails)
        return output.getvalue()

    def unchanged(self, *arguments, fails):
        before = list(self.world.events)
        self.step(*arguments, fails=fails)
        self.assertEqual(self.world.events, before)

    def record(self, name):
        return json.loads((self.records / f"{name}.json").read_text())

    def token(self, *arguments):
        """The confirmation token that a refused deletion or end of a recovery prints."""
        errors = io.StringIO()
        before = list(self.world.events)
        with contextlib.redirect_stdout(io.StringIO()) as output, contextlib.redirect_stderr(errors):
            self.assertEqual(recover.main(["--environment", "dev", "--records", str(self.records), *arguments]), 1)
        self.assertEqual(self.world.events, before)
        self.assertRegex(errors.getvalue(), "Nothing was (deleted|changed)|was not accepted")
        return re.search("--confirm ([0-9a-f]{16})", errors.getvalue())[1], output.getvalue()

    def restored(self, selected="trove-db"):
        self.step("close", "--cluster", selected)
        self.world.bootstraps = {name: f"{name}-{SOURCE}" for name in archive_generation.DATABASES if selected in (name, "both")}
        self.step("restore", "--confirm", self.token("restore")[0])

    def reconciled(self, selected="trove-db"):
        self.restored(selected)
        if selected != "trove-db":
            self.step("sign-in-reset")
        self.step("reconcile")

    def proof(self, **changes):
        clusters = {name: live for name, live in self.world.clusters.items() if name in archive_generation.DATABASES}
        record = self.record("data-authority")
        archive_generation.require_data_authority(record | changes, SITE, TARGET, record["mode"], clusters)
        return record

    # Context and records

    def test_requires_applied_bounded_recovery_with_open_access_and_private_records(self):
        for change, message in ((dict(runtime_enabled=False), "open access"), (dict(runtime_access_fenced=True), "open access"),
                                (dict(archive_generation=None), "archive"), (dict(recovery_policy={"mode": "disposable"}), "archive generation|disposable")):
            with self.subTest(change=change), patch.dict(self.outputs, change):
                self.unchanged("close", "--cluster", "trove-db", fails=message)
        self.records.chmod(0o755)
        self.unchanged("close", "--cluster", "trove-db", fails="private directory")
        self.records.chmod(0o700)
        for name, content, message in (("close", "{", "cannot be read"), (
                "close", json.dumps({"environment": "dev", "archive_generation": SOURCE}), "another environment or archive generation")):
            (self.records / f"{name}.json").write_text(content)
            self.unchanged("restore", fails=message)

    # close

    def test_close_stops_everything_before_it_configures_the_generation(self):
        self.world.lingering = {"trove-server": 2, "keycloak": 1}
        self.step("close", "--cluster", "keycloak-db")
        self.assertEqual(self.world.events, ["hold sync", "scale trove-server 0", "cleanup suspended True", "scale keycloak 0", "configure"])
        self.assertEqual(self.world.config["TROVE_DATABASE_GENERATION"], TARGET)
        self.assertEqual(self.record("sign-in-record")["realms"]["trove"], {KEPT: True, DISABLED: False})
        close = self.record("close")
        self.assertEqual((close["phase"], close["before"]["replicas"], close["sign_in_record"]), ("closed", 2, True))
        self.assertEqual((self.records / "close.json").stat().st_mode & 0o777, 0o600)
        # A repeated close keeps what the first one recorded about the running environment.
        self.step("close", "--cluster", "keycloak-db")
        self.assertEqual(self.record("close")["before"], close["before"])
        self.unchanged("close", "--cluster", "both", fails="names other databases")

    def test_close_waits_for_terminating_pods(self):
        self.world.lingering = {"trove-server": 1000}
        self.step("close", "--cluster", "trove-db", fails="still present")
        self.assertEqual(self.world.config["TROVE_DATABASE_GENERATION"], SOURCE)
        self.world.lingering = {}
        self.step("close", "--cluster", "trove-db")
        self.assertEqual(self.world.replicas["keycloak"], 1)

    def test_close_requires_a_new_generation_and_both_databases(self):
        with patch.dict(self.world.config, TROVE_DATABASE_GENERATION=TARGET):
            self.unchanged("close", "--cluster", "trove-db", fails="already serves this generation")
        with patch.dict(self.world.clusters):
            del self.world.clusters["keycloak-db"]
            self.unchanged("close", "--cluster", "trove-db", fails="does not exist")

    def test_close_requires_a_kept_database_that_archives(self):
        for name, selected in (("keycloak-db", "trove-db"), ("trove-db", "keycloak-db")):
            with patch.dict(self.world.clusters[name]["status"], conditions=[]):
                self.unchanged("close", "--cluster", selected, fails=f"{name} does not archive")
        with patch.dict(self.world.answers, {"SELECT last_failed_time": "f"}):
            self.unchanged("close", "--cluster", "trove-db", fails="keycloak-db does not archive")
        self.world.clusters["trove-db"]["status"]["conditions"] = []
        self.step("close", "--cluster", "trove-db")

    def test_close_requires_the_accounts_or_an_explicit_choice(self):
        self.world.keycloak_answers = False
        self.step("close", "--cluster", "both", fails="--without-sign-in-record")
        self.assertEqual((self.world.replicas["keycloak"], self.world.config["TROVE_DATABASE_GENERATION"]), (1, SOURCE))
        self.unchanged("restore", fails="Run close first")
        self.step("close", "--cluster", "both", "--without-sign-in-record")
        self.assertIs(self.record("close")["sign_in_record"], False)

    def sign_in_record(self):
        """An interrupted close that recorded the accounts before it stopped Keycloak."""
        with patch.object(recover, "wait_for_no_pods", side_effect=[None, RuntimeError("connection lost")]):
            self.step("close", "--cluster", "keycloak-db", fails="connection lost")

    def test_close_keeps_an_earlier_sign_in_record_when_keycloak_stops_answering(self):
        self.sign_in_record()
        self.world.keycloak_answers = False
        self.step("close", "--cluster", "keycloak-db")
        self.assertIs(self.record("close")["sign_in_record"], True)

    def test_only_close_takes_the_sign_in_record(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            self.step("sign-in-record")

    def test_a_missing_yaml_reader_stops_every_step_first(self):
        with patch.object(recover, "yaml", None):
            for step in (("close", "--cluster", "both"), ("verify",)):
                self.unchanged(*step, fails="has no PyYAML")

    # restore

    def test_restore_recovers_the_lost_database_and_moves_the_other(self):
        self.step("close", "--cluster", "trove-db")
        token, output = self.token("restore")
        for name in ("uid-trove-db", "claim-trove-db", "pv-trove-db", "vol-0abc"):
            self.assertIn(name, output)
        self.assertNotIn("keycloak-db", output)
        self.step("restore", "--confirm", token)
        self.assertEqual(self.world.events[-5:], [
            "delete trove-db", "delete claim trove-db-1", "create trove-db", "move keycloak-db", "base backups"])
        live = self.world.clusters["trove-db"]
        self.assertEqual(live["spec"]["bootstrap"], {"recovery": {
            "source": "origin", "database": "trove", "owner": "owner", "secret": {"name": "credentials"}}})
        self.assertEqual((recover.origin(live), recover.archive_server(live)), (f"trove-db-{SOURCE}", f"trove-db-{TARGET}"))
        self.assertEqual(live["metadata"]["annotations"], {"kept": "yes"})
        self.assertIn("pv-trove-db", self.world.volumes)
        record = self.record("restore")
        self.assertTrue(record["complete"])
        self.assertEqual(record["databases"]["trove-db"]["last_transaction"], TRANSACTION)
        # A completed restore is not repeated.
        events = len(self.world.events)
        self.step("restore")
        self.assertEqual(self.world.events[events:], ["base backups"])

    def test_restore_requires_the_closed_environment(self):
        self.unchanged("restore", fails="Run close first")
        self.step("close", "--cluster", "keycloak-db")
        for owner, name, value in ((self.world, "enabled", True), (self.world, "children_paused", False)):
            with patch.object(owner, name, value):
                self.unchanged("restore", fails="not closed any more")
        for values, change in ((self.world.pods, {"trove-server": ["Running"]}),
                               (self.world.pods, {"trove-artifact-cleanup": ["Pending"]}),
                               (self.world.config, {"TROVE_DATABASE_GENERATION": SOURCE})):
            with patch.dict(values, change):
                self.unchanged("restore", fails="not closed any more")
        with patch.dict(self.world.pods, keycloak=["Running"]):
            self.unchanged("restore", fails="Keycloak runs before")

    def test_restore_requires_empty_new_archives_and_a_source_backup(self):
        self.step("close", "--cluster", "trove-db")
        for name in archive_generation.DATABASES:
            with patch.object(self.world, "archives", self.world.archives | {f"databases/{name}-{TARGET}"}):
                self.unchanged("restore", fails=f"new archive of {name} is not empty")
        with patch.object(self.world, "archives", set()):
            self.unchanged("restore", fails="no completed base backup")

    def test_a_restore_requires_a_completed_base_backup_before_it_stops_or_deletes_anything(self):
        close, unusable = ("close", "--cluster", "trove-db"), (
            ({}, "has no completed base backup"),
            ({"20261220T030000": "FAILED"}, "has no completed base backup"),
            ({"20261220T030000": "DONE", "20261221T030000": None}, "20261221T030000/backup.info cannot be read: .*AccessDenied"))
        for base, message in unusable:
            with self.subTest(base=base), patch.object(self.world, "base", base):
                self.unchanged(*close, fails=message)
        self.assertEqual(list(self.records.iterdir()), [])
        # The newest backup failed, and an older one completed.
        self.world.base = {"20261220T030000": "DONE", "20261221T030000": "FAILED"}
        self.step(*close)
        for base, message in unusable:
            with self.subTest(base=base), patch.object(self.world, "base", base):
                self.unchanged("restore", fails=message)
        self.step("restore", "--confirm", self.token("restore")[0])

    def test_restore_refuses_the_generation_that_the_source_already_has(self):
        self.step("close", "--cluster", "trove-db")
        close = self.record("close")
        close["clusters"]["trove-db"]["spec"]["plugins"][0]["parameters"]["serverName"] = f"trove-db-{TARGET}"
        original = (self.records / "close.json").read_text()
        (self.records / "close.json").write_text(json.dumps(close))
        self.unchanged("restore", fails="already archived under the new generation")
        (self.records / "close.json").write_text(original)
        self.world.row = TARGET
        self.step("restore", "--confirm", self.token("restore")[0], fails="already holds the new generation")
        self.assertNotIn("base backups", self.world.events)

    def test_restore_refuses_a_second_lost_database(self):
        self.step("close", "--cluster", "trove-db")
        with patch.dict(self.world.clusters):
            del self.world.clusters["keycloak-db"]
            self.unchanged("restore", fails="close both databases")
        # Argo CD or a person recreated it empty.
        with patch.dict(self.world.clusters["keycloak-db"]["metadata"], uid="recreated"):
            self.unchanged("restore", fails="close both databases")

    def test_restore_keeps_volumes_that_are_not_retained(self):
        self.step("close", "--cluster", "trove-db")
        self.world.volumes["pv-trove-db"] = ("trove-db-1", "claim-trove-db", "Delete")
        self.unchanged("restore", fails="not retained")

    def test_a_confirmation_names_one_exact_target(self):
        self.step("close", "--cluster", "trove-db")
        token, _ = self.token("restore")
        self.world.clusters["trove-db"]["metadata"]["uid"] = "another"
        self.unchanged("restore", "--confirm", token, fails="Nothing was deleted")

    def test_an_interrupted_deletion_and_creation_resume(self):
        self.step("close", "--cluster", "trove-db")
        token, _ = self.token("restore")
        for broken in ("kubectl_input", "wait_until_recovered"):
            with patch.object(recover.reset if broken == "kubectl_input" else recover, broken, side_effect=RuntimeError("connection lost")):
                self.step("restore", *(("--confirm", token) if broken == "kubectl_input" else ()), fails="connection lost")
        self.step("restore")
        self.assertEqual(self.world.events.count("create trove-db"), 1)
        self.assertEqual(self.world.events.count("delete trove-db"), 1)

    def test_a_failed_recovery_needs_another_confirmation(self):
        self.step("close", "--cluster", "trove-db")
        self.world.recovery_fails = True
        self.step("restore", "--confirm", self.token("restore")[0], fails="recovery of trove-db failed")
        self.world.recovery_fails = False
        token, output = self.token("restore")
        self.assertIn("restored-trove-db-1", output)
        self.step("restore", "--confirm", token)
        self.assertEqual([target["uid"] for target in self.record("restore")["databases"]["trove-db"]["removed"]],
                         ["uid-trove-db", "restored-trove-db-1"])

    def test_restore_does_not_replace_a_database_that_replaced_the_restored_one(self):
        self.restored()
        self.world.clusters["trove-db"]["metadata"]["uid"] = "another"
        self.unchanged("restore", fails="Another trove-db replaced the restored one. It cannot be recovered again in place. Nothing further is deleted. Stop and report it.")

    def test_an_unobserved_recovery_time_is_reported(self):
        self.world.recovery_log = ""
        self.reconciled()
        self.assertIsNone(self.record("restore")["databases"]["trove-db"]["last_transaction"])
        self.assertIn("not observed", self.step("verify"))
        self.assertEqual(self.recovered_to(), REACHED | {"last_transaction": None})

    def rebuilt(self, *names, source=SOURCE, target=TARGET):
        """The databases that the recovery bootstrap of a rebuilt runtime creates; the others start empty."""
        for name, live in self.world.clusters.items():
            document = recover.recovery_cluster(live, f"{name}-{source}") if name in names else live
            document["spec"]["plugins"][0]["parameters"]["serverName"] = f"{name}-{target}"
            document["metadata"]["uid"] = f"rebuilt-{name}"
            self.world.clusters[name] = document
        self.world.config["TROVE_DATABASE_GENERATION"] = target

    def rebuilt_later(self, source):
        """The runtime that held the generation TARGET was lost and rebuilt under OTHER. Returns the earlier records."""
        earlier = self.next_generation()
        self.world.enabled, self.world.children_paused = True, False
        self.rebuilt(*archive_generation.DATABASES, source=source, target=OTHER)
        return earlier

    def test_a_runtime_rebuilt_from_a_refused_recovery_does_not_close(self):
        self.refused("both")
        earlier = self.rebuilt_later(TARGET)
        arguments = ("close", "--cluster", "both", "--without-sign-in-record")
        for options in ((), ("--previous-records", str(earlier))):
            self.unchanged(*arguments, *options, fails="rebuild the runtime again under another new generation from the generation "
                           "of the original archives")
            with self.assertRaises(AssertionError):
                self.unchanged(*arguments, *options, fails="--repeat")
        self.assertEqual(list(self.records.iterdir()), [])

    def test_a_runtime_whose_rebuild_was_refused_closes_for_another_rebuild(self):
        self.reconciled("both")
        self.step("verify")
        self.step("open")
        earlier = self.rebuilt_later(TARGET)
        self.step("close", "--cluster", "both", "--previous-records", str(earlier), "--without-sign-in-record")
        self.step("restore", fails="did not follow timeline 2")
        refused = self.next_generation("44444444-4444-4444-8444-444444444444")
        arguments = ("close", "--cluster", "both")
        way = "without --previous-records and confirm the printed token"
        self.unchanged(*arguments, "--repeat", str(refused), fails=way)
        self.unchanged(*arguments, "--previous-records", str(refused), fails=way)
        # Its own archives have no base backup, and none is needed.
        self.assertNotIn(f"databases/trove-db-{OTHER}", self.world.archives)
        self.step(*arguments, "--confirm", self.token(*arguments)[0], "--without-sign-in-record")
        self.unchanged("restore", fails=f"trove-db-{OTHER} has no completed base backup")

    def test_a_runtime_rebuilt_from_a_completed_restore_needs_its_records_or_a_confirmation(self):
        for proven in (True, False):
            with self.subTest(proven=proven):
                self.setUp()
                self.reconciled("both")
                self.step("verify")
                self.step("open")
                earlier = self.rebuilt_later(TARGET)
                arguments = ("close", "--cluster", "both", "--without-sign-in-record")
                options = ("--previous-records", str(earlier)) if proven else ("--confirm", self.token(*arguments)[0])
                self.step(*arguments, *options)
                self.assertIs(self.record("close")["rebuilt"], True)
                for name in archive_generation.DATABASES:
                    self.world.histories[name] |= {"timeline": 3, "history": history((1, "0/6000000"), (2, "0/7000000"))}
                    self.world.wal[f"{name}-{OTHER}"] = ["00000003.history.gz"]
                self.step("restore")
                self.assertEqual(self.record("restore")["databases"]["trove-db"]["source"], f"trove-db-{TARGET}")

    def test_a_runtime_rebuilt_from_a_generation_without_a_restore_closes_without_a_question(self):
        self.refused("both")
        # The original archives belong to a first setup.
        self.rebuilt_later(SOURCE)
        self.step("close", "--cluster", "both", "--without-sign-in-record")

    def test_a_rebuilt_runtime_requires_both_databases_from_their_archives(self):
        for restored in archive_generation.DATABASES:
            self.setUp()
            self.rebuilt(restored)
            for selected in ("trove-db", "keycloak-db", "both"):
                with self.subTest(restored=restored, selected=selected):
                    self.unchanged("close", "--cluster", selected, fails="restores both databases")
            self.world.pods = {name: [] for name in self.world.pods}
            self.unchanged("verify", fails=f"{restored} was created from an archive")
        self.setUp()
        self.rebuilt(*archive_generation.DATABASES)
        for selected in archive_generation.DATABASES:
            self.unchanged("close", "--cluster", selected, fails="restores both databases")
        self.world.row = None
        self.unchanged("reconcile", fails="needs close and restore")

    def test_a_rebuilt_runtime_adopts_the_databases_that_its_bootstrap_restored(self):
        self.sign_in_record()
        (self.records / "close.json").unlink()
        self.world.enabled, self.world.children_paused = True, False
        self.rebuilt(*archive_generation.DATABASES)
        self.world.internal, self.world.replicas["trove-server"], self.world.suspended = True, 0, True
        self.world.pods["trove-server"] = []
        first = self.record("sign-in-record")
        self.step("close", "--cluster", "both")
        # Its Keycloak already runs on restored data, so it is not a source for the record.
        self.assertEqual(self.record("sign-in-record"), first)
        self.world.bootstraps = {name: f"{name}-{SOURCE}" for name in archive_generation.DATABASES}
        self.step("restore")
        self.assertFalse([event for event in self.world.events if event.startswith(("delete", "create"))])
        self.step("sign-in-reset")
        self.step("reconcile")
        self.step("verify")
        self.assertEqual(self.proof()["databases"]["keycloak-db"]["uid"], "rebuilt-keycloak-db")
        # Without public access the server waits for the activation.
        self.world.events.clear()
        self.assertIn("run the cluster stage", self.step("open"))
        self.assertEqual(self.world.events, ["release sync"])
        self.assertEqual((self.world.replicas["trove-server"], self.world.suspended), (0, True))

    # Sign-in

    def test_a_repeated_close_after_the_restore_takes_no_other_record(self):
        self.restored("keycloak-db")
        first = self.record("sign-in-record")
        self.world.realms["trove"]["users"] = {}
        self.step("close", "--cluster", "keycloak-db")
        self.assertEqual(self.record("sign-in-record"), first)

    def test_sign_in_reset_keeps_an_account_that_registered_after_the_record(self):
        self.restored("keycloak-db")
        self.world.realms["trove"]["users"] |= {DELETED: True, NEW: True, OTHER: True}
        self.world.created = {DELETED: CLOCK * 1000 - 1, NEW: CLOCK * 1000, OTHER: None}
        self.assertIn("Kept 2 accounts", self.step("sign-in-reset"))
        self.assertEqual(set(self.world.realms["trove"]["users"]), {KEPT, DISABLED, NEW, OTHER})
        result = self.record("sign-in-reset")["realms"]["trove"]
        self.assertEqual((result["deleted_again"], result["kept_as_newer"]), ([DELETED], sorted([NEW, OTHER])))

    def test_sign_in_reset_applies_the_record_and_ends_every_session(self):
        self.restored("keycloak-db")
        for state in self.world.realms.values():
            state["users"] = {KEPT: True, DISABLED: True, DELETED: True}
        self.step("sign-in-reset")
        for state in self.world.realms.values():
            self.assertEqual(state, {"users": {KEPT: True, DISABLED: False}, "sessions": 0, "not_before": CLOCK})
        record = self.record("sign-in-reset")
        self.assertEqual((record["with_record"], record["cutoff"], record["lifespan"]), (True, CLOCK, 300))
        self.assertEqual(record["realms"]["trove"], {
            "deleted_again": [DELETED], "kept_as_newer": [], "disabled_again": [DISABLED], "disabled_but_missing": []})
        # An account that appeared after the first run is new.
        self.world.realms["trove"]["users"][NEW] = True
        self.step("sign-in-reset")
        self.assertIn(NEW, self.world.realms["trove"]["users"])

    def test_sign_in_reset_names_disabled_accounts_that_the_restore_lacks(self):
        self.restored("keycloak-db")
        self.world.realms["trove"]["users"] = {KEPT: True}
        self.assertIn("lack 1 disabled accounts", self.step("sign-in-reset"))
        self.assertEqual(self.record("sign-in-reset")["realms"]["trove"]["disabled_but_missing"], [DISABLED])

    def test_sign_in_reset_without_a_record_handles_no_account(self):
        self.world.keycloak_answers = False
        self.step("close", "--cluster", "keycloak-db", "--without-sign-in-record")
        self.step("restore", "--confirm", self.token("restore")[0])
        self.world.keycloak_answers = True
        self.world.realms["trove"]["users"][DELETED] = True
        self.assertIn("Review the accounts by hand", self.step("sign-in-reset"))
        self.assertIn(DELETED, self.world.realms["trove"]["users"])
        self.assertIs(self.record("sign-in-reset")["with_record"], False)

    def test_the_accounts_of_an_empty_replacement_delete_nothing(self):
        # Argo CD recreated the lost database empty, and Keycloak imported its realms without accounts.
        self.world.clusters["keycloak-db"]["status"]["systemID"] = "9" * 19
        accounts = {realm: state["users"] for realm, state in self.world.realms.items()}
        for state in self.world.realms.values():
            state["users"] = {}
        self.restored("keycloak-db")
        for realm, state in self.world.realms.items():
            state["users"] = dict(accounts[realm])
        self.unchanged("sign-in-reset", fails="describes another database")
        self.step("sign-in-reset", "--without-sign-in-record")
        self.assertEqual({realm: state["users"] for realm, state in self.world.realms.items()}, accounts)
        self.assertIs(self.record("sign-in-reset")["with_record"], False)

    def test_close_keeps_the_record_of_the_lost_database(self):
        self.sign_in_record()
        first = self.record("sign-in-record")
        self.world.clusters["keycloak-db"]["status"]["systemID"] = "9" * 19
        self.world.realms["trove"]["users"] = {}
        self.world.pods["keycloak"] = ["Running"]
        self.step("close", "--cluster", "keycloak-db")
        self.assertEqual(self.record("sign-in-record"), first)

    def test_sign_in_reset_refuses_without_its_requirements(self):
        self.unchanged("sign-in-reset", fails="Run close first")
        self.step("close", "--cluster", "keycloak-db")
        self.unchanged("sign-in-reset", fails="Run restore")
        self.step("restore", "--confirm", self.token("restore")[0])
        saved = (self.records / "sign-in-record.json").read_text()
        (self.records / "sign-in-record.json").unlink()
        self.unchanged("sign-in-reset", fails="sign-in record is missing")
        (self.records / "sign-in-record.json").write_text(saved)
        self.world.logout_works = False
        self.step("sign-in-reset", fails="still has sessions")
        self.assertFalse((self.records / "sign-in-reset.json").exists())

    def test_sign_in_reset_requires_a_restored_keycloak_database(self):
        self.restored()
        self.unchanged("sign-in-reset", fails="was not restored")

    # reconcile

    def test_reconcile_runs_the_operator_job_first_and_only_while_closed(self):
        self.restored()
        with patch.dict(self.world.pods, {"trove-server": ["Running"]}):
            self.unchanged("reconcile", fails="not closed any more")
        self.step("reconcile")
        self.assertEqual(self.world.events[-2:], ["job trove-database-operator-restore", "job trove-restore-reconcile"])
        self.assertEqual((self.world.row, self.record("reconcile")["settled_reservations"]), (TARGET, 3))
        events = len(self.world.events)
        self.step("reconcile")
        self.assertEqual(len(self.world.events), events)
        self.world.row = SOURCE
        self.unchanged("reconcile", fails="lost its reconciled generation")

    def test_the_jobs_of_a_restore_get_the_role_credentials_only_where_they_are_used(self):
        world = World()
        with patch.object(recover, "get", world.get):
            pods = [recover.operator_template(), recover.reconcile_template(OPERATOR, f"reset={'a' * 64}")]
        for pod, containers in zip(pods, ("initialize-schema,grants", "reconcile")):
            self.assertEqual(pod["metadata"], {"labels": {"app": recover.DATABASE_OPERATOR},
                                               "annotations": {"eks.amazonaws.com/skip-containers": containers}})

    def test_reconcile_comes_after_the_restore_and_the_sign_in_reset(self):
        self.step("close", "--cluster", "both")
        self.unchanged("reconcile", fails="Run restore")
        self.step("restore", "--confirm", self.token("restore")[0])
        self.unchanged("reconcile", fails="Run sign-in-reset")

    def test_reconcile_runs_a_failed_operator_job_again(self):
        # Sync is held from close to open, so Argo CD cannot replace the failed Job.
        for selected in ("trove-db", "keycloak-db"):
            self.setUp()
            self.world.jobs[recover.DATABASE_OPERATOR]["status"] = complete("Failed")
            self.restored(selected)
            if selected == "keycloak-db":
                self.step("sign-in-reset")
            self.world.job_fails = True
            for _ in range(2):
                self.step("reconcile", fails="Job trove-database-operator-restore-x failed")
            self.world.job_fails = False
            self.step("reconcile")
            self.assertEqual(self.world.events[-2:], ["job trove-database-operator-restore", "job trove-restore-reconcile"])

    def test_reconcile_waits_for_the_sessions_of_other_logins(self):
        self.restored()
        self.world.answers[SESSIONS] = "1"
        self.step("reconcile", fails="still has a session")
        self.assertNotIn("job trove-restore-reconcile", self.world.events)
        answers = iter("210")
        query = self.world.query
        with patch.object(self.world, "query", lambda arguments: next(answers) if arguments[-1].startswith(SESSIONS) else query(arguments)):
            self.step("reconcile")

    def test_reconcile_records_only_a_successful_job(self):
        self.restored()
        self.world.job_fails = True
        self.step("reconcile", fails="failed")
        self.world.job_fails = False
        with patch.object(self.world, "query", lambda arguments, query=self.world.query: "\n" if arguments[-1] == (
                "SELECT id FROM database_generation") else query(arguments)):
            self.step("reconcile", fails="does not hold the configured generation")
        event = self.world.audits[TARGET]
        for change in ({"operator": None}, {"result": None}, {"result": "erased-jobs/2/settled-reservations/3"}):
            with patch.dict(event, change):
                self.step("reconcile", fails="no audit event of this reconcile")
        with patch.dict(self.world.audits, clear=True):
            self.step("reconcile", fails="no audit event of this reconcile")
        self.assertFalse((self.records / "reconcile.json").exists())

    def audited(self, *names):
        """The audit event names the operator and a retained copy of exactly these records."""
        event = self.world.audits[TARGET]
        records = dict(entry.split("=") for entry in event["result"].split("/")[-1].split(","))
        self.assertEqual(list(records), list(names))
        for name, digest in records.items():
            path = self.records / f"audited-{name}-{digest}.json"
            self.assertEqual((hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_mode & 0o777), (digest, 0o600))
        self.assertEqual(self.record("reconcile")["audit"], {"operator": event["operator"], "records": event["result"].split("/")[-1]})
        return event["operator"], {name: self.record(f"audited-{name}-{digest}") for name, digest in records.items()}

    def test_the_audit_event_names_the_operator_and_the_records_of_a_restore(self):
        self.operator = COLLEAGUE
        self.restored("both")
        self.operator = OPERATOR
        self.step("sign-in-reset")
        reset_record = self.record("sign-in-reset")
        self.unchanged("reconcile", "--reset-record", str(self.records / "reset.json"), fails="A restore has no reset record")
        self.step("reconcile")
        operator, records = self.audited("close", "restore", "sign-in-record", "sign-in-reset")
        # Each record names who performed its step.
        self.assertEqual((operator, records["restore"]["operator"], records["sign-in-reset"]["operator"]), (OPERATOR, COLLEAGUE, OPERATOR))
        # A repeated step replaces its record, and the audit event still names a retained one.
        self.clock += 1
        self.operator = COLLEAGUE
        self.step("sign-in-reset")
        self.assertNotEqual(self.record("sign-in-reset"), reset_record)
        self.assertEqual(self.audited("close", "restore", "sign-in-record", "sign-in-reset")[1]["sign-in-reset"], reset_record)

    def test_a_repeated_reconcile_reports_the_first_audit_event(self):
        self.restored()
        with patch.object(recover, "audited", side_effect=RuntimeError("connection lost")):
            self.step("reconcile", fails="connection lost")
        self.operator = COLLEAGUE
        self.step("reconcile")
        self.assertEqual(self.audited("close", "restore")[0], OPERATOR)
        self.assertEqual(self.record("reconcile")["erased_jobs"], 2)

    def test_reconcile_of_a_new_database_requires_the_records_that_led_to_it(self):
        self.first_setup()
        proof = self.records / "data-authority.json"
        proof.unlink()
        self.unchanged("reconcile", fails="pass its inventory record as --reset-record")
        proof.write_text(json.dumps({"environment": "dev", "archive_generation": TARGET, "mode": "retained-restored"}))
        self.unchanged("reconcile", fails="pass its inventory record as --reset-record")
        path = self.reset_record(deleted=None)
        self.unchanged("reconcile", "--reset-record", str(path), fails="shows no completed deletion")
        self.step("reconcile", "--reset-record", str(self.reset_record()))
        self.assertEqual(self.audited("reset")[0], OPERATOR)

    def reset_record(self, **changes):
        path = self.records / "reset.json"
        path.write_text(json.dumps({"kind": "new-generation", "account": ACCOUNT, "environment": "dev", "archive_generation": TARGET,
                                    "keycloak_db_uid": "uid-keycloak-db", "deleted": {"revision": "a" * 40}} | changes))
        return path

    def first_setup(self):
        for name, live in self.world.clusters.items():
            live["spec"]["plugins"][0]["parameters"]["serverName"] = f"{name}-{TARGET}"
        self.world.row, self.world.config["TROVE_DATABASE_GENERATION"] = None, TARGET
        (self.records / "data-authority.json").write_text(
            json.dumps({"environment": "dev", "archive_generation": TARGET, "mode": "fresh-empty"}))

    def test_reconcile_of_a_new_database_stops_and_starts_the_server_itself(self):
        self.first_setup()
        self.step("reconcile")
        self.assertEqual(self.world.events, [
            "hold sync", "scale trove-server 0", "cleanup suspended True", "job trove-restore-reconcile",
            "scale trove-server 2", "cleanup suspended False", "release sync"])
        self.assertEqual(self.world.row, TARGET)

    def test_reconcile_of_an_internal_site_starts_no_server(self):
        self.first_setup()
        self.world.internal, self.world.replicas["trove-server"], self.world.suspended = True, 0, True
        self.world.pods["trove-server"] = []
        self.step("reconcile")
        self.assertEqual(self.world.events[-2:], ["job trove-restore-reconcile", "release sync"])
        self.assertEqual((self.world.row, self.world.replicas["trove-server"], self.world.suspended), (TARGET, 0, True))

    def test_an_interrupted_reconcile_of_a_new_database_resumes(self):
        self.first_setup()
        self.world.job_fails = True
        self.step("reconcile", fails="failed")
        self.assertEqual(self.world.replicas["trove-server"], 0)
        self.world.job_fails = False
        self.step("reconcile")
        self.assertEqual((self.world.replicas["trove-server"], self.world.enabled), (2, True))

    def test_reconcile_refuses_an_empty_replacement_of_a_lost_database(self):
        # The environment served this generation, and Argo CD created the lost trove-db again. The records directory is new.
        self.first_setup()
        live = self.world.clusters["trove-db"]
        for values, change in ((live["status"], {"conditions": []}), (self.world.answers, {"SELECT last_failed_time": "f"}),
                               (live["spec"]["plugins"][0]["parameters"], {"serverName": f"trove-db-{SOURCE}"})):
            with self.subTest(change=change), patch.dict(values, change):
                self.unchanged("reconcile", fails="needs close and restore")
        self.assertEqual((self.world.row, [path.name for path in self.records.iterdir()]), (None, ["data-authority.json"]))

    def test_reconcile_without_a_restore_refuses_other_data(self):
        self.unchanged("reconcile", fails="Apply the cluster stage")
        self.first_setup()
        self.world.row = SOURCE
        self.unchanged("reconcile", fails="run close first")
        self.world.row = None
        with patch.object(self.world, "enabled", False), patch.object(self.world, "children_paused", True):
            self.unchanged("reconcile", fails="held without a record")
        self.world.jobs[recover.DATABASE_OPERATOR]["status"] = {"active": 1}
        self.unchanged("reconcile", fails="has not finished")

    def test_reconcile_of_a_new_database_requires_a_completed_operator_job_before_it_holds_sync(self):
        self.first_setup()
        self.world.jobs[recover.DATABASE_OPERATOR]["status"] = complete("Failed")
        for _ in range(2):
            self.unchanged("reconcile", fails="has failed. Correct the cause and start a sync")
            self.assertEqual([path.name for path in self.records.iterdir()], ["data-authority.json"])
            self.assertTrue(self.world.enabled)
            self.assertIsNone(self.world.row)
        # Once this run holds sync, only the tool can repeat a failed Job.
        self.world.jobs[recover.DATABASE_OPERATOR]["status"] = complete()
        with patch.object(recover, "wait_for_no_sessions", side_effect=RuntimeError("connection lost")):
            self.step("reconcile", fails="connection lost")
        self.assertEqual(self.record("reconcile")["phase"], "stopped")
        self.world.jobs[recover.DATABASE_OPERATOR]["status"] = complete("Failed")
        with patch.object(recover, "held", return_value=False):
            self.step("reconcile", fails="sync is not held")
        self.assertNotIn("job trove-database-operator-restore", self.world.events)
        self.step("reconcile")
        self.assertIn("job trove-database-operator-restore", self.world.events)

    # verify

    def test_verify_writes_the_data_authority_of_the_restored_databases(self):
        self.reconciled("both")
        self.step("verify")
        record = self.proof()
        self.assertEqual(record["reconciled"], {"erased_jobs": 2, "settled_reservations": 3})
        self.assertEqual(record["databases"]["trove-db"], {
            "uid": "restored-trove-db-1", "system_identifier": "7" * 19, "recovered_from": f"trove-db-{SOURCE}",
            "recovered_to": REACHED})
        first = (self.records / "data-authority.json").read_bytes()
        self.step("verify")
        self.assertEqual((self.records / "data-authority.json").read_bytes(), first)

    def test_a_confirmation_outside_dev_is_entered_at_a_terminal(self):
        arguments = ["--environment", "staging", "--records", str(self.records), "restore", "--confirm", "0" * 16]
        with patch("sys.stdin", io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(recover.main(arguments), 1)
        self.assertIn("at a terminal", errors.getvalue())

    def test_verify_refuses_every_open_fact(self):
        self.restored("both")
        self.unchanged("verify", fails="Run reconcile first")
        self.step("sign-in-reset")
        self.step("reconcile")
        trove, keycloak = self.world.clusters["trove-db"], self.world.clusters["keycloak-db"]
        parameters = keycloak["spec"]["plugins"][0]["parameters"]
        for values, change, message in (
                (self.world.__dict__, {"row": SOURCE}, "Run reconcile first"),
                (self.world.config, {"TROVE_DATABASE_GENERATION": SOURCE}, "Run reconcile first"),
                (self.world.realms["trove"], {"sessions": 1}, "has sessions"),
                (trove["metadata"], {"uid": "another"}, "Another trove-db"),
                (keycloak["metadata"], {"uid": "another"}, "Another keycloak-db"),
                (trove["status"], {"systemID": None}, "no PostgreSQL system identifier"),
                (self.world.answers, {"system": "9" * 19}, "another PostgreSQL system"),
                (parameters, {"serverName": f"keycloak-db-{SOURCE}"}, "does not write its new archive"),
                (self.world.answers, {"SELECT last_failed_time": "f"}, "does not archive"),
                (keycloak["status"], {"conditions": []}, "does not archive"),
                (keycloak["metadata"], {"annotations": {recover.SKIP_EMPTY_ARCHIVE_CHECK: "enabled"}}, "turns off the check"),
                (self.world.__dict__, {"backup_phase": "running"}, "in time: trove-db: trove-db-backup running; keycloak-db: keycloak-db-backup running. Repeat verify"),
                (self.world.__dict__, {"backup_phase": "failed"}, "trove-db-backup failed. Repeat the finishing reset"),
                # Every phase but the unfinished ones and completed is a failure, as for the observer.
                (self.world.__dict__, {"backup_phases": {"keycloak-db": "invalid backup definition"}},
                 "keycloak-db-backup invalid backup definition. Repeat the finishing reset"),
                (self.world.__dict__, {"backup_phases": {"trove-db": "walArchivingFailing"}}, "trove-db-backup walArchivingFailing"),
                (self.world.__dict__, {"backups": ["trove-db"]}, "No base backup of keycloak-db"),
                (self.world.__dict__, {"root_generation": OTHER}, "does not render"),
                (self.world.__dict__, {"bootstraps": {"trove-db": f"trove-db-{SOURCE}"}}, "does not render"),
                (self.world.__dict__, {"clusters": {"trove-db": trove}}, "keycloak-db does not exist")):
            with self.subTest(message=message, change=list(change)), patch.dict(values, change):
                self.unchanged("verify", fails=message)
        self.assertFalse((self.records / "data-authority.json").exists())
        self.step("verify")

    # The end of a recovery

    def recovered_to(self):
        return self.proof()["databases"]["trove-db"]["recovered_to"]

    def ended(self, *entries, timeline=2, **options):
        self.world.histories["trove-db"] |= {"timeline": timeline, "history": history(*entries, **options)}

    def archived(self, *keys, server=f"trove-db-{SOURCE}"):
        self.world.wal[server] = list(keys)

    def test_a_missing_segment_ends_the_restore_before_anything_else_changes(self):
        self.step("close", "--cluster", "trove-db")
        self.ended((1, "0/4000000"))
        self.archived(*(segment(1, number) for number in (1, 2, 3, 5)))
        self.step("restore", "--confirm", self.token("restore")[0], fails="was not accepted")
        self.assertEqual(self.world.events[-1], "create trove-db")
        self.assertIs(self.record("restore")["complete"], False)
        self.unchanged("sign-in-reset", fails="Run restore until it completes first")
        self.unchanged("reconcile", fails="Run restore until it completes first")
        self.unchanged("verify", fails="Run restore until it completes first")

    def test_the_operator_accepts_the_exact_end_of_a_recovery(self):
        self.step("close", "--cluster", "trove-db")
        self.ended((1, "0/4000000"))
        self.archived(*(segment(1, number) for number in (1, 2, 3, 5)))
        deletion = self.token("restore")[0]
        self.step("restore", "--confirm", deletion, fails="was not accepted")
        for token in (deletion, "0" * 16):
            self.unchanged("restore", "--confirm", token, fails="was not accepted")
        token, output = self.token("restore")
        for text in ("0/4000000", f"trove-db-{SOURCE}", segment(1, 5)):
            self.assertIn(text, output)
        self.step("restore", "--confirm", token)
        self.world.bootstraps = {"trove-db": f"trove-db-{SOURCE}"}
        self.step("reconcile")
        # verify asks again, and another file in the archive needs another confirmation.
        self.unchanged("verify", fails="was not accepted")
        self.assertFalse((self.records / "data-authority.json").exists())
        with patch.dict(self.world.wal, {f"trove-db-{SOURCE}": [segment(1, number) for number in (3, 5, 6)]}):
            self.unchanged("verify", "--confirm", token, fails="was not accepted")
        self.assertIn("accepted position before 1 later files", self.step("verify", "--confirm", token))
        key = f"databases/trove-db-{SOURCE}/wals/{segment(1, 5)}"
        accepted = REACHED | {"lsn": "0/4000000", "archive_end": "accepted", "later_files": {
            "count": 1, "first": key, "last": key, "sha256": hashlib.sha256(key.encode()).hexdigest()}}
        self.assertEqual(self.recovered_to(), accepted)
        self.step("verify", "--confirm", token)
        self.assertEqual(self.recovered_to(), accepted)
        self.step("open")
        self.assertEqual(self.record("open")["recovered_to"], {"trove-db": accepted})

    def test_verify_compares_the_end_with_the_segments_of_the_newest_timeline(self):
        self.reconciled()
        # A full segment that holds the end is not a later one, and an end on a boundary leaves the next segment unread.
        for end, first in (("0/6000000", 6), ("0/6000001", 7), ("0/6FFFFFF", 7), ("0/7000000", 7), ("1/0", 256), ("1/1", 257)):
            self.ended((1, end))
            for number, refused in ((first - 1, False), (first, True), (first + 300, True)):
                with self.subTest(end=end, number=number):
                    self.archived(segment(1, 1), segment(1, number))
                    if refused:
                        self.unchanged("verify", fails="was not accepted")
                    else:
                        self.step("verify")
                        self.assertEqual(self.recovered_to(), REACHED | {"lsn": end})

    def test_verify_reads_every_name_of_the_archive(self):
        self.reconciled()
        for suffix in ("", ".gz", ".bz2", ".xz", ".snappy", ".zst", ".lz4"):
            self.archived(segment(1, 5, suffix), segment(1, 6, f".partial{suffix}"), segment(1, 9, f".00000028.backup{suffix}"))
            self.step("verify")
            self.archived(segment(1, 5, suffix), segment(1, 6, suffix))
            self.unchanged("verify", fails="was not accepted")
        for key in (segment(1, 6, ".gz.tmp"), segment(1, 6, ".partial.00000028.backup"), segment(1, 6, ".br"), "00000002.history.part",
                    segment(1, 6).split("/")[1], "0000000100000000/00000002.history", "0000000100000001/" + segment(1, 6).split("/")[1],
                    "0000000100000000/000000010000000000000100", segment(1, 6).lower().replace("0006", "000a"), ""):
            with self.subTest(key=key):
                self.archived(segment(1, 5), key)
                self.unchanged("verify", "--confirm", "0" * 16, fails="unknown name")

    def test_verify_requires_that_the_recovery_followed_the_newest_timeline(self):
        self.reconciled()
        message = "did not follow timeline 2"
        self.archived(segment(1, 5), "00000002.history.gz")
        self.unchanged("verify", fails=message)
        self.archived(segment(1, 5), segment(2, 6))
        self.unchanged("verify", fails=message)
        # The recovery missed timeline 2 and gave its number to its own one. A failover then added an entry for it.
        self.ended((1, "0/6000000"), (2, "0/9000000"), timeline=3)
        self.unchanged("verify", fails=message)
        self.archived(segment(3, 8), "00000003.history.gz", server=f"trove-db-{TARGET}")
        self.step("verify")
        self.assertEqual(self.recovered_to(), REACHED | {"timeline": 2, "lsn": "0/9000000"})
        self.archived()
        self.unchanged("verify", fails="did not follow timeline None")

    def test_verify_checks_the_ancestors_up_to_their_switch(self):
        self.reconciled()
        self.archived("00000003.history.gz", server=f"trove-db-{TARGET}")
        self.ended((1, "0/6000100"), (2, "0/8000000"), timeline=3)
        # The former primary continued on timeline 1 after the switch.
        self.archived(segment(1, 5), segment(1, 6), segment(1, 7), segment(1, 20), "00000002.history.gz", segment(2, 6), segment(2, 7))
        self.step("verify")
        # A gap on timeline 1 ended the recovery before the switch, and no segment of timeline 2 was archived.
        self.ended((1, "0/6000100"), (2, "0/4000000"), timeline=3)
        self.archived(segment(1, 3), segment(1, 5), segment(1, 7), "00000002.history.gz")
        token, output = self.token("verify")
        self.assertIn(segment(1, 5), output)
        self.assertNotIn(segment(1, 7), output)
        self.step("verify", "--confirm", token)

    def test_a_failover_after_the_restore_keeps_the_end_of_the_recovery(self):
        self.reconciled()
        self.ended((1, "0/6000000"), (2, "0/9000000"), timeline=3)
        self.step("verify")
        self.assertEqual(self.recovered_to(), REACHED)
        self.archived(segment(1, 5), segment(1, 6))
        self.unchanged("verify", fails="was not accepted")

    def test_a_recovery_target_is_refused(self):
        self.step("close", "--cluster", "trove-db")
        token = self.token("restore")[0]
        self.ended((1, "0/6000000"), reason="before 2026-12-20 10:00:00+00")
        self.step("restore", "--confirm", token, fails="stopped at a target .before 2026")
        self.ended((1, "0/6000000"))
        self.step("restore")
        self.world.bootstraps = {"trove-db": f"trove-db-{SOURCE}"}
        self.step("reconcile")
        self.ended((1, "0/6000000"), reason="reached consistency")
        self.unchanged("verify", "--confirm", "0" * 16, fails="stopped at a target")

    def test_a_restore_record_of_an_earlier_version_is_refused(self):
        self.reconciled()
        record = self.record("restore")
        record["databases"]["trove-db"]["recovered_to"] = record["databases"]["trove-db"].pop("last_transaction")
        (self.records / "restore.json").write_text(json.dumps(record))
        for step in ("verify", "restore"):
            self.unchanged(step, fails="form of an earlier version")

    def test_the_confirmation_covers_every_later_file(self):
        self.reconciled()
        self.archived(*(segment(1, number) for number in range(1, 20)))
        token, output = self.token("verify")
        for text in (segment(1, 6), segment(1, 19), '"count": 14'):
            self.assertIn(text, output)
        self.assertNotIn(segment(1, 10), output)
        # The same count, first and last file with another one between them.
        self.archived(*(segment(1, number, ".zst" if number == 10 else ".gz") for number in range(1, 20)))
        self.unchanged("verify", "--confirm", token, fails="was not accepted")

    # Repeating a refused recovery

    def later(self, selected="trove-db"):
        """Archives whose fifth segment the recovery reached no more, because it could not fetch the fourth."""
        for name in archive_generation.DATABASES:
            if selected in (name, "both"):
                self.world.histories[name] = {"timeline": 2, "segment_size": SEGMENT, "history": history((1, "0/4000000"))}

    def refused(self, selected="trove-db", *options):
        """A restore under the generation TARGET whose end was refused."""
        self.step("close", "--cluster", selected, *options)
        self.later(selected)
        self.step("restore", "--confirm", self.token("restore")[0], fails="was not accepted")

    def next_generation(self, generation=OTHER):
        """The infrastructure stage recorded another generation. Returns the records of the earlier one."""
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        earlier, self.records = self.records, Path(directory.name)
        self.outputs["archive_generation"] = self.world.root_generation = generation
        for name in archive_generation.DATABASES:
            self.world.wal[f"{name}-{generation}"] = ["00000002.history.gz", segment(2, 6)]
        return earlier

    def recovered(self):
        """The next recovery fetches every segment."""
        for name in archive_generation.DATABASES:
            self.world.histories[name] = {"timeline": 2, "segment_size": SEGMENT, "history": history((1, "0/6000000"))}

    def repeat(self, earlier, selected="trove-db", *options):
        arguments = ("close", "--cluster", selected, "--repeat", str(earlier), *options)
        token, output = self.token(*arguments)
        self.step(*arguments, "--confirm", token)
        return output

    def test_a_refused_recovery_is_repeated_from_its_original_archive(self):
        self.world.replicas["trove-server"] = 3
        self.refused("both")
        earlier, archive = self.next_generation(), copy.deepcopy(self.world.wal)
        output = self.repeat(earlier, "both")
        for name in archive_generation.DATABASES:
            for text in (f"restored-{name}-1", f"{name}-{TARGET}", f"{name}-{SOURCE}"):
                self.assertIn(text, output)
        self.assertNotIn("discarded", output)
        close = self.record("close")
        self.assertEqual(close["sources"], {name: f"{name}-{SOURCE}" for name in archive_generation.DATABASES})
        self.assertEqual(close["repeats"]["generation"], TARGET)
        self.recovered()
        self.world.bootstraps = {name: close["sources"][name] for name in archive_generation.DATABASES}
        self.step("restore", "--confirm", self.token("restore")[0])
        for name in archive_generation.DATABASES:
            live = self.world.clusters[name]
            self.assertEqual((live["metadata"]["uid"], recover.origin(live), recover.archive_server(live)),
                             (f"restored-{name}-2", f"{name}-{SOURCE}", f"{name}-{OTHER}"))
            self.assertNotIn(TARGET, json.dumps(live["spec"]))
            self.assertLessEqual({f"pv-{name}", f"pv-{name}-1", f"pv-{name}-2"}, set(self.world.volumes))
        self.assertEqual(self.world.wal, archive)
        for step in ("sign-in-reset", "reconcile", "verify", "open"):
            self.step(step)
        self.assertEqual(json.loads((self.records / "data-authority.json").read_text())["databases"]["trove-db"]["recovered_to"], REACHED)
        self.assertEqual(self.world.replicas["trove-server"], 3)

    def test_a_repeat_after_verify_refused_names_what_it_discards(self):
        self.reconciled("keycloak-db")
        self.later("keycloak-db")
        self.unchanged("verify", fails="was not accepted")
        since = self.record("sign-in-reset")["recorded_at"]
        self.world.realms["trove"]["users"] = {NEW: True}
        first, earlier = self.record("sign-in-record"), self.next_generation()
        self.assertIn(since, self.repeat(earlier, "keycloak-db"))
        self.assertEqual(self.record("sign-in-record")["realms"], first["realms"])
        self.assertEqual(self.record("sign-in-record")["clock"], first["clock"])
        self.assertIs(self.record("close")["sign_in_record"], True)
        self.assertEqual((self.world.replicas["keycloak"], self.world.pods["keycloak"]), (0, []))
        self.recovered()
        self.step("restore", "--confirm", self.token("restore")[0])
        # The kept database moves on from the archive of the refused generation.
        self.assertEqual(recover.archive_server(self.world.clusters["trove-db"]), f"trove-db-{OTHER}")

    def test_a_repeat_names_an_interrupted_sign_in_reset(self):
        self.reconciled("keycloak-db")
        self.later("keycloak-db")
        (self.records / "sign-in-reset.json").unlink()
        self.assertIn("since an interrupted sign-in-reset", self.repeat(self.next_generation(), "keycloak-db"))

    def test_a_repeat_requires_the_sign_in_record_or_an_explicit_choice(self):
        self.world.keycloak_answers = False
        self.refused("keycloak-db", "--without-sign-in-record")
        self.world.keycloak_answers = True
        earlier = self.next_generation()
        self.unchanged("close", "--cluster", "keycloak-db", "--repeat", str(earlier), fails="has no sign-in record")
        self.repeat(earlier, "keycloak-db", "--without-sign-in-record")
        self.assertIs(self.record("close")["sign_in_record"], False)
        self.assertFalse((self.records / "sign-in-record.json").exists())

    def test_a_repeat_changes_nothing_without_the_token_of_its_targets(self):
        self.refused()
        earlier = self.next_generation()
        arguments = ("close", "--cluster", "trove-db", "--repeat", str(earlier))
        token = self.token(*arguments)[0]
        self.unchanged(*arguments, "--confirm", "0" * 16, fails="Nothing was changed")
        self.world.clusters["trove-db"]["metadata"]["uid"] = "another"
        record = json.loads((earlier / "restore.json").read_text())
        record["databases"]["trove-db"]["uid"] = "another"
        (earlier / "restore.json").write_text(json.dumps(record))
        self.assertNotEqual(self.token(*arguments)[0], token)
        self.unchanged(*arguments, "--confirm", token, fails="Nothing was changed")
        self.assertEqual(list(self.records.iterdir()), [])

    def test_a_repeat_refuses_every_other_state(self):
        self.refused()
        earlier = self.next_generation()
        arguments = ("close", "--cluster", "trove-db", "--repeat", str(earlier))
        live, archives = self.world.clusters["trove-db"], self.world.archives

        def changed(name, change):
            record = json.loads((earlier / f"{name}.json").read_text())
            change(record)
            return record

        opened = {"environment": "dev", "archive_generation": TARGET, "phase": "opening"}
        for name, record, message in (
                ("close", changed("close", lambda record: record.update(phase="closing")), "no completed recovery"),
                ("close", changed("close", lambda record: record.update(rebuilt=True)), "rebuilt runtime"),
                ("close", changed("close", lambda record: record.update(archive_generation=OTHER)), "does not belong to an earlier generation"),
                ("close", changed("close", lambda record: record.update(environment="staging")), "another environment"),
                ("close", {}, "holds no close record"),
                ("restore", None, "no completed recovery"),
                ("restore", changed("restore", lambda record: record["databases"]["trove-db"].update(phase="creating")), "no completed recovery"),
                ("restore", changed("restore", lambda record: record.update(archive_generation=SOURCE)), "another environment or archive generation"),
                ("open", opened, "was opened"), ("open", opened | {"phase": "open"}, "was opened")):
            path = earlier / f"{name}.json"
            original = path.read_text() if path.exists() else None
            with self.subTest(name=name, message=message):
                path.unlink(missing_ok=True)
                if record is not None:
                    path.write_text(json.dumps(record))
                self.unchanged(*arguments, fails=message)
            path.unlink(missing_ok=True)
            if original is not None:
                path.write_text(original)
        self.unchanged("close", "--cluster", "keycloak-db", "--repeat", str(earlier), fails="covers every database of the earlier generation: trove-db")
        plugin, external = live["spec"]["plugins"][0]["parameters"], live["spec"]["externalClusters"][0]["plugin"]["parameters"]
        for values, change, message in (
                (live["metadata"], {"uid": "another"}, "replaced the one that the earlier generation restored. It cannot be recovered "
                 "again in place. Nothing further is deleted. Stop and report it."),
                (plugin, {"serverName": f"trove-db-{SOURCE}"}, "is not the database"),
                (plugin, {"serverName": f"trove-db-{OTHER}"}, "restores both databases"),
                (external, {"serverName": f"trove-db-{TARGET}"}, "is not the database"),
                (self.world.config, {"TROVE_DATABASE_GENERATION": OTHER}, "already serves this generation"),
                (self.world.__dict__, {"archives": archives | {f"databases/trove-db-{OTHER}"}}, "archive of trove-db is not empty"),
                (self.world.__dict__, {"archives": archives | {f"databases/keycloak-db-{OTHER}"}}, "archive of keycloak-db is not empty"),
                (self.world.__dict__, {"archives": set()}, "has no completed base backup"),
                (self.world.__dict__, {"base": {"20261220T030000": "FAILED"}}, "has no completed base backup"),
                (self.world.__dict__, {"base": {"20261220T030000": None}}, "backup.info cannot be read")):
            with self.subTest(change=change), patch.dict(values, change):
                self.unchanged(*arguments, fails=message)
        with patch.dict(self.world.clusters):
            del self.world.clusters["trove-db"]
            self.unchanged(*arguments, fails="does not exist")
        self.repeat(earlier)

    def test_an_interrupted_repeat_resumes(self):
        self.refused("both")
        earlier = self.next_generation()
        arguments = ("close", "--cluster", "both", "--repeat", str(earlier))
        token = self.token(*arguments)[0]
        self.world.realms["trove"]["users"] = {}
        with patch.object(recover, "wait_for_no_pods", side_effect=RuntimeError("connection lost")):
            self.step(*arguments, "--confirm", token, fails="connection lost")
        self.assertEqual(self.record("close")["phase"], "closing")
        self.step(*arguments)
        self.assertEqual(self.record("sign-in-record")["realms"]["trove"], {KEPT: True, DISABLED: False})
        self.assertEqual(self.record("close")["repeats"]["generation"], TARGET)
        self.recovered()
        token = self.token("restore")[0]
        for broken in ("kubectl_input", "wait_until_recovered"):
            with patch.object(recover.reset if broken == "kubectl_input" else recover, broken, side_effect=RuntimeError("connection lost")):
                self.step("restore", *(("--confirm", token) if broken == "kubectl_input" else ()), fails="connection lost")
        self.step("restore")
        for name in archive_generation.DATABASES:
            self.assertEqual(self.world.events.count(f"create {name}"), 2)
            self.assertEqual(recover.origin(self.world.clusters[name]), f"{name}-{SOURCE}")

    def added(self, earlier):
        """Repeat trove-db with the keycloak-db that was lost since then, up to verify. Returns the printed targets."""
        self.world.archives.add(f"databases/keycloak-db-{SOURCE}")
        output = self.repeat(earlier, "both")
        self.recovered()
        self.world.bootstraps = {name: f"{name}-{SOURCE}" for name in archive_generation.DATABASES}
        self.assertEqual(self.record("close")["sources"], self.world.bootstraps)
        self.step("restore", "--confirm", self.token("restore")[0])
        for name in archive_generation.DATABASES:
            self.assertEqual(recover.origin(self.world.clusters[name]), f"{name}-{SOURCE}")
        for step in ("sign-in-reset", "reconcile", "verify", "open"):
            self.step(step)
        return {target["database"]: target for target in json.loads(output[output.index("["):])}

    def test_a_repeat_adds_a_database_that_was_lost_after_the_refusal(self):
        self.refused()
        targets = self.added(self.next_generation())
        self.assertEqual({name: target["action"] for name, target in targets.items()}, {"trove-db": "repeat", "keycloak-db": "add"})
        self.assertEqual(targets["keycloak-db"], {
            "database": "keycloak-db", "action": "add", "uid": "uid-keycloak-db", "source": f"keycloak-db-{SOURCE}"})
        # The added Keycloak was not refused, so its own accounts are the record.
        self.assertIs(self.record("close")["sign_in_record"], True)
        self.assertEqual(set(self.record("close")["repeats"]["uids"]), {"trove-db"})

    def test_a_repeat_adds_a_database_that_was_lost_after_an_incomplete_restore(self):
        self.step("close", "--cluster", "trove-db")
        with patch.object(recover.reset, "start_generation", side_effect=RuntimeError("connection lost")):
            self.step("restore", "--confirm", self.token("restore")[0], fails="connection lost")
        self.assertEqual(recover.archive_server(self.world.clusters["keycloak-db"]), f"keycloak-db-{TARGET}")
        self.world.archives.add(f"databases/keycloak-db-{TARGET}")
        target = self.added(self.next_generation())["keycloak-db"]
        self.assertEqual(target["source"], f"keycloak-db-{SOURCE}")
        self.assertIn(f"it now writes keycloak-db-{TARGET}", target["discarded"])

    def test_a_repeat_follows_a_new_restore_that_found_no_base_backup(self):
        self.restored()
        self.world.wal[f"keycloak-db-{TARGET}"] = [segment(1, 6)]
        earlier = self.next_generation()
        arguments = ("close", "--cluster", "both", "--previous-records", str(earlier), "--without-sign-in-record")
        with patch.object(self.world, "archives", self.world.archives - {f"databases/keycloak-db-{TARGET}"}):
            self.unchanged(*arguments, fails=f"keycloak-db-{TARGET} has no completed base backup")
        # The restore checks again before it deletes anything.
        self.step(*arguments)
        self.world.archives.remove(f"databases/keycloak-db-{TARGET}")
        self.unchanged("restore", fails=f"keycloak-db-{TARGET} has no completed base backup")
        self.next_generation("44444444-4444-4444-8444-444444444444")
        self.repeat(earlier, "both", "--without-sign-in-record")
        self.step("restore", "--confirm", self.token("restore")[0])
        for name in archive_generation.DATABASES:
            live = self.world.clusters[name]
            self.assertEqual((recover.origin(live), recover.archive_server(live)),
                             (f"{name}-{SOURCE}", f"{name}-44444444-4444-4444-8444-444444444444"))

    def test_an_added_database_needs_a_known_archive_and_a_base_backup(self):
        self.refused()
        earlier = self.next_generation()
        arguments = ("close", "--cluster", "both", "--repeat", str(earlier))
        with patch.object(self.world, "archives", {f"databases/trove-db-{SOURCE}"}):
            self.unchanged(*arguments, fails=f"keycloak-db-{SOURCE} has no completed base backup")
        plugin = self.world.clusters["keycloak-db"]["spec"]["plugins"][0]["parameters"]
        with patch.dict(plugin, serverName="keycloak-db-44444444-4444-4444-8444-444444444444"):
            self.unchanged(*arguments, fails="does not write an archive that the earlier generation knows")

    def test_a_refused_repeat_is_repeated_from_the_same_archive(self):
        self.refused()
        self.repeat(self.next_generation())
        self.step("restore", "--confirm", self.token("restore")[0], fails="was not accepted")
        earlier = self.records
        self.records = Path(tempfile.mkdtemp(dir=earlier))
        self.outputs["archive_generation"] = "44444444-4444-4444-8444-444444444444"
        self.repeat(earlier)
        self.assertEqual(self.record("close")["sources"], {"trove-db": f"trove-db-{SOURCE}"})

    def test_a_recorded_plain_close_is_no_repeat(self):
        self.step("close", "--cluster", "trove-db")
        earlier = Path(tempfile.mkdtemp(dir=self.records))
        (earlier / "close.json").write_text(json.dumps({"environment": "dev", "archive_generation": SOURCE}))
        self.unchanged("close", "--cluster", "trove-db", "--repeat", str(earlier), fails="does not repeat that generation")

    def test_a_plain_close_requires_the_completed_recovery_of_a_restored_database(self):
        self.reconciled()
        self.step("verify")
        self.step("open")
        earlier = self.next_generation()
        # The kept database continued its timeline in the new archive.
        self.world.wal[f"keycloak-db-{TARGET}"] = [segment(1, 6)]
        # The other database, too, is kept only with a restored one that completed its recovery.
        for selected in ("trove-db", "keycloak-db", "both"):
            self.unchanged("close", "--cluster", selected, fails="--previous-records .* close --repeat")
        plugin = self.world.clusters["trove-db"]["spec"]["plugins"][0]["parameters"]
        with patch.dict(plugin, serverName="trove-db-44444444-4444-4444-8444-444444444444"):
            self.unchanged("close", "--cluster", "trove-db", "--previous-records", str(earlier), fails="another generation than trove-db-4444")
        self.step("close", "--cluster", "trove-db", "--previous-records", str(earlier))
        self.assertNotIn("sources", self.record("close"))
        # Its own archive is the source now.
        self.world.archives.add(f"databases/trove-db-{TARGET}")
        self.world.wal[f"trove-db-{TARGET}"] = [segment(1, 5)]
        self.step("restore", "--confirm", self.token("restore")[0])
        self.assertEqual(recover.origin(self.world.clusters["trove-db"]), f"trove-db-{TARGET}")

    def test_a_plain_close_refuses_a_refused_recovery(self):
        self.refused()
        earlier = self.next_generation()
        self.unchanged("close", "--cluster", "trove-db", "--previous-records", str(earlier), fails="close --repeat")

    def test_a_plain_close_refuses_a_restore_that_did_not_complete(self):
        self.step("close", "--cluster", "trove-db")
        with patch.object(recover.reset, "start_generation", side_effect=RuntimeError("connection lost")):
            self.step("restore", "--confirm", self.token("restore")[0], fails="connection lost")
        self.assertIs(self.record("recovery-end")["passed"], True)
        earlier = self.next_generation()
        self.unchanged("close", "--cluster", "trove-db", "--previous-records", str(earlier), fails="did not complete")

    def test_a_plain_close_refuses_a_recovery_that_verify_refused(self):
        self.reconciled()
        self.later()
        self.unchanged("verify", fails="was not accepted")
        earlier = self.next_generation()
        self.assertIs(json.loads((earlier / "restore.json").read_text())["complete"], True)
        self.unchanged("close", "--cluster", "trove-db", "--previous-records", str(earlier), fails="close --repeat")

    def test_a_plain_close_recognizes_a_restored_archive_without_its_recovery_source(self):
        self.refused()
        # Deleted by hand and created again without recovery_bootstrap.
        live = self.world.clusters["trove-db"]
        live["metadata"]["uid"] = "recreated"
        live["spec"]["bootstrap"] = {"initdb": live["spec"]["bootstrap"]["recovery"]}
        del live["spec"]["externalClusters"], live["spec"]["bootstrap"]["initdb"]["source"]
        earlier = self.next_generation()
        self.unchanged("close", "--cluster", "trove-db", "--previous-records", str(earlier), fails="did not complete")
        token, output = self.token("close", "--cluster", "trove-db")
        self.assertIn("or earlier ones with their archives, were restored", output)
        self.assertIn(f"trove-db-{TARGET}", output)
        self.step("close", "--cluster", "trove-db", "--confirm", token)

    def test_a_database_that_was_never_restored_closes_without_a_question(self):
        self.archived(segment(1, 5), segment(1, 6, ".partial"), "an-unknown-name")
        self.step("close", "--cluster", "both")
        self.setUp()
        # Archives without a generation belong to no restore of this tool.
        for name, live in self.world.clusters.items():
            del live["spec"]["plugins"][0]["parameters"]["serverName"]
            self.world.wal[name] = ["00000002.history.gz"]
            self.world.archives.add(f"databases/{name}")
        self.step("close", "--cluster", "trove-db")

    def test_a_plain_close_without_the_earlier_records_needs_a_confirmation(self):
        self.reconciled()
        self.next_generation()
        token, output = self.token("close", "--cluster", "trove-db")
        self.assertIn("nothing proves that the recovery reached the end", output)
        self.unchanged("close", "--cluster", "trove-db", "--confirm", "0" * 16, fails="Nothing was changed")
        self.step("close", "--cluster", "trove-db", "--confirm", token)

    def test_verify_refuses_an_unreadable_history(self):
        self.reconciled()
        answer = self.world.histories["trove-db"]
        for change, message in (({"history": ""}, "unknown form"), ({"history": "# nothing"}, "unknown form"),
                                ({"history": history((1, "0/6000000")) + "2\t0/70"}, "unknown form"),
                                ({"history": history((2, "0/6000000"), (1, "0/7000000")), "timeline": 3}, "unknown form"),
                                ({"timeline": 1}, "unknown form")):
            with self.subTest(change=change), patch.dict(answer, change):
                self.unchanged("verify", "--confirm", "0" * 16, fails=message)
        # psql fails when the file does not exist, for example on timeline 1.
        with patch.dict(self.world.histories):
            del self.world.histories["trove-db"]
            self.unchanged("verify", "--confirm", "0" * 16, fails="cannot be read")

    def test_verify_requires_the_kept_database_after_a_partial_restore(self):
        self.reconciled()
        with patch.dict(self.world.clusters["keycloak-db"]["metadata"], uid="recreated"):
            self.unchanged("verify", fails="Another keycloak-db")
        self.step("verify")
        self.assertEqual(self.proof()["databases"]["keycloak-db"]["recovered_from"], None)

    def test_verify_of_a_first_setup_requires_empty_databases(self):
        self.first_setup()
        (self.records / "data-authority.json").unlink()
        self.unchanged("verify", fails="runs")
        self.world.pods = {name: [] for name in self.world.pods}
        with patch.dict(self.world.answers, {TABLES: "1"}):
            self.unchanged("verify", fails="is not empty")
        with patch.object(self.world, "archives", {""}):
            self.unchanged("verify", fails="artifact bucket is not empty")
        parameters = self.world.clusters["keycloak-db"]["spec"]["plugins"][0]["parameters"]
        with patch.dict(parameters, serverName=f"keycloak-db-{SOURCE}"):
            self.unchanged("verify", fails="does not write the archive")
        self.assertFalse((self.records / "data-authority.json").exists())
        with patch.object(self.world, "archives", set()):
            self.step("verify")
        record = self.proof()
        self.assertEqual((record["mode"], record["reconciled"]), ("fresh-empty", None))

    def test_verify_of_disposable_databases_proves_only_that_they_are_empty(self):
        for live in self.world.clusters.values():
            live["spec"].pop("plugins")
        self.world.archives, self.world.pods = set(), {name: [] for name in self.world.pods}
        with patch.dict(self.outputs, archive_generation=None, recovery_policy={"mode": "disposable", "window_days": None}):
            with patch.dict(self.world.answers, {TABLES: "1"}):
                self.unchanged("verify", fails="is not empty")
            self.step("verify")
            self.unchanged("reconcile", fails="disposable recovery")
        record = self.record("data-authority")
        self.assertEqual((record["mode"], record["archive_generation"]), ("fresh-empty", None))
        archive_generation.require_data_authority(record, SITE, None, "fresh-empty", self.world.clusters)

    def test_verify_of_a_reset_requires_the_keycloak_database_that_it_kept(self):
        self.first_setup()
        path = self.reset_record()
        record = json.loads(path.read_text())
        self.step("reconcile", "--reset-record", str(path))
        self.world.start_generation(TARGET, 0)
        self.unchanged("verify", fails="--reset-record")
        for change in ({"deleted": None}, {"archive_generation": SOURCE}, {"keycloak_db_uid": None}, {"account": "0" * 12}):
            path.write_text(json.dumps(record | change))
            self.unchanged("verify", "--reset-record", str(path), fails="another reset")
        path.write_text(json.dumps(record | {"keycloak_db_uid": "earlier"}))
        self.unchanged("verify", "--reset-record", str(path), fails="Another keycloak-db")
        path.write_text(json.dumps(record))
        self.step("verify", "--reset-record", str(path))
        self.assertEqual(self.proof()["mode"], "retained-restored")

    # open

    def test_open_starts_the_server_before_it_releases_sync(self):
        self.reconciled()
        self.step("verify")
        self.world.phase = "Failed"
        self.step("open")
        self.assertEqual(self.world.events[-5:], [
            "scale trove-server 2", "cleanup suspended False", "release sync", "restart infrastructure", "restart apps"])
        self.unchanged("open", fails=None)
        for step in (("close", "--cluster", "trove-db"), ("restore",), ("reconcile",)):
            self.unchanged(*step, fails="complete")

    def test_an_interrupted_release_continues(self):
        self.reconciled()
        self.step("verify")
        with patch.object(recover, "suspend_cleanup", side_effect=RuntimeError("connection lost")):
            self.step("open", fails="connection lost")
        self.unchanged("reconcile", fails="complete")
        self.step("open")
        self.assertEqual((self.world.enabled, self.world.suspended, self.record("open")["phase"]), (True, False, "open"))

    def test_open_requires_the_position_that_verify_recorded(self):
        self.reconciled()
        self.step("verify")
        self.later()
        self.unchanged("verify", fails="was not accepted")
        self.unchanged("open", fails="checked again after verify")
        # restore accepts the end as well, but the data authority record still has the earlier position.
        self.step("restore", "--confirm", self.token("restore")[0])
        self.unchanged("open", fails="checked again after verify")
        self.step("verify", "--confirm", self.token("verify")[0])
        self.step("open")

    def test_open_requires_each_record(self):
        self.unchanged("open", fails="Run close first")
        self.step("close", "--cluster", "both")
        self.unchanged("open", fails="Run restore")
        self.step("restore", "--confirm", self.token("restore")[0])
        self.unchanged("open", fails="Run reconcile")
        self.step("sign-in-reset")
        self.step("reconcile")
        self.unchanged("open", fails="Run verify")
        self.world.bootstraps = {name: f"{name}-{SOURCE}" for name in archive_generation.DATABASES}
        self.step("verify")
        saved = (self.records / "sign-in-reset.json").read_text()
        (self.records / "sign-in-reset.json").unlink()
        self.unchanged("open", fails="Run sign-in-reset")
        (self.records / "sign-in-reset.json").write_text(json.dumps(json.loads(saved) | {"cutoff": CLOCK + 1}))
        self.unchanged("open", fails="Run verify")
        (self.records / "sign-in-reset.json").write_text(saved)
        self.world.row = SOURCE
        self.unchanged("open", fails="configured generation")

    def test_verify_and_open_apply_the_backup_rule_to_every_base_backup(self):
        self.reconciled()
        opened = ["scale trove-server 2", "cleanup suspended False", "release sync"]
        world, started = self.world, int(self.clock)
        # Backups of the schedule carry no label. A failure before the generation's backup, or in another generation, does not
        # count; a later one does.
        world.other_backups = [base_backup("keycloak-db-before", "keycloak-db", started - HOUR, "failed", None),
                               base_backup("keycloak-db-other", "keycloak-db", started + 60, "failed", OTHER)]
        self.step("verify")
        for database in archive_generation.DATABASES:
            later = base_backup(f"{database}-scheduled", database, int(self.clock), "failed", None)
            with self.subTest(database=database), patch.object(world, "other_backups", [later]):
                self.unchanged("verify", fails=f"The last base backup of the database {database}, {database}-scheduled, failed")
                # A failure between verify and open keeps the environment closed.
                self.unchanged("open", fails=f"{database}-scheduled, failed")
        self.assertFalse((self.records / "open.json").exists())
        # After more than 26 hours without another backup the generation's backup is too old.
        self.clock += 27 * HOUR
        self.unchanged("verify", fails="The database trove-db has no base backup from the last 26 hours")
        self.unchanged("open", fails="no base backup from the last 26 hours")
        # One that runs does not replace a recent completed one.
        running = [base_backup(f"{name}-scheduled", name, int(self.clock), "running", None) for name in archive_generation.DATABASES]
        with patch.object(world, "other_backups", running):
            self.unchanged("open", fails="in time: trove-db: no recent completed base backup while a newer one runs")
        # A recent completed one of the schedule is enough, once the generation's backup has completed.
        world.other_backups = [base_backup(f"{name}-scheduled", name, int(self.clock) - HOUR, "completed", None)
                               for name in archive_generation.DATABASES]
        with patch.object(world, "backup_phase", "running"):
            self.unchanged("open", fails="in time: trove-db: trove-db-backup running; keycloak")
        with patch.object(world, "backups", []):
            self.unchanged("open", fails="No base backup of trove-db runs or has completed in the new generation: none")
        self.step("open")
        self.assertEqual(world.events[-3:], opened)

    def test_both_databases_are_judged_by_one_inventory(self):
        self.reconciled()
        world = self.world
        world.backup_phases = {"keycloak-db": "running"}

        def sleep(seconds):
            # While verify waits for keycloak-db, it completes and a scheduled backup of trove-db fails.
            self.clock += seconds
            world.backup_phases = {}
            world.other_backups = [base_backup("trove-db-scheduled", "trove-db", int(self.clock), "failed", None)]

        with patch.object(recover.time, "sleep", sleep):
            self.unchanged("verify", fails="trove-db, trove-db-scheduled, failed")
        self.assertFalse((self.records / "data-authority.json").exists())
        world.other_backups = []
        self.step("verify")

    def test_each_round_reads_the_backups_once(self):
        self.reconciled()
        world = self.world
        self.step("verify")
        self.assertEqual(world.backup_reads, 1)
        # While verify waits, each round reads them once.
        world.backup_reads, world.backup_phases, sleeps = 0, {"keycloak-db": "running"}, []

        def sleep(seconds):
            self.clock += seconds
            sleeps.append(seconds)
            if len(sleeps) == 2:
                world.backup_phases = {}

        with patch.object(recover.time, "sleep", sleep):
            self.step("verify")
        self.assertEqual((world.backup_reads, len(sleeps)), (3, 2))
        # Every read changes the inventory, so a second read in the same round would find a failure of trove-db.
        get = world.get

        def changing(*arguments):
            found = get(*arguments)
            if arguments[0] == "backups.postgresql.cnpg.io":
                world.other_backups = [base_backup("trove-db-scheduled", "trove-db", int(self.clock), "failed", None)]
            return found

        world.backup_reads = 0
        with patch.object(world, "get", changing), patch.object(recover.reset, "get", changing), \
                patch.object(recover, "suspend_cleanup", side_effect=RuntimeError("connection lost")):
            self.step("open", fails="connection lost")
        self.assertEqual(world.backup_reads, 1)
        world.other_backups, world.backup_reads = [], 0
        # A resumed release reads them once as well.
        with patch.object(recover.reset, "get", changing):
            self.step("open")
        self.assertEqual((world.backup_reads, self.record("open")["phase"]), (1, "open"))

    def test_verify_waits_no_longer_than_its_limit(self):
        self.reconciled()
        world, sleeps = self.world, []
        world.backup_phases = {"keycloak-db": "running"}

        def sleep(seconds):
            # The backup completes during the last second.
            self.clock += seconds
            sleeps.append(seconds)
            world.backup_phases = {}

        with patch.object(recover.time, "sleep", sleep):
            self.unchanged("verify", "--wait-seconds", "1", fails="in time: keycloak-db: keycloak-db-backup running. Repeat verify")
        self.assertEqual(sleeps, [1])
        self.assertFalse((self.records / "data-authority.json").exists())

    def test_the_limit_of_verify_starts_with_the_backup_wait(self):
        # The checks before the wait take longer than the limit. The wait still has its full limit.
        self.reconciled()
        world, rendered = self.world, recover.rendered_cluster_values
        world.backup_phases = {"keycloak-db": "running"}

        def slow(name):
            self.clock += 15
            return rendered(name)

        def sleep(seconds):
            self.clock += seconds
            world.backup_phases = {}

        with patch.object(recover, "rendered_cluster_values", slow), patch.object(recover.time, "sleep", sleep):
            self.step("verify", "--wait-seconds", "20")
        self.assertTrue((self.records / "data-authority.json").exists())

    def test_a_slow_first_read_of_the_backups_uses_the_whole_limit(self):
        self.reconciled()
        world, read, reads, sleeps = self.world, recover.get, [], []
        world.backup_phases = {"keycloak-db": "running"}

        def get(*arguments, **options):
            result = read(*arguments, **options)
            if arguments[0] == "backups.postgresql.cnpg.io":
                reads.append(arguments)
                self.clock += 20
            return result

        with patch.object(recover, "get", get), patch.object(recover.time, "sleep", sleeps.append):
            self.unchanged("verify", "--wait-seconds", "20", fails="in time: keycloak-db: keycloak-db-backup running. Repeat verify")
        self.assertEqual((len(reads), sleeps), (1, []))
        self.assertFalse((self.records / "data-authority.json").exists())

    def test_open_checks_both_databases_after_the_token_wait(self):
        self.reconciled("keycloak-db")
        self.step("verify")
        world, kept = self.world, copy.deepcopy(self.world.clusters["keycloak-db"])
        failed = lambda: setattr(world, "other_backups", [base_backup("trove-db-scheduled", "trove-db", int(self.clock), "failed", None)])
        replaced = lambda: world.clusters["keycloak-db"]["metadata"].update(uid="replacement")
        for change, message in ((failed, "trove-db, trove-db-scheduled, failed"), (replaced, "Another keycloak-db replaced the one that verify checked")):
            self.clock = CLOCK + 10.0

            def sleep(seconds):
                self.clock += seconds
                change()

            with self.subTest(message=message), patch.object(recover.time, "sleep", sleep):
                self.unchanged("open", fails=message)
            world.other_backups, world.clusters["keycloak-db"] = [], copy.deepcopy(kept)
        self.assertFalse((self.records / "open.json").exists())
        self.step("open")

    def test_open_refuses_a_replaced_database_and_its_earlier_backups(self):
        self.reconciled()
        self.step("verify")
        world = self.world
        kept = copy.deepcopy(world.clusters["keycloak-db"])
        # Another keycloak-db replaced the verified one. Its labelled backup stays, and the replacement has a recent one of the
        # schedule.
        world.clusters["keycloak-db"]["metadata"].update(uid="replacement", creationTimestamp=instant(int(self.clock) + 60))
        world.other_backups = [base_backup("keycloak-db-scheduled", "keycloak-db", int(self.clock) + 120, "completed", None)]
        self.clock += 180
        self.unchanged("open", fails="Another keycloak-db replaced the one that verify checked")
        # Without the identity check, the backups alone still refuse it.
        with patch.object(recover, "require_verified_databases"):
            self.unchanged("open", fails="No base backup of keycloak-db runs or has completed in the new generation: none")
        # Also when an interrupted release continues.
        world.clusters["keycloak-db"], world.other_backups = copy.deepcopy(kept), []
        with patch.object(recover, "suspend_cleanup", side_effect=RuntimeError("connection lost")):
            self.step("open", fails="connection lost")
        world.clusters["keycloak-db"]["metadata"]["uid"] = "replacement"
        self.unchanged("open", fails="Another keycloak-db replaced the one that verify checked")
        world.clusters["keycloak-db"] = kept
        self.step("open")

    def test_an_interrupted_release_checks_the_backups_again(self):
        self.reconciled()
        self.step("verify")
        with patch.object(recover, "suspend_cleanup", side_effect=RuntimeError("connection lost")):
            self.step("open", fails="connection lost")
        self.world.other_backups = [base_backup("trove-db-scheduled", "trove-db", int(self.clock), "failed", None)]
        self.unchanged("open", fails="trove-db-scheduled, failed")
        self.world.other_backups = []
        self.step("open")
        self.assertEqual(self.record("open")["phase"], "open")

    def test_open_waits_until_earlier_access_tokens_expired(self):
        self.reconciled("keycloak-db")
        self.step("verify")
        self.clock = CLOCK + 10.0
        self.assertIn("Waiting 291 seconds", self.step("open"))
        self.assertGreater(self.clock, CLOCK + 300)

    # The side cluster

    def test_side_restore_changes_no_serving_database(self):
        self.world.archives.add(f"databases/trove-db-{TARGET}")
        before = copy.deepcopy(self.world.clusters)
        self.step("side-restore", "--target", "2026-01-31T12:00:00+01:00")
        self.assertEqual(self.world.events, ["create trove-db-side"])
        side = self.world.clusters.pop("trove-db-side")
        self.assertEqual(self.world.clusters, before)
        self.assertEqual(side["spec"]["bootstrap"]["recovery"]["recoveryTarget"], {"targetTime": "2026-01-31T11:00:00Z"})
        self.assertNotIn("plugins", side["spec"])
        self.assertEqual(recover.origin(side), f"trove-db-{TARGET}")
        self.assertEqual(side["spec"]["inheritedMetadata"], {"labels": {"troveplatform.org/backup": "true"}})
        self.assertEqual(side["spec"]["serviceAccountTemplate"]["metadata"]["annotations"]["eks.amazonaws.com/role-arn"], ROLE)
        self.assertEqual(list(self.records.iterdir()), [])
        self.world.clusters["trove-db-side"] = side
        self.unchanged("side-restore", "--target", "2026-01-31T11:00:00Z", fails=None)
        self.unchanged("side-restore", "--target", "2026-01-31T11:30:00Z", fails="another source or target")
        self.unchanged("side-restore", "--target", "2026-01-31T11:00:00Z", "--archive-generation", SOURCE, fails="another source or target")

    def test_side_restore_requires_a_base_backup_and_a_past_time_with_an_offset(self):
        self.unchanged("side-restore", "--target", "2026-01-31T11:00:00Z", fails="no completed base backup")
        for value in ("2026-01-31T11:00:00", "2999-01-31T11:00:00Z", "yesterday"):
            with self.subTest(value=value), self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                recover.main(["--environment", "dev", "--records", str(self.records), "side-restore", "--target", value])

    def test_a_failed_side_restore_names_its_own_removal(self):
        self.world.recovery_fails = True
        self.step("side-restore", "--archive-generation", SOURCE, "--target", "2026-01-31T11:00:00Z", fails="Remove the side cluster with --remove")

    def test_side_restore_removal_needs_a_confirmation_and_repeats(self):
        self.step("side-restore", "--archive-generation", SOURCE, "--target", "2026-01-31T11:00:00Z")
        token, output = self.token("side-restore", "--remove")
        self.assertIn("vol-0abc", output)
        self.assertNotIn('"cluster": "trove-db"', output)
        self.step("side-restore", "--remove", "--confirm", token)
        self.assertEqual(self.world.events[-4:], [
            "delete trove-db-side", "delete claim trove-db-side-1", "delete vol-0abc", "delete volume pv-trove-db-side-1"])
        self.assertEqual(set(self.world.clusters), set(archive_generation.DATABASES))
        self.assertIn("No side cluster", self.step("side-restore", "--remove"))



class KeycloakSignInTests(unittest.TestCase):
    """Run the script of the Keycloak pod with the settings of the AWS overlay and a stand-in for kcadm.sh."""

    KCADM = """#!/bin/sh
config=
for argument; do [ "$config" = next ] && config=$argument; [ "$argument" = --config ] && config=next; done
hosts=${KC_OPTS#-Djdk.net.hosts.file=}
{ printf '%s\\n' "$*"; cat "$hosts"; } >>"$CALLS"
if [ "$1 $2" = "config credentials" ]; then
  echo "Logging into the server as user $KC_BOOTSTRAP_ADMIN_USERNAME of realm master" >&2
  [ "$KC_CLI_PASSWORD" = "$EXPECTED" ] || { echo "Invalid user credentials [invalid_grant]" >&2; exit 1; }
  echo token >"$config"
else
  cat "$config"
fi
"""

    def run_script(self, expected="synthetic-password"):
        keycloak = next(document for document in render(ROOT / "infrastructure/aws")
                        if (document["kind"], document["metadata"]["name"]) == ("Deployment", "keycloak"))
        container, = keycloak["spec"]["template"]["spec"]["containers"]
        environment = {item["name"]: item["value"] for item in container["env"] if "value" in item}
        self.assertEqual((environment["KC_HTTP_ENABLED"], container["ports"]), ("false", [{"name": "https", "containerPort": 8443}]))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "tmp").mkdir()
            (root / "kcadm.sh").write_text(self.KCADM)
            (root / "kcadm.sh").chmod(0o700)
            script = recover.KCADM.replace("/opt/keycloak/bin/kcadm.sh", str(root / "kcadm.sh"))
            self.assertNotEqual(script, recover.KCADM)
            result = subprocess.run(["sh", "-c", script + 'kc get "realms/$1"', "sh", "trove"], capture_output=True, text=True, env={
                **environment, "PATH": os.environ["PATH"], "TMPDIR": str(root / "tmp"), "CALLS": str(root / "calls"), "EXPECTED": expected,
                "KC_BOOTSTRAP_ADMIN_USERNAME": "synthetic-admin", "KC_BOOTSTRAP_ADMIN_PASSWORD": "synthetic-password"})
            self.assertEqual(list((root / "tmp").iterdir()), [])
            return environment["KC_HOSTNAME"], result, (root / "calls").read_text().splitlines()

    def test_the_sign_in_reaches_the_https_listener_under_the_public_hostname(self):
        public, result, calls = self.run_script()
        host = public.removeprefix("https://").removesuffix("/auth")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "token\n", ""))
        self.assertEqual(calls[1::2], [f"127.0.0.1 {host}"] * 2)
        self.assertTrue(calls[0].startswith(
            f"config credentials --server https://{host}:8443/auth --realm master --user synthetic-admin --config "), calls[0])
        self.assertTrue(calls[2].startswith("get realms/trove --config "), calls[2])
        self.assertNotIn("synthetic-password", "".join(calls))

    def test_a_refused_sign_in_reports_the_reason_without_the_credentials(self):
        public, result, calls = self.run_script(expected="another")
        self.assertEqual((result.returncode, result.stdout), (1, ""))
        self.assertEqual(result.stderr, f"The sign-in to Keycloak at {public.replace('/auth', ':8443/auth')} failed: "
                                        "Invalid user credentials [invalid_grant]\n")
        self.assertEqual(len(calls), 2)


if __name__ == "__main__":
    unittest.main()
