# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run successive resets of one environment against stand-ins for the cluster, AWS and OpenTofu that keep their state.

The procedure, the setup command and the reset tool are the real ones, and so is the runtime observer of the closed site.
Stand-ins replace the observer of the running site, the recovery tool, the plan verifier and the certificate verifiers, whose
own tests cover them.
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
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run_aws_procedure as procedure  # noqa: E402
import setup_aws_environment as operator  # noqa: E402
import test_check_aws_environment_runtime as runtimes  # noqa: E402
import test_reset_aws_database as resets  # noqa: E402
import test_setup_aws_environment as setups  # noqa: E402

FIRST = "10000000-0000-4000-8000-000000000001"
NOON = datetime(2026, 1, 5, 12, tzinfo=timezone.utc)
CREDENTIAL = resets.FIRST
PREVIOUS_IMAGE = "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "e" * 64
certificate_bootstrap = operator.Setup.certificate_bootstrap
READY = {"conditions": [{"type": kind, "status": "True"} for kind in ("Ready", "ContinuousArchiving")]}


class Interrupted(operator.Stop):
    """The run ends after a command has done its work."""


def database(name, generation, uid, created="2026-01-01T00:00:00Z"):
    return {"metadata": {"name": name, "uid": uid, "creationTimestamp": created}, "status": copy.deepcopy(READY), "spec": {"plugins": [{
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


def publication(name, image, *, failed=False, created="2999-01-01T00:00:00Z"):
    """A finished Job of the publisher's schedule, which stays until enough later ones have finished, and its Pod."""
    spec = {"serviceAccountName": procedure.PUBLISHER, "containers": [{"name": "publish-certificate", "image": image}]}
    uid = f"00000000-0000-0000-0001-{int(name.rpartition('-')[2]):012d}"
    status = {"failed": 1} if failed else {"succeeded": 1}
    status["conditions"] = [{"type": "Failed" if failed else "Complete", "status": "True"}]
    job = {"metadata": {"name": name, "namespace": "trove", "uid": uid, "resourceVersion": "7", "creationTimestamp": created, "ownerReferences": [
        {"controller": True, "kind": "CronJob", "name": procedure.PUBLISHER, "uid": runtimes.POD_UID}]},
        "spec": {"template": {"spec": spec}}, "status": status}
    pod = {"metadata": {"name": f"{name}-x7k2p", "namespace": "trove", "uid": uid.replace("-0001-", "-0002-"), "resourceVersion": "7",
                        "ownerReferences": [{"controller": True, "kind": "Job", "name": name, "uid": uid}]},
           "spec": spec, "status": {"phase": "Failed" if failed else "Succeeded"}}
    return job, pod


def closed_site(setup, jobs, pods, issuing):
    """The closed site of the descriptor for the real observer, with the Jobs and Pods that the public site left."""
    site, e = runtimes.RuntimeTests(), setup.e
    site.e, site.config, site.fake = e, e.work / "kubeconfig.json", setups.FakeCommands(e)
    site.files, site.plan_changes, site.resources, site.infrastructure_resources, site.objects = {}, {}, [], [], {}
    site.initialized = lambda: None
    site.commands = runtimes.runtime.Observations(e)
    site.commands.env = setup.c.env | dict.fromkeys(("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"), "mock")
    site.commands.run = Mock(side_effect=site.run_read)
    site.operator = operator.Setup(e, site.commands)
    site.operator.checked_tool = lambda name: operator.TOOLS / name
    site.operator.certificate_bootstrap = lambda *arguments: certificate_bootstrap(site.operator, *arguments)
    site.service_account = setups.publisher_account()
    site.fake.versions = dict.fromkeys(site.fake.versions, "e" * 32)
    site.fake.values.update(setup.outputs(), certificate_secret_arn=setups.CERT_ARN, recovery_policy=e.data["recovery_policy"],
                            **e.data["runtime_lifecycle"])
    # The descriptor of a retained certificate needs no change for the fixture.
    certificate = copy.deepcopy(e.certificate)
    e.certificate["first_use_job"] = "removed-by-the-fixture"
    site.retained_site(issuing)
    assert e.certificate == certificate
    cron, = site.objects["cronjobs"]
    cron["metadata"]["uid"] = runtimes.POD_UID
    site.objects.update(jobs=jobs, pods=pods)
    return site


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
        state["requests"], state["reconciled"] = [], FIRST
        # The schedule of the public site keeps its last run.
        state["publications"] = [publication("publisher-1", PREVIOUS_IMAGE, created="2026-01-05T11:58:00Z")]
        # The site values that the live root shows. An interrupted apply leaves them behind the applied ones.
        state["shown"] = state["site"]
        self.image = PREVIOUS_IMAGE
        root = setups.root_document(annotations={"troveplatform.org/revision": candidate["sourceRevision"]})
        root["metadata"].update(name="root-aws", namespace="argocd", resourceVersion="5")
        root["spec"]["syncPolicy"] = {"automated": {"prune": True, "selfHeal": True}}
        state["apps"]["root-aws"] = root
        self.attempts, self.unsettled, self.extra_change, self.lost_applies, self.observed, self.backup_checks = 0, set(), None, 0, [], []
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
            state["apps"]["infrastructure"].setdefault("status", {})["resources"] = [
                {"kind": "CronJob", "name": name, "namespace": "trove"} for name in (procedure.PUBLISHER, "trove-artifact-backup")]
            for app in state["apps"].values():
                app.setdefault("status", {}).update(sync={"status": "Synced"}, health={"status": "Healthy"})
            for name in ("infrastructure", "apps"):
                state["apps"][name]["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
            generation, consumers = site["archive_generation"], site["apps_overlay"] != "closed"
            if state["cluster"] is None:
                # The stand-in for kubectl ignores the selector for the generation of a backup.
                state["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = []
                state["cluster"] = database("trove-db", generation, f"uid-{generation}", f"{datetime.now(timezone.utc):%Y-%m-%dT%H:%M:%SZ}")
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
                state["publications"] = [item for item in state["publications"] if item[0]["status"].get("failed")] + [
                    publication(f"publisher-{self.attempts + 2}", self.image)]

    # Stand-ins for the parts of the setup command that have their own tests

    def observe(self, setup, stage, kubeconfig, *, phase, first_use_job_uid):
        if phase == "verify" and stage in self.unsettled:
            self.unsettled.remove(stage)
            raise operator.Stop(f"{stage} did not settle within 20 minutes.")
        jobs, pods = (copy.deepcopy([item[index] for item in self.load()["publications"]]) for index in (0, 1))
        if stage not in ("candidate-staging", "certificate-issuance"):
            runtimes.runtime.finished_publications(*({item["metadata"]["name"]: item for item in items} for items in (jobs, pods)))
            if stage == "cluster":
                # The real check of the base backups, which the internal stage comes before.
                state = self.load()
                for cluster in (state["cluster"], state["keycloak_cluster"]):
                    try:
                        found = operator.archive_generation.required_backup_state(
                            setup.e.activation_record, cluster, state["backup_lists"]["backups.postgresql.cnpg.io"]["items"],
                            state["outputs"]["archive_generation"], datetime.now(timezone.utc))
                    except ValueError as error:
                        raise operator.Stop(str(error)) from None
                    assert found == (None if setup.e.activation_record is None else "current")
                self.backup_checks.append(found)
            return {"consumer_gate": self.gate()}
        assert self.gate() == "closed" and setup.live_root(kubeconfig)["spec"]["source"]["targetRevision"] == setup.e.revision
        issuing = self.load()["site"]["certificate_generation"] != "disabled"
        site = closed_site(setup, jobs, pods, issuing)
        found = runtimes.runtime.observe(site.operator, stage, phase, kubeconfig)["evidence"]
        assert found["consumer_gate"] == "closed"
        self.observed.append((stage, phase, len(jobs)))
        return {"consumer_gate": "closed"}


class Commands(setups.FakeCommands):
    """One provisioning session in the persistent world."""

    def __init__(self, world, environment):
        super().__init__(environment)
        self.world, self.verified = world, False
        world.image = procedure.observer.image(environment)
        self.versions = dict.fromkeys(self.versions, "e" * 32)
        generation = environment.certificate["generation"]
        self.certificate_version = setups.CERT_VERSION
        self.certificate_tags.update(
            ServingBootstrap="ready", ActiveGeneration=generation, ClusterUID=setups.CLUSTER_UID, ServingSecretUID=setups.SERVING_UID,
            BootstrapIntent=f"registered:{generation}:{setups.CLUSTER_UID}:{setups.SERVING_UID}:ready")

    def verified_tofu(self, root, action, path, *args, close_public_access=False, **options):
        state = self.world.load()
        if action == "plan":
            self.verified, self.closing = True, close_public_access
        else:
            assert options.get("open_public_access", False) == (self.after["public_access"] == "true") if root == "aws-cluster" else True
        return super().verified_tofu(root, action, path, *args, **options) if state else None

    def tofu(self, root, *args):
        world = self.world
        if args == ("output", "-json"):
            return operator.encode({name: {"value": value} for name, value in (self.values | world.load()["outputs"]).items()})
        if args == ("state", "pull") and root == "aws-cluster":
            root = world.load()["applied_root"]
            return operator.encode({"resources": [runtimes.resource("kubernetes_manifest", "root", {"object": runtimes.stored_object(root)})]})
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
                shown = state["shown"]
                live = state["apps"]["root-aws"]
                # verify_aws_runtime_plan.py keeps the generation of a site that synchronizes and closes a site only on request.
                if self.verified:
                    assert shown["archive_generation"] == self.after["archive_generation"] or not live["spec"]["syncPolicy"].get("automated")
                    assert self.closing or not (shown["apps_overlay"] != "closed" and self.after["apps_overlay"] == "closed")
                    if shown != self.before:
                        # Only a plan that finishes the interrupted apply passes, and only from recorded values.
                        assert self.before == self.after and shown in json.loads(self.e.earlier_site_values.read_bytes())
                self.marker = marker(variables)
                manifest = setups.root_document()
                manifest["spec"]["syncPolicy"] = {"automated": {"prune": True, "selfHeal": True}}
                action = ["update"] if self.before != self.after else ["no-op"]
                self.current_plan = setups.plan(
                    setups.initial_change(), setups.root_change(["update"] if shown != self.after else ["no-op"], before=live, after=live, before_manifest=manifest,
                                                                after_manifest=copy.deepcopy(manifest)),
                    {"address": "terraform_data.site_values", "change": {
                        "actions": action, "before": {"input": self.before}, "after": {"input": self.after}}})
            if world.extra_change and world.extra_change[0] == root:
                self.current_plan["resource_changes"].append(setups.change(["update"], world.extra_change[1]))
            super().tofu(root, *args)
            for item in self.current_plan["resource_changes"]:
                if item["address"] == "terraform_data.certificate_activation[0]":
                    item["change"]["actions"] = ["update"] if state["marker"] != self.marker else ["no-op"]
            Path(next(item for item in args if item.startswith("-out=")).split("=", 1)[1]).write_bytes(
                operator.encode({"plan": self.current_plan, "variables": variables, "id": os.urandom(8).hex(), "verified": self.verified}))
            self.verified = False
            return b""
        if args[:2] == ("show", "-json") and len(args) == 3:
            saved = json.loads(Path(args[2]).read_bytes())
            self.current_plan = saved["plan"]
            if root == "aws-cluster":
                self.after = rendered(world.load()["site"], saved["variables"])
            return operator.encode(self.current_plan)
        if args[0] == "apply":
            saved = json.loads(Path(args[-1]).read_bytes())
            assert saved["verified"]
            with world.state() as state:
                state["applies"] = [*state.get("applies", []), root]
                if root == "aws":
                    state["outputs"]["archive_generation"] = saved["variables"]["archive_generation"]
                    return b""
                state["site"], state["marker"] = rendered(state["site"], saved["variables"]), marker(saved["variables"])
                generation = state["site"]["archive_generation"]
                assert generation == state["outputs"]["archive_generation"]
                if world.lost_applies:
                    # The new site values are applied, and the patch of the root is not.
                    world.lost_applies -= 1
                    state["applies"].pop()
                    interrupted = True
                else:
                    state["shown"], interrupted = state["site"], False
            if interrupted:
                raise operator.Stop("OpenTofu apply of aws-cluster failed (exit 1).")
            with world.state() as state:
                source = state["apps"]["root-aws"]["spec"]
                source["source"]["kustomize"]["patches"] = [{"patch": "".join(
                    f'value: "{name}-{generation}"\n' for name in ("trove-db", "keycloak-db"))}]
                source["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
                state["applied_root"] = copy.deepcopy(state["apps"]["root-aws"])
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
        result = subprocess.run([sys.executable, "-c", resets.RUNNER, *arguments], capture_output=True, timeout=300, env={
            **os.environ, **env, "FAKE_CLOCK": self.world.clock().isoformat(), "PATH": f"{self.world.directory}:{os.environ['PATH']}",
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
                ("get certificaterequests", {"items": state["requests"]}), ("get jobs", {"items": [job for job, _ in state["publications"]]}),
                ("get pods", {"items": [pod for _, pod in state["publications"]]}),
                ("get scheduledbackups", state["backup_lists"]["scheduledbackups.postgresql.cnpg.io"]),
                ("get clusters.postgresql.cnpg.io --namespace", {"items": [
                    item for item in (state["cluster"], state["keycloak_cluster"], *state.get("side_clusters", [])) if item]}),
                ("get cronjobs", {"items": [state["cronjob"] | {"metadata": {"name": "trove-artifact-backup"}}, {"metadata": {
                    "name": procedure.PUBLISHER, "uid": runtimes.POD_UID}}]}),
                *((f"get {kind} ", {"items": state.get(kind, [])}) for kind in (
                    "services", "deployments", "statefulsets", "daemonsets", "replicasets", "ingressroutes.traefik.io", "ingresses.networking.k8s.io")),
                (f"get cronjob {procedure.PUBLISHER}", {"metadata": {"uid": runtimes.POD_UID}}),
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
                item.setdefault("status", {"phase": "failed"} if state.pop("backup_fails", False) else {
                    "phase": "completed", "stoppedAt": f"{datetime.now(timezone.utc):%Y-%m-%dT%H:%M:%SZ}"})
            complete = {item["spec"]["cluster"]["name"] for item in backups if item["status"]["phase"] == "completed"}
        if complete != {"trove-db", "keycloak-db"}:
            raise operator.CommandFailed("verify", 1, b"verify stopped: a base backup failed")
        (records / "data-authority.json").write_bytes(operator.encode({"mode": "retained-restored", "archive_generation": generation}))
        return b""


class Run(procedure.Reset):
    """The order of the steps with every command in this process."""

    def __init__(self, world, site, approval=None, interrupted=None, restart=False):
        super().__init__(site, approval, restart)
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
            step = (name, arguments[-1] if name != "setup_aws_environment.py" else tuple(arguments[1:3]), tuple(self.p.state["completed"]))
            if step not in self.interrupted:
                self.interrupted.append(step)
                raise Interrupted("the connection was lost")

    def read(self, *arguments):
        """kubectl fails without the kubeconfig that a session writes."""
        try:
            assert operator.read_object((self.p.work / "kubeconfig.json").read_bytes())["kind"] == "Config"
        except (OSError, ValueError, operator.Stop):
            return subprocess.CompletedProcess(arguments, 1, b"", b"error: no configuration has been provided")
        state, kind = self.world.load(), arguments[1].partition(".")[0]
        items = state["requests"] if kind == "certificaterequests" else state.get("live_certificates", [])
        return subprocess.CompletedProcess(arguments, 0, operator.encode({"items": items}), b"")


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
        self.world.clock = lambda: self.clock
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
            self.assertEqual(len(self.world.calls("kubectl", "delete", "--raw", "/apis/postgresql.cnpg.io/v1/namespaces/trove/clusters/trove-db")), number - 3)
            self.assertEqual(len(state["created"]), 2 * (number - 3))
            self.assertEqual(site["certificate"], {
                "store_arn": setups.CERT_ARN, "generation": "generation-example", "source": "retained", "trust_roots": site["certificate"]["trust_roots"],
                "current_version": setups.CERT_VERSION, "leaf_sha256": setups.CERT_FINGERPRINT})
            operator.Environment(self.site)
            # The preflight and eight steps in sessions, `finish` once more before `verify`, a plan and an apply for each of
            # three stages, and the site check.
            self.assertEqual(len(interrupted), 9 + 1 + 6 + 1)
            # The real observer accepted the closed site with the last publication of the public one.
            self.assertEqual({(stage, phase) for stage, phase, jobs in self.world.observed if jobs == 1}, {
                ("candidate-staging", "verify"), ("certificate-issuance", "prepare"), ("certificate-issuance", "verify")})
            self.world.observed.clear()
            # The internal stage comes before the base backups of the new generation, and the public stage after them.
            self.assertEqual(set(self.world.backup_checks), {None, "current"})
            self.world.backup_checks.clear()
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
        # test_check_aws_environment_runtime.py compares databases.
        with patch.object(operator.Setup, "require_reviewed_databases") as compared:
            self.assertIsNone(self.attempt())
        compared.assert_called_once()
        self.assertEqual(self.world.load()["applies"], ["aws"] + ["aws-cluster"] * 4)
        # The failed base backup is replaced, and the other one is kept.
        self.assertEqual(len(self.world.load()["created"]), 3)

    def test_a_replaced_database_restarts_the_reset_under_another_generation(self):
        deletion = self.until("deletion")
        with self.world.state() as state:
            state["backup_fails"] = True
        with self.assertRaisesRegex(operator.Stop, "a base backup failed"):
            self.attempt(deletion)
        earlier = json.loads(self.site.read_bytes())["site"]["archive_generation"]
        # Another trove-db replaced the one whose labelled backup started. It cannot archive into the generation, and Argo CD
        # reports the Cluster as degraded.
        with self.world.state() as state:
            state["apps"]["infrastructure"]["status"]["health"] = {"status": "Degraded"}
            latest = datetime.strptime(state["created"][-1]["metadata"]["creationTimestamp"], "%Y-%m-%dT%H:%M:%SZ")
            state["cluster"]["metadata"].update(uid="uid-replacement", creationTimestamp=f"{latest + timedelta(seconds=1):%Y-%m-%dT%H:%M:%SZ}")
        for _ in range(2):
            with self.assertRaisesRegex(operator.Stop, "trove-db was replaced after its base backup"):
                self.attempt()
        created = len(self.world.load()["created"])
        # The restart needs its own approval and changes nothing before it.
        with contextlib.redirect_stdout(io.StringIO()) as output:
            with self.assertRaises(procedure.ApprovalNeeded) as needed:
                Run(self.world, self.site, restart=True).run()
        self.assertIn("Approval of restart.", output.getvalue())
        self.assertEqual(json.loads(self.site.read_bytes())["site"]["archive_generation"], earlier)
        with self.assertRaisesRegex(operator.Stop, "does not match restart"):
            self.attempt("0" * 64)
        restart = re.fullmatch(r"(?s).*--approve ([0-9a-f]{64})", str(needed.exception))[1]
        # The restart takes a new inventory, whose deletion needs its own approval.
        deletion = self.attempt(restart)
        self.assertIn("Approval of deletion.", self.output)
        restarted = json.loads(self.site.read_bytes())["site"]["archive_generation"]
        self.assertIn("uid-replacement", (self.root / f"trove-dev-operator/reset-{restarted}/reset.json").read_text())
        public = self.attempt(deletion)
        self.assertIn("Approval of public.", self.output)
        self.assertIsNone(self.attempt(public))
        site, state = json.loads(self.site.read_bytes()), self.world.load()
        generation = site["site"]["archive_generation"]
        self.assertNotEqual(generation, earlier)
        self.assertEqual((state["outputs"]["archive_generation"], self.world.gate(), state["cluster"]["metadata"]["uid"]),
                         (generation, "ready", f"uid-{generation}"))
        # Both databases took a base backup under the new generation. The records of the earlier one remain.
        self.assertEqual({item["spec"]["cluster"]["name"] for item in state["created"][created:]}, {"trove-db", "keycloak-db"})
        work = self.root / "trove-dev-operator"
        records = {path.parent.name: json.loads(path.read_bytes()) for path in work.glob("reset-*/procedure.json")}
        self.assertEqual(records[f"reset-{generation}"]["restarted_from"], earlier)
        self.assertTrue(records[f"reset-{generation}"]["finished"])
        self.assertEqual(json.loads((work / f"reset-{earlier}/reset.json").read_bytes())["archive_generation"], earlier)
        # A later reset starts as usual.
        self.publish("4" * 40)
        self.assertEqual([name for name, _ in self.reset()], ["start", "deletion", "public"])

    def test_a_restart_needs_a_completed_deletion(self):
        self.until("deletion")
        with self.assertRaisesRegex(operator.Stop, "Only a reset whose deletion completed"):
            Run(self.world, self.site, restart=True).run()

    def test_a_changed_descriptor_plans_an_unsettled_stage_again(self):
        """A repaired tool changes the descriptor's configuration revision, which the approval of the stage names."""
        deletion = self.until("deletion")
        self.world.unsettled = {"cluster"}
        with self.assertRaisesRegex(operator.Stop, "cluster did not settle"):
            self.attempt(deletion)
        site = json.loads(self.site.read_bytes())
        site["cost"]["basis"] += " Changed."
        self.site.write_bytes(operator.encode(site))
        self.assertIsNotNone(self.attempt())
        self.assertIn("Approval of public", self.output)

    def test_an_interrupted_apply_of_each_cluster_step_is_finished(self):
        approval = self.until("deletion")
        for step, message in (("closed", "aws-cluster failed"), ("certificate-issuance", "aws-cluster failed"), ("internal", "aws-cluster failed")):
            with self.subTest(step=step):
                # The first apply of the step ends early. The next run finishes it and stops in the following step.
                self.world.lost_applies = 1
                with self.assertRaisesRegex(operator.Stop, message):
                    self.attempt(approval)
                self.assertEqual(procedure.Procedure(self.site).state["completed"][-1], {
                    "closed": "deletion", "certificate-issuance": "closed", "internal": "certificate-issuance"}[step])
                approval = None
                original = Run.stage
                following = {"closed": "certificate-issuance", "certificate-issuance": "internal"}.get(step)

                def stage(run, name):
                    if name == following:
                        raise operator.Stop("following step")
                    return original(run, name)

                with patch.object(Run, "stage", stage):
                    if following:
                        with self.assertRaisesRegex(operator.Stop, "following step"):
                            self.attempt()
                    else:
                        approval = self.attempt()
        self.world.lost_applies = 1
        with self.assertRaisesRegex(operator.Stop, "aws-cluster failed"):
            self.attempt(approval)
        self.assertEqual(self.world.load()["shown"]["public_access"], "false")
        # The approval of the opening still covers what is left of it. test_check_aws_environment_runtime.py compares databases.
        with patch.object(operator.Setup, "require_reviewed_databases") as compared:
            self.assertIsNone(self.attempt())
        compared.assert_called_once()
        self.assertEqual((self.world.load()["applies"], self.world.gate()), (["aws"] + ["aws-cluster"] * 4, "ready"))

    def test_a_failed_publication_is_inspected_before_the_start_or_the_internal_stage(self):
        failed = publication("publisher-90", PREVIOUS_IMAGE, failed=True)
        with self.world.state() as state:
            state["publications"].append(failed)
        with self.assertRaisesRegex(operator.Stop, "publisher-90 failed. Inspect and remove it first"):
            self.attempt()
        with self.world.state() as state:
            state["publications"].remove(json.loads(json.dumps(failed)))
        deletion, run = self.until("deletion"), Commands.run

        def fails_after_the_deletion(commands, *arguments, **options):
            result = run(commands, *arguments, **options)
            if "--yes" in arguments:
                with self.world.state() as state:
                    if not any(job["metadata"]["name"] == "publisher-90" for job, _ in state["publications"]):
                        state["publications"].append(failed)
            return result

        with patch.object(Commands, "run", fails_after_the_deletion), \
             self.assertRaisesRegex(operator.Stop, "publisher-90 failed. Inspect and remove it first"):
            self.attempt(deletion)
        self.assertEqual(procedure.Procedure(self.site).state["completed"][-1], "certificate-issuance")
        self.assertIn(("certificate-issuance", "verify", 2), self.world.observed)
        with self.world.state() as state:
            state["publications"] = [item for item in state["publications"] if item[0]["metadata"]["name"] != "publisher-90"]
        self.assertIsNotNone(self.attempt())
        self.assertIn("Approval of public", self.output)

    def test_facts_that_changed_since_the_start_stop_the_deletion(self):
        deletion = self.until("deletion")
        original = self.world.load()

        def app(status):
            apps = copy.deepcopy(original["apps"])
            apps["apps"]["status"].update(status)
            return {"apps": apps}

        for change, message in (
                ({"renewal": "2026-01-06T06:00:00Z"}, "renews the certificate"),
                (app({"health": {"status": "Degraded"}}), "The Application apps is Synced and Degraded"),
                (app({"sync": {"status": "OutOfSync"}}), "The Application apps is OutOfSync and Healthy"),
                ({"publications": [publication("publisher-90", PREVIOUS_IMAGE, failed=True)]}, "publisher-90 failed"),
                ({"side_clusters": [database("trove-db-side", FIRST, "side")]}, "Unexpected database cluster trove-db-side"),
                ({"services": [{"metadata": {"name": "mine"}, "spec": {"type": "ClusterIP"}}]}, "Service mine")):
            with self.subTest(message=message):
                self.world.save(original | change)
                with self.assertRaisesRegex(operator.Stop, message):
                    self.attempt(deletion)
                deletion = deletion if self.world.load()["cluster"] else self.fail("The database was deleted.")
        self.world.save(original)
        for name, target, value, message in (
                ("credential", operator.Setup, {"credential_versions": lambda *_: {"trove-dev/x": {"current": None}}}, "no current version"),
                ("version", operator.Setup, {"certificate_bootstrap": Mock(side_effect=operator.Stop("Another certificate version."))},
                 "Another certificate version")):
            with self.subTest(changed=name), patch.multiple(target, **value), self.assertRaisesRegex(operator.Stop, message):
                self.attempt(deletion)
        self.world.extra_change = ("aws-cluster", "helm_release.argocd")
        with self.assertRaisesRegex(operator.Stop, "step closed has unexpected changes: update helm_release.argocd"):
            self.attempt(deletion)
        self.world.extra_change = None
        self.assertEqual(self.world.load()["cluster"], original["cluster"])
        self.assertEqual(self.world.load()["applies"], ["aws"])
        self.assertIsNotNone(self.attempt())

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
        recheck = procedure.Session.require_unchanged_facts

        def changes_after_the_check(session):
            recheck(session)
            self.world.extra_change = ("aws-cluster", "helm_release.argocd")

        with patch.object(procedure.Session, "require_unchanged_facts", changes_after_the_check), \
             self.assertRaisesRegex(operator.Stop, "step closed has unexpected changes: update helm_release.argocd"):
            self.attempt(deletion)
        self.assertEqual((self.world.load()["applies"], self.world.load()["cluster"]), (["aws"], None))
        self.world.extra_change = None
        self.assertIsNotNone(self.attempt())

    def test_each_cluster_step_accepts_only_its_own_site_values(self):
        environment = operator.Environment(self.site)
        change = [{"section": "resource_changes", "address": "terraform_data.site_values", "actions": ["update"]}]
        old = json.dumps(["../components/certificate-publication", "../components/certificate-issuance"])
        closed = json.dumps(["../components/certificate-publication", "../components/consumers-closed"])
        accept = lambda step, **values: procedure.require_cluster_change(environment, step, change, values, [])  # noqa: E731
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
                procedure.require_cluster_change(environment, "closed", [item], {}, [])
        root = [{"section": "resource_changes", "address": "kubernetes_manifest.root", "actions": ["update"]}]
        procedure.require_cluster_change(environment, "closed", root, {}, [])
        with self.assertRaisesRegex(operator.Stop, "root Application field spec.syncPolicy.syncOptions"):
            procedure.require_cluster_change(environment, "closed", root, {}, ["spec.syncPolicy.syncOptions"])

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
                *((original, NOON.replace(hour=hour, minute=minute), "would touch the daily backup window, 02:45 to 04:30 UTC")
                  for hour, minute in ((1, 15), (1, 20), (1, 40), (3, 30), (4, 1), (4, 29))),
                (changed(cronjob=copy.deepcopy(original["cronjob"]) | {"spec": original["cronjob"]["spec"] | {"schedule": "0 13 * * *"}}), NOON,
                 "trove-artifact-backup at 13:00 UTC"),
                (changed(backup_lists=original["backup_lists"] | {"backups.postgresql.cnpg.io": {"items": [
                    {"metadata": {"name": "daily"}, "status": {"phase": "running"}}]}}), NOON, "outstanding database backup"),
                (changed(renewal="2026-01-06T06:00:00Z"), NOON, "renews the certificate"),
                (changed(apps={**original["apps"], "infrastructure": resets.application("infrastructure", automated=False)}), NOON, "sync of infrastructure is off"),
                (changed(apps={**original["apps"], "apps": resets.application("apps", running=True)}), NOON, "running sync of apps"),
                (changed(configmap=None), NOON, "the site is closed"),
                (changed(side_clusters=[database("trove-db-side", FIRST, "side")]), NOON, "Unexpected database cluster trove-db-side"),
                (changed(publications=[[{"metadata": {"name": "manual-check"}, "spec": {"template": {"spec": {}}}}, publication(
                    "publisher-1", PREVIOUS_IMAGE)[1]]]), NOON, "Job manual-check"),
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
        for hour, minute in ((1, 20), (4, 10)):
            self.clock = NOON.replace(hour=hour, minute=minute)
            with self.assertRaisesRegex(operator.Stop, "would touch the daily backup window"):
                self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        # An earlier run paused the site and stopped before it deleted anything.
        with self.world.state() as state:
            del state["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"]
        with self.assertRaisesRegex(operator.Stop, "would touch the daily backup window"):
            self.attempt()
        self.assertIsNotNone(self.world.load()["cluster"])
        with self.world.state() as state:
            state["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
            state["secret_deletion_fails"] = True
        self.clock += timedelta(hours=6)
        with self.assertRaisesRegex(operator.Stop, "Connection reset"):
            self.attempt()
        # Once the database is gone, a backup that starts soon delays nothing.
        self.assertIsNone(self.world.load()["cluster"])
        self.clock = NOON.replace(hour=3) + timedelta(days=1)
        self.assertIsNotNone(self.attempt())
        self.assertEqual(self.output.count("Warning: The site is offline during the daily backup window"), 7)
        self.assertEqual(self.world.gate(), "internal")

    def test_the_publisher_must_confirm_the_registered_version(self):
        deletion = self.until("deletion")
        with patch.object(Commands, "kubectl", lambda commands, *args: b"Confirmed TLS version other\n" if args[0] == "logs" else
                          kubectl(commands, *args)) if (kubectl := Commands.kubectl) else None:
            with self.assertRaisesRegex(operator.Stop, "did not confirm the registered version"):
                self.attempt(deletion)
        self.assertNotIn("activation_evidence", json.loads(self.site.read_bytes()))
        # The earlier candidate can publish between the deletion and the closed site.
        current = self.world.load()["publications"]
        early = publication("publisher-81", self.world.image)
        earlier = procedure.Procedure(self.site)
        earlier.state["earlier_publications"].append(early[0]["metadata"]["uid"])
        earlier.save()
        manual = publication("publisher-82", self.world.image)
        manual[0]["metadata"].pop("ownerReferences")
        for found in (publication("publisher-80", PREVIOUS_IMAGE), early, manual):
            with self.world.state() as state:
                state["publications"] = [found]
            with self.subTest(found[0]["metadata"]["name"]), patch.object(procedure, "PUBLICATION_LIMIT", 0), \
                 self.assertRaisesRegex(operator.Stop, "has not completed a run in time"):
                self.attempt()
        with self.world.state() as state:
            state["publications"] = current
        self.assertIn("Approval of public", self.attempt() and self.output)

    def test_the_closed_step_records_the_earlier_publications(self):
        deletion = self.until("deletion")
        original = Run.stage
        with patch.object(Run, "stage", side_effect=operator.Stop("next step")), self.assertRaisesRegex(operator.Stop, "next step"):
            self.attempt(deletion)
        self.assertEqual(Run.stage, original)
        self.assertEqual(procedure.Procedure(self.site).state["earlier_publications"],
                         [job["metadata"]["uid"] for job, _ in self.world.load()["publications"]])

    def test_a_due_renewal_stops_every_stage_that_can_create_the_certificate(self):
        approval = self.until("deletion")
        with self.world.state() as state:
            state["renewal"] = "2026-01-10T12:00:00Z"
        original = Run.setup

        def late(moment):
            """The renewal time is reached during a command of setup_aws_environment.py."""
            def setup(run, action, stage, *arguments):
                if (action, stage) == moment:
                    self.clock = NOON + timedelta(days=5)
                return original(run, action, stage, *arguments)
            return patch.object(Run, "setup", setup)

        def refused(approval, step):
            applies = self.world.load()["applies"]
            with self.assertRaisesRegex(operator.Stop, f"renewal of the certificate is due at 2026-01-10 12:00 UTC, so the step {step} would.*Nothing was applied"):
                self.attempt(approval)
            self.assertEqual(self.world.load()["applies"], applies)
            return self.world.load()

        with late(("apply", "certificate-issuance")):
            # The issuance is applied before the renewal is due, and the internal stage follows after it.
            with self.assertRaisesRegex(operator.Stop, "the step internal would"):
                self.attempt(approval)
        self.assertEqual(self.world.gate(), "closed")
        refused(None, "internal")
        # The Certificate was renewed, for example by hand. An existing one is not created again.
        with self.world.state() as state:
            state["live_certificates"] = [{"metadata": {"name": procedure.CERTIFICATE}, "status": {"renewalTime": "2026-03-10T12:00:00Z"}}]
        public = self.attempt()
        self.assertIn("Approval of public", self.output)
        with self.world.state() as state:
            state["live_certificates"] = []
        refused(public, "public")
        self.clock = NOON
        approve = Run.approve

        def takes_days(run, *arguments):
            approve(run, *arguments)
            self.clock = NOON + timedelta(days=5)

        with patch.object(Run, "approve", takes_days):
            refused(public, "public")
        self.clock = NOON
        self.assertIsNone(self.attempt())

    def test_a_renewal_that_becomes_due_while_a_stage_is_planned_stops_its_apply(self):
        approval = self.until("deletion")
        original = Run.setup
        for step, stage in (("certificate-issuance", "certificate-issuance"), ("internal", "cluster")):
            def late(run, action, name, *arguments, stage=stage):
                original(run, action, name, *arguments)
                if (action, name) == ("plan", stage):
                    self.clock = datetime(2026, 2, 28, 23, 3, tzinfo=timezone.utc)

            with self.subTest(step=step), patch.object(Run, "setup", late), \
                 self.assertRaisesRegex(operator.Stop, f"so the step {step} would request a new certificate"):
                self.attempt(approval)
            # Only the closed site, and for the second round also the issuance, is applied.
            self.assertEqual(self.world.load()["applies"], ["aws", "aws-cluster"] + ["aws-cluster"] * (step == "internal"))
            self.clock, approval = NOON, None
        # The sync of the finish run can create the Certificate as well.
        original_step = Run.step

        def slow(run, name):
            if name == "finish":
                self.fail("The sync started.")
            original_step(run, name)

        apply = Run.stage

        def late_after(run, name):
            apply(run, name)
            if name == "internal":
                self.clock = datetime(2026, 2, 28, 23, 3, tzinfo=timezone.utc)

        with patch.object(Run, "stage", late_after), patch.object(Run, "step", slow), \
             self.assertRaisesRegex(operator.Stop, "so the step finish would request a new certificate"):
            self.attempt()
        self.clock = NOON
        self.assertIn("Approval of public", self.attempt() and self.output)

    def test_a_renewal_after_the_activation_record_makes_the_record_and_the_plan_again(self):
        public = self.until("public")
        before = procedure.Procedure(self.site).state["records"]["public"]
        site = json.loads(self.site.read_bytes())
        version, leaf = "f" * 32, "d" * 64
        site["certificate"].update(current_version=version, leaf_sha256=leaf)
        self.site.write_bytes(operator.encode(site))
        with self.world.state() as state:
            state["live_certificates"] = [{"metadata": {"name": procedure.CERTIFICATE}, "status": {"renewalTime": "2026-05-01T00:00:00Z"}}]
        with patch.object(setups, "CERT_VERSION", version), patch.object(setups, "CERT_FINGERPRINT", leaf):
            # The approval of the earlier plan opens nothing.
            with self.assertRaisesRegex(operator.Stop, "does not match public"):
                self.attempt(public)
            self.assertNotEqual(self.attempt(), public)
            self.assertIn("Approval of public", self.output)
            state, site = procedure.Procedure(self.site).state, json.loads(self.site.read_bytes())
            self.assertNotEqual(state["records"]["public"], before)
            activation = json.loads((self.site.parent / site["activation_evidence"]["path"]).read_bytes())
            self.assertEqual((activation["certificate"]["version"], activation["certificate"]["leaf_sha256"]), (version, leaf))
            self.assertIsNone(self.attempt(re.search("--approve ([0-9a-f]{64})", self.output)[1]))
        self.assertEqual((self.world.gate(), self.world.load()["applies"]), ("ready", ["aws"] + ["aws-cluster"] * 4))

    def test_the_guard_renews_an_unreadable_kubeconfig(self):
        deletion = self.until("deletion")
        path = procedure.Procedure(self.site).work / "kubeconfig.json"
        for content in (b'{"kind": "Con', None):
            path.write_bytes(content) if content else path.unlink()
            self.assertIsNotNone(self.attempt())
            self.assertEqual(operator.read_object(path.read_bytes())["kind"], "Config")
        # A cluster that does not answer is reported.
        with patch.object(Run, "read", lambda *_: subprocess.CompletedProcess((), 1, b"", b"")), \
             self.assertRaisesRegex(operator.Stop, "certificaterequests of cert-manager cannot be read"):
            self.attempt(deletion)

    def test_the_guard_starts_another_session_only_for_an_outdated_kubeconfig(self):
        reset = procedure.Reset.__new__(procedure.Reset)
        answer = subprocess.CompletedProcess((), 0, b'{"items": []}', b"")
        failed = "Unable to connect to the server: "
        for text, reason in (
                ("Error from server (Forbidden): hunter2", "The API server answered Forbidden."),
                ("Error from server (TooManyRequests): hunter2", "The API server answered TooManyRequests."),
                ("error: You must be logged in to the server (Unauthorized)", "The API server answered Unauthorized."),
                ("The provisioning role could not be assumed.", "The provisioning role could not be assumed."),
                ("kubectl get did not answer in 3 attempts.", "The API server did not answer in time."), ("hunter2", "")):
            failure = subprocess.CompletedProcess((), 1, b"", text.encode() + b"\n")
            with self.subTest(text=text), patch.object(reset, "read", side_effect=[failure, answer]) as read, \
                    patch.object(reset, "step") as step, self.assertRaises(operator.Stop) as stopped:
                reset.certificates("certificates")
            self.assertEqual((read.call_count, step.call_count), (1, 0))
            self.assertEqual(str(stopped.exception), f"The certificates of cert-manager cannot be read. {reason}".strip())
        for text in ("error: stat kubeconfig.json: no such file or directory", 'error: error loading config file "kubeconfig.json": yaml',
                     "The connection to the server 127.0.0.1:8443 was refused - did you specify the right host or port?",
                     failed + "dial tcp: lookup old.eks.amazonaws.com: no such host",
                     failed + "tls: failed to verify certificate: x509: certificate signed by unknown authority"):
            failure = subprocess.CompletedProcess((), 1, b"", text.encode() + b"\n")
            with self.subTest(text=text), patch.object(reset, "step") as step:
                with patch.object(reset, "read", side_effect=[failure, answer]):
                    self.assertEqual(reset.certificates("certificates"), [])
                with patch.object(reset, "read", return_value=failure) as read, self.assertRaisesRegex(operator.Stop, "cannot be read"):
                    reset.certificates("certificates")
            self.assertEqual((read.call_count, step.call_args_list), (2, [(("connect",),)] * 2))

    def test_the_guard_repeats_a_timeout_inside_one_session(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        sessions, attempts = directory / "sessions", directory / "attempts"
        for name, body in (("operator", f"echo session >> '{sessions}'\nexec \"$@\""), ("kubectl", (
                f"echo \"$*\" >> '{attempts}'\n[ $(wc -l < '{attempts}') -gt \"$HANGS\" ] && echo '{{\"items\": []}}' && exit\n"
                "echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2\nexit 1"))):
            (directory / name).write_text(f"#!/bin/sh\n{body}\n")
            (directory / name).chmod(0o755)
        reset = procedure.Reset.__new__(procedure.Reset)
        reset.p = SimpleNamespace(environment="dev", work=directory)
        for hangs, count in ((1, 2), (9, 3)):
            sessions.unlink(missing_ok=True)
            attempts.unlink(missing_ok=True)
            with self.subTest(hangs=hangs), patch.object(operator, "OPERATOR", directory / "operator"), patch.object(reset, "step") as step, \
                    patch.dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}", HANGS=str(hangs)):
                if count == 2:
                    self.assertEqual(reset.certificates("certificates"), [])
                else:
                    with self.assertRaisesRegex(operator.Stop, "The API server did not answer in time"):
                        reset.certificates("certificates")
            self.assertEqual((len(sessions.read_text().splitlines()), len(attempts.read_text().splitlines()), step.call_count), (1, count, 0))
            self.assertIn("--request-timeout=30s get certificates.cert-manager.io", attempts.read_text())

    def test_the_log_of_the_publisher_is_read_again_after_a_timeout(self):
        session = procedure.Session.__new__(procedure.Session)
        session.c, session.kubeconfig, session.e = operator.Commands(None), "kubeconfig", None
        session.p = SimpleNamespace(state={"earlier_publications": []})
        job = {"metadata": {"name": "job", "uid": "1", "creationTimestamp": "2026-01-01T00:00:00Z"}, "status": {"succeeded": 1},
               "spec": {"template": {"spec": {"containers": [{"image": "image"}]}}}}
        cut = subprocess.CompletedProcess((), 1, b"", b"error: context deadline exceeded (Client.Timeout or context cancellation while reading body)\n")
        log = subprocess.CompletedProcess((), 0, b"Confirmed TLS version 1\n", b"")
        with patch.object(session, "publications", return_value=[job]), patch.object(procedure.observer, "image", return_value="image"), \
                patch.object(operator.subprocess, "run", side_effect=[cut, log]) as run, contextlib.redirect_stdout(io.StringIO()):
            session.confirm_publication("1")
        self.assertEqual([call.args[0][4:] for call in run.call_args_list], [("logs", "--namespace", "trove", "job/job")] * 2)

    def test_no_parent_reports_the_traceback_of_a_child(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tool = directory / "tool.py"
        reset, session = procedure.Reset.__new__(procedure.Reset), procedure.Session.__new__(procedure.Session)
        reset.p = SimpleNamespace(environment="dev")
        session.c, session.kubeconfig, session.e = operator.Commands(None), directory / "kubeconfig", SimpleNamespace(work=directory)
        for source, message in (("raise ValueError('hunter2')", None), ("import sys; sys.exit('Stopped: Reason.')", "Stopped: Reason.")):
            tool.write_text(source)
            with self.subTest(source=source), patch.object(operator, "TOOLS", directory):
                with self.assertRaises(operator.Stop) as stopped:
                    session.tool("tool.py", capture=True)
                self.assertEqual(str(stopped.exception), message or "tool.py stopped.")
                with self.assertRaises(operator.Stop) as stopped:
                    reset.call(sys.executable, "-B", tool, session=False)
                self.assertEqual(str(stopped.exception), message or "A command ended with status 1.")

    def test_a_changed_live_root_stops_every_automatic_step(self):
        def force(change=("Force=true",)):
            with self.world.state() as state:
                policy = state["apps"]["root-aws"]["spec"]["syncPolicy"]
                policy.pop("syncOptions", None) if change is None else policy.update(syncOptions=list(change))

        force()
        with self.assertRaisesRegex(operator.Stop, "(?s)root Application field spec.syncPolicy.syncOptions.*Nothing was changed"):
            self.attempt()
        force(None)
        deletion = self.until("deletion")
        force()
        with self.assertRaisesRegex(operator.Stop, "root Application field spec.syncPolicy.syncOptions"):
            self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        force(None)
        original = Run.stage

        def changed(run, name):
            force()
            try:
                original(run, name)
            finally:
                force(None)

        with patch.object(Run, "stage", changed), self.assertRaisesRegex(operator.Stop, "root Application field spec.syncPolicy.syncOptions"):
            self.attempt(deletion)
        self.assertEqual(self.world.load()["applies"], ["aws", "aws-cluster"])

    def test_a_changed_policy_of_the_automated_sync_is_refused_before_anything_changes(self):
        def automated(policy):
            with self.world.state() as state:
                state["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"] = policy

        for policy in ({}, {"prune": False, "selfHeal": True}, {"prune": True, "selfHeal": True, "allowEmpty": True}):
            automated(policy)
            with self.subTest(policy=policy), self.assertRaisesRegex(operator.Stop, "sync of root-aws has other settings"):
                self.attempt()
            self.assertNotIn("applies", self.world.load())
        automated({"prune": True, "selfHeal": True, "enabled": True})
        deletion = self.until("deletion")
        # The check is repeated before the deletion.
        automated({})
        with self.assertRaisesRegex(operator.Stop, "sync of root-aws has other settings"):
            self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])

    def test_the_renewal_margin_covers_a_sync_that_outlasts_its_session(self):
        values = (Path(__file__).resolve().parents[2] / "bootstrap/helm-values/aws.yaml").read_text()
        timeout = timedelta(seconds=int(re.search(r'controller\.sync\.timeout\.seconds: "(\d+)"', values)[1]))
        session = timedelta(hours=1)
        self.assertGreater(procedure.RENEWAL_REST, timeout + session)
        self.assertLess(procedure.RENEWAL_REST, procedure.RENEWAL_MARGIN)

    def test_the_finish_step_synchronizes_only_the_applied_root_with_the_candidate(self):
        deletion, original = self.until("deletion"), Run.step

        def changed(change):
            def step(run, name):
                kept = self.world.load()["apps"]["root-aws"]
                if name == "finish":
                    with self.world.state() as state:
                        change(state["apps"]["root-aws"]["spec"])
                try:
                    original(run, name)
                finally:
                    if name == "finish":
                        with self.world.state() as state:
                            state["apps"]["root-aws"] = kept
            return patch.object(Run, "step", step)

        for change in (lambda spec: spec["source"].update(targetRevision="9" * 40),
                       lambda spec: spec["source"]["kustomize"].pop("commonAnnotations"),
                       lambda spec: spec["source"]["kustomize"]["patches"].append({"patch": "other"}),
                       lambda spec: spec["syncPolicy"].update(syncOptions=["Force=true"])):
            with changed(change), self.assertRaisesRegex(operator.Stop, "root|candidate"):
                self.attempt(deletion)
            deletion = None
            self.assertEqual(self.world.load().get("created", []), [])
            self.assertEqual(procedure.Procedure(self.site).state["completed"][-1], "internal")
        self.assertIn("Approval of public", self.attempt() and self.output)

    def test_a_deletion_that_reached_nothing_repeats_every_check(self):
        deletion = self.until("deletion")
        with self.world.state() as state:
            state["delete_fails"] = True
        with self.assertRaisesRegex(operator.Stop, "Unable to connect"):
            self.attempt(deletion)
        record = json.loads((procedure.Procedure(self.site).directory / "reset.json").read_bytes())
        self.assertIn("started", record)
        self.clock = NOON.replace(hour=4, minute=10)
        with self.assertRaisesRegex(operator.Stop, "would touch the daily backup window"):
            self.attempt()
        self.clock = NOON
        with self.world.state() as state:
            state["secrets"][CREDENTIAL].update(versions=["version-2"], scheduled="window")
        with self.assertRaisesRegex(operator.Stop, "has changed since its approval. Nothing was deleted"):
            self.attempt()
        self.assertIsNotNone(self.world.load()["cluster"])
        self.assertIn(CREDENTIAL, self.world.load()["secrets"])

    def test_a_due_renewal_stops_the_first_and_the_repeated_issuance(self):
        approval = self.until("deletion")
        self.world.unsettled = {"candidate-staging"}
        with self.assertRaisesRegex(operator.Stop, "candidate-staging did not settle"):
            self.attempt(approval)
        applies = self.world.load()["applies"]
        self.clock = datetime(2026, 2, 28, 23, 30, tzinfo=timezone.utc)
        with self.assertRaisesRegex(operator.Stop, "step certificate-issuance would request a new certificate"):
            self.attempt()
        self.clock = NOON
        self.world.lost_applies = 1
        with self.assertRaisesRegex(operator.Stop, "aws-cluster failed"):
            self.attempt()
        self.clock = datetime(2026, 2, 28, 23, 30, tzinfo=timezone.utc)
        with self.assertRaisesRegex(operator.Stop, "step certificate-issuance would request a new certificate"):
            self.attempt()
        # The interrupted apply is not in the list, and nothing followed it.
        self.assertEqual(self.world.load()["applies"], applies)

    def test_an_unreadable_plan_of_the_public_stage_is_planned_again(self):
        public = self.until("public")
        record = Path(procedure.Procedure(self.site).state["records"]["public"])
        for content in (b"", b"{"):
            (record / "approval.json").write_bytes(content)
            again = self.attempt()
            self.assertNotEqual(again, public)
            record = Path(procedure.Procedure(self.site).state["records"]["public"])
        self.assertIsNone(self.attempt(again))

    def test_the_deletion_covers_only_the_approved_storage(self):
        """Another volume appears between the last comparison of the command and the deletion."""
        deletion, original = self.until("deletion"), procedure.Session.reset

        def appears(session, *arguments, **options):
            if "--yes" in arguments:
                with self.world.state() as state:
                    state["volumes"].append(resets.volume("pvc-9", "trove-db-9", "vol-" + "9" * 17))
                    state["volume_claims"] = {**state.get("volume_claims", {}), "vol-" + "9" * 17: "trove-db-9"}
            return original(session, *arguments, **options)

        with patch.object(procedure.Session, "reset", appears), self.assertRaisesRegex(operator.Stop, "volume pvc-9"):
            self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        self.assertEqual(self.world.calls("aws", "ec2", "delete-volume"), [])

    def test_the_deletion_uses_only_the_approved_candidate(self):
        deletion, original = self.until("deletion"), procedure.Session.reset
        candidate = self.root / "candidate.json"
        data = candidate.read_bytes()

        def substituted(session, *arguments, **options):
            if "--yes" in arguments:
                candidate.write_bytes(data.replace(b"sha-", b"SHA-", 1))
            return original(session, *arguments, **options)

        with patch.object(procedure.Session, "reset", substituted), self.assertRaisesRegex(operator.Stop, "The candidate differs"):
            self.attempt(deletion)
        self.assertIsNotNone(self.world.load()["cluster"])
        candidate.write_bytes(data)
        self.assertIsNotNone(self.attempt())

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
                    procedure, "Reset", lambda site, approval, restart: Run(self.world, site, approval, restart=restart)):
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
