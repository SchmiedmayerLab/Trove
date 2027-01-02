# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Run the development database reset against stand-ins for kubectl and the AWS CLI."""

import copy
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
import reset_aws_database  # noqa: E402

SCRIPT = ROOT / "tools/reset_aws_database.py"
REVISION = "0123456789abcdef0123456789abcdef01234567"
ENDPOINT = "https://EXAMPLE.gr7.us-west-2.eks.amazonaws.com"
ROLE = "arn:aws:sts::111122223333:assumed-role/trove-dev-deployer/operator"

# The command with a clock that shows the moments of FAKE_CLOCK one after the other.
RUNNER = textwrap.dedent(f"""\
    import datetime, os, sys
    sys.dont_write_bytecode = True
    sys.path.insert(0, {str(ROOT / "tools")!r})
    import reset_aws_database
    moments = [datetime.datetime.fromisoformat(item) for item in os.environ["FAKE_CLOCK"].split()]
    reset_aws_database.now = lambda: moments.pop(0) if len(moments) > 1 else moments[0]
    try:
        reset_aws_database.main()
    except RuntimeError as error:
        sys.exit(f"Failed: {{error}}")
    """)
NOON = "2026-01-05T12:00:00+00:00"

# Both stand-ins log to one file, so the tests see the order of all calls.
FAKE_KUBECTL = textwrap.dedent("""\
    #!{python}
    import calendar, copy, json, os, sys, time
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
        print(json.dumps({{"clusters": [{{"cluster": {{"server": state["server"], **state.get("tls", {{}})}}}}]}}))
    elif command == "get":
        kind = arguments[1]
        if kind == "application":
            show(state["apps"].get(arguments[2]))
        elif kind == "clusters.postgresql.cnpg.io/keycloak-db":
            show(state["keycloak_cluster"])
        elif kind.startswith("clusters.postgresql.cnpg.io/"):
            show(state["cluster"])
        elif kind.startswith(("persistentvolumeclaims/", "persistentvolumes/")):
            kind, name = kind.split("/")
            items = state["claims" if kind == "persistentvolumeclaims" else "volumes"]
            show(next((item for item in items if item["metadata"]["name"] == name), None))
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
        elif kind == "deployment":
            show(state["deployment"])
        elif kind == "job":
            show(state.get("operator_job"))
        elif kind == "pods":
            show({{"items": state.get("pods", [])}})
        elif kind in ("scheduledbackups.postgresql.cnpg.io", "backups.postgresql.cnpg.io", "jobs.batch"):
            show(state["backup_lists"].get(kind))
        else:
            sys.exit("Unexpected kubectl read")
    elif command == "scale":
        state["deployment"]["spec"]["replicas"] = 0
        state["secrets"].update(state.pop("secrets_after_stop", {{}}))
    elif command == "patch":
        app = state["apps"][arguments[2]]
        body = json.loads(arguments[arguments.index("--patch") + 1])
        if "json" in arguments:
            app["spec"]["syncPolicy"].pop("automated")
            if arguments[2] == "root-aws" and state.get("backup_after_pause"):
                state["backup_lists"]["jobs.batch"]["items"].append(state["backup_after_pause"])
            if arguments[2] == "root-aws" and state.get("database_backup_after_pause"):
                state["backup_lists"]["backups.postgresql.cnpg.io"]["items"].append(state["database_backup_after_pause"])
            if arguments[2] == "root-aws" and state.get("volume_after_pause"):
                state["volumes"].append(state["volume_after_pause"])
            if arguments[2] == "root-aws" and state.get("cluster_uid_after_pause"):
                state["cluster"]["metadata"]["uid"] = state["cluster_uid_after_pause"]
            if arguments[2] == "root-aws" and state.get("keycloak_uid_after_pause"):
                state["keycloak_cluster"]["metadata"]["uid"] = state["keycloak_uid_after_pause"]
        else:
            merge(app, body)
            if body.get("status", {{}}).get("operationState", {{}}).get("phase") == "Terminating":
                app.pop("operation", None)
            if arguments[2] == "root-aws" and app["spec"]["syncPolicy"].get("automated") and "spec" in body:
                app["operation"] = {{"sync": {{"source": copy.deepcopy(app["spec"]["source"])}}}}
                generation = state.get("generation_after_sync")
                if generation and "syncPolicy" in body.get("spec", {{}}):
                    ready = {{"conditions": [{{"type": kind, "status": "True"}} for kind in ("Ready", "ContinuousArchiving")]}}
                    state["cluster"] = {{"metadata": {{"name": "trove-db", "uid": "uid-" + generation,
                        "creationTimestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}}, "status": ready,
                        "spec": {{"plugins": [{{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
                        "parameters": {{"barmanObjectName": "trove-backup", "serverName": "trove-db-" + generation}}}}]}}}}
                    keycloak = state["keycloak_cluster"]
                    keycloak["spec"]["plugins"][0]["parameters"]["serverName"] = "keycloak-db-" + generation
                    keycloak["status"] = ready
    elif command == "create":
        document = json.loads(sys.stdin.read())
        document["metadata"]["name"] = document["metadata"].pop("generateName") + str(len(state.setdefault("created", [])))
        # The current time, but at least one second after the backup created before, so that a retry is always newer than
        # the failure it replaces.
        created = int(time.time())
        if state["created"]:
            created = max(created, calendar.timegm(time.strptime(state["created"][-1]["metadata"]["creationTimestamp"],
                                                                "%Y-%m-%dT%H:%M:%SZ")) + 1)
        document["metadata"]["creationTimestamp"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(created))
        state["created"].append(document)
        state["backup_lists"]["backups.postgresql.cnpg.io"]["items"].append(document)
        show(document)
    elif command == "delete" and state.pop("delete_fails", False):
        json.dump(state, open(path, "w"))
        sys.exit("Unable to connect to the server")
    elif command == "delete":
        *_, kind, name = arguments[2].split("/")
        items = [state["cluster"]] if kind == "clusters" else state["claims" if kind == "persistentvolumeclaims" else "volumes"]
        live = next((item for item in items if item and item["metadata"]["name"] == name), None)
        if live is None:
            sys.exit("Error from server (NotFound): " + name + " not found")
        if live["metadata"]["uid"] != json.loads(sys.stdin.read())["preconditions"]["uid"]:
            sys.exit("Error from server (Conflict): the UID in the precondition does not match")
        if kind == "clusters":
            state["cluster"] = None
            if state.get("volume_during_deletion"):
                state["volumes"].append(state["volume_during_deletion"])
        else:
            items.remove(live)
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
    if arguments[:2] == ["s3", "rm"] and state.get("rm_fails"):
        state["rm_fails"] = False
        json.dump(state, open(os.environ["FAKE_STATE"], "w"))
        sys.exit("upload failed: connection reset")
    def save():
        json.dump(state, open(os.environ["FAKE_STATE"], "w"))
    if arguments[:2] == ["s3", "rm"] and state.get("secrets_during_rm"):
        state["secrets"].update(state.pop("secrets_during_rm"))
        save()
    if arguments[:2] == ["ec2", "wait"] and arguments[4] in state.get("attached", []):
        sys.exit("Waiter VolumeAvailable failed: Max attempts exceeded")
    if arguments[:2] == ["ec2", "delete-volume"]:
        state.setdefault("deleted_volumes", []).append(arguments[3])
        save()
    if arguments[0] == "secretsmanager":
        secrets = state["secrets"]
        operation, target = arguments[1], arguments[arguments.index("--secret-id") + 1] if "--secret-id" in arguments else None
        name = next((name for name, secret in secrets.items() if target in (name, secret["arn"])), None)
        if operation == "list-secrets":
            assert "--include-planned-deletion" in arguments
            prefix = arguments[arguments.index("--filters") + 1].removeprefix("Key=name,Values=")
            print(json.dumps({{"names": [name for name in [*secrets, *state.get("lagging", [])] if name.startswith(prefix)],
                              "next": None}}))
        elif operation == "describe-secret":
            if name is None:
                sys.exit("An error occurred (ResourceNotFoundException) when calling the DescribeSecret operation")
            secret = secrets[name]
            print(json.dumps({{"Name": name, "ARN": secret["arn"], "VersionIdsToStages": {{v: ["AWSCURRENT"] for v in secret["versions"]}},
                              **({{"DeletedDate": "2026-12-25"}} if "scheduled" in secret else {{}})}}))
            # A deletion without recovery finishes a moment later.
            if secret.get("scheduled") == "deleting":
                del secrets[name]
                save()
        elif operation == "delete-secret":
            assert "--force-delete-without-recovery" in arguments and target.startswith("arn:")
            if name is not None:
                secrets[name] |= {{"scheduled": "deleting", "versions": []}}
            if state.pop("secret_deletion_fails", False):
                save()
                sys.exit("Connection reset")
            save()
        else:
            sys.exit("Unexpected Secrets Manager call")
    elif arguments[:2] == ["sts", "get-caller-identity"]:
        print(json.dumps({{"Arn": state["identity"], "Account": state["identity"].split(":")[4]}}))
    elif arguments[:2] == ["eks", "describe-cluster"]:
        print(json.dumps({{"cluster": {{"endpoint": state["endpoint"], "resourcesVpcConfig": {{"endpointPublicAccess": "tls" not in state}}}}}}))
    elif arguments[:2] == ["s3api", "list-objects-v2"]:
        print(json.dumps(state.get("prefixes", ["databases/trove-db/", "databases/keycloak-db/"])))
    elif arguments[:2] in (["s3api", "list-object-versions"], ["s3api", "list-multipart-uploads"]):
        bucket, prefix = arguments[arguments.index("--bucket") + 1], arguments[arguments.index("--prefix") + 1]
        occupied = f"{{bucket}}/{{prefix}}" in state.get("occupied", [])
        key = "Versions" if arguments[1] == "list-object-versions" else "Uploads"
        print(json.dumps({{key: [{{"Key": prefix + "/0"}}]}} if occupied else {{}}))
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


def secret(name, suffix="AbC123", **changes):
    return {name: {"arn": f"arn:aws:secretsmanager:us-west-2:111122223333:secret:{name}-{suffix}", "versions": ["version-1"], **changes}}


FIRST = "trove-dev-inference-platform-0b6f1d4e-8c55-4f6a-9a51-2f6c1e0b3d42"
SECOND = "trove-dev-inference-platform-6f0b1c55-8a67-4c50-9a5e-2f1c7e0b3d42"
OTHER_SECRETS = {name: value for other in ("tls-certificate", "inference-provider-key", "inference-keyring", "server-credentials",
                                           FIRST.replace("dev", "prod")) for name, value in secret(other).items()}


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
        "deployment": {"spec": {"replicas": 1}},
        "secrets": copy.deepcopy(OTHER_SECRETS),
    }
    value.update(changes)
    return value


GENERATION = "12345678-1234-4234-8234-123456789abc"


def generation_state(applied=True, **changes):
    """A bounded deployment with managed backups whose infrastructure and root name the new generation."""
    fake = state(**changes)
    plugin = {"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True, "parameters": {"barmanObjectName": "trove-backup"}}
    fake["keycloak_cluster"] = {
        "metadata": {"name": "keycloak-db", "uid": "uid-keycloak-db", "creationTimestamp": "2026-01-01T00:00:00Z"},
        "spec": {"plugins": [copy.deepcopy(plugin)]},
        "status": {"conditions": [{"type": "ContinuousArchiving", "status": "True"}]}}
    fake["outputs"].update(backup_bucket="trove-dev-backups-example", runtime_enabled=True, runtime_access_fenced=False)
    fake["backup_lists"]["scheduledbackups.postgresql.cnpg.io"]["items"] = [{"metadata": {"name": "trove-db-daily"}}]
    if applied:
        fake["outputs"]["archive_generation"] = GENERATION
        fake["apps"]["root-aws"]["spec"]["source"]["kustomize"] = {"patches": [{"patch": (
            f'value: "trove-db-{GENERATION}"\nvalue: "keycloak-db-{GENERATION}"\n')}]}
    fake["generation_after_sync"] = GENERATION
    return fake


NEW_GENERATION = ("--new-generation", GENERATION, "--generation-wait-seconds", "0")


# What the roles of the service accounts in terraform/aws/identities.tf may create or change, by role and resource, and
# whether the reset deletes it. The test compares the actions of the inline policies. It compares neither the key prefixes
# and conditions of a statement nor the contents of the policies that AWS manages, and it does not cover roles in other
# files, such as those of the nodes, the control plane and the deployment function. A name that derives from the
# configuration, as those of the platform credentials do, must not outlive the database.
WORKLOAD_WRITES = {
    "server": {"aws_s3_bucket.artifacts": ("deleted", "s3:PutObject"),
               "local.inference_platform_secrets": ("deleted", "secretsmanager:CreateSecret secretsmanager:PutSecretValue")},
    "database-operator": {"local.inference_platform_secrets": ("deleted", "secretsmanager:CreateSecret")},
    # The volumes of trove-db. Those of keycloak-db remain.
    "ebs-csi": {"service-role/AmazonEBSCSIDriverPolicy": ("deleted", "managed")},
    # The new generation archives under another name.
    "trove-db-backup": {"aws_s3_bucket.backups": ("kept", "s3:PutObject")},
    "keycloak-db-backup": {"aws_s3_bucket.backups": ("kept", "s3:PutObject")},
    "artifact-backup": {"aws_s3_bucket.backups": ("kept", "s3:PutObject")},
    # A message to the report topic of the account stack.
    "backup-alert": {"local.backup_alert_topic_arn": ("kept", "sns:Publish")},
    # Belong to the account, the cluster and the site, which remain.
    "vpc-cni": {"AmazonEKS_CNI_Policy": ("kept", "managed")},
    "load-balancer-controller": {
        "*": ("kept", """
            iam:CreateServiceLinkedRole ec2:AuthorizeSecurityGroupIngress ec2:CreateSecurityGroup
            elasticloadbalancing:CreateLoadBalancer elasticloadbalancing:CreateTargetGroup elasticloadbalancing:CreateListener
            elasticloadbalancing:CreateRule elasticloadbalancing:ModifyListener elasticloadbalancing:AddListenerCertificates
            elasticloadbalancing:ModifyRule elasticloadbalancing:SetRulePriorities
            elasticloadbalancing:ModifyLoadBalancerAttributes elasticloadbalancing:SetIpAddressType
            elasticloadbalancing:SetSecurityGroups elasticloadbalancing:SetSubnets elasticloadbalancing:ModifyTargetGroup
            elasticloadbalancing:ModifyTargetGroupAttributes elasticloadbalancing:ModifyListenerAttributes
            elasticloadbalancing:ModifyCapacityReservation elasticloadbalancing:ModifyIpPools"""),
        "security-group": ("kept", "ec2:CreateTags"),
        "local.elb_arn": ("kept", "elasticloadbalancing:AddTags elasticloadbalancing:RegisterTargets")},
    "cert-manager": {"data.aws_route53_zone.this": ("kept", "route53:ChangeResourceRecordSets")},
    "certificate-publisher": {"data.aws_secretsmanager_secret.certificate": (
        "kept", "secretsmanager:PutSecretValue secretsmanager:UpdateSecretVersionStage")},
}


class ResetTests(unittest.TestCase):
    def run_reset(self, *extra, environment="dev", fake=None,
                  buckets=("trove-dev-artifacts-example", "trove-dev-backups-example"), clock=NOON, root=None):
        fake = fake or state()
        if "--inventory" in extra and "--root-sha256" not in extra:
            try:
                deleted = json.loads(Path(extra[extra.index("--inventory") + 1]).read_text()).get("deleted")
            except (OSError, ValueError, AttributeError):
                deleted = None
            if deleted:
                # The approved root of the second run, which only finishes.
                extra = (*extra, "--root-sha256", reset_aws_database.root_sha256(root or fake["apps"]["root-aws"]))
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
                [sys.executable, "-c", RUNNER, "--environment", environment, "--candidate",
                 str(directory / "candidate.json"), "--artifact-bucket", buckets[0],
                 *(["--backup-bucket", buckets[1]] if buckets[1] else []),
                 "--wait-seconds", "0", *extra],
                capture_output=True, text=True, timeout=300,
                env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "FAKE_LOG": str(directory / "log"),
                     "FAKE_STATE": str(directory / "state"), "TF_DATA_DIR": str(data), "AWS_REGION": "us-west-2",
                     "AWS_DEFAULT_REGION": "us-west-2", "TF_CLI_ARGS_state": "-state=obsolete.tfstate", "FAKE_CLOCK": clock})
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
            ({"server": "https://127.0.0.1:8443"}, "is not trove-dev"),
            ({"server": "https://127.0.0.1:8443", "tls": {}}, "is not trove-dev"),
            ({"server": "https://127.0.0.1:8443", "tls": {"tls-server-name": "OTHER.gr7.us-west-2.eks.amazonaws.com"}}, "is not trove-dev"),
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
            ("kubectl", "get"), ("kubectl", "config"), ("aws", "sts"), ("aws", "eks"), ("aws", "s3api"), ("aws", "ec2"),
            ("aws", "secretsmanager")}, set())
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
        complete = {"conditions": [{"type": "Complete", "status": "True"}], "succeeded": 1}
        fake["backup_lists"]["jobs.batch"]["items"] = [
            {"metadata": {"name": "trove-artifact-backup-old"}, "status": complete},
            {"metadata": {"name": "artifact-backup-manual", "ownerReferences": [
                {"kind": "CronJob", "name": "trove-artifact-backup", "controller": True}]}, "status": complete}]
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
            "kubectl delete --raw /apis/postgresql.cnpg.io/v1/namespaces/trove/clusters/trove-db",
            "kubectl delete --raw /api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1",
            "kubectl delete --raw /api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1-wal",
            "aws ec2 wait volume-available",
            "aws ec2 delete-volume --volume-id",
            "kubectl delete --raw /api/v1/persistentvolumes/pvc-1",
            "aws ec2 wait volume-available",
            "aws ec2 delete-volume --volume-id",
            "kubectl delete --raw /api/v1/persistentvolumes/pvc-2",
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
        self.assertIn("BACKUP_PLUGIN = archive_generation.PLUGIN", script)
        self.assertEqual(reset_aws_database.archive_generation.PLUGIN, "barman-cloud.cloudnative-pg.io")
        patch = next(item["patch"] for item in yaml.safe_load(overlay)["patches"]
                     if "/spec/plugins" in item.get("patch", ""))
        plugins = next(operation["value"] for operation in yaml.safe_load(patch) if operation["path"] == "/spec/plugins")
        # No serverName parameter: the plugin archives under destinationPath/CLUSTER/.
        self.assertEqual(plugins, [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": True,
                                    "parameters": {"barmanObjectName": store["metadata"]["name"]}}])

    def inventory_record(self, directory, fake=None):
        record = Path(directory) / "new-generation.json"
        result, _, _ = self.run_reset(*NEW_GENERATION, "--record", str(record), fake=fake or generation_state(applied=False))
        self.assertEqual(result.returncode, 0, result.stderr)
        return record

    def test_new_generation_requires_the_retained_keycloak_database_to_archive(self):
        for conditions in ([], [{"type": "ContinuousArchiving", "status": "False"}]):
            fake = generation_state(applied=False)
            fake["keycloak_cluster"]["status"]["conditions"] = conditions
            result, calls, after = self.run_reset(*NEW_GENERATION, fake=fake)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("keycloak-db does not archive its WAL", result.stderr)
            self.assertEqual(after, fake)

    def test_new_generation_inventory_records_unused_targets_and_changes_nothing(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "new-generation.json"
            fake = generation_state(applied=False)
            result, calls, after = self.run_reset(*NEW_GENERATION, "--record", str(record), fake=fake)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(after, fake)
            self.assertFalse([call for call in calls if call[1] in ("patch", "delete", "create") or "rm" in call])
            value = json.loads(record.read_text())
            self.assertEqual(record.stat().st_mode & 0o777, 0o600)
            self.assertEqual((value["kind"], value["archive_generation"], value["trove_db_uid"], value["keycloak_db_uid"]),
                             ("new-generation", GENERATION, "uid-trove-db", "uid-keycloak-db"))
            self.assertEqual(value["retained_servers"], {"trove-db": "trove-db", "keycloak-db": "keycloak-db"})
            self.assertEqual(value["empty_prefixes"], [
                f"s3://trove-dev-backups-example/databases/trove-db-{GENERATION}",
                f"s3://trove-dev-backups-example/databases/keycloak-db-{GENERATION}"])
            listings = [call for call in calls if call[1:3] in (["s3api", "list-object-versions"],
                                                                ["s3api", "list-multipart-uploads"])]
            self.assertEqual(len(listings), 4)
            self.assertTrue(all("--expected-bucket-owner" in call and "111122223333" in call for call in listings))
            result, _, _ = self.run_reset(*NEW_GENERATION, "--record", str(record), fake=fake)
            self.assertNotEqual(result.returncode, 0)

    def test_new_generation_refuses_used_targets_and_unapplied_infrastructure(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            for occupied in (f"trove-dev-backups-example/databases/trove-db-{GENERATION}",
                             f"trove-dev-backups-example/databases/keycloak-db-{GENERATION}"):
                with self.subTest(occupied=occupied):
                    fake = generation_state(occupied=[occupied])
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertIn("not empty", result.stderr)
                    self.assertFalse([call for call in calls if call[1] == "delete" or "rm" in call])
            for defect in ("archive", "fenced", "disposable"):
                with self.subTest(defect=defect):
                    fake = generation_state()
                    if defect == "archive":
                        fake["outputs"]["archive_generation"] = None
                    elif defect == "fenced":
                        fake["outputs"]["runtime_access_fenced"] = True
                    else:
                        fake["outputs"]["recovery_policy"] = {"mode": "disposable", "window_days": None}
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertNotEqual(result.returncode, 0)
                    # The refusal comes before the site is stopped.
                    self.assertEqual(after, fake)
                    self.assertNotIn("Automated sync is off", result.stderr)

    def test_new_generation_refuses_databases_that_already_carry_the_new_names(self):
        # The cluster stage was applied before the reset: its sync moved the running databases to the new names.
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state()
            fake["cluster"]["spec"]["plugins"][0]["parameters"]["serverName"] = f"trove-db-{GENERATION}"
            fake["keycloak_cluster"]["spec"]["plugins"][0]["parameters"]["serverName"] = f"keycloak-db-{GENERATION}"
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertIn("already archives under the new archive generation", result.stderr)
            self.assertFalse([call for call in calls if call[1] == "delete" or "rm" in call or "delete-volume" in call])
            self.assertEqual(after["cluster"], fake["cluster"])

    def test_new_generation_arguments_are_complete(self):
        for extra in ((*NEW_GENERATION, "--no-backups"), ("--record", "x.json"),
                      (*NEW_GENERATION, "--yes", "--record", "x.json"), (*NEW_GENERATION, "--yes"),
                      (*NEW_GENERATION, "--inventory", "x.json"),
                      ("--new-generation", GENERATION.upper())):
            with self.subTest(extra=extra):
                result, calls, _ = self.run_reset(*extra, fake=generation_state(),
                                                  buckets=("trove-dev-artifacts-example", None if "--no-backups" in extra
                                                           else "trove-dev-backups-example"))
                self.assertEqual(result.returncode, 2)
                self.assertEqual(calls, [])

    def test_new_generation_pauses_sync_deletes_then_finishes_after_the_cluster_stage(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            # The infrastructure stage is applied; the cluster stage is not, so both databases keep their names.
            fake = generation_state()
            fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertEqual(result.returncode, 0, result.stderr)
            changes = [" ".join(call[:4]) for call in calls if call[1] in ("patch", "delete", "create") or
                       call[1:3] in (["ec2", "delete-volume"], ["s3", "rm"])]
            self.assertEqual(changes, [
                "kubectl patch application root-aws", "kubectl patch application infrastructure",
                "kubectl patch application apps",
                "kubectl delete --raw /apis/postgresql.cnpg.io/v1/namespaces/trove/clusters/trove-db",
                "kubectl delete --raw /api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1",
            "kubectl delete --raw /api/v1/namespaces/trove/persistentvolumeclaims/trove-db-1-wal",
                "aws ec2 delete-volume --volume-id", "kubectl delete --raw /api/v1/persistentvolumes/pvc-1",
                "aws ec2 delete-volume --volume-id", "kubectl delete --raw /api/v1/persistentvolumes/pvc-2",
                "aws s3 rm s3://trove-dev-artifacts-example",
                "kubectl patch application root-aws"])
            self.assertNotIn("automated", after["apps"]["root-aws"]["spec"]["syncPolicy"])
            self.assertIn("Apply the cluster stage", result.stdout)
            # Nothing in the backup bucket is deleted, and the Keycloak database stays.
            self.assertFalse([call for call in calls if call[0] == "aws" and
                              "trove-dev-backups-example" in " ".join(call) and call[2] not in ("list-object-versions", "list-multipart-uploads", "list-objects-v2")])
            self.assertNotIn("keycloak", json.dumps([call for call in calls if call[1] == "delete"]))
            # The finish run resumes sync and backs up.
            after["apps"]["root-aws"]["spec"]["source"]["kustomize"] = generation_state()["apps"]["root-aws"]["spec"]["source"]["kustomize"]
            # A closed site has no server configuration.
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after | {"configmap": None})
            self.assertIn("Run the cluster stage without activation evidence first", result.stderr)
            self.assertFalse([call for call in calls if call[1] in ("patch", "delete", "create")])
            result, calls, final = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse([call for call in calls if call[1] == "delete" or "rm" in call])
            self.assertEqual(final["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"],
                             {"prune": True, "selfHeal": True, "enabled": True})
            deleted = json.loads(record.read_text())["deleted"]
            self.assertEqual((deleted["revision"], deleted["operator"]), (REVISION, ROLE))
            self.assertEqual([(item["kind"], item["spec"]["cluster"]["name"], item["metadata"]["name"]) for item in final["created"]],
                             [("Backup", name, f"{name}-{GENERATION[:8]}-{index}") for index, name in enumerate(("trove-db", "keycloak-db"))])
            self.assertIn("reconcile next", result.stdout)
            # A repeated finish keeps the backups and starts another only for a failed one.
            final["backup_lists"]["backups.postgresql.cnpg.io"]["items"][0]["status"] = {"phase": "failed"}
            final["backup_lists"]["backups.postgresql.cnpg.io"]["items"][1]["status"] = {"phase": "completed"}
            result, _, final = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=final)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([item["spec"]["cluster"]["name"] for item in final["created"]], ["trove-db", "keycloak-db", "trove-db"])
            # A completed backup with another method or plugin parameters does not reach the archive, so another one starts.
            for index, change in ((1, {"method": "volumeSnapshot"}),
                                  (3, {"pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io", "parameters": {"a": "b"}}})):
                final["backup_lists"]["backups.postgresql.cnpg.io"]["items"][index]["spec"].update(change)
                final["backup_lists"]["backups.postgresql.cnpg.io"]["items"][index]["status"] = {"phase": "completed"}
                result, _, final = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=final)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(final["created"][-1]["spec"]["cluster"]["name"], "keycloak-db")
            self.assertEqual(len(final["created"]), 5)
            # Every phase but the unfinished ones and completed is a failure, as for the observer, so another one starts.
            items = final["backup_lists"]["backups.postgresql.cnpg.io"]["items"]
            self.assertEqual(items[-1]["spec"]["cluster"]["name"], "keycloak-db")
            items[-1]["status"] = {"phase": "invalid backup definition"}
            result, _, final = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=final)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((len(final["created"]), final["created"][-1]["spec"]["cluster"]["name"]), (6, "keycloak-db"))
            # A trove-db that replaced the one whose base backup started cannot archive into the generation, whose earlier
            # labelled backups it does not own. Each case holds one earlier labelled backup of trove-db, completed or unfinished.
            trove = [item for item in items if item["spec"]["cluster"]["name"] == "trove-db"]
            others = [item for item in items if item["spec"]["cluster"]["name"] != "trove-db"]
            for status in ({"phase": "completed", "stoppedAt": trove[0]["metadata"]["creationTimestamp"]}, {"phase": "running"}, {}):
                replaced = copy.deepcopy(final)
                replaced["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = others + [trove[0] | {"status": status}]
                replaced["cluster"]["metadata"].update(uid="uid-replacement", creationTimestamp=time.strftime(
                    "%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 120)))
                # The replacement is not ready, and the volume of its predecessor's claim remains. Neither hides the report.
                replaced["cluster"]["status"] = {}
                replaced["claims"] = [{"metadata": {"name": "trove-db-1", "uid": "uid-trove-db-1-replacement"}}]
                replaced["volumes"] = [volume("pvc-earlier", "trove-db-1", "vol-0eeeeeeeeeeeeeeee")]
                replaced["volume_claims"] = {"vol-0eeeeeeeeeeeeeeee": "trove-db-1"}
                with self.subTest(status=status):
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=replaced)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("trove-db was replaced after its base backup under the archive generation", result.stderr)
                    self.assertIn("cannot be completed. Nothing further is deleted. Stop and report it.", result.stderr)
                    self.assertEqual(len(after["created"]), 6)
                    self.assertFalse([call for call in calls if call[1] == "create"])

    def test_an_active_certificate_closes_the_site_before_the_cluster_stage(self):
        for active in (True, False):
            with self.subTest(active=active), tempfile.TemporaryDirectory() as directory:
                fake = generation_state()
                fake["apps"]["root-aws"]["spec"]["source"]["kustomize"] = {"patches": [{"patch": (
                    'value: ["../components/certificate-publication"' + (', "../components/certificate-issuance"]' if active else "]"))}]}
                record = self.inventory_record(directory)
                shown, _, _ = self.run_reset(*NEW_GENERATION, fake=copy.deepcopy(fake) | {
                    "outputs": generation_state(applied=False)["outputs"]})
                self.assertEqual(shown.returncode, 0, shown.stderr)
                self.assertEqual("Certificate: active. The cluster stage closes the site first" in shown.stdout, active)
                deleted, _, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                self.assertEqual(deleted.returncode, 0, deleted.stderr)
                self.assertEqual("The cluster stage closes the site first" in deleted.stdout.split("Apply the cluster stage")[1], active)

    def test_new_generation_rerun_after_a_failed_bucket_deletion_completes_before_finish(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state(rm_fails=True)
            fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertNotEqual(result.returncode, 0)
            self.assertIsNone(after["cluster"])
            self.assertNotIn("deleted", json.loads(record.read_text()))
            # The rerun is still the delete phase: it empties the bucket, sets the revision and records the deletion.
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([call[3] for call in calls if call[1:3] == ["s3", "rm"]], ["s3://trove-dev-artifacts-example"])
            self.assertTrue([call for call in calls if call[1] == "patch" and REVISION in call[-1]])
            self.assertEqual(json.loads(record.read_text())["deleted"]["revision"], REVISION)
            self.assertEqual(record.stat().st_mode & 0o777, 0o600)
            # A new database before the recorded deletion is refused, never deleted.
            marker = json.loads(record.read_text())
            del marker["deleted"]
            record.write_text(json.dumps(marker))
            after["cluster"] = {"metadata": {"name": "trove-db", "uid": "uid-new"}, "spec": {}}
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after)
            self.assertIn("before the reset recorded its deletion", result.stderr)
            self.assertFalse([call for call in calls if call[1] == "delete" or "rm" in call])

    def secret_calls(self, calls, operation):
        return [call[call.index("--secret-id") + 1] for call in calls if call[1:3] == ["secretsmanager", operation]]

    def assert_nothing_deleted(self, calls):
        self.assertFalse([call for call in calls if call[1] == "delete" or "rm" in call or call[2] in ("delete-volume", "delete-secret")])

    def test_deletes_the_inventoried_credentials_before_the_new_database_can_exist(self):
        # The new database derives the same names, so a leftover secret would refuse its operator Job.
        secrets = OTHER_SECRETS | secret(FIRST) | secret(SECOND, scheduled="window")
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "new-generation.json"
            inventory, calls, _ = self.run_reset(*NEW_GENERATION, "--record", str(record),
                                                 fake=generation_state(applied=False, secrets=secrets, lagging=[FIRST[:-1] + "9"]))
            self.assertEqual(inventory.returncode, 0, inventory.stderr)
            self.assert_nothing_deleted(calls)
            self.assertIn(f"deleted without recovery:\n    {secrets[FIRST]['arn']} (versions version-1)\n    {secrets[SECOND]['arn']}",
                          inventory.stdout)
            self.assertEqual([(item["name"], item["versions"]) for item in json.loads(record.read_text())["platform_credentials"]],
                             [(FIRST, ["version-1"]), (SECOND, ["version-1"])])
            fake = generation_state(secrets=secrets)
            fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(after["secrets"], OTHER_SECRETS)
            self.assertEqual(self.secret_calls(calls, "delete-secret"), [secrets[FIRST]["arn"], secrets[SECOND]["arn"]])
            order = [" ".join(call[:3]) for call in calls]
            stop, database, first = (order.index(step) for step in (
                "kubectl scale deployment", "kubectl delete --raw", "aws secretsmanager delete-secret"))
            revision = next(index for index, call in enumerate(calls) if call[1] == "patch" and REVISION in call[-1])
            gone = max(index for index, step in enumerate(order) if step == "aws secretsmanager describe-secret")
            self.assertEqual(sorted((stop, database, first, gone, revision)), [stop, database, first, gone, revision])
            self.assertNotIn("get-secret-value", json.dumps(calls))
            # The new database created its credential after the cluster stage; the finish run keeps it.
            created = OTHER_SECRETS | secret(FIRST, suffix="NeW456")
            after["apps"]["root-aws"]["spec"]["source"]["kustomize"] = generation_state()["apps"]["root-aws"]["spec"]["source"]["kustomize"]
            result, _, final = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after | {"secrets": created})
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("Platform inference credentials", result.stdout)
            self.assertEqual(final["secrets"], created)

    def test_deletes_only_the_reviewed_storage(self):
        added = volume("pvc-9", "trove-db-2", "vol-0ddddddddddddddddd")
        claims = {"vol-0aaaaaaaaaaaaaaaa": "trove-db-1", "vol-0bbbbbbbbbbbbbbbb": "trove-db-1-wal", "vol-0ddddddddddddddddd": "trove-db-2"}
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            reviewed = json.loads(record.read_text())
            self.assertEqual(reviewed["targets"]["claims"], {"trove-db-1": "uid-trove-db-1", "trove-db-1-wal": "uid-trove-db-1-wal"})
            self.assertEqual(reviewed["targets"]["volumes"]["pvc-1"], {
                "volume": "vol-0aaaaaaaaaaaaaaaa", "claim": "trove-db-1", "uid": "uid-pvc-1", "claim_uid": "uid-trove-db-1"})
            volumes = state()["volumes"]
            for name, changes, message in (
                    ("volume", {"volumes": [*volumes, added]}, "volume pvc-9 (vol-0ddddddddddddddddd)"),
                    ("claim", {"claims": [*state()["claims"], {"metadata": {"name": "trove-db-2", "uid": "uid-trove-db-2"}}]}, "claim trove-db-2"),
                    ("missing", {"volumes": volumes[1:]}, "volume pvc-1"),
                    ("late", {"volume_after_pause": added}, "volume pvc-9")):
                for started in (False, True):
                    if name == "missing" and started:
                        continue
                    with self.subTest(change=name, started=started):
                        record.write_text(json.dumps(reviewed | ({"started": "2026-12-25T00:00:00Z"} if started else {})))
                        fake = generation_state(volume_claims=claims, **changes)
                        if started:
                            fake["cluster"]["metadata"]["deletionTimestamp"] = "2026-12-25T00:00:01Z"
                        result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                        self.assertIn(message, result.stderr)
                        self.assertIn("The deletion has started" if started else "Nothing was deleted", result.stderr)
                        self.assert_nothing_deleted(calls)
            # A volume that appears while the reviewed ones are deleted is kept and named.
            record.write_text(json.dumps(reviewed))
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=generation_state(
                volume_claims=claims, volume_during_deletion=added))
            self.assertIn("Storage appeared during the deletion and was kept: volume pvc-9", result.stderr)
            self.assertIn(added, after["volumes"])
            self.assertNotIn("vol-0ddddddddddddddddd", [call[4] for call in calls if call[1:3] == ["ec2", "delete-volume"]])
            self.assertIn("started", json.loads(record.read_text()))
            # Another object under a reviewed name is refused by the API server.
            replaced = generation_state(volumes=[dict(volumes[0], metadata={"name": "pvc-1", "uid": "uid-other"}), *volumes[1:]])
            with patch.object(reset_aws_database, "kubectl_input", side_effect=RuntimeError("(Conflict)")):
                self.assertRaisesRegex(RuntimeError, "Conflict", reset_aws_database.delete_object,
                                       "/api/v1", "persistentvolumes", "pvc-1", "uid-pvc-1")
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=replaced)
            self.assertIn("volume pvc-1", result.stderr)
            self.assert_nothing_deleted(calls)

    def test_deletes_only_for_the_reviewed_candidate(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            reviewed = json.loads(record.read_text())
            # The same revision under another publication record.
            for value in (reviewed | {"candidate_sha256": "0" * 64}, reviewed | {"candidate_sha256": "0" * 64, "started": "2026-12-25T00:00:00Z"},
                          reviewed | {"candidate_sha256": "0" * 64, "deleted": {"revision": REVISION}}):
                record.write_text(json.dumps(value))
                fake = generation_state()
                result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                self.assertIn("The candidate differs", result.stderr)
                self.assertEqual(after, fake)

    def test_no_backup_runs_during_the_inventory_or_the_deletion(self):
        def running(database="trove-db"):
            return {"metadata": {"name": "daily"}, "spec": {"cluster": {"name": database}}, "status": {"phase": "running"}}

        # Only a completed or failed backup has ended. A failure that the operator can still leave, or a phase that the
        # reset does not know, can still write.
        phases = (("running", True), (None, True), ("pending", True), ("started", True), ("finalizing", True), ("walArchivingFailing", True), ("future phase", True),
                  ("invalid backup definition", True), ("completed", False), ("failed", False))
        fake = generation_state(applied=False)
        for phase, blocked in phases:
            fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = [running() | {"status": {"phase": phase}}]
            result, _, _ = self.run_reset(*NEW_GENERATION, fake=fake)
            self.assertEqual("outstanding database backup" in result.stderr, blocked, (phase, result.stderr))
        # A backup that stays, such as one of an earlier trove-db that a reset deleted, is named with the way to end it.
        fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = [running() | {"status": {"phase": "invalid backup definition"}}]
        self.assertIn("backup: daily of trove-db in phase invalid backup definition. AWS.md, Backups, describes how to end",
                      self.run_reset(*NEW_GENERATION, fake=fake)[0].stderr)
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            record.write_text(json.dumps(json.loads(record.read_text()) | {"started": "2026-12-25T00:00:00Z"}))
            for database, blocked in (("keycloak-db", True), ("trove-db", False)):
                # The backup of the deleted database cannot end any more.
                fake = generation_state(cluster=None, claims=[], volumes=[])
                fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = [running(database)]
                result, _, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                self.assertEqual("outstanding database backup" in result.stderr, blocked, result.stderr)
                self.assertEqual(result.returncode != 0, blocked)
        # The check after sync is held applies the same phases to a backup that started meanwhile, and nothing is deleted
        # while it can write.
        # The reviewed inventory holds a platform credential, which survives.
        secrets = OTHER_SECRETS | secret(FIRST)
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, generation_state(applied=False, secrets=copy.deepcopy(secrets)))
            self.assertEqual([item["name"] for item in json.loads(record.read_text())["platform_credentials"]], [FIRST])
            for database, phase in [(database, phase) for database in ("trove-db", "keycloak-db") for phase, blocked in phases if blocked]:
                fake = generation_state(secrets=copy.deepcopy(secrets))
                fake["database_backup_after_pause"] = running(database) | {"status": {"phase": phase}}
                with self.subTest(database=database, phase=phase, after="pause"):
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"outstanding database backup: daily of {database} in phase {phase or 'none'}", result.stderr)
                    self.assertEqual(after["secrets"][FIRST], secrets[FIRST])
                    self.assertTrue([call for call in calls if call[1] == "patch"])
                    self.assertFalse([call for call in calls if "rm" in call or any(
                        str(item).startswith("delete") for item in call)], calls)
                    self.assertEqual([after[key] for key in ("cluster", "claims", "volumes", "secrets")],
                                     [fake[key] for key in ("cluster", "claims", "volumes", "secrets")])
            # A running artifact copy stops the bounded reset as well, in the inventory and after sync is held.
            copying = {"metadata": {"name": "trove-artifact-backup-new"}, "status": {"active": 1}}
            # The preflight runs the inventory without a record, and the procedure's recorded inventory supplies the approval.
            # Neither runs while an artifact copy or a database backup of either database can write.
            fresh = Path(directory) / "copying.json"
            work = [("jobs.batch", copying, "outstanding backup job")] + [
                ("backups.postgresql.cnpg.io", running(database), f"outstanding database backup: daily of {database}")
                for database in ("trove-db", "keycloak-db")]
            for (kind, running_item, message), recorded in [(entry, recorded) for entry in work
                                                            for recorded in ((), ("--record", str(fresh)))]:
                fake = generation_state(applied=False, secrets=copy.deepcopy(secrets))
                fake["backup_lists"][kind]["items"].append(copy.deepcopy(running_item))
                with self.subTest(running=message, recorded=bool(recorded)):
                    result, calls, after = self.run_reset(*NEW_GENERATION, *recorded, fake=fake)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertFalse(fresh.exists())
                    self.assertEqual(after, fake)
                    self.assertFalse([call for call in calls if call[1] == "patch" or "rm" in call or any(
                        str(item).startswith("delete") for item in call)], calls)
            fake = generation_state(secrets=copy.deepcopy(secrets))
            fake["backup_after_pause"] = copy.deepcopy(copying)
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("outstanding backup job", result.stderr)
            self.assertTrue([call for call in calls if call[1] == "patch"])
            self.assertFalse([call for call in calls if "rm" in call or any(str(item).startswith("delete") for item in call)], calls)
            self.assertEqual([after[key] for key in ("cluster", "claims", "volumes", "secrets")],
                             [fake[key] for key in ("cluster", "claims", "volumes", "secrets")])

    def test_the_finishing_root_is_refused_before_the_deletion(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state()
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), "--root-sha256",
                                                  reset_aws_database.root_sha256(fake["apps"]["root-aws"]), fake=fake)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("--root-sha256 finishes a reset, but the inventory record shows no completed deletion", result.stderr)
            self.assertFalse([call for call in calls if call[1] in ("patch", "delete", "create") or "rm" in call])
            self.assertEqual(after, fake)
            # An empty or malformed digest, for example from an unset shell variable, is no way around the check.
            for value in ("", "A" * 64, "0" * 63):
                with self.subTest(value=value):
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), "--root-sha256",
                                                          value, fake=fake)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("--root-sha256: expected a SHA-256 digest", result.stderr)
                    self.assertFalse(calls)
                    self.assertEqual(after, fake)
            result, calls, _ = self.run_reset(*NEW_GENERATION, "--root-sha256", "0" * 64, fake=fake)
            self.assertIn("--root-sha256 finishes a reset from its --inventory record", result.stderr)
            self.assertFalse(calls)

    def test_a_scheduled_credential_is_accepted_only_after_its_own_deletion_was_attempted(self):
        reviewed = OTHER_SECRETS | secret(FIRST)
        arn = reviewed[FIRST]["arn"]
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, fake=generation_state(applied=False, secrets=reviewed))
            value = json.loads(record.read_text())
            for attempted in ([], [arn.replace("AbC123", "NeW456")], [arn]):
                for versions in (["version-1"], [], ["version-2"], ["version-1", "version-2"]):
                    with self.subTest(attempted=attempted, versions=versions):
                        # The database is gone, so the deletion has started.
                        record.write_text(json.dumps(value | {"started": "2026-12-25T00:00:00Z", "credential_deletions": attempted}))
                        fake = generation_state(cluster=None, claims=[], secrets=reviewed | secret(FIRST, versions=versions, scheduled="window"))
                        result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                        accepted = attempted == [arn] and "version-2" not in versions
                        self.assertEqual("changed after the reviewed inventory" in result.stderr, not accepted, result.stderr)
                        self.assertEqual((result.returncode == 0, len(self.secret_calls(calls, "delete-secret"))), (accepted, int(accepted)))

    def test_a_credential_that_changes_during_the_deletion_is_kept(self):
        reviewed = OTHER_SECRETS | secret(FIRST)
        for changed in (secret(FIRST, versions=["version-2"]), secret(FIRST, suffix="NeW456"), secret(FIRST, scheduled="window")):
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as directory:
                record = self.inventory_record(directory, fake=generation_state(applied=False, secrets=reviewed))
                result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=generation_state(
                    secrets=reviewed, secrets_during_rm=changed))
                self.assertIn(f"changed after the reviewed inventory: {FIRST}", result.stderr)
                self.assertEqual((self.secret_calls(calls, "delete-secret"), after["secrets"]), ([], OTHER_SECRETS | changed))

    def test_a_deletion_that_reached_nothing_is_checked_like_the_first(self):
        reviewed = OTHER_SECRETS | secret(FIRST)
        late, window = "2026-01-05T04:10:00+00:00", "would touch the daily backup window, 02:45 to 04:30 UTC. Nothing was deleted"
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, fake=generation_state(applied=False, secrets=reviewed))
            result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=generation_state(
                secrets=reviewed, delete_fails=True))
            self.assertIn("Unable to connect", result.stderr)
            self.assertIn("started", json.loads(record.read_text()))
            rotated = after | {"secrets": reviewed | secret(FIRST, versions=["version-2"], scheduled="window")}
            for fake, clock, message in ((after, late, window), (rotated, NOON, "Nothing was deleted. Review a new inventory"),
                                         (after | {"volumes": after["volumes"][1:]}, NOON, "volume pvc-1. Nothing was deleted")):
                with self.subTest(message=message):
                    result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=copy.deepcopy(fake), clock=clock)
                    self.assertIn(message, result.stderr)
                    self.assert_nothing_deleted(calls)
            # A database that is being deleted is incomplete, so the deletion continues at any time.
            after["cluster"]["metadata"]["deletionTimestamp"] = "2026-01-05T01:00:00Z"
            result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after, clock=late)
            self.assertEqual((result.returncode, after["cluster"]), (0, None), result.stderr)

    def test_a_private_endpoint_is_reached_through_the_setup_connection(self):
        result, _, _ = self.run_reset(fake=state(server="https://127.0.0.1:8443", tls={"tls-server-name": ENDPOINT.removeprefix("https://")}))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_the_approved_root_includes_the_policy_of_its_sync(self):
        def digest(automated):
            app = application("root-aws")
            app["spec"]["syncPolicy"]["automated"] = automated
            return reset_aws_database.root_sha256(app)

        approved = digest(dict(reset_aws_database.ROOT_AUTOMATED))
        # A removed policy is the one that the finish step turns on again.
        for same in (None, reset_aws_database.ROOT_AUTOMATED | {"enabled": True}, reset_aws_database.ROOT_AUTOMATED | {"enabled": False}):
            self.assertEqual(digest(same), approved)
        for other in ({"prune": False, "selfHeal": True}, {"prune": False, "selfHeal": True, "enabled": False}, {"selfHeal": True}, {}):
            self.assertNotEqual(digest(other), approved)

    def test_the_clock_is_checked_before_the_site_stops_and_before_the_first_deletion(self):
        early, late = "2026-01-05T01:14:00+00:00", "2026-01-05T01:17:00+00:00"
        # Between the second and the third check, only the server is stopped.
        for clock, stopped, replicas in ((late, False, 1), (f"{early} {late}", True, 1), (f"{early} {early} {late}", True, 0), (early, None, 0)):
            with self.subTest(clock=clock), tempfile.TemporaryDirectory() as directory:
                result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(self.inventory_record(directory)),
                                                      fake=generation_state(), clock=clock)
                if stopped is None:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    continue
                self.assertIn("would touch the daily backup window", result.stderr)
                self.assert_nothing_deleted(calls)
                self.assertEqual(after["deployment"]["spec"]["replicas"], replicas)
                self.assertEqual(any(call[:3] == ["kubectl", "scale", "deployment"] for call in calls), not replicas)
                if stopped and replicas:
                    self.assertEqual(calls[-1][:4], ["kubectl", "get", "deployment", "trove-server"])
                self.assertIn("abandon the reset as AWS.md describes under Abandoning a Reset", result.stderr)
                self.assertEqual("the reset can also be abandoned" in result.stderr, stopped)

    def test_another_retained_database_stops_the_deletion(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            replaced = generation_state()
            replaced["keycloak_cluster"]["metadata"]["uid"] = "uid-other"
            for fake, stopped in ((replaced, False), (generation_state(keycloak_uid_after_pause="uid-other"), True)):
                with self.subTest(stopped=stopped):
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertIn("The retained keycloak-db is another database than the reviewed one", result.stderr)
                    self.assert_nothing_deleted(calls)
                    self.assertEqual(after["deployment"]["spec"]["replicas"], 0 if stopped else 1)

    def test_every_reviewed_ebs_volume_is_accounted_for(self):
        handle = "vol-0aaaaaaaaaaaaaaaa"
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            started = json.loads(record.read_text()) | {"started": "2026-12-25T00:00:00Z"}

            def rerun(**changes):
                """The database and the PersistentVolume are gone. The EBS volume remains."""
                record.write_text(json.dumps(started))
                return self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=generation_state(
                    cluster=None, claims=[], volumes=state()["volumes"][1:], **changes))

            for changes, message in (({"attached": [handle]}, f"The EBS volume {handle} is still attached"),
                                     ({"volume_claims": {handle: "other-1"}}, f"the EBS volume {handle} was not created for the claim")):
                result, calls, _ = rerun(**changes)
                self.assertIn(message, result.stderr)
                self.assertNotIn(handle, [call[4] for call in calls if call[1:3] == ["ec2", "delete-volume"]])
                self.assertNotIn("deleted", json.loads(record.read_text()))
            result, calls, _ = rerun()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual([call[4] for call in calls if call[1:3] == ["ec2", "delete-volume"]], [handle, "vol-0bbbbbbbbbbbbbbbb"])
            result, calls, _ = rerun(deleted_volumes=[handle])
            self.assertEqual([call[4] for call in calls if call[1:3] == ["ec2", "delete-volume"]], ["vol-0bbbbbbbbbbbbbbbb"])

    def test_the_finish_run_synchronizes_only_the_approved_root(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            _, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=generation_state())
            approved = after["apps"]["root-aws"]

            def changed(**source):
                """The failed operation of another source, which a restart would repeat."""
                fake = copy.deepcopy(after)
                app = fake["apps"]["root-aws"]
                app["spec"]["source"].update(source)
                app["status"] = {"operationState": {"phase": "Failed", "syncResult": {"source": copy.deepcopy(app["spec"]["source"])}}}
                return fake

            options = changed()
            options["apps"]["root-aws"]["spec"]["syncPolicy"]["syncOptions"] = ["Force=true"]
            for paused in (True, False):
                for fake in (changed(targetRevision="2" * 40), changed(path="other"), copy.deepcopy(options)):
                    if not paused:
                        # The finish run is repeated before verify.
                        fake["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True, "enabled": True}
                    with self.subTest(paused=paused, spec=fake["apps"]["root-aws"]["spec"]):
                        result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake, root=approved)
                        self.assertIn("The live root Application differs from the approved one. No sync was started", result.stderr)
                        self.assertFalse([call for call in calls if call[1] in ("patch", "create")])
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_credentials_that_changed_after_the_inventory(self):
        reviewed = OTHER_SECRETS | secret(FIRST)
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, fake=generation_state(applied=False, secrets=reviewed))
            for name, secrets in (("added", reviewed | secret(SECOND)), ("rotated", reviewed | secret(FIRST, versions=["version-2"])),
                                  ("replaced", reviewed | secret(FIRST, suffix="NeW456")), ("missing", OTHER_SECRETS)):
                with self.subTest(change=name):
                    fake = generation_state(secrets=secrets)
                    result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertIn("changed after the reviewed inventory", result.stderr)
                    self.assertEqual(after, fake)
            # The server wrote a credential until it stopped.
            fake = generation_state(secrets=reviewed, secrets_after_stop=secret(SECOND))
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertIn(SECOND, result.stderr)
            self.assertIn("Automated sync is off and the server is stopped", result.stderr)
            self.assertIn("run the reset again", result.stderr)
            self.assert_nothing_deleted(calls)
            value = json.loads(record.read_text())
            entry, = value["platform_credentials"]
            for damaged in (None, {}, ["x"], [None], [{}], [entry | {"name": "tls-certificate"}], [entry | {"arn": None}],
                            [entry | {"versions": "version-1"}], [entry | {"versions": [1]}],
                            [{key: item for key, item in entry.items() if key != "versions"}]):
                with self.subTest(damaged=damaged):
                    record.write_text(json.dumps(value | {"platform_credentials": damaged}))
                    fake = generation_state(secrets=reviewed)
                    result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertTrue(result.stderr.startswith("Failed: The inventory record holds no valid list"), result.stderr)
                    self.assertEqual(after, fake)

    def test_a_rerun_deletes_the_credentials_that_an_interruption_left(self):
        secrets = OTHER_SECRETS | secret(FIRST) | secret(SECOND)
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, fake=generation_state(applied=False, secrets=secrets))
            fake = generation_state(secrets=secrets, secret_deletion_fails=True)
            fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
            result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertIn("secretsmanager delete-secret failed", result.stderr)
            self.assertNotIn("deleted", json.loads(record.read_text()))
            self.assertIsNone(after["cluster"])
            # A credential that is not in the record stays also now.
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=copy.deepcopy(after) | {
                "secrets": after["secrets"] | secret(FIRST, suffix="NeW456")})
            self.assertIn("The deletion has started", result.stderr)
            self.assert_nothing_deleted(calls)
            result, _, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=after)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(after["secrets"], OTHER_SECRETS)
            self.assertIn("deleted", json.loads(record.read_text()))

    def test_a_disposable_reset_deletes_the_credentials(self):
        result, calls, after = self.disposable_reset(secrets=OTHER_SECRETS | secret(FIRST))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(after["secrets"], OTHER_SECRETS)
        result, calls, _ = self.disposable_reset(secrets=OTHER_SECRETS | secret(FIRST), secrets_after_stop=secret(SECOND))
        self.assertIn("changed after the reviewed inventory", result.stderr)
        self.assertIn("Automated sync is off and the server is stopped", result.stderr)
        self.assert_nothing_deleted(calls)

    def test_refuses_a_secret_with_the_prefix_that_is_no_credential(self):
        result, calls, _ = self.disposable_reset(secrets=secret("trove-dev-inference-platform-notes"))
        self.assertIn("is not a platform credential", result.stderr)
        self.assertFalse([call for call in calls if call[1] == "patch"])
        self.assert_nothing_deleted(calls)

    def test_waits_for_the_server_and_the_operator_job(self):
        for changes, expected in (
                ({"pods": [{"metadata": {"name": "probe"}, "status": {"phase": "Running"}}]}, "still run: pod probe"),
                ({"operator_job": {"status": {"active": 1}}}, "still run: Job trove-database-operator"),
                ({"operator_job": {"status": {}}}, "still run: Job"), ({"operator_job": None, "pods": []}, None),
                ({"pods": [{"metadata": {"name": "done"}, "status": {"phase": "Succeeded"}}],
                  "operator_job": {"status": {"conditions": [{"type": "Failed", "status": "True"}]}}}, None)):
            with self.subTest(changes=changes):
                values = {"deployment": None, "job": changes.get("operator_job"), "pods": {"items": changes.get("pods", [])}}
                with patch.object(reset_aws_database, "get", side_effect=lambda kind, *_: values[kind]):
                    if expected:
                        with self.assertRaisesRegex(RuntimeError, expected):
                            reset_aws_database.stop_credential_writers(0)
                    else:
                        reset_aws_database.stop_credential_writers(0)

    @staticmethod
    def provision(secrets, attempt):
        """What provision-inference of a new database does in Secrets Manager: a name that exists refuses the first write."""
        if FIRST in secrets:
            return "InvalidRequestException" if "scheduled" in secrets[FIRST] else "ResourceExistsException"
        secrets.update(secret(FIRST, suffix=f"AbC{attempt:03d}"))
        return None

    def test_each_generation_provisions_its_credential_in_the_same_secret_store(self):
        generations = [f"{index}2345678-1234-4234-8234-123456789abc" for index in (2, 3)]
        fake = generation_state(applied=False)
        self.assertIsNone(self.provision(fake["secrets"], 1))
        with tempfile.TemporaryDirectory() as directory:
            for attempt, generation in enumerate(generations, 2):
                record = Path(directory) / f"{generation}.json"
                options = ("--new-generation", generation, "--generation-wait-seconds", "0")
                before, fake["generation_after_sync"] = copy.deepcopy(fake["secrets"]), generation
                result, _, fake = self.run_reset(*options, "--record", str(record), fake=fake)
                self.assertEqual(result.returncode, 0, result.stderr)
                fake["outputs"]["archive_generation"] = generation
                # The first run ends after a part of the deletion and is repeated.
                result, _, fake = self.run_reset("--yes", *options, "--inventory", str(record), fake=fake | {"secret_deletion_fails": True})
                self.assertIn("run the reset again", result.stderr)
                result, _, fake = self.run_reset("--yes", *options, "--inventory", str(record), fake=fake)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(fake["secrets"], OTHER_SECRETS)
                # The cluster stage creates the database, and its operator Job provisions the credential. Left over or only
                # scheduled for deletion, the credential of the earlier generation refuses it.
                self.assertEqual(self.provision(before, attempt), "ResourceExistsException")
                before[FIRST]["scheduled"] = "window"
                self.assertEqual(self.provision(before, attempt), "InvalidRequestException")
                self.assertIsNone(self.provision(fake["secrets"], attempt))
                fake["apps"]["root-aws"]["spec"]["source"]["kustomize"] = {"patches": [{"patch": (
                    f'value: "trove-db-{generation}"\nvalue: "keycloak-db-{generation}"\n')}]}
                created = copy.deepcopy(fake["secrets"])
                result, _, fake = self.run_reset("--yes", *options, "--inventory", str(record), fake=fake)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((fake["secrets"], fake["cluster"]["metadata"]["uid"]), (created, f"uid-{generation}"))
                # The next generation finds the volume of this database and its completed backups.
                handle = "vol-" + str(attempt) * 17
                fake["claims"] = [{"metadata": {"name": "trove-db-1", "uid": "uid-trove-db-1"}}]
                fake["volumes"].append(volume(f"pvc-{generation}", "trove-db-1", handle))
                fake["volume_claims"] = {handle: "trove-db-1"}
                for backup in fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"]:
                    backup["status"] = {"phase": "completed"}

    def test_the_reset_accounts_for_everything_that_a_workload_may_create(self):
        text = (ROOT / "terraform/aws/identities.tf").read_text()
        statements = {}
        policies = dict(re.findall(r"(?ms)^    ([a-z-]+) += jsonencode\(\{\n(.*?)^    \}\)$", text))
        local = dict(re.findall(r"(?ms)^  (\w+) += jsonencode\(\{\n(.*?)^  \}\)$", text))
        policies |= {name: local.pop(value) for name, value in re.findall(r"(?m)^    ([a-z-]+) += local\.(\w+)$", text)}
        self.assertEqual(local, {})
        clusters, database = re.search(
            r'(?ms)^    for cluster in (\[.*?\]) : "\$\{cluster\}-backup" => jsonencode\(\{\n(.*?)^    \}\)$', text).groups()
        policies |= {f"{cluster}-backup": database for cluster in json.loads(clusters)}
        # A policy in another form would not be compared.
        counted = [policy for name, policy in policies.items() if name != "keycloak-db-backup"]
        self.assertEqual(sum(policy.count("Effect ") for policy in counted), text.count("Effect "))
        other = re.compile(r"\w+:(Get|List|Describe|Validate|Delete|Abort|Deregister|Remove|Revoke)\w*\*?")
        for name, policy in policies.items():
            for statement in policy.split("Effect ")[1:]:
                actions = re.search(r"(?s)Action += (\[.*?\]|\".*?\")", statement)[1]
                resource = re.search(r"(?m)^ *Resource += (\[$(?s:.*?)^ *\]|.*)", statement)[1]
                writes = {action for action in re.findall(r'"([^"]+)"', actions) if not other.fullmatch(action)}
                if not writes:
                    continue
                places = re.findall(r"(?:data\.)?aws_\w+\.\w+|local\.\w+", resource) or [
                    "security-group" if ":security-group/" in resource else resource.strip('"')]
                for place in places:
                    statements.setdefault(name, {}).setdefault(place, set()).update(writes)
        for name, managed in re.findall(r"(?ms)^    ([a-z-]+) = \{(?:(?!^    \}).)*?managed += (\[.*?\])", text):
            for policy in json.loads(managed):
                statements.setdefault(name, {})[policy] = {"managed"}
        self.assertEqual(statements, {name: {place: set(actions.split()) for place, (_, actions) in places.items()}
                                      for name, places in WORKLOAD_WRITES.items()})
        self.assertEqual({outcome for places in WORKLOAD_WRITES.values() for outcome, _ in places.values()}, {"deleted", "kept"})

    def test_uses_the_namespace_of_the_infrastructure(self):
        self.assertIn('inference_platform_namespace = "${local.name}-inference-platform"', (ROOT / "terraform/aws/secrets.tf").read_text())
        self.assertEqual(reset_aws_database.PLATFORM_CREDENTIALS, "trove-dev-inference-platform")

    def test_a_volume_without_a_claim_uid_is_named(self):
        fake = generation_state(applied=False)
        fake["volumes"][0]["spec"]["claimRef"].pop("uid")
        result, _, _ = self.run_reset(*NEW_GENERATION, fake=fake)
        self.assertIn("Reset volume pvc-1 names the claim trove-db-1 without a UID", result.stderr)

    def test_new_generation_finish_checks_the_recorded_deletion(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state()
            for deleted, cluster_uid, message in (
                    ({"revision": "1" * 40, "artifact_bucket": "trove-dev-artifacts-example"}, "uid-new", "another candidate"),
                    ({"revision": REVISION, "artifact_bucket": "trove-dev-artifacts-other"}, "uid-new", "another candidate"),
                    ({"revision": REVISION, "artifact_bucket": "trove-dev-artifacts-example"}, "uid-trove-db", "still exists")):
                with self.subTest(deleted=deleted, cluster_uid=cluster_uid):
                    value = json.loads(record.read_text())
                    record.write_text(json.dumps({**value, "deleted": deleted}))
                    fake["cluster"]["metadata"]["uid"] = cluster_uid
                    result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("recorded deletion", result.stderr)
                    self.assertFalse([call for call in calls if call[1] in ("delete", "patch", "create") or "rm" in call])

    def test_new_generation_names_volumes_kept_by_earlier_restores(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state()
            fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
            # An earlier restore replaced trove-db-1; its volume still names the earlier claim incarnation.
            fake["volumes"].append(volume("pvc-earlier", "trove-db-1", "vol-0eeeeeeeeeeeeeeee"))
            fake["volumes"][-1]["spec"]["claimRef"]["uid"] = "uid-earlier-claim"
            fake["volume_claims"] = {"vol-0eeeeeeeeeeeeeeee": "trove-db-1"}
            result, calls, _ = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertIn("names an earlier incarnation of the claim trove-db-1", result.stderr)
            self.assertIn("pvc-earlier", result.stderr)

    def test_a_restore_sync_hold_counts_as_paused(self):
        fake = generation_state()
        fake["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"] = {"prune": True, "selfHeal": True, "enabled": False}
        fake["apps"]["root-aws"]["spec"]["source"].pop("kustomize")
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory, fake=generation_state(applied=False))
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse([call for call in calls if call[1] == "patch" and call[3] == "root-aws" and "json" in call])
        self.assertEqual(after["apps"]["root-aws"]["spec"]["syncPolicy"]["automated"]["enabled"], False)

    def test_new_generation_waits_for_outstanding_backups(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.inventory_record(directory)
            fake = generation_state()
            fake["backup_lists"]["backups.postgresql.cnpg.io"]["items"] = [{"status": {"phase": "running"}}]
            result, calls, after = self.run_reset("--yes", *NEW_GENERATION, "--inventory", str(record), fake=fake)
            self.assertIn("outstanding database backup", result.stderr)
            self.assertEqual(after, fake)


if __name__ == "__main__":
    unittest.main()
