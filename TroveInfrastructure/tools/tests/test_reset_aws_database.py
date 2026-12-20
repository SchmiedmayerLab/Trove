# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the development database reset against stand-ins for kubectl and the AWS CLI."""

import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/reset_aws_database.py"
REVISION = "0123456789abcdef0123456789abcdef01234567"
ENDPOINT = "https://EXAMPLE.gr7.us-west-2.eks.amazonaws.com"
ROLE = "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/operator"

# Both stand-ins log to one file, so the tests see the order of all calls.
FAKE_KUBECTL = textwrap.dedent("""\
    #!{python}
    import copy, json, os, sys
    arguments = sys.argv[1:]
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps(["kubectl", *arguments]) + "\\n")
    path = os.environ["FAKE_STATE"]
    state = json.load(open(path))
    def merge(base, change):
        for key, value in change.items():
            base[key] = merge(base.get(key, {{}}), value) if isinstance(value, dict) else value
        return base
    def show(value):
        print(json.dumps(value) if value is not None else "")
    command = arguments[0]
    if command == "config":
        print(state["server"])
    elif command == "get":
        kind = arguments[1]
        if kind == "application":
            show(state["apps"].get(arguments[2]))
        elif kind == "clusters.postgresql.cnpg.io/keycloak-db":
            show(state["keycloak_cluster"])
        elif kind.startswith("clusters.postgresql.cnpg.io/"):
            show(state["cluster"])
        elif kind == "persistentvolumeclaims":
            show({{"items": state["claims"]}})
        elif kind == "persistentvolumes":
            show({{"items": state["volumes"]}})
        elif kind == "configmap":
            show(state["configmap"])
        elif kind.startswith("objectstores.barmancloud.cnpg.io/"):
            show(state["stores"].get(kind.split("/")[1]))
        elif kind == "cronjob":
            show(state["cronjob"])
        elif kind in ("scheduledbackups.postgresql.cnpg.io", "backups.postgresql.cnpg.io", "jobs.batch"):
            show(state["backup_lists"].get(kind))
        else:
            sys.exit("Unexpected kubectl read")
    elif command == "patch":
        app = state["apps"][arguments[2]]
        body = json.loads(arguments[arguments.index("--patch") + 1])
        if "json" in arguments:
            app["spec"]["syncPolicy"].pop("automated")
            if arguments[2] == "root-aws" and state.get("backup_after_pause"):
                state["backup_lists"]["jobs.batch"]["items"].append(state["backup_after_pause"])
            if arguments[2] == "root-aws" and state.get("volume_after_pause"):
                state["volumes"].append(state["volume_after_pause"])
            if arguments[2] == "root-aws" and state.get("cluster_uid_after_pause"):
                state["cluster"]["metadata"]["uid"] = state["cluster_uid_after_pause"]
        else:
            merge(app, body)
            if body.get("status", {{}}).get("operationState", {{}}).get("phase") == "Terminating":
                app.pop("operation", None)
            if arguments[2] == "root-aws" and app["spec"]["syncPolicy"].get("automated") and "spec" in body:
                app["operation"] = {{"sync": {{"source": copy.deepcopy(app["spec"]["source"])}}}}
    elif command == "delete":
        kind = arguments[1]
        if kind.startswith("clusters.postgresql.cnpg.io/"):
            state["cluster"] = None
        elif kind == "persistentvolumeclaims":
            state["claims"] = []
        elif kind == "persistentvolume":
            state["volumes"] = [volume for volume in state["volumes"] if volume["metadata"]["name"] != arguments[2]]
    json.dump(state, open(path, "w"))
    """)

FAKE_TOFU = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    arguments = sys.argv[1:]
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps(["tofu", *arguments]) + "\\n")
    state = json.load(open(os.environ["FAKE_STATE"]))
    if any(key.startswith(("TF_CLI_ARGS", "TOFU_CLI_ARGS")) for key in os.environ):
        sys.exit("Unexpected injected CLI argument")
    if arguments[1:] == ["workspace", "show"]:
        print(state.get("workspace", "default"))
    elif arguments[1:] == ["state", "pull"]:
        print(json.dumps({{"version": 4, "lineage": "fixture-lineage", "serial": 1,
                          "outputs": {{name: {{"value": value}} for name, value in state["outputs"].items()}}}}))
    else:
        sys.exit("Unexpected tofu command")
    """)

FAKE_AWS = textwrap.dedent("""\
    #!{python}
    import json, os, sys
    arguments = sys.argv[1:]
    with open(os.environ["FAKE_LOG"], "a") as log:
        log.write(json.dumps(["aws", *arguments]) + "\\n")
    state = json.load(open(os.environ["FAKE_STATE"]))
    if arguments[:2] == ["sts", "get-caller-identity"]:
        print(json.dumps({{"Arn": state["identity"], "Account": state["identity"].split(":")[4]}}))
    elif arguments[:2] == ["eks", "describe-cluster"]:
        print(json.dumps({{"cluster": {{"endpoint": state["endpoint"]}}}}))
    elif arguments[:2] == ["s3api", "list-objects-v2"]:
        print(json.dumps(state.get("prefixes", ["databases/trove-db/", "databases/keycloak-db/"])))
    elif arguments[:2] == ["ec2", "describe-volumes"]:
        volume = arguments[3]
        if volume in state.get("deleted_volumes", []):
            sys.exit("An error occurred (InvalidVolume.NotFound): The volume does not exist.")
        claim = state.get("volume_claims", {{}}).get(volume, {{
            "vol-0aaaaaaaaaaaaaaaa": "trove-db-1", "vol-0bbbbbbbbbbbbbbbb": "trove-db-1-wal"}}.get(volume))
        print(json.dumps({{"Volumes": [{{"VolumeId": volume, "Tags": [
            {{"Key": "kubernetes.io/created-for/pvc/name", "Value": claim}},
            {{"Key": "kubernetes.io/created-for/pvc/namespace", "Value": "trove"}}]}}]}}))
    """)


def application(name, automated=True, running=False):
    app = {"metadata": {"name": name, "resourceVersion": "5"},
           "spec": {"source": {"targetRevision": "1" * 40}, "syncPolicy": {"retry": {"limit": 5}}}}
    if automated:
        app["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True}
    if running:
        app["operation"] = {"sync": {"source": {"targetRevision": "1" * 40}}}
    return app


def volume(name, claim, handle, namespace="trove"):
    return {"metadata": {"name": name, "uid": f"uid-{name}"}, "spec": {"claimRef": {"namespace": namespace, "name": claim,
                                                                                       "uid": f"uid-{claim}"},
                                                 "csi": {"volumeHandle": handle}}}


def state(**changes):
    value = {
        "server": ENDPOINT, "endpoint": ENDPOINT, "identity": ROLE,
        "apps": {name: application(name) for name in ("root-aws", "infrastructure", "apps")},
        "cluster": {"metadata": {"name": "trove-db", "uid": "uid-trove-db"}, "spec": {"plugins": [{
            "name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
            "parameters": {"barmanObjectName": "trove-backup"}}]}},
        "keycloak_cluster": None,
        "backup_lists": {kind: {"items": []} for kind in (
            "scheduledbackups.postgresql.cnpg.io", "backups.postgresql.cnpg.io", "jobs.batch")},
        "outputs": {"account_id": "111122223333", "region": "us-west-2", "cluster_name": "trove-dev", "cluster_endpoint": ENDPOINT,
                    "artifact_bucket": "trove-dev-artifacts-example",
                    "recovery_policy": {"mode": "bounded", "window_days": 14}},
        "stores": {"trove-backup": {"spec": {"configuration": {
            "destinationPath": "s3://trove-dev-backups-example/databases"}}}},
        "cronjob": {"spec": {"jobTemplate": {"spec": {"template": {"spec": {"containers": [{"name": "copy", "env": [
            {"name": "ARTIFACT_BUCKET", "value": "trove-dev-artifacts-example"},
            {"name": "BACKUP_BUCKET", "value": "trove-dev-backups-example"}]}]}}}}}},
        "claims": [{"metadata": {"name": "trove-db-1", "uid": "uid-trove-db-1"}},
                   {"metadata": {"name": "trove-db-1-wal", "uid": "uid-trove-db-1-wal"}}],
        "volumes": [volume("pvc-1", "trove-db-1", "vol-0aaaaaaaaaaaaaaaa"),
                    volume("pvc-2", "trove-db-1-wal", "vol-0bbbbbbbbbbbbbbbb"),
                    volume("pvc-3", "keycloak-db-1", "vol-0cccccccccccccccc")],
        "configmap": {"data": {"S3_BUCKET": "trove-dev-artifacts-example"}},
    }
    value.update(changes)
    return value


class ResetTests(unittest.TestCase):
    def run_reset(self, *extra, environment="dev", fake=None,
                  buckets=("trove-dev-artifacts-example", "trove-dev-backups-example")):
        fake = fake or state()
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            for name, source in (("kubectl", FAKE_KUBECTL), ("aws", FAKE_AWS), ("tofu", FAKE_TOFU)):
                (directory / name).write_text(source.format(python=sys.executable))
                (directory / name).chmod(0o755)
            (directory / "state").write_text(json.dumps(fake))
            data = directory / "tofu-data"
            data.mkdir()
            backend = {"type": fake.get("backend_type", "s3"), "config": {"bucket": "trove-dev-tofu-state-111122223333",
                       "region": "us-west-2", "key": fake.get("backend_key", "aws/terraform.tfstate")}}
            (data / "terraform.tfstate").write_text(json.dumps({"backend": backend}))
            (directory / "log").touch()
            digests = {"server": "1", "web": "2", "validator": "3", "authoring": "4"}
            repositories = {"server": "trove-server", "web": "trove-web", "validator": "trove-fhir-validator",
                            "authoring": "trove-authoring-worker"}
            (directory / "candidate.json").write_text(json.dumps({
                "schemaVersion": 1, "sourceRevision": REVISION, "validatorIdentity": "sha256:" + "7" * 64,
                "images": {component: {"repository": f"ghcr.io/schmiedmayerlab/{repositories[component]}",
                                       "digest": "sha256:" + digit * 64} for component, digit in digests.items()}}))
            result = subprocess.run(
                [sys.executable, str(SCRIPT), "--environment", environment, "--candidate",
                 str(directory / "candidate.json"), "--artifact-bucket", buckets[0],
                 *(["--backup-bucket", buckets[1]] if buckets[1] else []),
                 "--wait-seconds", "0", *extra],
                capture_output=True, text=True, timeout=60,
                env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "FAKE_LOG": str(directory / "log"),
                     "FAKE_STATE": str(directory / "state"), "TF_DATA_DIR": str(data), "AWS_REGION": "us-west-2",
                     "AWS_DEFAULT_REGION": "us-west-2", "TF_CLI_ARGS_state": "-state=obsolete.tfstate"})
            calls = [json.loads(line) for line in (directory / "log").read_text().splitlines()]
            return result, calls, json.loads((directory / "state").read_text())

    def test_refuses_every_environment_but_dev(self):
        for environment in ("prod", "staging", "dev2"):
            with self.subTest(environment=environment):
                result, calls, _ = self.run_reset("--yes", environment=environment)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("only in the dev environment", result.stderr)
                self.assertEqual(calls, [])

    def test_refuses_another_role_or_cluster(self):
        for changes, message in (
            ({"identity": "arn:aws:sts::111122223333:assumed-role/trove-prod-deployer/operator"}, "provisioning role"),
            ({"identity": "arn:aws:sts::111122223333:assumed-role/trove-dev-github-deploy/run"}, "provisioning role"),
            ({"server": "https://OTHER.gr7.us-west-2.eks.amazonaws.com"}, "is not trove-dev"),
        ):
            with self.subTest(changes=changes):
                result, calls, _ = self.run_reset("--yes", fake=state(**changes))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse([call for call in calls if call[1] in ("patch", "delete") or "rm" in call])

    def test_without_yes_lists_what_it_would_delete_and_changes_nothing(self):
        result, calls, after = self.run_reset()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pvc-1 (vol-0aaaaaaaaaaaaaaaa), pvc-2 (vol-0bbbbbbbbbbbbbbbb)", result.stdout)
        self.assertIn("Backups: s3://trove-dev-backups-example/databases/trove-db/\n", result.stdout)
        self.assertIn("s3://trove-dev-artifacts-example", result.stdout)
        self.assertNotIn("pvc-3", result.stdout)
        self.assertEqual({tuple(call[:2]) for call in calls} - {
            ("kubectl", "get"), ("kubectl", "config"), ("aws", "sts"), ("aws", "eks"), ("aws", "s3api"), ("aws", "ec2")}, set())
        self.assertEqual({call[2] for call in calls if call[1] in ("s3api", "ec2")}, {"list-objects-v2", "describe-volumes"})
        self.assertEqual(after, state())

    def disposable_state(self, **changes):
        fake = state(stores={}, cronjob=None)
        fake["outputs"]["recovery_policy"] = {"mode": "disposable", "window_days": None}
        fake.update(changes)
        if fake["cluster"]:
            fake["cluster"]["spec"].pop("plugins")
        fake["apps"]["infrastructure"]["spec"]["source"].update(
            repoURL="https://github.com/SchmiedmayerLab/Trove.git",
            path="TroveInfrastructure/infrastructure/aws-dev-disposable")
        return fake

    def disposable_reset(self, **changes):
        fake = self.disposable_state(**changes)
        return self.run_reset("--yes", "--no-backups", fake=fake, buckets=("trove-dev-artifacts-example", None))

    def test_missing_or_mismatched_disposable_policy_blocks_reset(self):
        for defect in ("missing", "bounded", "malformed", "wrong-account", "wrong-endpoint", "wrong-bucket", "overlay"):
            fake = self.disposable_state()
            outputs = fake["outputs"]
            if defect == "missing":
                outputs.pop("recovery_policy")
            elif defect == "bounded":
                outputs["recovery_policy"] = {"mode": "bounded", "window_days": 14}
            elif defect == "malformed":
                outputs["recovery_policy"] = {"mode": "disposable"}
            elif defect == "wrong-account":
                outputs["account_id"] = "000000000000"
            elif defect == "wrong-endpoint":
                outputs["cluster_endpoint"] = "https://other.example.org"
            elif defect == "wrong-bucket":
                outputs["artifact_bucket"] = "trove-dev-artifacts-other"
            else:
                fake["apps"]["infrastructure"]["spec"]["source"]["path"] = "TroveInfrastructure/infrastructure/aws-dev"
            result, calls, after = self.run_reset("--yes", "--no-backups", fake=fake,
                                                  buckets=("trove-dev-artifacts-example", None))
            with self.subTest(defect=defect):
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Reset requires", result.stderr)
                self.assertEqual(after, fake)
                self.assertFalse(any(call[1] in ("patch", "delete") or "rm" in call or "delete-volume" in call for call in calls))

    def test_outstanding_backup_workloads_block_reset_before_any_mutation(self):
        for kind, item in (
            ("scheduledbackups.postgresql.cnpg.io", {"metadata": {"name": "keycloak-db-daily"}}),
            ("backups.postgresql.cnpg.io", {"status": {"phase": "running"}}),
            ("backups.postgresql.cnpg.io", {}),
            ("jobs.batch", {"metadata": {"name": "trove-artifact-backup-001"}, "status": {"active": 1}}),
            ("jobs.batch", {"metadata": {"ownerReferences": [{"kind": "CronJob", "name": "trove-artifact-backup"}]}}),
            ("jobs.batch", {"spec": {"template": {"spec": {"serviceAccountName": "trove-artifact-backup"}}}}),
            ("jobs.batch", {"metadata": {"ownerReferences": [{"kind": "Backup", "apiVersion": "postgresql.cnpg.io/v1"}]}}),
        ):
            fake = self.disposable_state()
            fake["backup_lists"][kind]["items"] = [item]
            result, calls, after = self.run_reset("--yes", "--no-backups", fake=fake,
                                                  buckets=("trove-dev-artifacts-example", None))
            with self.subTest(kind=kind, item=item):
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("backup", result.stderr)
                self.assertEqual(after, fake)
                self.assertFalse(any(call[1] in ("patch", "delete") or "rm" in call or "delete-volume" in call for call in calls))

        fake = self.disposable_state()
        fake["backup_lists"].pop("jobs.batch")
        result, calls, after = self.run_reset("--yes", "--no-backups", fake=fake,
                                              buckets=("trove-dev-artifacts-example", None))
        self.assertIn("Could not verify outstanding backup workloads", result.stderr)
        self.assertEqual(after, fake)
        self.assertFalse(any(call[1] in ("patch", "delete") or "rm" in call for call in calls))

    def test_rechecks_backups_after_stopping_sync(self):
        result, calls, _ = self.disposable_reset(backup_after_pause={
            "metadata": {"name": "trove-artifact-backup-new"}, "status": {"active": 1}})
        self.assertIn("outstanding backup job", result.stderr)
        self.assertTrue(any(call[1] == "patch" for call in calls))
        self.assertFalse(any(call[1] == "delete" or "rm" in call or "delete-volume" in call for call in calls))

    def test_rejects_noncanonical_disposable_state(self):
        for defect in ({"backend_type": "local"}, {"backend_key": "wrong/state.tfstate"}, {"workspace": "stale"}):
            with self.subTest(defect=defect):
                result, calls, _ = self.disposable_reset(**defect)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("backend", result.stderr)
                self.assertFalse(any(call[1] in ("patch", "delete") or "rm" in call or "delete-volume" in call for call in calls))

    def test_refuses_unreviewed_target_changes_after_stopping_sync(self):
        added = volume("pvc-new", "trove-db-2", "vol-0dddddddddddddddd")
        changes = ({"volume_after_pause": added, "volume_claims": {"vol-0dddddddddddddddd": "trove-db-2"}},
                   {"cluster_uid_after_pause": "uid-new-trove-db"})
        for change in changes:
            with self.subTest(change=change):
                result, calls, _ = self.disposable_reset(**change)
                self.assertIn("Reset targets changed", result.stderr)
                self.assertTrue(any(call[1] == "patch" for call in calls))
                self.assertFalse(any(call[1] == "delete" or "rm" in call or "delete-volume" in call for call in calls))

    def test_terminal_backup_history_does_not_block_disposable_reset(self):
        fake = self.disposable_state()
        fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = [{"status": {"phase": "completed"}}]
        fake["backup_lists"]["jobs.batch"]["items"] = [{"metadata": {"name": "trove-artifact-backup-old"},
                                                       "status": {"conditions": [{"type": "Complete", "status": "True"}]}}]
        result, _, _ = self.run_reset("--yes", "--no-backups", fake=fake,
                                      buckets=("trove-dev-artifacts-example", None))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_resets_in_order_and_keeps_keycloak(self):
        result, calls, after = self.disposable_reset()
        self.assertEqual(result.returncode, 0, result.stderr)
        changes = [call for call in calls if call[1] in ("patch", "delete") or call[1:3] in (["ec2", "delete-volume"],
                                                                                           ["s3", "rm"], ["ec2", "wait"])]
        summary = [" ".join(call[:4]) for call in changes]
        self.assertEqual(summary, [
            "kubectl patch application root-aws",
            "kubectl patch application infrastructure",
            "kubectl patch application apps",
            "kubectl delete clusters.postgresql.cnpg.io/trove-db --namespace",
            "kubectl delete persistentvolumeclaims --namespace",
            "aws ec2 wait volume-available",
            "aws ec2 delete-volume --volume-id",
            "kubectl delete persistentvolume pvc-1",
            "aws ec2 wait volume-available",
            "aws ec2 delete-volume --volume-id",
            "kubectl delete persistentvolume pvc-2",
            "aws s3 rm s3://trove-dev-artifacts-example",
            "kubectl patch application root-aws",
            "kubectl patch application root-aws",
        ])
        self.assertEqual([call[4] for call in changes if call[1:3] == ["ec2", "delete-volume"]],
                         ["vol-0aaaaaaaaaaaaaaaa", "vol-0bbbbbbbbbbbbbbbb"])
        self.assertNotIn("keycloak", json.dumps(changes))
        # The revision patch is the revision command's patch; then the root's own policy returns.
        revision = json.loads(changes[-2][changes[-2].index("--patch") + 1])
        self.assertEqual(revision["spec"]["source"]["targetRevision"], REVISION)
        self.assertEqual(set(revision["spec"]["source"]), {"targetRevision", "kustomize"})
        self.assertEqual(revision["spec"]["source"]["kustomize"]["commonAnnotations"][
            "troveplatform.org/fhir-validator-identity"], "sha256:" + "7" * 64)
        restored = json.loads(changes[-1][changes[-1].index("--patch") + 1])
        self.assertEqual(restored, {"spec": {"syncPolicy": {"automated": {"prune": True, "selfHeal": True}}}})
        self.assertIn(f"Argo CD started a sync of {REVISION}", result.stdout)
        self.assertEqual([volume["metadata"]["name"] for volume in after["volumes"]], ["pvc-3"])
        self.assertIsNone(after["cluster"])
        self.assertNotIn("automated", after["apps"]["infrastructure"]["spec"]["syncPolicy"])

    def test_ends_running_operations_and_resumes_an_interrupted_reset(self):
        apps = {"root-aws": application("root-aws", automated=False),
                "infrastructure": application("infrastructure", running=True),
                "apps": application("apps", automated=False)}
        result, calls, after = self.disposable_reset(apps=apps, cluster=None, claims=[])
        self.assertEqual(result.returncode, 0, result.stderr)
        terminations = [json.loads(call[call.index("--patch") + 1]) for call in calls
                        if call[1] == "patch" and "Terminating" in call[-1]]
        self.assertEqual(terminations, [{"metadata": {"resourceVersion": "5"},
                                         "status": {"operationState": {"phase": "Terminating"}}}])
        # The volumes of the deleted claims are still found and deleted.
        self.assertEqual([volume["metadata"]["name"] for volume in after["volumes"]], ["pvc-3"])
        self.assertEqual(after["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"],
                         {"prune": True, "selfHeal": True})

    def test_refuses_buckets_outside_the_environment_or_named_otherwise_by_the_manifests(self):
        for buckets, fake, message in (
            (("trove-prod-artifacts-example", "trove-dev-backups-example"), None, "artifacts bucket"),
            (("trove-dev-artifacts-example", "other-backups"), None, "backups bucket"),
            (("trove-dev-artifacts-example", "trove-dev-backups-example"),
             state(configmap={"data": {"S3_BUCKET": "someone-elses-bucket"}}), "another artifact bucket"),
            (("trove-dev-artifacts-example", "trove-dev-backups-example"),
             state(stores={"trove-backup": {"spec": {"configuration": {"destinationPath": "s3://elsewhere/databases"}}}}),
             "archives to"),
            (("trove-dev-artifacts-other", "trove-dev-backups-example"), None, "another artifact bucket"),
        ):
            with self.subTest(buckets=buckets, message=message):
                result, calls, _ = self.run_reset("--yes", fake=fake, buckets=buckets)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse([call for call in calls if call[1] in ("patch", "delete") or "rm" in call])

    def test_requires_the_backup_configuration_unless_backups_are_off(self):
        for changes, message in (({"stores": {}}, "ObjectStore trove-backup does not exist"),
                                 ({"cronjob": None}, "CronJob trove-artifact-backup does not exist")):
            with self.subTest(changes=changes):
                result, calls, _ = self.run_reset("--yes", fake=state(**changes))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse([call for call in calls if call[1] in ("patch", "delete") or "rm" in call])
        result, calls, _ = self.disposable_reset()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[3] for call in calls if call[1:3] == ["s3", "rm"]], ["s3://trove-dev-artifacts-example"])

    def test_no_backups_cannot_bypass_deployed_archiving(self):
        for fake in (state(), state(stores={}), state(stores={}, cronjob=None)):
            result, calls, after = self.run_reset("--yes", "--no-backups", fake=fake,
                                                  buckets=("trove-dev-artifacts-example", None))
            self.assertIn("conflicts with deployed backup", result.stderr)
            self.assertEqual(after, fake)
            self.assertFalse(any("rm" in call or "delete-volume" in call for call in calls))

    def test_preserves_the_archives_of_a_replaced_cluster(self):
        cluster = state()["cluster"]
        cluster["spec"]["plugins"][0]["parameters"]["serverName"] = "trove-db-2"
        prefixes = ["databases/keycloak-db/", "databases/trove-db-2/", "databases/trove-db-analytics/",
                    "databases/trove-db/", "databases/trove-dbx/"]
        fake = state(cluster=cluster, prefixes=prefixes)
        result, calls, after = self.run_reset("--yes", fake=fake)
        self.assertIn("Reset is blocked", result.stderr)
        self.assertEqual(after, fake)
        self.assertFalse(any("rm" in call or "delete-volume" in call or call[1] in ("patch", "delete") for call in calls))
        for server in ("keycloak-db", "trove-dbx", "trove-db-analytics"):
            cluster["spec"]["plugins"][0]["parameters"]["serverName"] = server
            result, _, _ = self.run_reset("--yes", fake=state(cluster=cluster))
            self.assertNotEqual(result.returncode, 0, server)

    def test_refuses_an_ebs_volume_tagged_for_another_claim(self):
        result, calls, _ = self.run_reset("--yes", fake=state(volume_claims={"vol-0aaaaaaaaaaaaaaaa": "keycloak-db-1"}))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("was not created for the claim trove/trove-db-1", result.stderr)
        # The tags are checked in the inventory, before anything changes.
        self.assertFalse([call for call in calls if call[1] in ("patch", "delete") or "rm" in call
                          or call[1:3] == ["ec2", "delete-volume"]])

    def test_a_rerun_tolerates_an_ebs_volume_that_is_already_deleted(self):
        result, calls, after = self.disposable_reset(deleted_volumes=["vol-0aaaaaaaaaaaaaaaa"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([volume["metadata"]["name"] for volume in after["volumes"]], ["pvc-3"])
        self.assertEqual([call[4] for call in calls if call[1:3] == ["ec2", "delete-volume"]], ["vol-0bbbbbbbbbbbbbbbb"])

    def test_restores_the_committed_root_policy(self):
        script = (ROOT / "tools/reset_aws_database.py").read_text()
        committed = yaml.safe_load((ROOT / "argocd-apps/aws/root-app.yaml").read_text())["spec"]["syncPolicy"]["automated"]
        self.assertIn(f"ROOT_AUTOMATED = {json.dumps(committed).replace('true', 'True')}", script)


    def test_uses_the_committed_backup_names(self):
        documents = list(yaml.safe_load_all((ROOT / "infrastructure/aws/backup.yaml").read_text()))
        store = next(document for document in documents if document["kind"] == "ObjectStore")
        job = next(document for document in documents if document["kind"] == "CronJob")
        overlay = (ROOT / "infrastructure/aws/kustomization.yaml").read_text()
        script = SCRIPT.read_text()
        self.assertIn(f'OBJECT_STORE = "{store["metadata"]["name"]}"', script)
        self.assertIn(f'ARTIFACT_BACKUP = "{job["metadata"]["name"]}"', script)
        self.assertIn('BACKUP_PLUGIN = "barman-cloud.cloudnative-pg.io"', script)
        patch = next(item["patch"] for item in yaml.safe_load(overlay)["patches"]
                     if "/spec/plugins" in item.get("patch", ""))
        plugins = next(operation["value"] for operation in yaml.safe_load(patch) if operation["path"] == "/spec/plugins")
        # No serverName parameter: the plugin archives under destinationPath/CLUSTER/.
        self.assertEqual(plugins, [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
                                    "parameters": {"barmanObjectName": store["metadata"]["name"]}}])

if __name__ == "__main__":
    unittest.main()
