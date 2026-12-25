# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run successive resets of one environment against stand-ins for the cluster, AWS and OpenTofu that keep their state.

The procedure, the setup command and the reset tool are the real ones. Stand-ins replace the runtime observer, the
recovery tool and the certificate verifiers, whose own tests cover them.
"""

import contextlib
import copy
from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run_aws_procedure as procedure  # noqa: E402
import setup_aws_environment as operator  # noqa: E402
import test_reset_aws_database as resets  # noqa: E402
import test_setup_aws_environment as setups  # noqa: E402

FIRST = "10000000-0000-4000-8000-000000000001"
NOON = datetime(2026, 1, 5, 12, tzinfo=timezone.utc)
CREDENTIAL = resets.FIRST
READY = {"conditions": [{"type": kind, "status": "True"} for kind in ("Ready", "ContinuousArchiving")]}


class Interrupted(operator.Stop):
    """The run ends after a command has done its work."""


def database(name, generation, uid):
    return {"metadata": {"name": name, "uid": uid}, "status": copy.deepcopy(READY), "spec": {"plugins": [{
        "name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
        "parameters": {"barmanObjectName": "trove-backup", "serverName": f"{name}-{generation}"}}]}}


def rendered(before, variables):
    """The site values of terraform/aws-cluster/site.tf that the variables of a stage change."""
    issuing, consumers, public = (bool(variables[name]) for name in (
        "certificate_generation", "certificate_serving_ready", "public_access"))
    internal = ["../components/consumers-internal"] if consumers and not public else []
    return before | {
        "archive_generation": variables["archive_generation"], "apps_overlay": variables["overlay"] if consumers else "closed",
        "public_access": str(public).lower(), "certificate_publisher_suspended": str(not consumers).lower(),
        "certificate_generation": variables["certificate_generation"] or "disabled",
        "infrastructure_components": json.dumps(["../components/certificate-publication"] + ["../components/certificate-issuance"] * issuing +
                                                ["../components/consumers-closed"] * (not consumers) + internal),
        "apps_components": json.dumps(internal)}


def marker(variables):
    return {"candidate": variables["certificate_candidate"], "generation": variables["certificate_generation"],
            "ready": variables["certificate_serving_ready"]}


class World:
    """The live environment. The stand-ins of the reset tests read and change the same state file."""

    def __init__(self, directory, candidate):
        self.directory = directory
        self.path = directory / "state"
        self.log = directory / "log"
        self.log.touch()
        for name, source in (("kubectl", resets.FAKE_KUBECTL), ("aws", resets.FAKE_AWS), ("tofu", resets.FAKE_TOFU)):
            (directory / name).write_text(source.format(python=sys.executable))
            (directory / name).chmod(0o755)
        endpoint = "https://api.example.test"
        state = resets.generation_state(applied=False, server=endpoint, endpoint=endpoint,
                                        identity=f"arn:aws:sts::{setups.ACCOUNT}:assumed-role/trove-dev-deployer/operator")
        state["outputs"].update(account_id=setups.ACCOUNT, cluster_endpoint=endpoint, archive_generation=FIRST)
        del state["generation_after_sync"]
        state["cluster"], state["keycloak_cluster"] = (database(name, FIRST, f"uid-{name}") for name in ("trove-db", "keycloak-db"))
        state["backup_lists"]["scheduledbackups.postgresql.cnpg.io"]["items"] = [
            {"metadata": {"name": name}, "spec": {"schedule": schedule}} for name, schedule in (
                ("trove-db-daily", "0 0 3 * * *"), ("keycloak-db-daily", "0 15 3 * * *"))]
        state["cronjob"]["spec"]["schedule"] = "0 4 * * *"
        state["secrets"].update(resets.secret(CREDENTIAL))
        generation = "generation-example"
        self.variables = {"archive_generation": FIRST, "overlay": "aws-dev", "certificate_generation": generation,
                          "certificate_serving_ready": True, "public_access": True}
        # A public site with an active certificate.
        state["site"] = rendered({"hostname": setups.HOST}, self.variables)
        state["marker"] = {"candidate": None, "generation": generation, "ready": True}
        state["requests"], state["jobs"], state["reconciled"] = [], [], FIRST
        root = setups.root_document(annotations={"troveplatform.org/revision": candidate["sourceRevision"]})
        root["metadata"].update(name="root-aws", resourceVersion="5")
        root["spec"]["syncPolicy"] = {"automated": {"prune": True, "selfHeal": True}}
        state["apps"]["root-aws"] = root
        self.attempts, self.unsettled, self.extra_change = 0, set(), None
        self.save(state)
        self.sync()

    def load(self):
        return json.loads(self.path.read_text())

    def save(self, state):
        self.path.write_text(json.dumps(state))

    @contextlib.contextmanager
    def state(self):
        state = self.load()
        yield state
        self.save(state)

    def calls(self, *prefix):
        found = [json.loads(line) for line in self.log.read_text().splitlines()]
        return [call for call in found if call[:len(prefix)] == list(prefix)]

    def gate(self):
        site = self.load()["site"]
        return "ready" if site["public_access"] == "true" else "closed" if site["apps_overlay"] == "closed" else "internal"

    def sync(self):
        """What Argo CD and the operators do once the root synchronizes."""
        with self.state() as state:
            root = state["apps"]["root-aws"]
            assert root["spec"]["syncPolicy"].get("automated")
            site, source = state["site"], root["spec"]["source"]
            root["status"] = {"operationState": {"phase": "Succeeded", "syncResult": {"source": copy.deepcopy(source)}}}
            for name in ("infrastructure", "apps"):
                state["apps"][name]["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
            generation, consumers = site["archive_generation"], site["apps_overlay"] != "closed"
            if state["cluster"] is None:
                # The stand-in for kubectl ignores the selector for the generation of a backup.
                state["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = []
                state["cluster"] = database("trove-db", generation, f"uid-{generation}")
                self.attempts += 1
                handle = "vol-" + str(self.attempts % 10) * 17
                state["claims"] = [{"metadata": {"name": "trove-db-1", "uid": "uid-trove-db-1"}}]
                state["volumes"].append(resets.volume(f"pvc-{generation}", "trove-db-1", handle))
                state["volume_claims"] = {handle: "trove-db-1"}
            state["cluster"]["spec"] = database("trove-db", generation, "")["spec"]
            state["keycloak_cluster"]["spec"] = database("keycloak-db", generation, "")["spec"]
            state["occupied"] = sorted({*state.get("occupied", []), *(
                f"trove-dev-backups-example/databases/{name}-{generation}" for name in ("trove-db", "keycloak-db"))})
            state["configmap"] = {"data": {"S3_BUCKET": "trove-dev-artifacts-example"}} if consumers else None
            state["deployment"] = {"spec": {"replicas": 1}} if consumers else None
            if consumers and state["reconciled"] != generation and state.get("provisioned") != generation:
                # The operator Job of an empty database. Secrets Manager refuses a name that exists or is being deleted.
                assert CREDENTIAL not in state["secrets"], "ResourceExistsException"
                state["secrets"].update(resets.secret(CREDENTIAL, suffix=f"AbC{self.attempts:03d}"))
                state["provisioned"] = generation
            if consumers:
                state["jobs"] = [{"metadata": {"name": "publisher-1", "creationTimestamp": "2999-01-01T00:00:00Z"}, "status": {"succeeded": 1},
                                  "spec": {"template": {"spec": {"serviceAccountName": procedure.PUBLISHER}}}}]

    # Stand-ins for the parts of the setup command that have their own tests

    def observe(self, setup, stage, kubeconfig, *, phase, first_use_job_uid):
        if phase == "verify" and stage in self.unsettled:
            self.unsettled.remove(stage)
            raise operator.Stop(f"{stage} did not settle within 20 minutes.")
        if stage == "candidate-staging":
            assert self.gate() == "closed" and setup.live_root(kubeconfig)["spec"]["source"]["targetRevision"] == setup.e.revision
        return {"consumer_gate": self.gate()}


class Commands(setups.FakeCommands):
    """One provisioning session in the persistent world."""

    def __init__(self, world, environment):
        super().__init__(environment)
        self.world = world
        self.versions = dict.fromkeys(self.versions, "e" * 32)
        generation = environment.certificate["generation"]
        self.certificate_version = setups.CERT_VERSION
        self.certificate_tags.update(
            ServingBootstrap="ready", ActiveGeneration=generation, ClusterUID=setups.CLUSTER_UID, ServingSecretUID=setups.SERVING_UID,
            BootstrapIntent=f"registered:{generation}:{setups.CLUSTER_UID}:{setups.SERVING_UID}:ready")

    def verified_tofu(self, root, action, path, *args, close_public_access=False, **options):
        state = self.world.load()
        if action == "plan":
            self.closing = close_public_access
        else:
            assert options.get("open_public_access", False) == (self.after["public_access"] == "true") if root == "aws-cluster" else True
        return super().verified_tofu(root, action, path, *args, **options) if state else None

    def tofu(self, root, *args):
        world = self.world
        if args == ("output", "-json"):
            return operator.encode({name: {"value": value} for name, value in (self.values | world.load()["outputs"]).items()})
        if args[0] == "plan":
            variables = json.loads(Path(next(item for item in args if item.startswith("-var-file=")).split("=", 1)[1]).read_bytes())
            state = world.load()
            if root == "aws":
                before, after = state["outputs"]["archive_generation"], variables["archive_generation"]
                self.current_plan = setups.plan(setups.change(["no-op"]))
                self.current_plan["output_changes"] = {"archive_generation": {
                    "actions": ["update"] if before != after else ["no-op"], "before": before, "after": after}}
            else:
                self.before, self.after = state["site"], rendered(state["site"], variables)
                live = state["apps"]["root-aws"]
                # verify_aws_runtime_plan.py keeps the generation of a site that synchronizes and closes a site only on request.
                assert self.before["archive_generation"] == self.after["archive_generation"] or not live["spec"]["syncPolicy"].get("automated")
                assert self.closing or not (self.before["apps_overlay"] != "closed" and self.after["apps_overlay"] == "closed")
                self.marker = marker(variables)
                action = ["update"] if self.before != self.after else ["no-op"]
                self.current_plan = setups.plan(
                    setups.initial_change(), setups.root_change(action, before=live, after=live, before_manifest=setups.root_document(),
                                                                after_manifest=setups.root_document()),
                    {"address": "terraform_data.site_values", "change": {
                        "actions": action, "before": {"input": self.before}, "after": {"input": self.after}}})
            if world.extra_change and world.extra_change[0] == root:
                self.current_plan["resource_changes"].append(setups.change(["update"], world.extra_change[1]))
            super().tofu(root, *args)
            for item in self.current_plan["resource_changes"]:
                if item["address"] == "terraform_data.certificate_activation[0]":
                    item["change"]["actions"] = ["update"] if state["marker"] != self.marker else ["no-op"]
            Path(next(item for item in args if item.startswith("-out=")).split("=", 1)[1]).write_bytes(
                operator.encode({"plan": self.current_plan, "variables": variables, "id": os.urandom(8).hex()}))
            return b""
        if args[:2] == ("show", "-json") and len(args) == 3:
            saved = json.loads(Path(args[2]).read_bytes())
            self.current_plan = saved["plan"]
            if root == "aws-cluster":
                self.after = rendered(world.load()["site"], saved["variables"])
            return operator.encode(self.current_plan)
        if args[0] == "apply":
            saved = json.loads(Path(args[-1]).read_bytes())
            with world.state() as state:
                state["applies"] = [*state.get("applies", []), root]
                if root == "aws":
                    state["outputs"]["archive_generation"] = saved["variables"]["archive_generation"]
                    return b""
                state["site"], state["marker"] = rendered(state["site"], saved["variables"]), marker(saved["variables"])
                generation = state["site"]["archive_generation"]
                assert generation == state["outputs"]["archive_generation"]
                source = state["apps"]["root-aws"]["spec"]
                source["source"]["kustomize"]["patches"] = [{"patch": "".join(
                    f'value: "{name}-{generation}"\n' for name in ("trove-db", "keycloak-db"))}]
                source["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
            world.sync()
            return b""
        return super().tofu(root, *args)

    def run(self, *args, env=None, **options):
        if args[0] == "kubectl":
            return self.kubectl(*args[3:])
        if args[0] == "git":
            return {"rev-parse": setups.CONFIG.encode(), "status": b"", "show": b"manifest", "diff": b""}.get(args[1], b"tracked")
        name, arguments = Path(args[2]).name, args[3:]
        if args[0] != sys.executable or name not in ("verify_aws_certificate.py", "recover_aws_environment.py", "reset_aws_database.py"):
            return super().run(*args, env=env, **options)
        if name == "verify_aws_certificate.py":
            return f"Stored certificate, version {setups.CERT_VERSION}, leaf SHA-256 {setups.CERT_FINGERPRINT}\n".encode()
        if name == "recover_aws_environment.py":
            return self.recover(*arguments)
        data = Path(env["TF_DATA_DIR"])
        data.mkdir(exist_ok=True)
        (data / "terraform.tfstate").write_text(json.dumps({"backend": {"type": "s3", "config": {
            "bucket": self.e.bucket, "region": setups.REGION, "key": "aws/terraform.tfstate"}}}))
        result = subprocess.run(args, capture_output=True, timeout=60, env={
            **os.environ, **env, "PATH": f"{self.world.directory}:{os.environ['PATH']}",
            "FAKE_LOG": str(self.world.log), "FAKE_STATE": str(self.world.path)})
        if result.returncode:
            raise operator.CommandFailed(f"{name} failed", result.returncode, result.stderr)
        return result.stdout

    def kubectl(self, *args):
        state = self.world.load()
        joined = " ".join(args)
        if args[0] == "logs":
            return f"Confirmed TLS version {setups.CERT_VERSION}\n".encode()
        for pattern, value in (
                ("get certificates.cert-manager.io", {"status": {"conditions": [{"type": "Ready", "status": "True"}],
                                                                 "renewalTime": state.get("renewal", "2026-03-01T00:00:00Z")}}),
                ("get certificaterequests", {"items": state["requests"]}), ("get jobs", {"items": state["jobs"]}),
                ("get scheduledbackups", state["backup_lists"]["scheduledbackups.postgresql.cnpg.io"]),
                ("get cronjob", state["cronjob"]), ("get clusters.postgresql.cnpg.io/trove-db", state["cluster"] or {}),
                ("get applications", {"items": list(state["apps"].values())}), ("application root-aws", state["apps"]["root-aws"])):
            if pattern in joined:
                return operator.encode(value)
        return super().run("kubectl", *args)

    def recover(self, *arguments):
        """reconcile and verify, as far as the procedure and the descriptor read their records."""
        records, step = (Path(arguments[arguments.index("--records") + 1]), next(item for item in arguments if item in ("reconcile", "verify")))
        reset = json.loads(Path(arguments[arguments.index("--reset-record") + 1]).read_bytes())
        with self.world.state() as state:
            generation = state["outputs"]["archive_generation"]
            assert reset["deleted"] and reset["archive_generation"] == generation and self.world.gate() == "internal"
            backups = [item for item in state["backup_lists"]["backups.postgresql.cnpg.io"]["items"]
                       if item["metadata"]["labels"][resets.reset_aws_database.GENERATION_LABEL] == generation]
            if step == "reconcile":
                state["reconciled"] = generation
                return b""
            assert state["reconciled"] == generation
            for item in backups:
                item.setdefault("status", {"phase": "failed" if state.pop("backup_fails", False) else "completed"})
            complete = {item["spec"]["cluster"]["name"] for item in backups if item["status"]["phase"] == "completed"}
        if complete != {"trove-db", "keycloak-db"}:
            raise operator.CommandFailed("verify", 1, b"verify stopped: a base backup failed")
        (records / "data-authority.json").write_bytes(operator.encode({"mode": "retained-restored", "archive_generation": generation}))
        return b""


class Run(procedure.Reset):
    """The order of the steps with every command in this process."""

    def __init__(self, world, site, approval=None, interrupted=None):
        super().__init__(site, approval)
        self.world, self.interrupted = world, interrupted

    def call(self, *command, session=True):
        command = [str(item) for item in command]
        name, arguments = Path(command[2]).name, command[3:]
        commands = lambda environment: Commands(self.world, environment)  # noqa: E731
        if name == "run_aws_procedure.py":
            assert session
            procedure.Session(procedure.Procedure(Path(arguments[0])), commands).run(arguments[-1])
        elif name == "setup_aws_environment.py":
            assert not session
            with patch.object(operator, "Commands", commands):
                operator.main([*arguments, "--operator-session"])
        else:
            assert name == "deploy_candidate.py"
            served = self.world.load()["apps"]["root-aws"]["spec"]["source"]["targetRevision"]
            assert self.world.gate() == "ready" and served == arguments[arguments.index("--revision") + 1]
            self.world.checked = served
        if self.interrupted is not None:
            step = (name, arguments[-1] if name != "setup_aws_environment.py" else (
                *arguments[1:3], tuple(self.p.state["completed"])))
            if step not in self.interrupted:
                self.interrupted.append(step)
                raise Interrupted("the connection was lost")

    def requests(self):
        return self.world.load()["requests"]


class ProcedureTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.enterContext(patch.dict(os.environ, {
            "TROVE_ENVIRONMENT": "dev", "AWS_REGION": setups.REGION, "AWS_DEFAULT_REGION": setups.REGION,
            "AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull, "AWS_SESSION_TOKEN": "mock"}))
        (self.root / "infrastructure/terraform/aws").mkdir(parents=True)
        (self.root / "world").mkdir()
        self.publish(setups.REVISION)
        data = setups.descriptor(self.root / "candidate.json")
        # The first activation used a certificate of its own and pinned an authorization that later versions do not match.
        data["certificate"].pop("first_use_job")
        data["certificate"].update(source="retained", current_version="0" * 32, leaf_sha256="0" * 64,
                                   retained_authorization=setups.evidence_file(self.root, "authorization.json"))
        data["credential_mode"] = "adopt"
        data["custody_evidence"] = setups.custody_evidence(self.root, "adopt", dict.fromkeys(operator.write_aws_secrets.KEYRINGS, "e" * 32))
        data["site"]["archive_generation"] = FIRST
        self.site = self.root / "site.json"
        self.site.write_bytes(operator.encode(data))
        self.world = World(self.root / "world", setups.candidate())
        self.clock = NOON
        for target, name, value in (
                (operator, "GLOBAL_ROOT", self.root / "global"), (operator, "INFRA", self.root / "infrastructure"),
                (procedure, "now", lambda: self.clock), (procedure.Session, "head", staticmethod(lambda: setups.CONFIG)),
                (procedure.observer, "custody", lambda *_: None),
                (procedure.recover_aws_environment, "yaml", object()),
                (operator.Setup, "verify_certificate", lambda *_, **__: None),
                (operator.Setup, "certificate_bootstrap", self.bootstrap),
                (operator.Setup, "checked_runtime", lambda setup, stage, kubeconfig, **options: self.world.observe(
                    setup, stage, kubeconfig, **options))):
            self.enterContext(patch.object(target, name, value))
        self.enterContext(patch("sys.stdin", io.StringIO()))

    @staticmethod
    def bootstrap(setup, stage, _kubeconfig):
        """bootstrap_aws_certificate.py refuses an authorization that names another version of the certificate."""
        assert stage == "certificate-registration" and "retained_authorization" not in setup.e.evidence_files
        return {"plan_sha256": "a" * 64}

    def publish(self, revision):
        value = setups.candidate() | {"sourceRevision": revision, "tag": f"sha-{revision}-123-1"}
        (self.root / "candidate.json").write_bytes(operator.encode(value))

    def attempt(self, approval=None, interrupted=None):
        """One call of the command: its approval hash, or None when the reset is complete."""
        with contextlib.redirect_stdout(io.StringIO()) as output:
            try:
                run = Run(self.world, self.site, approval, interrupted)
                run.run()
            except procedure.ApprovalNeeded as needed:
                self.output = output.getvalue() + str(needed)
                return re.fullmatch(r"(?s).*--approve ([0-9a-f]{64})", str(needed))[1]
        self.output = output.getvalue()
        return None

    def reset(self, interrupted=None):
        """Run the command until it completes and return the names of the approvals it asked for."""
        asked, approval = [], None
        for _ in range(80):
            try:
                approval = self.attempt(approval, interrupted)
            except Interrupted:
                approval = None
                continue
            if approval is None:
                return asked
            asked.append((re.search("Approval of (.*?)\\. Review", self.output)[1], approval))
        self.fail("The reset does not complete.")

    def until(self, name):
        """Approve everything before the named approval and return its hash."""
        approval = None
        while True:
            approval = self.attempt(approval)
            if f"Approval of {name}." in self.output:
                return approval

    def test_two_resets_with_interruptions_after_every_command(self):
        kept = {name: value for name, value in self.world.load()["secrets"].items() if name != CREDENTIAL}
        generations = [FIRST]
        for number in (4, 5):
            revision = str(number) * 40
            self.publish(revision)
            before, interrupted = self.world.load(), []
            asked = self.reset(interrupted)
            # Each run that ends after a command repeats an open question. It never asks for anything else.
            self.assertEqual(list(dict.fromkeys(name for name, _ in asked)), ["start", "deletion", "public"])
            site, state = json.loads(self.site.read_bytes()), self.world.load()
            generation = site["site"]["archive_generation"]
            generations.append(generation)
            self.assertEqual((self.world.checked, self.world.gate(), state["site"]["archive_generation"]), (revision, "ready", generation))
            self.assertEqual(state["cluster"]["metadata"]["uid"], f"uid-{generation}")
            self.assertEqual(state["keycloak_cluster"]["metadata"]["uid"], "uid-keycloak-db")
            self.assertEqual({name: value for name, value in state["secrets"].items() if name != CREDENTIAL}, kept)
            self.assertNotEqual(state["secrets"][CREDENTIAL]["arn"], before["secrets"][CREDENTIAL]["arn"])
            self.assertEqual(state["requests"], [])
            # Nothing is applied or deleted twice: the generation, the closed, issuing, internal and public site.
            self.assertEqual(state["applies"][len(before.get("applies", [])):], ["aws"] + ["aws-cluster"] * 4)
            self.assertEqual(len(self.world.calls("kubectl", "delete", "clusters.postgresql.cnpg.io/trove-db")), number - 3)
            self.assertEqual(len(state["created"]), 2 * (number - 3))
            self.assertEqual(site["certificate"], {
                "store_arn": setups.CERT_ARN, "generation": "generation-example", "source": "retained", "trust_roots": site["certificate"]["trust_roots"],
                "current_version": setups.CERT_VERSION, "leaf_sha256": setups.CERT_FINGERPRINT})
            operator.Environment(self.site)
            # The preflight and eight steps in sessions, a plan and an apply for each of three stages, and the site check.
            self.assertEqual(len(interrupted), 9 + 6 + 1)
        self.assertEqual(len(set(generations)), 3)
        # Every archive remains, and only the artifact bucket was emptied.
        self.assertEqual({name.rpartition("trove-db-")[2] for name in self.world.load()["occupied"] if "/trove-db-" in name}, set(generations))
        self.assertEqual({call[3] for call in self.world.calls("aws", "s3", "rm")}, {"s3://trove-dev-artifacts-example"})

    def test_asks_for_exactly_three_approvals(self):
        self.publish("4" * 40)
        self.assertEqual([name for name, _ in self.reset()], ["start", "deletion", "public"])

    def test_an_approval_covers_only_its_review(self):
        before, site = self.world.load(), self.site.read_bytes()
        with self.assertRaisesRegex(operator.Stop, "No review waits"):
            self.attempt("0" * 64)
        start = self.attempt()
        self.assertIn(f"{FIRST} -> ", self.output)
        with self.assertRaisesRegex(operator.Stop, "does not match start"):
            self.attempt("0" * 64)
        self.assertEqual((self.world.load(), self.site.read_bytes()), (before, site))
        deletion = self.attempt(start)
        self.assertEqual(self.world.load()["cluster"], before["cluster"])
        # A credential was rotated after the review. The next review names it.
        with self.world.state() as state:
            state["secrets"][CREDENTIAL]["versions"] = ["version-2"]
        with self.assertRaisesRegex(operator.Stop, "has changed since its approval. Nothing was deleted"):
            self.attempt(deletion)
        changed = self.attempt()
        self.assertIn("version-2", self.output)
        self.assertNotEqual(changed, deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        public = self.attempt(changed)
        self.assertEqual(self.world.gate(), "internal")
        with self.assertRaisesRegex(operator.Stop, "does not match public"):
            self.attempt(changed)
        self.assertEqual(self.world.gate(), "internal")
        self.assertIsNone(self.attempt(public))

    def test_failures_inside_a_step_continue_where_they_stopped(self):
        deletion = self.until("deletion")
        with self.world.state() as state:
            state.update(secret_deletion_fails=True, backup_fails=True)
        self.world.unsettled = {"candidate-staging", "certificate-issuance", "cluster"}
        for approval, message in ((deletion, "Connection reset"), (None, "candidate-staging did not settle"),
                                  (None, "certificate-issuance did not settle"), (None, "cluster did not settle"),
                                  (None, "a base backup failed")):
            with self.assertRaisesRegex(operator.Stop, message):
                self.attempt(approval)
        public = self.attempt()
        self.assertIn("Approval of public", self.output)
        self.assertEqual(self.world.load()["applies"], ["aws"] + ["aws-cluster"] * 3)
        self.world.unsettled = {"cluster"}
        with self.assertRaisesRegex(operator.Stop, "cluster did not settle"):
            self.attempt(public)
        self.assertIsNone(self.attempt())
        self.assertEqual(self.world.load()["applies"], ["aws"] + ["aws-cluster"] * 4)
        # The failed base backup is replaced, and the other one is kept.
        self.assertEqual(len(self.world.load()["created"]), 3)

    def test_unexpected_changes_stop_before_the_site_goes_offline(self):
        before = self.world.load()
        for root, address in (("aws", "aws_iam_role_policy.workload"), ("aws-cluster", "helm_release.argocd")):
            with self.subTest(address=address):
                self.world.extra_change = (root, address)
                with self.assertRaisesRegex(operator.Stop, f"(?s){address}.*Nothing was changed"):
                    self.attempt()
        self.assertEqual(self.world.load(), before)

    def test_unexpected_changes_stop_an_automatic_stage(self):
        deletion = self.until("deletion")
        self.world.extra_change = ("aws-cluster", "helm_release.argocd")
        with self.assertRaisesRegex(operator.Stop, "step closed has unexpected changes: update helm_release.argocd"):
            self.attempt(deletion)
        self.assertEqual((self.world.load()["applies"], self.world.load()["cluster"]), (["aws"], None))
        self.world.extra_change = None
        self.assertIsNotNone(self.attempt())

    def test_each_cluster_step_accepts_only_its_own_site_values(self):
        environment = operator.Environment(self.site)
        change = [{"section": "resource_changes", "address": "terraform_data.site_values", "actions": ["update"]}]
        old = json.dumps(["../components/certificate-publication", "../components/certificate-issuance"])
        closed = json.dumps(["../components/certificate-publication", "../components/consumers-closed"])
        accept = lambda step, **values: procedure.require_cluster_change(environment, step, change, values)  # noqa: E731
        accept("closed", public_access=["true", "false"], infrastructure_components=[old, closed])
        accept("public", public_access=["false", "true"])
        for step, values in (("internal", {"public_access": ["false", "true"]}), ("closed", {"hostname": ["a", "b"]}),
                             ("closed", {"infrastructure_components": [old, json.dumps(["../components/consumers-closed"])]}),
                             ("certificate-issuance", {"apps_overlay": ["closed", "aws-dev"]}),
                             ("closed", {"archive_generation": [FIRST, "other"]})):
            with self.subTest(step=step, values=values), self.assertRaisesRegex(operator.Stop, f"site value {next(iter(values))}"):
                accept(step, **values)
        for item in ({"section": "resource_changes", "address": "terraform_data.site_values", "actions": ["create"]},
                     {"section": "resource_drift", "address": "helm_release.argocd", "actions": ["update"]}):
            with self.assertRaisesRegex(operator.Stop, item["address"]):
                procedure.require_cluster_change(environment, "closed", [item], {})

    def test_a_certificate_request_stops_the_run(self):
        request = {"metadata": {"name": "trove-main-tls-cert-7", "uid": "new", "ownerReferences": [
            {"kind": "Certificate", "name": "trove-main-tls-cert"}]}}
        other = {"metadata": {"name": "trove-internal-ca-2", "uid": "other", "ownerReferences": [
            {"kind": "Certificate", "name": "trove-internal-ca"}]}}
        with self.world.state() as state:
            # A request of the last renewal is known before the start.
            state["requests"] = [copy.deepcopy(request) | {"metadata": request["metadata"] | {"uid": "old"}}, other]
        deletion = self.until("deletion")
        with self.world.state() as state:
            state["requests"].append(request)
        for approval in (deletion, None):
            with self.assertRaisesRegex(operator.Stop, "requested a certificate for the site: trove-main-tls-cert-7"):
                self.attempt(approval)
        self.assertIsNotNone(self.world.load()["cluster"])

    def test_the_preflight_refuses_what_would_stop_the_reset_later(self):
        original = self.world.load()
        changed = lambda **values: original | values  # noqa: E731
        for state, clock, message in (
                (original, NOON.replace(hour=1, minute=40), "trove-db-daily at 03:00 UTC"),
                (original, NOON.replace(hour=3, minute=30), "trove-artifact-backup at 04:00 UTC"),
                (changed(renewal="2026-01-06T06:00:00Z"), NOON, "renews the certificate"),
                (changed(apps={**original["apps"], "infrastructure": resets.application("infrastructure", automated=False)}), NOON, "sync of infrastructure is off"),
                (changed(apps={**original["apps"], "apps": resets.application("apps", running=True)}), NOON, "running sync of apps"),
                (changed(configmap=None), NOON, "the site is closed"),
                (changed(outputs=original["outputs"] | {"archive_generation": "another"}), NOON, "another archive generation")):
            with self.subTest(message=message):
                self.world.save(state)
                self.clock = clock
                site = self.site.read_bytes()
                with self.assertRaisesRegex(operator.Stop, message):
                    self.attempt()
                self.assertEqual((self.world.load(), self.site.read_bytes()), (state, site))

    def test_the_deletion_checks_the_backup_window_again(self):
        deletion = self.until("deletion")
        self.clock = NOON.replace(hour=2)
        with self.assertRaisesRegex(operator.Stop, "within the expected outage"):
            self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        self.clock += timedelta(hours=6)
        self.assertIsNotNone(self.attempt())
        self.assertEqual(self.world.gate(), "internal")

    def test_the_publisher_must_confirm_the_registered_version(self):
        deletion = self.until("deletion")
        with patch.object(Commands, "kubectl", lambda commands, *args: b"Confirmed TLS version other\n" if args[0] == "logs" else
                          kubectl(commands, *args)) if (kubectl := Commands.kubectl) else None:
            with self.assertRaisesRegex(operator.Stop, "did not confirm the registered version"):
                self.attempt(deletion)
        self.assertNotIn("activation_evidence", json.loads(self.site.read_bytes()))

    def test_every_other_environment_keeps_its_own_approvals(self):
        data = json.loads(self.site.read_bytes())
        for name in ("staging", "prod"):
            self.site.write_bytes(operator.encode(data | {"environment": name}))
            with self.subTest(environment=name), self.assertRaisesRegex(operator.Stop, "runs only in dev.*one approval per stage"):
                self.attempt()
            with self.subTest(environment=name), self.assertRaisesRegex(operator.Stop, "at a terminal"):
                operator.require_terminal(name, "public access")
        operator.require_terminal("dev", "public access")

    def test_the_command_ends_with_the_next_command(self):
        def main(*arguments):
            with contextlib.redirect_stdout(io.StringIO()) as output, patch.object(
                    procedure, "Reset", lambda site, approval: Run(self.world, site, approval)):
                return procedure.main([str(self.site), "reset", *arguments]), output.getvalue()

        status, output = main()
        self.assertEqual(status, procedure.AWAITING_APPROVAL)
        command = output.splitlines()[-1].split()
        self.assertEqual(command[:4], [sys.executable, str(procedure.SCRIPT), str(self.site), "reset"])
        main(*command[4:])
        self.world.extra_change = ("aws-cluster", "helm_release.argocd")
        deletion = procedure.Procedure(self.site).deletion()
        with self.assertRaisesRegex(operator.Stop, f"(?s)helm_release.argocd.*continue with\n  {sys.executable} {procedure.SCRIPT} {self.site} reset$"):
            main("--approve", deletion)

    def test_a_restored_keycloak_database_keeps_its_source(self):
        site = json.loads(self.site.read_bytes())
        values = dict(configuration="c", candidate_sha256="d", generation="g", version="v", leaf="l")
        for clusters, kept in ((["trove-db", "keycloak-db"], ["keycloak-db"]), (["trove-db"], None)):
            site["site"]["recovery_bootstrap"] = {"clusters": clusters, "source_archive_generation": FIRST}
            bootstrap = procedure.next_descriptor(site, **values)["site"].get("recovery_bootstrap")
            self.assertEqual(bootstrap, kept and {"clusters": kept, "source_archive_generation": FIRST})


if __name__ == "__main__":
    unittest.main()
