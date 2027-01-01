# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Offline checks of the environment operator's planning and approval boundaries."""

import base64
import contextlib
import copy
import ctypes
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import bootstrap_aws_certificate
import prepare_certificate_first_use
import setup_aws_environment as operator
from test_archive_generation import archive_snapshot


RUN, POPEN = subprocess.run, subprocess.Popen
ACCOUNT = "123456789012"
REGION = "us-west-2"
REVISION = "1" * 40
CONFIG = "2" * 40
HOST = "dev.example.test"
CLUSTER_UID = "12345678-1234-1234-1234-123456789abc"
SERVING_UID = "abcdefab-1234-1234-1234-123456789abc"
CERT_ARN = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:tls-certificate-ABC123"
ISSUER = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
ROLE_ID = "AROA" + "1" * 17
ROLE_NAME = operator.publisher.publisher_role_name("dev", "generation-example", ISSUER)
ROLE_ARN = f"arn:aws:iam::{ACCOUNT}:role/{ROLE_NAME}"
CERT_VERSION = "c" * 32
CERT_FINGERPRINT = "f" * 64
ZONE = "ZTEST"
NS = ["ns1.example.test", "ns2.example.test"]
VALIDATOR = "sha256:" + operator.sha(b"manifest")
ARCHIVE = b"reviewed lambda archive"
DIGEST = "sha256:" + "3" * 64


def publisher_account():
    return {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {
        "name": "trove-certificate-publisher", "namespace": "trove",
        "uid": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "resourceVersion": "123",
        "annotations": {"eks.amazonaws.com/role-arn": ROLE_ARN}}}


def candidate():
    return {"schemaVersion": 1, "sourceRevision": REVISION, "run": "123", "attempt": "1",
            "tag": f"sha-{REVISION}-123-1", "validatorIdentity": VALIDATOR,
            "images": {component: {"repository": repository, "digest": DIGEST,
                                   "platforms": {"amd64": DIGEST, "arm64": DIGEST}}
                       for component, repository in operator.set_aws_revision.CANDIDATE.values()}}


def evidence_file(directory, name, value=None):
    path = directory / name
    path.write_bytes(operator.encode(value) if value is not None else b"synthetic evidence")
    return {"path": name, "sha256": operator.sha(path.read_bytes())}


def custody_evidence(directory, mode, versions=None):
    keyrings = {name: None if mode == "initialize" else {
        "arn": f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:{name}-ABC123", "version": versions[name]}
        for name in operator.write_aws_secrets.KEYRINGS}
    return evidence_file(directory, "custody.json", {"schema_version": 1, "account": ACCOUNT, "environment": "dev",
        "region": REGION, "hostname": HOST, "credential_mode": mode,
        "authorization": "initialize-fresh-environment" if mode == "initialize" else "adopt-retained-identity",
        "keyrings": keyrings, "proof": evidence_file(directory, "custody-proof.json")})


def descriptor(candidate_path):
    directory = candidate_path.parent
    return {"schema_version": 1, "account": ACCOUNT, "environment": "dev", "region": REGION,
            "hosted_zone_id": ZONE, "dns_zone": "example.test", "hostname": HOST,
            "github_repository": "example/project", "api_access": "development", "api_allowed_cidrs": ["192.0.2.1/32"],
            "configuration_revision": CONFIG, "credential_mode": "initialize", "candidate": candidate_path.name,
            "runtime_lifecycle": {"runtime_enabled": True, "runtime_access_fenced": False},
            "recovery_policy": {"mode": "bounded", "window_days": 14},
            "custody_evidence": custody_evidence(directory, "initialize"),
            "certificate": {"store_arn": CERT_ARN, "generation": "generation-example", "source": "first-use",
                            "trust_roots": evidence_file(directory, "roots.pem"), "first_use_job": "first-use-example"},
            "candidate_sha256": operator.sha(candidate_path.read_bytes()),
            "cost": {"daily_usd": 10, "monthly_usd": 305, "monthly_budget_usd": 500, "basis": "Reviewed estimate"},
            "site": {"overlay": "aws-dev", "staging_certificate": False, "identity_provider": None,
                     "archive_generation": "20000000-0000-4000-8000-000000000002"},
            "external_credentials": {"sources": {}}}


def change(actions, address="aws_instance.example"):
    return {"address": address, "change": {"actions": actions}}


def lambda_change():
    return {"address": "aws_lambda_function.deploy[0]", "change": {"actions": ["create"],
            "after": {"filename": operator.LAMBDA_ARCHIVE,
                      "source_code_hash": base64.b64encode(hashlib.sha256(ARCHIVE).digest()).decode()},
            "after_unknown": {}}}


def root_document(revision=REVISION, annotations=None):
    kustomize = {"forceCommonAnnotations": True, "patches": []}
    if annotations is not None:
        kustomize["commonAnnotations"] = annotations
    return {"metadata": {"uid": "root-uid"}, "spec": {"source": {
        "repoURL": operator.set_aws_revision.REPOSITORY, "path": "TroveInfrastructure/argocd-apps/aws",
        "targetRevision": revision, "kustomize": kustomize}}}


def initial_change(create=False, revision=REVISION):
    return {"address": operator.INITIAL_REVISION, "change": {"actions": ["create"] if create else ["no-op"],
            "before": None if create else {"input": revision, "output": revision},
            "after": {"input": revision, "output": None if create else revision},
            "after_unknown": {"output": True} if create else {}}}


def root_change(actions=None, before=None, after=None, unknown=None, before_manifest=None, after_manifest=None):
    computed = sorted(operator.ROOT_COMPUTED_FIELDS)
    return {"address": "kubernetes_manifest.root",
            "change": {"actions": actions or ["create"],
                       "before": None if before is None else {"manifest": before_manifest or before, "object": before, "computed_fields": computed},
                       "after": {"manifest": after_manifest or after or root_document(), "object": after or root_document(),
                                 "computed_fields": computed},
                       "after_unknown": unknown or {}}}


def plan(*changes, drift=()):
    return {"format_version": "1.2", "resource_changes": list(changes), "resource_drift": list(drift)}


class FakeCommands:
    def __init__(self, environment):
        self.e = environment
        self.env = {"TROVE_ENVIRONMENT": environment.name, "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
                    "AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull, "AWS_SESSION_TOKEN": "mock"}
        self.calls = []
        self.account = ACCOUNT
        self.delegation = NS
        self.current_plan = plan(change(["create"]), lambda_change())
        self.state_versions = {"aws": "state-one", "aws-cluster": "cluster-one"}
        self.histories = {}
        self.tags = {}
        self.root = None
        self.initial_revision = REVISION
        self.certificate_version = None
        self.certificate_history = {}  # the versions beside the current one
        self.certificate_tags = {"Environment": environment.name, "Hostname": HOST, "managed-by": "external-secrets"}
        self.verified_calls = []
        self.cluster_created_at = "2026-01-01T00:00:00Z"
        self.clusters = {"clusters": [environment.cluster]}
        self.external_ready = False
        self.github_ready = False
        self.versions = {name: None for name in operator.write_aws_secrets.NAMES}
        self.values = {"account_id": ACCOUNT, "region": REGION, "hostname": HOST, "cluster_name": environment.cluster,
                       "hosted_zone_id": ZONE, "tags": {"Environment": environment.name},
                       "certificate_secret_arn": CERT_ARN, "certificate_publisher_generation": "generation-example",
                       "certificate_publisher_role_arn": ROLE_ARN, "certificate_publisher_role_id": ROLE_ID,
                       "runtime_enabled": True, "runtime_access_fenced": False,
                       "cluster_endpoint": "https://api.example.test",
                       "storage_endpoint_ips": ["192.0.2.3"],
                       "secrets_manager_endpoint_ips": ["192.0.2.4"],
                       "session_manager_instance_id": "i-test" if environment.private_api else None}

    def aws(self, *args, stdin=None):
        self.calls.append(("aws", *args))
        operation = args[1]
        if operation == "get-caller-identity":
            return {"Account": self.account, "Arn": f"arn:aws:sts::{self.account}:assumed-role/{self.e.role}/operator"}
        if operation == "get-resource-policy":
            return {"ARN": CERT_ARN, "Name": "tls-certificate",
                    "ResourcePolicy": json.dumps(operator.publisher.retained_policy(CERT_ARN, "dev", ROLE_ID))}
        if args[0] == "iam" and ROLE_NAME in args:
            return {
                "get-role": {"Role": {"RoleId": ROLE_ID, "RoleName": ROLE_NAME, "Arn": ROLE_ARN, "Path": "/",
                    "PermissionsBoundary": {"PermissionsBoundaryArn": f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary"},
                    "AssumeRolePolicyDocument": operator.publisher.publisher_trust(ACCOUNT, ISSUER)}},
                "list-role-policies": {"PolicyNames": ["certificate-publisher"], "IsTruncated": False},
                "list-attached-role-policies": {"AttachedPolicies": [], "IsTruncated": False},
                "get-role-policy": {"RoleName": ROLE_NAME, "PolicyName": "certificate-publisher",
                    "PolicyDocument": operator.publisher.publisher_policy(CERT_ARN, "dev", HOST, "generation-example")},
            }[operation]
        if operation == "list-attached-role-policies":
            return {"AttachedPolicies": [{"PolicyName": name} for name in (self.e.role, f"{self.e.cluster}-boundary")]}
        if operation == "list-clusters":
            return self.clusters
        zone = {"Name": "example.test.", "Id": f"/hostedzone/{ZONE}", "Config": {"PrivateZone": False}}
        if operation == "get-hosted-zone":
            return {"HostedZone": zone, "DelegationSet": {"NameServers": NS}}
        if operation == "list-hosted-zones-by-name":
            return {"HostedZones": [zone]}
        if operation == "get-bucket-location":
            return {"LocationConstraint": REGION}
        if operation == "get-bucket-versioning":
            return {"Status": "Enabled"}
        if operation == "get-public-access-block":
            return {"PublicAccessBlockConfiguration": dict.fromkeys(
                ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets"), True)}
        if operation == "get-bucket-encryption":
            return {"ServerSideEncryptionConfiguration": {"Rules": [
                {"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}}
        if operation == "list-object-versions":
            key = args[args.index("--prefix") + 1]
            root = next(root for root, state_key in operator.STATE_KEYS.items() if state_key == key)
            version = self.state_versions[root]
            return {"Versions": [{"Key": key, "IsLatest": True, "VersionId": version, "ETag": "etag"}] if version else []}
        if operation in ("describe-secret", "list-secret-version-ids"):
            identifier = args[args.index("--secret-id") + 1]
            name = identifier.split(":secret:")[-1].removesuffix("-ABC123") if identifier.startswith("arn:") else identifier
            if name == operator.write_aws_secrets.CERTIFICATE:
                history = {self.certificate_version: ["AWSCURRENT"]} | self.certificate_history if self.certificate_version else {}
                if operation == "list-secret-version-ids":
                    return {"Versions": [{"VersionId": key, "VersionStages": value} for key, value in history.items()]}
                return {"ARN": CERT_ARN, "Name": name, "Tags": [{"Key": key, "Value": value}
                        for key, value in self.certificate_tags.items()], "VersionIdsToStages": history}
            arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:{name}-ABC123"
            value = self.versions.get(name)
            history = self.histories.get(name, {value: ["AWSCURRENT"]} if value else {})
            if operation == "list-secret-version-ids":
                return {"Versions": [{"VersionId": item, "VersionStages": stages} for item, stages in history.items()]}
            tags = self.tags.get(name, [{"Key": "Project", "Value": "Trove"}, {"Key": "Environment", "Value": self.e.name}])
            return {"Name": name, "ARN": arn, "Tags": tags, "DeletedDate": None, "VersionIdsToStages": history}
        if operation in ("put-secret-value", "update-secret-version-stage"):
            name = args[args.index("--secret-id") + 1].split(":secret:")[-1].removesuffix("-ABC123")
            if operation == "put-secret-value":
                assert stdin is not None
                token = args[args.index("--client-request-token") + 1]
                stage = args[args.index("--version-stages") + 1]
                self.versions[name] = token
                self.histories[name] = {token: ["AWSCURRENT", stage]}
            else:
                version = args[args.index("--remove-from-version-id") + 1]
                self.histories[name][version].remove(args[args.index("--version-stage") + 1])
            return {}
        if operation == "describe-cluster":
            return {"cluster": {"arn": f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/{self.e.cluster}",
                                "identity": {"oidc": {"issuer": "https://" + ISSUER}},
                                "endpoint": self.values["cluster_endpoint"], "status": "ACTIVE", "createdAt": self.cluster_created_at,
                                "certificateAuthority": {"data": "mock-ca"},
                                "resourcesVpcConfig": {"endpointPrivateAccess": True,
                                                       "endpointPublicAccess": not self.e.private_api,
                                                       "publicAccessCidrs": self.e.data["api_allowed_cidrs"]}}}
        if operation == "describe-instance-information":
            return {"InstanceInformationList": [{"InstanceId": "i-test", "PingStatus": "Online"}]}
        raise AssertionError(args)

    def verified_tofu(self, root, action, path, *args, receipt_sha256=None, open_public_access=False):
        self.verified_calls.append((root, action))
        receipt = path.with_suffix(".tfplan.trove-receipt")
        if action == "plan":
            result = self.tofu(root, *args)
            receipt.write_bytes(operator.encode({"plan_sha256": operator.sha(path.read_bytes())}))
            return result
        if receipt_sha256 != operator.sha(receipt.read_bytes()):
            raise AssertionError("Incorrect approved receipt")
        return self.tofu(root, "apply", "-input=false", "-lock-timeout=60s", str(path))

    def tofu(self, root, *args):
        self.calls.append(("tofu", root, *args))
        if args[0] == "init":
            return b""
        if args[0] == "plan":
            path = next(argument.removeprefix("-out=") for argument in args if argument.startswith("-out="))
            Path(path).write_bytes(b"saved plan")
            variable_path = next(argument.removeprefix("-var-file=") for argument in args if argument.startswith("-var-file="))
            variables = json.loads(Path(variable_path).read_bytes())
            self.current_plan["variables"] = {key: {"value": value} for key, value in variables.items()}
            if root == "aws-cluster" and "-target=helm_release.argocd" not in args:
                marker = {"address": "terraform_data.certificate_activation[0]", "type": "terraform_data",
                          "change": {"actions": ["create"], "after": {"input": {
                              "candidate": variables["certificate_candidate"], "generation": variables["certificate_generation"],
                              "ready": variables["certificate_serving_ready"]}}, "after_unknown": {}}}
                self.current_plan["resource_changes"] = [item for item in self.current_plan["resource_changes"]
                                                         if item["address"] != marker["address"]] + [marker]
            if root == "aws" and "-refresh-only" not in args:
                archive = operator.INFRA / "terraform/aws" / operator.LAMBDA_ARCHIVE
                archive.parent.mkdir(parents=True, exist_ok=True)
                archive.write_bytes(ARCHIVE)
            return b""
        if args == ("show", "-json"):
            return operator.encode({"values": {"root_module": {"resources": [{"address": operator.INITIAL_REVISION,
                "values": {"input": self.initial_revision, "output": self.initial_revision}}]}}})
        if args[:2] == ("show", "-json"):
            return operator.encode(self.current_plan)
        if args[:2] == ("show", "-no-color"):
            return b"plan review"
        if args[0] == "apply":
            if root == "aws-cluster" and any(item["address"] == "kubernetes_manifest.root"
                                              for item in self.current_plan["resource_changes"]):
                self.root = next(item["change"]["after"]["manifest"] for item in self.current_plan["resource_changes"]
                                 if item["address"] == "kubernetes_manifest.root")
            return b""
        if args == ("output", "-json"):
            return operator.encode({name: {"value": value} for name, value in self.values.items()})
        raise AssertionError(args)

    def run(self, *args, **kwargs):
        self.calls.append(args)
        if args[0] == "dig":
            return ("\n".join(name + "." for name in self.delegation) + "\n").encode()
        if args[0] == "kubectl":
            if "namespace" in args and "kube-system" in args:
                return operator.encode({"metadata": {"uid": CLUSTER_UID}})
            if "secret" in args and "jsonpath={.metadata.uid}" in args:
                return SERVING_UID.encode()
            if "certificate" in args:
                return b""
            if args[-1].endswith("/namespaces/argocd/applications"):
                return operator.encode({"items": []})
            if "application" in args:
                return operator.encode(self.root) if self.root else b""
            return b"ok"
        if args[1] == str(operator.TOOLS / "write_aws_secrets.py"):
            for name, version in self.versions.items():
                if not version:
                    self.versions[name] = "new-" + name
            return b""
        if args[0] == "git":
            return b"tracked"
        raise AssertionError(args)

    @contextlib.contextmanager
    def session(self, instance, parameters):
        self.calls.append(("session-start", instance, parameters))
        process = Mock()
        process.poll.return_value = None
        process.wait.return_value = 0
        yield process
        self.calls.append(("session-terminated", instance))

    def external_credentials(self, *, apply):
        self.calls.append(("external", apply))
        if apply:
            self.external_ready = True
        return self.external_ready

    def github(self, *, apply, create=False):
        self.calls.append(("github", apply, create))
        if apply:
            self.github_ready = True
        return self.github_ready


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        # Commands must exercise the isolated wrapper environment, never the
        # invoking shell's AWS profile, configuration or credentials.
        self.enterContext(patch.dict(os.environ, {
            "TROVE_ENVIRONMENT": "dev", "AWS_REGION": REGION, "AWS_DEFAULT_REGION": REGION,
            "AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "AWS_SESSION_TOKEN": "mock",
        }, clear=True))
        def start_patch(target, attribute, **options):
            patcher = patch.object(target, attribute, **options)
            patcher.start()
            self.addCleanup(patcher.stop)
            return patcher
        start_patch(operator, "GLOBAL_ROOT", new=self.root / "global")
        start_patch(operator, "INFRA", new=self.root / "infrastructure")
        (operator.INFRA / "terraform/aws").mkdir(parents=True)
        # Any accidental real process execution is a failing test, including credential lookup.
        for name in ("run", "call", "Popen"):
            start_patch(operator.subprocess, name, side_effect=AssertionError(f"Unexpected real {name}"))
        start_patch(operator.os, "execve", side_effect=AssertionError("Unexpected real execve"))
        start_patch(ctypes, "CDLL", side_effect=AssertionError("Unexpected real Keychain/framework lookup"))
        self.verifier_available_patch = start_patch(operator.Setup, "runtime_verifier_available", autospec=True)
        self.verify_certificate_patch = start_patch(operator.Setup, "verify_certificate", autospec=True)
        self.runtime_plan_patch = start_patch(operator.Setup, "runtime_plan", autospec=True)
        candidate_path = self.root / "candidate.json"
        candidate_path.write_bytes(operator.encode(candidate()))
        self.descriptor = self.root / "environment.json"
        self.data = descriptor(candidate_path)
        self.configure()
        self.record = self.root / "record"
        self.record.mkdir()
        self.silence = contextlib.redirect_stdout(io.StringIO())
        self.silence.__enter__()
        self.addCleanup(self.silence.__exit__, None, None, None)
        self.gate = patch.object(operator.Setup, "runtime_check", autospec=True, return_value={"mocked": "evidence"})
        self.runtime = self.gate.start()
        self.addCleanup(self.gate.stop)

    def configure(self):
        self.descriptor.write_bytes(operator.encode(self.data))
        self.environment = operator.Environment(self.descriptor)
        self.c = FakeCommands(self.environment)
        self.setup = operator.Setup(self.environment, self.c)
        self.environment.work.mkdir(mode=0o700, exist_ok=True)

    def approval(self):
        return operator.sha((self.record / "approval.json").read_bytes())

    def seed_initialized_credentials(self):
        self.c.versions = dict.fromkeys(self.c.versions, "existing")
        for name in operator.write_aws_secrets.KEYRINGS:
            arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:{name}-ABC123"
            token = operator.write_aws_secrets.initialization_token(arn)
            self.c.versions[name] = token
            marker, writing, confirmed = self.setup.custody_paths(name)
            record_id, approval = "a" * 32, "b" * 64
            receipt = {"arn": arn, "token": token, "record_id": record_id, "approval": approval}
            for path, phase in ((marker, "reserved"), (writing, "write-started"), (confirmed, "confirmed")):
                if not path.exists():
                    value = dict(receipt, phase=phase)
                    if phase == "confirmed":
                        value["current"] = token
                    path.write_bytes(operator.encode(value))
            ledger = self.environment.ledger()
            (ledger / f"attempt-{record_id}-{name}").write_bytes(operator.encode(dict(receipt, phase="reserved")))
            (ledger / f"used-{record_id}").write_bytes(operator.encode({"approval": approval}))

    def ready_activation(self):
        self.data["certificate"].update(current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.data["activation_evidence"] = evidence_file(self.root, "activation.json", {
            "schema_version": 1, "account": ACCOUNT, "environment": "dev", "region": REGION, "hostname": HOST,
            "authorization": "activate-consumers", "archive_generation": self.data["site"]["archive_generation"],
            "candidate_sha256": self.data["candidate_sha256"],
            "custody_evidence_sha256": self.data["custody_evidence"]["sha256"],
            "certificate": {"arn": CERT_ARN, "generation": self.data["certificate"]["generation"],
                            "version": CERT_VERSION, "leaf_sha256": CERT_FINGERPRINT,
                            "cluster_uid": CLUSTER_UID, "serving_secret_uid": SERVING_UID},
            "data_authority": {"mode": "fresh-empty", "proof": evidence_file(self.root, "data-proof.json")}})
        self.descriptor.write_bytes(operator.encode(self.data))
        self.environment = operator.Environment(self.descriptor)
        self.c.e = self.environment
        self.setup = operator.Setup(self.environment, self.c)


    def test_preflight_exact_account_zone_and_bucket(self):
        self.setup.preflight()
        self.assertEqual([call[2] for call in self.c.calls if call[0] == "aws"], [
            "get-caller-identity", "list-attached-role-policies", "get-hosted-zone", "list-hosted-zones-by-name",
            "get-bucket-location", "get-bucket-versioning", "get-public-access-block", "get-bucket-encryption"])
        for call in self.c.calls[-4:]:
            self.assertEqual(call[-4:], ("--bucket", self.environment.bucket, "--expected-bucket-owner", ACCOUNT))

    def test_wrong_account_stops_before_any_other_reads(self):
        self.c.account = "999999999999"
        with self.assertRaisesRegex(operator.Stop, "account or provisioning role"):
            self.setup.preflight()
        self.assertEqual(self.c.calls, [("aws", "sts", "get-caller-identity")])

    def test_pending_dns_stops_before_backend(self):
        self.c.delegation = []
        with self.assertRaisesRegex(operator.Stop, "delegation is pending"):
            self.setup.preflight()
        self.assertFalse(any("s3api" in call or "tofu" in call for call in self.c.calls))

    def test_backends_and_infrastructure_plan_then_exact_apply(self):
        (self.root / "terraform/aws").mkdir(parents=True)
        with patch.object(operator, "INFRA", self.root):
            self.setup.initialize()
        self.assertEqual(self.c.calls, [
            ("tofu", root, "init", "-input=false", f"-backend-config=bucket={self.environment.bucket}",
             f"-backend-config=key={key}", f"-backend-config=region={REGION}",
             "-backend-config=encrypt=true", "-backend-config=use_lockfile=true")
            for root, key in operator.STATE_KEYS.items()])
        self.setup.plan("infrastructure", self.record)
        variable = json.loads((self.record / "site.tfvars.json").read_bytes())
        self.assertEqual(variable, self.environment.variables("aws"))
        self.assertEqual([call for call in self.c.calls if call[0] == "tofu" and call[2] in ("plan", "show")], [
            ("tofu", "aws", "plan", "-input=false", "-lock-timeout=60s", "-no-color",
             f"-var-file={self.record / 'site.tfvars.json'}", f"-out={self.record / 'saved.tfplan'}"),
            ("tofu", "aws", "show", "-json", str(self.record / "saved.tfplan")),
            ("tofu", "aws", "show", "-no-color", str(self.record / "saved.tfplan"))])
        approval = self.approval()
        self.setup.apply("infrastructure", self.record, approval)
        self.assertGreaterEqual(self.runtime.call_count, 4)
        apply_index = self.c.calls.index(("tofu", "aws", "apply", "-input=false", "-lock-timeout=60s",
                                          str(self.record / "saved.tfplan")))
        self.assertIn(("tofu", "aws", "output", "-json"), self.c.calls[apply_index + 1:])
        self.assertIn("--raw=/readyz", next(call for call in self.c.calls[apply_index + 1:] if call[0] == "kubectl"))
        self.assertTrue((self.record / "apply-completed").exists())
        with self.assertRaisesRegex(operator.Stop, "already used"):
            self.setup.apply("infrastructure", self.record, approval)

    def test_wrong_approval_changed_plan_and_wrong_stage_are_refused(self):
        self.setup.plan("infrastructure", self.record)
        approval = self.approval()
        with self.assertRaisesRegex(operator.Stop, "Approval does not match"):
            self.setup.apply("infrastructure", self.record, "0" * 64)
        with self.assertRaisesRegex(operator.Stop, "stage changed"):
            self.setup.apply("refresh", self.record, approval)
        (self.record / "saved.tfplan").write_text("different")
        with self.assertRaisesRegex(operator.Stop, "Saved plan changed"):
            self.setup.apply("infrastructure", self.record, approval)
        self.assertFalse(any("apply" in call for call in self.c.calls))

    def test_refresh_is_a_separate_saved_plan(self):
        self.c.current_plan = plan()
        self.setup.plan("refresh", self.record)
        self.assertTrue(any("-refresh-only" in call for call in self.c.calls))
        self.setup.apply("refresh", self.record, self.approval())
        apply_index = self.c.calls.index(("tofu", "aws", "apply", "-input=false", "-lock-timeout=60s",
                                          str(self.record / "saved.tfplan")))
        self.assertIn(("tofu", "aws", "output", "-json"), self.c.calls[apply_index + 1:])
        self.assertIn("--raw=/readyz", next(call for call in self.c.calls[apply_index + 1:] if call[0] == "kubectl"))

    def test_requires_refreshed_outputs(self):
        self.c.values["storage_endpoint_ips"] = []
        with self.assertRaisesRegex(operator.Stop, "Refresh infrastructure outputs"):
            self.setup.plan("argocd", self.record)

    def test_credentials_adopt_existing_and_generate_only_missing(self):
        name = operator.write_aws_secrets.NAMES[0]
        self.c.versions[name] = "existing"
        self.setup.plan("credentials", self.record)
        review = json.loads((self.record / "review.txt").read_bytes())
        self.assertEqual(review["keep"], [name])
        self.setup.apply("credentials", self.record, self.approval())
        written = [call for call in self.c.calls if "put-secret-value" in call]
        self.assertEqual(len(written), len(operator.write_aws_secrets.NAMES) - 1)
        for keyring in operator.write_aws_secrets.KEYRINGS:
            self.assertTrue(self.setup.custody_paths(keyring)[2].exists())
        self.assertEqual(self.c.versions[name], "existing")
        rerun = self.root / "rerun"
        rerun.mkdir()
        self.setup.plan("credentials", rerun)
        self.assertEqual(json.loads((rerun / "review.txt").read_bytes())["generate"], [])

    def test_adoption_requires_retained_keyrings(self):
        self.data["credential_mode"] = "adopt"
        retained = {name: str(index + 1) * 32 for index, name in enumerate(operator.write_aws_secrets.KEYRINGS)}
        self.data["custody_evidence"] = custody_evidence(self.root, "adopt", retained)
        self.configure()
        with self.assertRaisesRegex(operator.Stop, "keyring is missing"):
            self.setup.plan("credentials", self.record)
        self.c.versions.update(retained)
        self.setup.plan("credentials", self.record)
        self.setup.apply("credentials", self.record, self.approval())
        for name in operator.write_aws_secrets.KEYRINGS:
            self.assertEqual(self.c.versions[name], retained[name])

    def test_credentials_drift_requires_new_plan(self):
        self.setup.plan("credentials", self.record)
        self.c.versions[operator.write_aws_secrets.NAMES[0]] = "changed"
        with self.assertRaisesRegex(operator.Stop, "credential versions changed"):
            self.setup.apply("credentials", self.record, self.approval())
        self.assertFalse((self.record / "apply-started").exists())

    def test_commands_refuse_unexpected_aws_environment_override(self):
        commands = operator.Commands(self.environment)
        self.assertEqual(commands.env["AWS_CONFIG_FILE"], os.devnull)
        self.assertEqual(commands.env["AWS_SHARED_CREDENTIALS_FILE"], os.devnull)
        with patch.dict(os.environ, {"AWS_PROFILE": "synthetic-unexpected-profile"}):
            with self.assertRaisesRegex(operator.Stop, "Unexpected AWS environment override"):
                operator.Commands(self.environment)

    def test_cluster_verifier_uses_both_initialized_backends(self):
        commands = operator.Commands(self.environment)
        saved = self.record / "saved.tfplan"
        with patch.object(commands, "run") as run:
            commands.verified_tofu("aws-cluster", "plan", saved, "plan", f"-out={saved}")
            commands.verified_tofu("aws-cluster", "apply", saved, receipt_sha256="a" * 64)
        for call, action in zip(run.call_args_list, ("plan", "apply"), strict=True):
            self.assertEqual(call.kwargs["env"]["TF_DATA_DIR"], str(self.environment.work / "data-aws-cluster"))
            self.assertEqual(call.args[3:], (str(operator.RUNTIME_PLAN), "--mode", "cluster", "--infrastructure-data-dir",
                str(self.environment.work / "data-aws"), *(("--approved-receipt-sha256", "a" * 64) if action == "apply" else ()),
                "--operator", action, "--configuration", str(operator.INFRA / "terraform/aws-cluster"),
                "--plan-file", str(saved), *(("plan", f"-out={saved}") if action == "plan" else ())))

    def test_only_a_cluster_stage_with_activation_evidence_authorizes_public_access(self):
        commands = operator.Commands(self.environment)
        with patch.object(commands, "run") as run:
            for authorized in (False, True):
                commands.verified_tofu("aws-cluster", "plan", self.record / "saved.tfplan", open_public_access=authorized)
                self.assertEqual("--open-public-access" in run.call_args.args, authorized)

    def test_bootstrap_approval_rejects_reissued_receipt_for_same_plan(self):
        self.c.current_plan = plan(change(["create"], "helm_release.argocd"), initial_change(create=True))
        self.setup.plan("argocd", self.record)
        receipt = self.record / "saved.tfplan.trove-receipt"
        receipt.write_bytes(operator.encode(dict(json.loads(receipt.read_bytes()), receipt_id="replacement")))
        with self.assertRaisesRegex(operator.Stop, "receipt changed"):
            self.setup.apply("argocd", self.record, self.approval())
        self.assertEqual(self.c.verified_calls, [("aws-cluster", "plan")])
        self.assertFalse((self.record / "apply-started").exists())

    def test_argocd_target_then_full_cluster_and_candidate_plan(self):
        self.c.current_plan = plan(change(["create"], "helm_release.argocd"), initial_change(create=True))
        self.setup.plan("argocd", self.record)
        self.assertTrue(any(call[-2:] == ("-target=helm_release.argocd", "-target=terraform_data.initial_revision")
                            for call in self.c.calls))
        self.setup.apply("argocd", self.record, self.approval())
        self.seed_initialized_credentials()
        cluster = self.root / "cluster"
        cluster.mkdir()
        self.c.current_plan = plan(root_change(), initial_change())
        self.setup.plan("cluster-closed", cluster)
        cluster_variables = json.loads((cluster / "site.tfvars.json").read_bytes())
        self.assertEqual(cluster_variables["initial_revision"], REVISION)
        self.assertEqual(cluster_variables["state_bucket"], self.environment.bucket)
        self.setup.apply("cluster-closed", cluster, operator.sha((cluster / "approval.json").read_bytes()))
        self.assertEqual(self.c.verified_calls, [("aws-cluster", "plan"), ("aws-cluster", "apply")] * 2)
        self.c.root["spec"]["source"]["kustomize"]["commonAnnotations"] = operator.set_aws_revision.patch(
            REVISION, self.environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"]
        self.c.certificate_tags.update(ServingBootstrap="ready", ActiveGeneration=self.environment.certificate["generation"],
                                       ClusterUID=CLUSTER_UID, ServingSecretUID=SERVING_UID,
                                       BootstrapIntent=f"registered:{self.environment.certificate['generation']}:{CLUSTER_UID}:{SERVING_UID}:ready")
        self.c.certificate_version = CERT_VERSION
        self.ready_activation()
        deployment = self.root / "deployment"
        deployment.mkdir()
        self.setup.plan("deployment", deployment)
        review = json.loads((deployment / "review.txt").read_bytes())
        self.assertEqual(review["candidate_patch"], operator.set_aws_revision.patch(REVISION, self.environment.digests, VALIDATOR))
        with self.assertRaisesRegex(operator.Stop, "planning-only"):
            self.setup.apply("deployment", deployment, operator.sha((deployment / "approval.json").read_bytes()))

    def test_private_api_kubeconfig_and_foreground_session(self):
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        kubeconfig = self.setup.kubeconfig(self.c.values)
        address = json.loads(kubeconfig.read_text())["clusters"][0]["cluster"]
        self.assertEqual(address["server"], "https://127.0.0.1:8443")
        self.assertEqual(address["tls-server-name"], "api.example.test")
        with patch.object(operator.socket, "socket"):
            self.setup.connect()
        start = next(call for call in self.c.calls if call[0] == "session-start")
        self.assertEqual(start[1:], ("i-test", {"host": ["api.example.test"], "portNumber": ["443"],
                                                "localPortNumber": ["8443"]}))
        self.assertEqual(self.c.calls[-1], ("session-terminated", "i-test"))

    def test_missing_runtime_hook_blocks_activation(self):
        self.gate.stop()
        with patch.object(operator, "RUNTIME_CHECK", self.root / "missing.py"):
            with self.assertRaisesRegex(operator.Stop, "TLS registration and runtime fencing"):
                self.setup.plan("infrastructure", self.record)
            with self.assertRaisesRegex(operator.Stop, "runtime fencing"):
                self.setup.prerequisites("cluster-closed")
        self.assertFalse(any("apply" in call for call in self.c.calls))

    def test_external_credentials_check_apply_and_activation_guard(self):
        self.data["site"]["inference_provider"] = {"base_url": "https://provider.example.test/v1",
                                                  "model": "sample", "data_handling_policy": "example"}
        self.data["site"]["initial_teams"] = [{"name": "Example Team", "administrators": ["alice"]}]
        self.data["external_credentials"]["sources"]["inference"] = {"service": "example-service", "account": "operator"}
        self.configure()
        self.setup.plan("external-credentials", self.record)
        self.assertEqual([call for call in self.c.calls if call[0] == "external"], [("external", False)])
        self.assertFalse(self.c.external_ready)
        self.setup.apply("external-credentials", self.record, self.approval())
        self.assertEqual([call for call in self.c.calls if call[0] == "external"][-3:],
                         [("external", False), ("external", True), ("external", False)])
        self.assertTrue(self.c.external_ready)
        self.seed_initialized_credentials()
        self.c.versions["inference-provider-key"] = "existing-provider"
        self.assertTrue(self.setup.prerequisites("cluster-closed").exists())
        self.c.external_ready = False
        with self.assertRaisesRegex(operator.Stop, "verified synchronization"):
            self.setup.prerequisites("cluster-closed")

    def test_external_helper_receives_nonsecret_source_references(self):
        self.data["site"]["inference_provider"] = {"base_url": "https://provider.example.test/v1",
                                                  "model": "sample", "data_handling_policy": "example"}
        self.data["site"]["initial_teams"] = [{"name": "Example Team", "administrators": ["alice"]}]
        self.data["external_credentials"]["sources"]["inference"] = {"service": "example-service", "account": "operator"}
        self.configure()
        import sync_aws_external_credentials
        with patch.object(sync_aws_external_credentials.Store, "__init__", return_value=None) as store, patch.object(
                sync_aws_external_credentials, "synchronize", return_value=True) as sync:
            commands = operator.Commands(self.environment)
            self.assertTrue(commands.external_credentials(apply=False))
            self.assertTrue(commands.external_credentials(apply=True))
        store.assert_called_with("dev", ACCOUNT, REGION)
        self.assertEqual(sync.call_args_list[0].args[1:], ([("inference", "example-service", "operator")], None))
        self.assertEqual([entry.kwargs for entry in sync.call_args_list], [{"apply": False}, {"apply": True}])

    def test_retained_identity_source_is_exact_and_exclusive(self):
        self.data["site"]["identity_provider"] = {
            "alias": "institution", "display_name": "Example University", "issuer": "https://idp.example.test",
            "authorization_url": "https://idp.example.test/authorize", "token_url": "https://idp.example.test/token",
            "jwks_url": "https://idp.example.test/jwks", "user_info_url": "https://idp.example.test/userinfo",
            "client_id": "example-client", "scopes": ["openid", "email"], "identity_claim": "preferred_username",
            "administrators": ["alice"],
        }
        arn = f"arn:aws:secretsmanager:{REGION}:{ACCOUNT}:secret:identity-provider-client-secret-ABC123"
        self.data["external_credentials"]["retained_identity_arn"] = arn
        self.configure()
        self.assertEqual(self.environment.external_kinds(), {"identity"})
        self.assertEqual(self.environment.retained_identity, arn)
        self.data["external_credentials"]["sources"]["identity"] = {"service": "service", "account": "operator"}
        with self.assertRaisesRegex(operator.Stop, "exactly one"):
            self.configure()

    def test_missing_external_source_blocks_activation(self):
        self.data["site"]["directory"] = {"url": "ldaps://directory.example.test", "bind_dn": "cn=service",
                                          "search_base": "dc=example,dc=test"}
        self.configure()
        with self.assertRaisesRegex(operator.Stop, "source for every"):
            self.setup.prerequisites("cluster-closed")

    def test_github_check_and_apply_have_a_distinct_approval(self):
        self.setup.plan("github", self.record)
        self.assertEqual([call for call in self.c.calls if call[0] == "github"], [("github", False, False)])
        review = json.loads((self.record / "review.txt").read_bytes())
        self.assertEqual(review["variables"], {"AWS_REGION": REGION, "TROVE_HOSTNAME": HOST})
        with self.assertRaisesRegex(operator.Stop, "stage changed"):
            self.setup.apply("infrastructure", self.record, self.approval())
        self.setup.apply("github", self.record, self.approval())
        self.assertEqual([call for call in self.c.calls if call[0] == "github"], [("github", False, False), ("github", False, False), ("github", True, False)])
        self.assertGreaterEqual(self.runtime.call_count, 4)

    def test_cli_enters_operator_wrapper_with_descriptor_environment(self):
        with patch.object(operator.os, "umask"), patch.object(operator.os, "execve", side_effect=SystemExit(0)) as launch:
            with self.assertRaises(SystemExit):
                operator.main([str(self.descriptor), "plan", "infrastructure"])
        _, args, env = launch.call_args.args
        self.assertEqual(args, [str(operator.OPERATOR), sys.executable, str(Path(operator.__file__).resolve()),
                                str(self.descriptor), "plan", "infrastructure", "--operator-session"])
        self.assertEqual(env["TROVE_ENVIRONMENT"], "dev")

    def test_external_and_github_check_changes_require_new_approval(self):
        self.data["site"]["inference_provider"] = {"base_url": "https://provider.example.test/v1",
                                                  "model": "sample", "data_handling_policy": "example"}
        self.data["site"]["initial_teams"] = [{"name": "Example Team", "administrators": ["alice"]}]
        self.data["external_credentials"]["sources"]["inference"] = {"service": "example-service", "account": "operator"}
        self.configure()
        self.setup.plan("external-credentials", self.record)
        self.c.external_ready = True
        with self.assertRaisesRegex(operator.Stop, "Setup check changed"):
            self.setup.apply("external-credentials", self.record, self.approval())
        github = self.root / "github"
        github.mkdir()
        self.setup.plan("github", github)
        self.c.github_ready = True
        with self.assertRaisesRegex(operator.Stop, "Setup check changed"):
            self.setup.apply("github", github, operator.sha((github / "approval.json").read_bytes()))
        self.assertFalse((github / "apply-started").exists())

    def test_initial_github_protection_requires_separate_stage_and_approval(self):
        self.data["github_protection"] = {"reviewers": ["reviewer"], "deployment_refs": [["branch", "main"], ["tag", "release-*"]]}
        self.configure()
        with self.assertRaisesRegex(operator.Stop, "Select github-initial-setup"):
            self.setup.plan("github", self.record)
        self.setup.plan("github-initial-setup", self.record)
        self.assertEqual([call for call in self.c.calls if call[0] == "github"], [("github", False, True)])
        review = json.loads((self.record / "review.txt").read_bytes())
        self.assertEqual(review["protection"], self.data["github_protection"])
        with self.assertRaisesRegex(operator.Stop, "stage changed"):
            self.setup.apply("github", self.record, self.approval())
        self.setup.apply("github-initial-setup", self.record, self.approval())
        self.assertEqual([call for call in self.c.calls if call[0] == "github"], [("github", False, True), ("github", False, True), ("github", True, True)])

    def test_github_helper_gets_exact_environment_and_mode(self):
        import configure_aws_github
        with patch.object(configure_aws_github, "configure", return_value=True) as configure:
            commands = operator.Commands(self.environment)
            self.assertTrue(commands.github(apply=False))
            self.assertTrue(commands.github(apply=True))
        self.assertEqual([entry.args for entry in configure.call_args_list],
                         [("dev", ACCOUNT, REGION, "example/project", HOST)] * 2)
        self.assertEqual([entry.kwargs for entry in configure.call_args_list], [{"apply": False}, {"apply": True}])
        self.data["github_protection"] = {"reviewers": ["reviewer"], "deployment_refs": [["branch", "main"]]}
        self.configure()
        with patch.object(configure_aws_github, "configure", return_value=True) as configure:
            commands = operator.Commands(self.environment)
            self.assertTrue(commands.github(apply=False, create=True))
            self.assertTrue(commands.github(apply=True, create=True))
        for apply, entry in zip((False, True), configure.call_args_list):
            self.assertEqual(entry.kwargs, {"apply": apply, "create": True, "reviewers": ["reviewer"],
                                           "refs": [["branch", "main"]]})

    def test_reviewed_archive_is_restored_and_tampered_copy_refused(self):
        self.setup.plan("infrastructure", self.record)
        archive = operator.INFRA / "terraform/aws" / operator.LAMBDA_ARCHIVE
        archive.write_bytes(b"archive from another plan")
        self.setup.apply("infrastructure", self.record, self.approval())
        self.assertEqual(archive.read_bytes(), ARCHIVE)
        other = self.root / "another-plan"
        other.mkdir()
        self.setup.plan("infrastructure", other)
        (other / "deploy-function.zip").write_bytes(b"tampered")
        with self.assertRaisesRegex(operator.Stop, "Reviewed archive changed"):
            self.setup.apply("infrastructure", other, operator.sha((other / "approval.json").read_bytes()))

    def test_archive_hash_from_plan_must_match(self):
        self.c.current_plan["resource_changes"][1]["change"]["after"]["source_code_hash"] = "wrong"
        with self.assertRaisesRegex(operator.Stop, "planned source hash"):
            self.setup.plan("infrastructure", self.record)
        self.assertFalse((self.record / "approval.json").exists())

    def test_remote_state_and_cluster_identity_are_bound(self):
        self.setup.plan("infrastructure", self.record)
        self.c.state_versions["aws"] = "new-state-version"
        with self.assertRaisesRegex(operator.Stop, "State, cluster identity"):
            self.setup.apply("infrastructure", self.record, self.approval())
        other = self.root / "refresh"
        other.mkdir()
        self.c.current_plan = plan()
        self.setup.plan("refresh", other)
        self.c.cluster_created_at = "2026-01-02T00:00:00Z"
        with self.assertRaisesRegex(operator.Stop, "State, cluster identity"):
            self.setup.apply("refresh", other, operator.sha((other / "approval.json").read_bytes()))

    def test_environment_lock_is_independent_of_descriptor_location(self):
        other = self.root / "other-site"
        other.mkdir()
        shutil.copyfile(self.descriptor, other / "environment.json")
        shutil.copyfile(self.environment.candidate_path, other / "candidate.json")
        for path, _ in self.environment.evidence_files.values():
            shutil.copyfile(path, other / path.name)
        same = operator.Environment(other / "environment.json")
        self.assertNotEqual(self.environment.work, same.work)
        self.assertEqual(self.environment.ledger(), same.ledger())
        with operator.lock_file(self.environment.ledger() / "operator.lock"):
            with self.assertRaisesRegex(operator.Stop, "holds the environment"):
                with operator.lock_file(same.ledger() / "operator.lock"):
                    self.fail("second operator lock acquired")

    def test_copied_record_and_independent_consumption(self):
        self.setup.plan("infrastructure", self.record)
        approval = self.approval()
        copy_record = self.root / "copied-record"
        shutil.copytree(self.record, copy_record)
        with self.assertRaisesRegex(operator.Stop, "record identity or location"):
            self.setup.apply("infrastructure", copy_record, approval)
        self.setup.apply("infrastructure", self.record, approval)
        (self.record / "apply-started").unlink()
        (self.record / "apply-completed").unlink()
        with self.assertRaisesRegex(operator.Stop, "already used"):
            self.setup.apply("infrastructure", self.record, approval)

    def test_ambiguous_history_tags_and_previously_seen_keyring(self):
        keyring = operator.write_aws_secrets.KEYRING
        self.c.histories[keyring] = {"previous": ["AWSPREVIOUS"]}
        with self.assertRaisesRegex(operator.Stop, "history requires explicit recovery"):
            self.setup.prerequisites("credentials")
        self.c.histories[keyring] = {"unlabeled": []}
        with self.assertRaisesRegex(operator.Stop, "history requires explicit recovery"):
            self.setup.prerequisites("credentials")
        self.c.histories.clear()
        self.c.tags[keyring] = [{"Key": "Project", "Value": "Other"}, {"Key": "Environment", "Value": "dev"}]
        with self.assertRaisesRegex(operator.Stop, "unexpected Project tag"):
            self.setup.prerequisites("credentials")
        self.c.tags.clear()
        self.c.versions[keyring] = "retained"
        with self.assertRaisesRegex(operator.Stop, "not from this fresh setup ledger"):
            self.setup.prerequisites("credentials")
        self.seed_initialized_credentials()
        self.setup.prerequisites("credentials")
        self.c.versions[keyring] = None
        with self.assertRaisesRegex(operator.Stop, "previously written keyring is missing"):
            self.setup.prerequisites("credentials")

    def test_confirmed_keyring_checks_every_receipt_and_current_identity(self):
        self.seed_initialized_credentials()
        keyring = operator.write_aws_secrets.KEYRING
        snapshot = self.setup.credential_versions(operator.write_aws_secrets.KEYRINGS)
        self.setup.observe_keyrings(snapshot)
        marker, writing, confirmed = self.setup.custody_paths(keyring)
        attempt = self.environment.ledger() / f"attempt-{'a' * 32}-{keyring}"
        for path, field, value in ((marker, "token", "changed"), (writing, "arn", CERT_ARN),
                                   (confirmed, "current", "changed"), (confirmed, "phase", "reserved"),
                                   (attempt, "approval", "changed")):
            with self.subTest(receipt=path.name, field=field):
                original = path.read_bytes()
                path.write_bytes(operator.encode(dict(operator.read_object(original), **{field: value})))
                with self.assertRaises(operator.Stop):
                    self.setup.observe_keyrings(snapshot)
                path.write_bytes(original)
        original = writing.read_bytes()
        writing.unlink()
        with self.assertRaisesRegex(operator.Stop, "recorded first write"):
            self.setup.observe_keyrings(snapshot)
        writing.write_bytes(original)
        altered = copy.deepcopy(snapshot)
        altered[keyring].update(current="changed", versions={"changed": ["AWSCURRENT"]})
        with self.assertRaisesRegex(operator.Stop, "recorded first write"):
            self.setup.observe_keyrings(altered)
        altered = copy.deepcopy(snapshot)
        altered[keyring]["arn"] = altered[keyring]["arn"].removesuffix("ABC123") + "XYZ456"
        with self.assertRaisesRegex(operator.Stop, "not from this fresh setup ledger"):
            self.setup.observe_keyrings(altered)
        original = confirmed.read_bytes()
        confirmed.unlink()
        self.setup.observe_keyrings(snapshot)
        self.assertEqual(confirmed.read_bytes(), original)

    def test_retained_adoption_uses_independent_pins_without_rewriting_fresh_receipts(self):
        self.seed_initialized_credentials()
        name = operator.write_aws_secrets.KEYRING
        receipts = {path: path.read_bytes() for path in self.setup.custody_paths(name)}
        versions = {key: str(index + 1) * 32 for index, key in enumerate(operator.write_aws_secrets.KEYRINGS)}
        self.data["credential_mode"] = "adopt"
        self.data["custody_evidence"] = custody_evidence(self.root, "adopt", versions)
        self.configure()
        self.c.versions.update(versions)
        self.setup.observe_keyrings(self.setup.credential_versions(operator.write_aws_secrets.KEYRINGS))
        self.assertTrue(all(path.read_bytes() == content for path, content in receipts.items()))
        self.c.versions[name] = "different"
        with self.assertRaisesRegex(operator.Stop, "independently pinned retained custody"):
            self.setup.observe_keyrings(self.setup.credential_versions(operator.write_aws_secrets.KEYRINGS))

    def test_runtime_response_duplicate_fields_and_stage_contract(self):
        self.gate.stop()
        hook = self.root / "runtime.py"
        hook.write_text("# mocked")
        response = {"schema_version": 2, "account": ACCOUNT, "environment": "dev", "region": REGION,
                    "hostname": HOST, "stage": "credentials", "phase": "prepare", "candidate_sha256": self.data["candidate_sha256"],
                    "evidence": {"states": self.setup.state_objects(), "certificate": self.setup.certificate_state(),
                                 "runtime_lifecycle": self.data["runtime_lifecycle"],
                                 "custody_evidence_sha256": self.data["custody_evidence"]["sha256"]}}
        with patch.object(operator, "RUNTIME_CHECK", hook), patch.object(self.c, "run", side_effect=[
                b"tracked", operator.encode(response), b"tracked",
                operator.encode(response).rstrip()[:-1] + b',"phase":"prepare"}']):
            self.setup.runtime_check("credentials")
            with self.assertRaisesRegex(operator.Stop, "Duplicate JSON"):
                self.setup.runtime_check("credentials")

    def test_runtime_configuration_exists_for_noncluster_stages_with_no_child_state(self):
        self.gate.stop()
        self.c.state_versions["aws-cluster"] = None
        hook = self.root / "runtime.py"
        hook.write_text("# observer interface fixture")
        run = self.c.run
        observed = []

        def observe(*args, **kwargs):
            if str(hook) not in args or "--phase" not in args:
                return run(*args, **kwargs)
            stage = args[args.index("--stage") + 1]
            self.assertNotIn("--kubeconfig", args)
            config = operator.read_object((self.environment.work / "kubeconfig.json").read_bytes())
            self.assertEqual(config["clusters"], [{"name": self.environment.cluster, "cluster": {
                "server": self.c.values["cluster_endpoint"], "certificate-authority-data": "mock-ca"}}])
            self.assertEqual(config["users"][0]["user"]["exec"]["args"], [
                "eks", "get-token", "--region", REGION, "--cluster-name", self.environment.cluster, "--output", "json"])
            self.assertTrue(any("--raw=/readyz" in call for call in self.c.calls))
            evidence = {"states": self.setup.state_objects(), "certificate": self.setup.certificate_state(),
                        "runtime_lifecycle": self.data["runtime_lifecycle"]}
            if stage == "credentials":
                evidence["custody_evidence_sha256"] = self.data["custody_evidence"]["sha256"]
            observed.append(stage)
            return operator.encode({"schema_version": 2, "account": ACCOUNT, "environment": "dev", "region": REGION,
                "hostname": HOST, "stage": stage, "phase": args[args.index("--phase") + 1],
                "candidate_sha256": self.data["candidate_sha256"], "evidence": evidence})

        stages = ("infrastructure", "refresh", "credentials", "external-credentials", *operator.GITHUB_STAGES)
        with patch.object(operator, "RUNTIME_CHECK", hook), patch.object(self.c, "run", side_effect=observe):
            for stage in stages:
                self.c.calls.clear()
                path = self.setup.runtime_path(stage)
                self.assertEqual(path, self.environment.work / "kubeconfig.json")
                self.setup.runtime_check(stage, path)
        self.assertEqual(observed, list(stages))

    def test_initial_infrastructure_skips_kubeconfig_only_with_independent_absence(self):
        self.c.state_versions = dict.fromkeys(operator.STATE_KEYS)
        self.c.clusters = {"clusters": []}
        self.assertIsNone(self.setup.runtime_path("infrastructure"))
        self.assertFalse((self.environment.work / "kubeconfig.json").exists())
        self.assertFalse(any(call[0] == "kubectl" for call in self.c.calls))
        self.c.clusters["clusters"] = [self.environment.cluster]
        with self.assertRaisesRegex(operator.Stop, "no verified infrastructure state"):
            self.setup.runtime_path("infrastructure")
        self.c.clusters["clusters"] = []
        self.c.state_versions["aws"] = "existing-state"
        with self.assertRaisesRegex(operator.Stop, "state exists without its EKS cluster"):
            self.setup.runtime_path("infrastructure")
        self.c.clusters["nextToken"] = "next"
        with self.assertRaisesRegex(operator.Stop, "Incomplete EKS cluster inventory"):
            self.setup.runtime_path("infrastructure")

    def test_private_infrastructure_post_apply_uses_temporary_verified_connection(self):
        self.gate.stop()
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        path = self.setup.runtime_path("infrastructure")
        order = []

        @contextlib.contextmanager
        def private_session():
            order.append("connect")
            try:
                yield path, Mock()
            finally:
                order.append("disconnect")

        def observe(*args, **kwargs):
            self.assertEqual(order, ["connect"])
            return {"verified": True}

        with patch.object(self.setup, "ready", side_effect=operator.Stop("private API unavailable")), \
                patch.object(operator, "approve_interactively") as approve, \
                patch.object(self.setup, "private_api_session", side_effect=private_session), \
                patch.object(self.setup, "observe_runtime", side_effect=observe):
            self.assertEqual(self.setup.runtime_check("infrastructure", path, phase="verify"), {"verified": True})
        approve.assert_called_once()
        self.assertEqual(order, ["connect", "disconnect"])

    def test_runtime_observes_exact_resume_intent_only_during_prepare(self):
        self.gate.stop()
        hook = self.root / "runtime.py"
        hook.write_text("# mocked")
        intent = "empty:" + "b" * 64
        self.setup.resume_intent = intent
        self.c.root = root_document()
        self.c.certificate_tags["BootstrapIntent"] = intent
        kubeconfig = self.setup.kubeconfig(self.c.values)
        run = self.c.run
        calls = []
        def observe(*args, **kwargs):
            if str(hook) not in args or "--phase" not in args:
                return run(*args, **kwargs)
            calls.append(args)
            phase = args[args.index("--phase") + 1]
            response = {"schema_version": 2, "account": ACCOUNT, "environment": "dev", "region": REGION,
                        "hostname": HOST, "stage": "certificate-registration", "phase": phase,
                        "candidate_sha256": self.data["candidate_sha256"], "evidence": {
                            "states": self.setup.state_objects(), "certificate": self.setup.certificate_state(),
                            "runtime_lifecycle": self.data["runtime_lifecycle"], "cluster_uid": CLUSTER_UID,
                            "root_uid": "root-uid", "consumer_gate": "closed",
                            "custody_evidence_sha256": self.data["custody_evidence"]["sha256"]}}
            return operator.encode(response)
        with patch.object(operator, "RUNTIME_CHECK", hook), patch.object(self.c, "run", side_effect=observe):
            self.setup.runtime_check("certificate-registration", kubeconfig)
            self.c.certificate_tags["BootstrapIntent"] = "empty:" + "c" * 64
            with self.assertRaisesRegex(operator.Stop, "does not confirm the exact pending"):
                self.setup.runtime_check("certificate-registration", kubeconfig)
            self.certificate_registration_fixture()
            self.setup.runtime_check("certificate-registration", kubeconfig, phase="verify")
        self.assertEqual(calls[0][calls[0].index("--resume-intent") + 1], intent)
        self.assertNotIn("--resume-intent", calls[-1])

    def test_runtime_plan_verifier_is_required_for_infrastructure_and_refresh(self):
        self.runtime_plan_patch.stop()
        self.verifier_available_patch.stop()
        path = self.root / "verify_runtime.py"
        lifecycle = self.data["runtime_lifecycle"]
        values = dict(lifecycle, recovery_policy=self.data["recovery_policy"])
        def runtime_document(refresh, previous=None):
            applied = dict(values, **(previous or {}))
            return operator.encode({"resource_changes": [] if refresh else [change(["create"])],
                                    "variables": {key: {"value": value} for key, value in values.items()},
                                    "planned_values": {"outputs": {key: {"value": value} for key, value in values.items()}},
                                    "output_changes": {key: {"before": applied[key], "after": value, "after_unknown": False}
                                                       for key, value in values.items()}})
        with patch.object(operator, "RUNTIME_PLAN", path):
            with self.assertRaisesRegex(operator.Stop, "verifier is unavailable"):
                self.setup.runtime_plan(b"{}", "infrastructure")
            path.write_text("# mocked")
            for stage in ("infrastructure", "refresh"):
                with patch.object(self.c, "run", return_value=b"") as run:
                    raw = runtime_document(stage == "refresh")
                    self.setup.runtime_plan(raw, stage)
                self.assertEqual(run.call_args.args, (sys.executable, "-I", "-B", str(path), "--mode", "setup"))
                self.assertEqual(run.call_args.kwargs, {"stdin": raw})
            with self.assertRaisesRegex(operator.Stop, "cannot change"):
                self.setup.runtime_plan(runtime_document(True, {"runtime_enabled": True, "runtime_access_fenced": True}), "refresh")

    def test_occupied_port_refuses_before_session_creation(self):
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        with patch.object(operator.socket, "socket") as socket:
            socket.return_value.__enter__.return_value.bind.side_effect = OSError("occupied")
            with self.assertRaisesRegex(operator.Stop, "8443 is occupied"):
                self.setup.connect()
        self.assertFalse(self.c.calls)

    def test_session_termination_is_explicit_and_verified(self):
        commands = operator.Commands(self.environment)
        with patch.object(commands, "aws", side_effect=[{}, {"Sessions": []},
                {"Sessions": [{"SessionId": "test-session", "Status": "Terminated"}]}]) as aws:
            commands.stop_session("test-session")
        self.assertEqual(aws.call_args_list[0].args, ("ssm", "terminate-session", "--session-id", "test-session"))
        self.assertEqual(aws.call_args_list[-1].args, ("ssm", "describe-sessions", "--state", "History",
                                                      "--filters", "key=SessionId,value=test-session"))
        with patch.object(commands, "aws", side_effect=[{}, {"Sessions": [{"SessionId": "test-session"}]},
                {"Sessions": []}]), patch.object(operator.time, "monotonic", side_effect=[0, 31]):
            with self.assertRaisesRegex(operator.Stop, "termination could not be confirmed"):
                commands.stop_session("test-session")

    def test_session_cleanup_still_terminates_if_plugin_exits_before_signal(self):
        commands = operator.Commands(self.environment)
        process = Mock()
        process.poll.return_value = None
        process.stdout.fileno.return_value = 3
        process.pid = 4567
        thread = Mock()
        thread.is_alive.return_value = False
        with patch.object(commands, "aws", side_effect=[{"Sessions": []},
                {"Sessions": [{"SessionId": "owned-session", "Target": "i-test"}]}]), \
                patch.object(commands, "stop_session") as stop, patch.object(operator.subprocess, "Popen", return_value=process), \
                patch.object(operator.select, "select", return_value=([process.stdout], [], [])), \
                patch.object(operator.os, "read", return_value=b"Starting session with SessionId: owned-session\n"), \
                patch.object(operator.os, "killpg", side_effect=ProcessLookupError), \
                patch.object(operator.threading, "Thread", return_value=thread):
            with commands.session("i-test", {"host": ["api.example.test"]}):
                pass
        stop.assert_called_once_with("owned-session")
        process.stdout.close.assert_called_once()

    def test_connect_initializes_backends_before_opening_tunnel(self):
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        order = []
        with patch.object(operator, "Commands", return_value=self.c), patch.object(operator.Setup, "source"), \
                patch.object(operator.Setup, "preflight"), patch.object(operator.Setup, "initialize",
                side_effect=lambda: order.append("initialize")), patch.object(operator.Setup, "connect",
                side_effect=lambda _: order.append("connect")), patch.object(operator.os, "umask"):
            self.assertEqual(operator.main([str(self.descriptor), "connect", "--operator-session"]), 0)
        self.assertEqual(order, ["initialize", "connect"])

    def test_oidc_callback_and_offline_discovery(self):
        identity = {"alias": "institution", "display_name": "Example University", "issuer": "https://idp.example.test",
                    "authorization_url": "https://idp.example.test/authorize", "token_url": "https://idp.example.test/token",
                    "jwks_url": "https://idp.example.test/jwks", "user_info_url": "https://idp.example.test/userinfo",
                    "client_id": "example-client", "scopes": ["openid", "email"], "identity_claim": "preferred_username",
                    "administrators": ["alice"]}
        self.data["site"]["identity_provider"] = identity
        mapping = {"issuer": "issuer", "authorization_endpoint": "authorization_url", "token_endpoint": "token_url",
                   "jwks_uri": "jwks_url", "userinfo_endpoint": "user_info_url"}
        discovery = self.root / "discovery.json"
        metadata = {key: identity[field] for key, field in mapping.items()}
        discovery.write_bytes(operator.encode(metadata))
        self.data["oidc_discovery"] = {"path": discovery.name, "sha256": operator.sha(discovery.read_bytes())}
        self.configure()
        result = self.environment.oidc_registration()
        self.assertEqual(result["redirect_uri"], f"https://{HOST}/auth/realms/trove-researchers/broker/institution/endpoint")
        self.assertEqual(result["scopes"], ["openid", "email"])
        self.assertTrue(result["discovery_verified"])
        metadata["issuer"] = "https://different.example.test"
        discovery.write_bytes(operator.encode(metadata))
        self.data["oidc_discovery"]["sha256"] = operator.sha(discovery.read_bytes())
        with self.assertRaisesRegex(operator.Stop, "OIDC discovery evidence does not match"):
            self.configure()

    def test_provider_urls_and_unsupported_directory_attribute(self):
        self.data["site"]["directory"] = {"url": "ldaps://user:pass@directory.example.test", "bind_dn": "cn=service",
                                          "search_base": "dc=example,dc=test"}
        with self.assertRaisesRegex(operator.Stop, "omit credentials"):
            self.configure()
        self.data["site"]["directory"]["url"] = "ldap://directory.example.test"
        self.data["site"]["directory"]["mail_attribute"] = "mail"
        with self.assertRaisesRegex(operator.Stop, "unexpected configuration"):
            self.configure()
        del self.data["site"]["directory"]["mail_attribute"]
        self.configure()

    def test_interactive_run_approves_each_mutation_and_can_resume(self):
        calls = []
        def invoke(environment, action, stage, *args):
            calls.append((action, stage))
            if action == "plan":
                record = args[1]
                record.mkdir()
                (record / "approval.json").write_bytes(b"review")
            else:
                self.assertEqual(args[-1], operator.sha(b"review"))
        def approve(message, digest):
            calls.append(("approve", digest))
        with patch.object(operator.sys.stdin, "isatty", return_value=True), \
                patch.object(operator, "invoke_stage", side_effect=invoke), patch.object(operator, "approve_interactively", side_effect=approve):
            operator.interactive_run(self.environment, "argocd")
            # Without activation evidence the site stays internal, so the later stages wait.
            self.assertEqual([call for call in calls if call[0] == "plan"][-1], ("plan", "cluster"))
            calls.clear()
            self.environment.activation_record = {}
            operator.interactive_run(self.environment, "argocd")
        expected = ["argocd", "cluster-closed", "candidate-staging", "certificate-registration", "certificate-issuance",
                    "certificate-first-use", "certificate-ready", "cluster", "github"]
        self.assertEqual(calls, [item for name in expected for item in
                                 (("plan", name), ("approve", operator.sha(b"review")), ("apply", name))]
                         + [("plan", "deployment")])
        calls.clear()
        with patch.object(operator.sys.stdin, "isatty", return_value=True), \
                patch.object(operator, "invoke_stage", side_effect=invoke), patch.object(operator, "approve_interactively",
                side_effect=operator.Stop("declined")):
            with self.assertRaisesRegex(operator.Stop, "declined"):
                operator.interactive_run(self.environment, "cluster")
        self.assertEqual(calls, [("plan", "cluster")])

    def test_private_run_connects_before_refresh_and_credentials(self):
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        connected = False
        stages = []

        @contextlib.contextmanager
        def tunnel(_):
            nonlocal connected
            connected = True
            try:
                yield
            finally:
                connected = False

        def invoke(environment, action, stage, *args):
            self.assertEqual(connected, stage != "infrastructure")
            if action == "plan":
                stages.append(stage)
                record = args[1]
                record.mkdir()
                (record / "approval.json").write_bytes(b"review")

        with patch.object(operator.sys.stdin, "isatty", return_value=True), \
                patch.object(operator, "run_tunnel", side_effect=tunnel), \
                patch.object(operator, "invoke_stage", side_effect=invoke), patch.object(operator, "approve_interactively"):
            operator.interactive_run(self.environment)
        self.assertEqual(stages[:4], ["infrastructure", "refresh", "credentials", "argocd"])
        self.assertFalse(connected)

    def test_interactive_pending_intent_is_used_only_for_the_original_stage(self):
        intent = "empty:" + "b" * 64
        calls = []
        def invoke(environment, action, stage, *args):
            calls.append((action, stage, args))
            if action == "plan":
                record = args[1]
                record.mkdir()
                (record / "approval.json").write_bytes(b"fresh review")
        with patch.object(operator.sys.stdin, "isatty", return_value=True), \
                patch.object(operator, "invoke_stage", side_effect=invoke), patch.object(operator, "approve_interactively"):
            operator.interactive_run(self.environment, "certificate-registration", intent)
        self.assertEqual([(action, stage) for action, stage, args in calls if "--resume-intent" in args],
                         [("plan", "certificate-registration"), ("apply", "certificate-registration")])
        self.assertTrue(all(args[args.index("--resume-intent") + 1] == intent for action, stage, args in calls[:2]))

    def test_guard_blocks_direct_keychain_framework_lookup(self):
        with self.assertRaisesRegex(AssertionError, "Unexpected real Keychain"):
            ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")

    def test_complete_history_adapter_refuses_unlabeled_external_version(self):
        import sync_aws_external_credentials as sync
        self.c.histories["inference-provider-key"] = {"unlabeled": []}
        def check(store, *_args, **_kwargs):
            return store.describe("inference-provider-key")
        with patch.object(sync.Store, "__init__", return_value=None), \
                patch.object(sync.Store, "aws", side_effect=self.c.aws), patch.object(sync, "synchronize", side_effect=check):
            with self.assertRaisesRegex(operator.Stop, "credential history requires explicit recovery"):
                operator.Commands(self.environment).external_credentials(apply=False)

    def test_keyring_reservation_happens_after_other_credentials_and_recovers_before_write(self):
        self.setup.plan("credentials", self.record)
        original = operator.write_aws_secrets.generate
        keyring = operator.write_aws_secrets.KEYRING
        def fail_before_generation(name):
            if name == keyring:
                raise operator.Stop("interrupted before generation")
            return original(name)
        with patch.object(operator.write_aws_secrets, "generate", side_effect=fail_before_generation):
            with self.assertRaisesRegex(operator.Stop, "interrupted before generation"):
                self.setup.apply("credentials", self.record, self.approval())
        marker, writing, confirmed = self.setup.custody_paths(keyring)
        self.assertTrue(marker.exists())
        self.assertFalse(writing.exists())
        self.assertFalse(confirmed.exists())
        self.assertFalse(self.setup.custody_paths(operator.write_aws_secrets.INFERENCE_KEYRING)[0].exists())
        rerun = self.root / "resume"
        rerun.mkdir()
        self.setup.plan("credentials", rerun)
        self.setup.apply("credentials", rerun, operator.sha((rerun / "approval.json").read_bytes()))
        self.assertTrue(confirmed.exists())

    def test_uncertain_keyring_write_stops_only_its_own_custody(self):
        self.setup.plan("credentials", self.record)
        keyring = operator.write_aws_secrets.KEYRING
        original = self.c.aws
        def fail_put(*args, **kwargs):
            if "put-secret-value" in args and any(f":secret:{keyring}-" in arg for arg in args):
                raise operator.Stop("simulated lost first-write response")
            return original(*args, **kwargs)
        with patch.object(self.c, "aws", side_effect=fail_put):
            with self.assertRaisesRegex(operator.Stop, "lost first-write"):
                self.setup.apply("credentials", self.record, self.approval())
        self.assertTrue(self.setup.custody_paths(keyring)[1].exists())
        self.assertFalse(self.setup.custody_paths(operator.write_aws_secrets.INFERENCE_KEYRING)[0].exists())
        retry = self.root / "retry"
        retry.mkdir()
        with self.assertRaisesRegex(operator.Stop, "previously written keyring is missing"):
            self.setup.plan("credentials", retry)

    def test_interruption_before_keyrings_reserves_neither(self):
        self.setup.plan("credentials", self.record)
        original = self.c.aws
        def fail_put(*args, **kwargs):
            if "put-secret-value" in args:
                raise operator.Stop("database initialization interrupted")
            return original(*args, **kwargs)
        with patch.object(self.c, "aws", side_effect=fail_put):
            with self.assertRaisesRegex(operator.Stop, "database initialization interrupted"):
                self.setup.apply("credentials", self.record, self.approval())
        self.assertTrue(all(not self.setup.custody_paths(name)[0].exists() for name in operator.write_aws_secrets.KEYRINGS))

    def test_a_reset_of_an_initialized_environment_activates_reconciled_data(self):
        self.ready_activation()
        path = self.root / "activation.json"
        activation = json.loads(path.read_bytes())
        activation["data_authority"]["mode"] = "retained-restored"
        self.data["activation_evidence"] = evidence_file(self.root, "activation.json", activation)
        self.descriptor.write_bytes(operator.encode(self.data))
        self.assertEqual(self.data["credential_mode"], "initialize")
        self.assertIsNotNone(operator.Environment(self.descriptor).activation_record)

    def test_documented_descriptor_is_valid(self):
        guide = (Path(__file__).resolve().parents[2] / "AWS.md").read_text()
        section = guide.split("\n## Operator Environment Setup\n", 1)[1]
        documented = json.loads(section.split("```json\n", 1)[1].split("```", 1)[0])

        def fill(value, reviewed):
            """Replaces only the uppercase placeholders with the values of this test's descriptor."""
            if isinstance(value, dict):
                return {key: fill(item, reviewed.get(key, {})) for key, item in value.items()}
            return reviewed if isinstance(value, str) and re.fullmatch(r"[A-Z][A-Z0-9_/]+", value) else value

        # The custody record binds the host name.
        self.data = fill(documented, self.data) | {name: self.data[name] for name in ("dns_zone", "hostname")}
        self.configure()
        self.assertEqual(self.environment.data["recovery_policy"], documented["recovery_policy"])
        del self.data["site"]["archive_generation"]
        with self.assertRaisesRegex(operator.Stop, "requires a named archive generation"):
            self.configure()

    def run_documented(self, *blocks, before="", after=""):
        """Run commands of the guide in bash. Each wrapper prints its arguments and the backend and environment that it receives."""
        account = self.root / "checkout/aws/account"
        account.mkdir(parents=True, exist_ok=True)
        for wrapper in ("tofu", "kubectl", "aws"):
            path = account / f"{wrapper}-operator.sh"
            path.write_text("#!/usr/bin/env bash\n[[ \"$*\" != *metadata.uid* ]] || { [[ \"$*\" == *kube-system* ]] && "
                            f"printf %s {CLUSTER_UID} || printf %s {SERVING_UID}; exit; }}\n"
                            f"echo \"{wrapper} [$*] $TROVE_ENVIRONMENT $TF_WORKSPACE $TF_DATA_DIR $KUBECONFIG\"\n")
            path.chmod(0o755)
        environment = {key: value for key, value in os.environ.items() if not key.startswith(("TF_", "TROVE_")) and key != "KUBECONFIG"}
        # The other tests of this class start no process.
        with patch.object(subprocess, "Popen", POPEN):
            return RUN(["bash", "-euo", "pipefail", "-c", "\n".join((before, *blocks, after))], cwd=account, text=True,
                       capture_output=True, check=True, env=environment | {"SITE": str(self.descriptor)}).stdout

    def documented_block(self, heading, start):
        section = (Path(__file__).resolve().parents[2] / "AWS.md").read_text().split(f"\n{heading}\n", 1)[1].split(f"\n{heading.split()[0]} ", 1)[0]
        return next(block for block in map(textwrap.dedent, re.findall(r"(?ms)^ *```bash\n(.*?)^ *```", section)) if block.startswith(start))

    def test_documented_operator_shell_selects_the_backends_that_setup_initializes(self):
        shell = self.documented_block("### Operator Shell", "export TROVE_ENVIRONMENT")
        initialize = self.documented_block("### Operator Shell", "mkdir -p")
        for name in ("dev", "staging", "production"):
            self.descriptor.write_bytes(operator.encode(self.data | {"environment": name}))
            work = self.root.resolve() / f"trove-{name}-operator"
            infrastructure, cluster, kubeconfig = work / "data-aws", work / "data-aws-cluster", work / "kubeconfig.json"
            answers = self.run_documented(shell, initialize, before="RECORDS=/records", after=(
                "recover verify; echo $(output -raw backup_bucket); cluster plan -out=p; kubectl get nodes; aws sts get-caller-identity")).splitlines()
            backend = (f"-backend-config=bucket=trove-{name}-tofu-state-{ACCOUNT} -backend-config=key=ROOT/terraform.tfstate "
                       f"-backend-config=region={REGION} -backend-config=encrypt=true -backend-config=use_lockfile=true")
            with self.subTest(environment=name):
                self.assertEqual(answers, [
                    f"tofu [../../terraform/aws init -lockfile=readonly {backend.replace('ROOT', 'aws')}] {name} default {infrastructure} {kubeconfig}",
                    f"tofu [../../terraform/aws-cluster init -lockfile=readonly {backend.replace('ROOT', 'aws-cluster')}] {name} default {cluster} {kubeconfig}",
                    f"kubectl [{kubeconfig} python3 ../../tools/recover_aws_environment.py --environment {name} --records /records verify] "
                    f"{name} default {infrastructure} {kubeconfig}",
                    f"tofu [../../terraform/aws output -raw backup_bucket] {name} default {infrastructure} {kubeconfig}",
                    f"tofu [../../terraform/aws-cluster --infrastructure-data-dir {infrastructure} plan -out=p] {name} default {cluster} {kubeconfig}",
                    f"kubectl [{kubeconfig} kubectl get nodes] {name} default {infrastructure} {kubeconfig}",
                    f"aws [aws sts get-caller-identity] {name} default {infrastructure} {kubeconfig}"])
                self.assertEqual(backend.replace("ROOT", "aws").split("=key=")[1].split()[0], operator.STATE_KEYS["aws"])

    def test_documented_activation_record_of_a_rebuild_is_valid(self):
        self.ready_activation()
        path, records = self.root / "activation.json", self.root / "records"
        reviewed = json.loads(path.read_bytes())
        records.mkdir()
        proof = evidence_file(records, "data-authority.json", {"mode": "retained-restored"})
        reviewed["data_authority"] = {"mode": "retained-restored", "proof": proof | {"path": str(records / "data-authority.json")}}
        self.run_documented(self.documented_block("### Operator Shell", "export TROVE_ENVIRONMENT"),
                            self.documented_block("#### Rebuild Steps", "jq --arg cluster_uid"),
                            before=f"RECORDS='{records}' WORK='{self.root}'")
        self.assertEqual(json.loads(path.read_bytes()), reviewed)
        self.data["activation_evidence"] = {"path": path.name, "sha256": operator.sha(path.read_bytes())}
        self.descriptor.write_bytes(operator.encode(self.data))
        self.assertEqual(operator.Environment(self.descriptor).activation_record, reviewed)

    def test_documented_rebuild_files_and_retained_authorization(self):
        records = self.root / "applied"
        records.mkdir()
        (records / "site.tfvars.json").write_bytes(operator.encode({"archive_generation": "former", "kept": 1}))
        ended = self.root / "ended.json"
        ended.write_bytes(operator.encode({"registration": {"ActiveGeneration": "former"}}))
        self.run_documented(
            self.documented_block("### Operator Shell", "export TROVE_ENVIRONMENT"),
            self.documented_block("#### Rebuild Preparation", "jq --arg generation").replace("infra plan", ": infra plan"),
            self.documented_block("#### Rebuild Steps", "jq -n --arg environment"),
            before=(f"WORK='{self.root}' AWS_RECORD='{records}' CLUSTER_RECORD='{records}' CANDIDATE='{self.environment.candidate_path}' "
                    f"SOURCE_GENERATION=served AWS_VARS='{self.root}/aws.json' CLUSTER_VARS='{self.root}/cluster.json' RECORD='{ended}' "
                    f"CERTIFICATE_ARN={CERT_ARN} CERTIFICATE_VERSION={CERT_VERSION} CERTIFICATE_FINGERPRINT={CERT_FINGERPRINT}"))
        self.assertEqual(json.loads((self.root / "aws.json").read_bytes()), {"archive_generation": "served", "kept": 1})
        self.assertEqual(json.loads((self.root / "cluster.json").read_bytes()), {
            "archive_generation": "served", "kept": 1, "certificate_serving_ready": True, "public_access": False,
            "certificate_candidate": self.environment.certificate_candidate()})
        authorization = json.loads((self.root / "retained-authorization.json").read_bytes())
        outputs = {name: authorization.pop(name) for name in ("generation", "publisher_role_id")}
        self.assertIn("output -raw certificate_publisher_generation", outputs["generation"])
        self.assertIn("output -raw certificate_publisher_role_id", outputs["publisher_role_id"])
        self.assertEqual(authorization, {
            "environment": "dev", "account": ACCOUNT, "region": REGION, "hostname": HOST, "arn": CERT_ARN, "cluster_uid": CLUSTER_UID,
            "version": CERT_VERSION, "fingerprint": CERT_FINGERPRINT, "authorization": "register-retained-unregistered-certificate",
            "ended_registration": json.loads(ended.read_bytes())})

    def test_archive_generation_descriptor_pins_both_roots(self):
        generation = "12345678-1234-4234-8234-123456789abc"
        # A first setup with fresh custody names its generation.
        self.assertEqual(self.data["credential_mode"], "initialize")
        self.assertEqual(self.environment.variables("aws")["archive_generation"], self.data["site"]["archive_generation"])
        del self.data["site"]["archive_generation"]
        self.descriptor.write_bytes(operator.encode(self.data))
        with self.assertRaisesRegex(operator.Stop, "requires a named archive generation"):
            operator.Environment(self.descriptor)
        self.data["site"]["archive_generation"] = generation
        self.data["credential_mode"] = "adopt"
        retained = {name: str(index + 1) * 32 for index, name in enumerate(operator.write_aws_secrets.KEYRINGS)}
        self.data["custody_evidence"] = custody_evidence(self.root, "adopt", retained)
        self.data["certificate"].update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.data["certificate"].pop("first_use_job", None)
        self.descriptor.write_bytes(operator.encode(self.data))
        environment = operator.Environment(self.descriptor)
        self.assertEqual(environment.variables("aws")["archive_generation"], generation)
        for stage in ("argocd", "cluster-closed", "certificate-issuance", "cluster"):
            self.assertEqual(environment.variables("aws-cluster", stage)["archive_generation"], generation)
        for mode, named in (("fresh-empty", generation), ("retained-restored", "22345678-1234-4234-8234-123456789abc"),
                            ("retained-restored", generation)):
            self.data["activation_evidence"] = evidence_file(self.root, "activation.json", {
                "schema_version": 1, "account": ACCOUNT, "environment": "dev", "region": REGION, "hostname": HOST,
                "authorization": "activate-consumers", "archive_generation": named,
                "candidate_sha256": self.data["candidate_sha256"],
                "custody_evidence_sha256": self.data["custody_evidence"]["sha256"],
                "certificate": {"arn": CERT_ARN, "generation": self.data["certificate"]["generation"],
                                "version": CERT_VERSION, "leaf_sha256": CERT_FINGERPRINT,
                                "cluster_uid": CLUSTER_UID, "serving_secret_uid": SERVING_UID},
                "data_authority": {"mode": mode, "proof": evidence_file(self.root, "data-proof.json")}})
            self.descriptor.write_bytes(operator.encode(self.data))
            if named != generation:
                with self.assertRaisesRegex(operator.Stop, "Activation record differs"):
                    operator.Environment(self.descriptor)
                continue
            if mode == "retained-restored":
                self.assertEqual(operator.Environment(self.descriptor).activation_record["data_authority"]["mode"], mode)
                continue
            with self.assertRaisesRegex(operator.Stop, "Activation data authority differs from custody mode"):
                operator.Environment(self.descriptor)
        del self.data["activation_evidence"]
        for bad in ("../other", generation.upper(), ""):
            self.data["site"]["archive_generation"] = bad
            self.descriptor.write_bytes(operator.encode(self.data))
            with self.assertRaises(operator.Stop):
                operator.Environment(self.descriptor)
        self.data["site"]["archive_generation"] = generation
        self.data["recovery_policy"] = {"mode": "disposable", "window_days": None}
        self.descriptor.write_bytes(operator.encode(self.data))
        with self.assertRaises(operator.Stop):
            operator.Environment(self.descriptor)

    def test_the_descriptor_after_a_replaced_database_is_disposable(self):
        """AWS.md, Replaced Database During a Reset or Restore, turns a bounded dev descriptor with initial custody into this one."""
        self.assertEqual((self.data["environment"], self.data["credential_mode"], self.data["recovery_policy"]["mode"]),
                         ("dev", "initialize", "bounded"))
        self.data["site"]["recovery_bootstrap"] = {"clusters": ["trove-db"]}
        self.descriptor.write_bytes(operator.encode(self.data))
        operator.Environment(self.descriptor)
        changed = copy.deepcopy(self.data)
        for name in ("archive_generation", "recovery_bootstrap"):
            del changed["site"][name]
        changed.pop("activation_evidence", None)
        # Keeping the bounded policy, as an ordinary rebuild does, leaves a descriptor that no stage accepts.
        self.descriptor.write_bytes(operator.encode(changed))
        with self.assertRaisesRegex(operator.Stop, "requires a named archive generation"):
            operator.Environment(self.descriptor)
        changed["recovery_policy"] = {"mode": "disposable", "window_days": None}
        self.descriptor.write_bytes(operator.encode(changed))
        environment = operator.Environment(self.descriptor)
        self.assertEqual(environment.variables("aws")["recovery_policy"], {"mode": "disposable", "window_days": None})
        self.assertIsNone(environment.variables("aws").get("archive_generation"))
        for stage in ("argocd", "cluster-closed", "certificate-issuance", "cluster"):
            self.assertIsNone(environment.variables("aws-cluster", stage).get("archive_generation"))
            self.assertNotIn("recovery_bootstrap", environment.variables("aws-cluster", stage))

    def test_recovery_bootstrap_names_restored_databases_and_another_generation(self):
        site, source = self.data["site"], "12345678-1234-4234-8234-123456789abc"
        for bootstrap in ({"clusters": ["trove-db"]}, {"clusters": ["trove-db", "keycloak-db"], "source_archive_generation": source}):
            site["recovery_bootstrap"] = bootstrap
            self.descriptor.write_bytes(operator.encode(self.data))
            environment = operator.Environment(self.descriptor)
            self.assertEqual(environment.variables("aws-cluster", "cluster")["recovery_bootstrap"], bootstrap)
            self.assertNotIn("recovery_bootstrap", environment.variables("aws"))
        for bootstrap in ({}, {"clusters": []}, {"clusters": ["other-db"]}, {"clusters": ["trove-db", "trove-db"]},
                          {"clusters": ["trove-db"], "source_archive_generation": site["archive_generation"]},
                          {"clusters": ["trove-db"], "source_archive_generation": source.upper()},
                          {"clusters": ["trove-db"], "target": "x"}):
            site["recovery_bootstrap"] = bootstrap
            self.descriptor.write_bytes(operator.encode(self.data))
            with self.subTest(bootstrap=bootstrap), self.assertRaises(operator.Stop):
                operator.Environment(self.descriptor)

    def test_closed_issuance_and_activation_variables_are_distinct(self):
        self.assertEqual(self.environment.variables("aws")["certificate_secret_arn"], CERT_ARN)
        closed = self.environment.variables("aws-cluster", "cluster-closed")
        issued = self.environment.variables("aws-cluster", "certificate-issuance")
        active = self.environment.variables("aws-cluster", "cluster")
        self.assertEqual((closed["certificate_generation"], closed["certificate_candidate"],
                          closed["certificate_serving_ready"]), (None, None, False))
        self.assertEqual(issued["certificate_generation"], self.environment.certificate["generation"])
        self.assertEqual(issued["certificate_candidate"], self.environment.certificate_candidate())
        self.assertFalse(issued["certificate_serving_ready"])
        self.assertEqual(active["certificate_candidate"], issued["certificate_candidate"])
        self.assertTrue(active["certificate_serving_ready"])
        # Only activation evidence opens public access.
        self.assertFalse(active["public_access"])
        self.ready_activation()
        for stage in operator.CLUSTER_STAGES:
            self.assertEqual(self.environment.variables("aws-cluster", stage)["public_access"], stage == "cluster")
            self.assertEqual(self.setup.opens(stage), stage == "cluster")

    def test_keycloak_starts_only_after_the_databases_were_verified(self):
        self.gate.stop()
        kubeconfig = self.setup.kubeconfig(self.c.values)
        reviewed = AssertionError("the databases are known")

        def cluster_stage(gate="closed"):
            """The message that stops the stage, or None when it goes on to the live root."""
            with patch.object(operator.Setup, "runtime_check", return_value={"consumer_gate": gate}), \
                    patch.object(self.setup, "outputs", return_value=self.c.values), \
                    patch.object(self.setup, "kubeconfig", return_value=kubeconfig), \
                    patch.object(self.setup, "live_root", side_effect=reviewed):
                try:
                    self.setup.prerequisites("cluster")
                except operator.Stop as error:
                    return str(error)
                except AssertionError as error:
                    self.assertIs(error, reviewed)

        self.assertIn("recover_aws_environment.py verify", cluster_stage())
        self.assertIsNone(cluster_stage("internal"))
        generation = self.data["site"].get("archive_generation")
        authority = {"account": ACCOUNT, "environment": "dev", "region": REGION, "hostname": HOST,
                     "archive_generation": generation, "mode": "fresh-empty"}
        reset = {"kind": "new-generation", "account": ACCOUNT, "environment": "dev", "region": REGION,
                 "archive_generation": generation, "deleted": {"revision": REVISION}}
        for record, valid in ((authority, True), (authority | {"mode": "retained-restored"}, True), (reset, True),
                              (authority | {"mode": None}, False), (authority | {"hostname": "other.example.test"}, False),
                              (authority | {"archive_generation": "another"}, False), (reset | {"deleted": None}, False),
                              (reset | {"account": "999999999999"}, False)):
            with self.subTest(record=record):
                self.data["database_evidence"] = evidence_file(self.root, "databases.json", record)
                self.descriptor.write_bytes(operator.encode(self.data))
                self.environment = self.setup.e = operator.Environment(self.descriptor)
                if valid:
                    self.assertIsNone(cluster_stage())
                else:
                    self.assertIn("another site or archive generation", cluster_stage())
        # A restored database is not new.
        del self.environment.evidence_files["databases"]
        with patch.dict(self.environment.data["site"], recovery_bootstrap={"clusters": ["trove-db", "keycloak-db"]}):
            self.assertIsNone(cluster_stage())

    def test_the_cluster_stage_passes_through_the_internal_gate(self):
        self.gate.stop()
        hook = self.root / "observer.py"
        hook.touch()
        kubeconfig = self.setup.kubeconfig(self.c.values)

        def accepted(phase):
            gates = []
            for gate in ("closed", "internal", "ready"):
                answer = {"schema_version": 2, "account": ACCOUNT, "environment": "dev", "region": REGION, "hostname": HOST,
                          "stage": "cluster", "phase": phase, "candidate_sha256": self.data["candidate_sha256"], "evidence": {
                              "states": self.setup.state_objects(), "certificate": self.setup.certificate_state(),
                              "runtime_lifecycle": self.data["runtime_lifecycle"], "cluster_uid": CLUSTER_UID, "root_uid": "root-uid",
                              "consumer_gate": gate, "custody_evidence_sha256": self.data["custody_evidence"]["sha256"]}}
                if self.environment.data["recovery_policy"]["mode"] == "bounded":
                    answer["evidence"]["barman_sha256"] = "a" * 64
                if self.environment.activation_record is not None:
                    answer["evidence"]["activation_evidence_sha256"] = self.data["activation_evidence"]["sha256"]
                run = self.c.run
                with patch.object(operator, "RUNTIME_CHECK", hook), patch.object(self.setup, "live_root", return_value={"metadata": {"uid": "root-uid"}}), \
                        patch.object(self.c, "run", side_effect=lambda *args, **kwargs: operator.encode(answer) if str(hook) in args and
                                     "--phase" in args else run(*args, **kwargs)):
                    try:
                        self.setup.runtime_check("cluster", kubeconfig, phase=phase)
                        gates.append(gate)
                    except operator.Stop as error:
                        self.assertIn("consumer gate", str(error))
            return gates

        self.assertEqual((accepted("prepare"), accepted("verify")), (["closed", "internal"], ["internal"]))
        self.ready_activation()
        self.assertEqual((accepted("prepare"), accepted("verify")), (["internal", "ready"], ["ready"]))
        with patch.dict(self.environment.data, recovery_policy={"mode": "disposable", "window_days": None}):
            self.assertEqual((accepted("prepare"), accepted("verify")), (["closed", "internal", "ready"], ["ready"]))

    def test_publisher_generation_and_live_identity_must_match_applied_outputs(self):
        self.assertEqual(self.environment.variables("aws", "infrastructure")["certificate_publisher_generation"],
                         self.environment.certificate["generation"])
        for key, stale in (("generation", "previous"), ("role_id", "AROA" + "2" * 17),
                           ("role_arn", ROLE_ARN + "-other")):
            for value in (None, stale):
                with self.subTest(key=key, value=value), patch.dict(self.c.values, {"certificate_publisher_" + key: value}):
                    with self.assertRaisesRegex(operator.Stop, "publisher"):
                        self.setup.prerequisites("certificate-registration")
        self.assertFalse(any(call[0] == "kubectl" for call in self.c.calls))

    def test_registered_verification_uses_pinned_role_only_for_the_registered_target(self):
        self.data["certificate"].pop("first_use_job")
        self.data["certificate"].update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.configure()
        self.verify_certificate_patch.stop()
        self.c.certificate_version = CERT_VERSION
        with patch.object(self.setup, "checked_tool", return_value=self.root / "verify_aws_certificate.py"):
            with self.assertRaisesRegex(operator.Stop, "current infrastructure publisher"):
                self.setup.verify_certificate(self.root / "unbound")
            kubeconfig = self.setup.kubeconfig(self.c.values)
            with patch.object(self.c, "run", side_effect=[
                    f"Stored certificate, version {CERT_VERSION}, leaf SHA-256 {CERT_FINGERPRINT}".encode(),
                    f"Matching stored and serving certificates, version {CERT_VERSION}, leaf SHA-256 {CERT_FINGERPRINT}".encode()
            ]) as run:
                self.setup.verify_certificate()
                self.setup.verify_certificate(kubeconfig)
            stored, registered = [call.args for call in run.call_args_list]
            self.assertIn("--stored-only", stored)
            self.assertNotIn("--publisher-role-id", stored)
            self.assertEqual(registered[registered.index("--publisher-role-id") + 1], ROLE_ID)

    def renewed(self, version="f" * 32, leaf="d" * 64):
        """The state after a renewal: another current version, which the verifier confirms as the serving one."""
        self.ready_activation()
        self.certificate_registration_fixture("ready", version)
        self.c.certificate_history = {CERT_VERSION: ["AWSPREVIOUS"]} if version != CERT_VERSION else {}
        run = self.c.run

        def verifier(*args, **options):
            if args[0] == sys.executable and Path(args[2]).name == "verify_aws_certificate.py":
                self.c.calls.append(args)
                self.assertEqual(options["env"]["KUBECONFIG"], str(self.environment.work / "kubeconfig.json"))
                return f"Matching stored and serving certificates, version {args[args.index('--version') + 1]}, leaf SHA-256 {leaf}\n".encode()
            return run(*args, **options)
        self.enterContext(patch.object(self.c, "run", side_effect=verifier))
        self.enterContext(patch.object(self.setup, "checked_tool", side_effect=lambda name: operator.TOOLS / name))
        return version, leaf

    def record_renewal(self, approval=None):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.setup.record_renewal(approval)
        return output.getvalue()

    def files(self):
        return {path.name: path.read_bytes() for path in self.root.glob("*.json")}

    def test_a_renewal_is_recorded_after_its_review_and_changes_only_the_certificate(self):
        version, leaf = self.renewed()
        before, data, record = self.files(), copy.deepcopy(self.data), json.loads((self.root / "activation.json").read_bytes())
        review = self.record_renewal()
        for change in (f"certificate.current_version: {CERT_VERSION} -> {version}", f"certificate.leaf_sha256: {CERT_FINGERPRINT} -> {leaf}",
                       f"activation_evidence.path: activation.json -> activation-{version}.json"):
            self.assertIn(change, review)
        self.assertIn("The descriptor and the activation evidence are unchanged.", review)
        self.assertEqual(self.files(), before)
        self.record_renewal(re.search("--approve ([0-9a-f]{64})", review)[1])
        after = self.files()
        activation = after.pop(f"activation-{version}.json")
        descriptor = json.loads(after.pop(self.descriptor.name))
        del before[self.descriptor.name]
        self.assertEqual(after, before)
        self.assertEqual(json.loads(activation), record | {"certificate": record["certificate"] | {"version": version, "leaf_sha256": leaf}})
        self.assertEqual(descriptor, data | {
            "certificate": data["certificate"] | {"current_version": version, "leaf_sha256": leaf},
            "activation_evidence": {"path": f"activation-{version}.json", "sha256": operator.sha(activation)}})
        verifier = next(call for call in self.c.calls if str(call[2]).endswith("verify_aws_certificate.py"))
        self.assertEqual(verifier[verifier.index("--publisher-role-id") + 1], ROLE_ID)
        changing = {"put-secret-value", "update-secret-version-stage", "tag-resource", "apply", "patch", "create", "delete", "annotate", "replace"}
        self.assertFalse([call for call in self.c.calls if changing.intersection(map(str, call))])
        # The new descriptor passes the check that refused the renewed site, and a repetition changes nothing.
        self.environment = self.c.e = operator.Environment(self.descriptor)
        self.setup = operator.Setup(self.environment, self.c)
        self.enterContext(patch.object(self.setup, "checked_tool", side_effect=lambda name: operator.TOOLS / name))
        self.setup.certificate_registration(self.setup.kubeconfig(self.c.values), ready=True)
        self.assertIn("Nothing to record", self.record_renewal())

    def test_a_renewal_without_an_activation_record_changes_two_fields(self):
        version, leaf = self.renewed()
        del self.data["activation_evidence"]
        self.descriptor.write_bytes(operator.encode(self.data))
        self.setup.e = operator.Environment(self.descriptor)
        self.record_renewal(re.search("--approve ([0-9a-f]{64})", self.record_renewal())[1])
        self.assertEqual(json.loads(self.descriptor.read_bytes()), self.data | {
            "certificate": self.data["certificate"] | {"current_version": version, "leaf_sha256": leaf}})

    def test_a_renewal_that_does_not_match_the_site_is_refused(self):
        self.renewed()
        approval = re.search("--approve ([0-9a-f]{64})", self.record_renewal())[1]
        before = self.files()
        reset = self.environment.work / "reset-one"

        def refused(reason, **options):
            with self.assertRaisesRegex(operator.Stop, reason):
                self.setup.record_renewal(options.get("approval", approval))
            self.assertEqual(self.files(), before)
        refused("does not match this change", approval="0" * 64)
        with patch.dict(self.c.certificate_tags, ActiveGeneration="other"):
            refused("another generation")
        for tag in ("ClusterUID", "ServingSecretUID"):
            with self.subTest(tag=tag), patch.dict(self.c.certificate_tags, {tag: "9" * 8 + "-9999-9999-9999-" + "9" * 12}):
                refused("another cluster or serving Secret")
        # The verifier refuses a serving Secret, registration, chain or hostname that does not match.
        failure = operator.Stop("Refused: Serving Secret does not match the registered generation and version.")
        with patch.object(self.setup, "verified_leaf", side_effect=failure):
            refused("Serving Secret does not match")
        with patch.object(self.c, "certificate_version", None):
            refused("no current version")
        with patch.object(self.setup, "certificate_state", side_effect=[self.setup.certificate_state(), {}]):
            refused("changed during the verification")
        for history, reason in (
                ({}, "previous version of the store is missing"),
                ({CERT_VERSION: []}, "previous version of the store is missing"),
                ({"e" * 32: ["AWSPREVIOUS"], CERT_VERSION: []}, "directly follows the pinned version"),
                ({CERT_VERSION: ["AWSPREVIOUS"], "e" * 32: ["TROVECANDIDATE"]}, "outstanding publication"),
                ({CERT_VERSION: ["AWSPREVIOUS", "TROVECANDIDATE"]}, "outstanding publication")):
            with self.subTest(history=history), patch.object(self.c, "certificate_history", history):
                refused(reason)
        reset.mkdir()
        (reset / "procedure.json").write_text("{}")
        refused("reset-one")
        # An interrupted reset that a removal superseded stays as evidence outside the names of resets.
        reset.rename(reset.with_name("superseded-reset-one"))
        # A finished reset does not stop it either.
        (self.environment.work / "reset-two").mkdir()
        (self.environment.work / "reset-two" / "procedure.json").write_text('{"finished": "2026-01-01T00:00:00Z"}')
        self.setup.record_renewal(approval)
        self.assertNotEqual(self.files(), before)

    def test_an_unchanged_version_is_no_renewal(self):
        self.renewed(CERT_VERSION, CERT_FINGERPRINT)
        before = self.files()
        self.assertIn("Nothing to record", self.record_renewal())
        for tag in ("ClusterUID", "ServingSecretUID"):
            with self.subTest(tag=tag), patch.dict(self.c.certificate_tags, {tag: "9" * 8 + "-9999-9999-9999-" + "9" * 12}), \
                    self.assertRaisesRegex(operator.Stop, "another cluster or serving Secret"):
                self.record_renewal()
        with patch.object(self.setup, "verified_leaf", return_value="d" * 64), \
                self.assertRaisesRegex(operator.Stop, "another fingerprint"):
            self.record_renewal()
        self.assertEqual(self.files(), before)

    def test_an_existing_activation_record_is_never_replaced(self):
        version, _ = self.renewed()
        path = self.root / f"activation-{version}.json"
        approval = re.search("--approve ([0-9a-f]{64})", self.record_renewal())[1]
        path.write_bytes(b"{}")
        before = self.files()
        for given in (None, approval):
            with self.subTest(approval=given), self.assertRaisesRegex(operator.Stop, "exists with another content"):
                self.record_renewal(given)
        self.assertEqual(self.files(), before)
        path.unlink()
        # Another writer creates the record after the first look at it.
        create = operator.exclusive_file

        def raced(target, data):
            if target.name == path.name:
                path.write_bytes(b"{}")
            create(target, data)
        with patch.object(operator, "exclusive_file", side_effect=raced), \
                self.assertRaisesRegex(operator.Stop, "exists with another content"):
            self.record_renewal(approval)
        self.assertEqual(self.files(), before)
        path.unlink()
        # A command that ended between the two files is completed by its repetition. The scoped kubeconfig is still written.
        replace = operator.replace_file

        def interrupted(target, data):
            if target.name == self.descriptor.name:
                raise OSError("interrupted")
            replace(target, data)
        with patch.object(operator, "replace_file", side_effect=interrupted), self.assertRaisesRegex(OSError, "interrupted"):
            self.record_renewal(approval)
        record = path.read_bytes()
        # A link is no record, even to identical content.
        moved = path.with_name("moved.json")
        path.rename(moved)
        path.symlink_to(moved)
        with self.assertRaisesRegex(operator.Stop, "exists with another content"):
            self.record_renewal(approval)
        path.unlink()
        moved.rename(path)
        self.record_renewal(approval)
        self.assertEqual(path.read_bytes(), record)
        self.assertEqual(json.loads(self.descriptor.read_bytes())["activation_evidence"],
                         {"path": path.name, "sha256": operator.sha(record)})

    def deployed(self, revision="b" * 40, digest="sha256:" + "4" * 64, name="candidate-next.json"):
        """The state after a deployment: another candidate in the live root, which Argo CD has synchronized."""
        document = candidate()
        document.update(sourceRevision=revision, run="124", tag=f"sha-{revision}-124-1")
        for image in document["images"].values():
            image.update(digest=digest)
        path = self.root / name
        path.write_bytes(operator.encode(document))
        source = operator.set_aws_revision.patch(*operator.set_aws_revision.candidate_values(document))["spec"]["source"]
        self.c.root = root_document(revision, source["kustomize"]["commonAnnotations"])
        spec = self.c.root["spec"]["source"]
        self.c.root["status"] = {"sync": {"status": "Synced", "revision": revision, "comparedTo": {"source": copy.deepcopy(spec)}},
                                 "health": {"status": "Healthy"}, "operationState": {
                                     "phase": "Succeeded", "operation": {"sync": {"revision": revision, "source": copy.deepcopy(spec)}}}}
        run = self.c.run

        def git(*args, **options):
            if args[0] == "git":
                return {"rev-parse": CONFIG.encode(), "show": b"manifest"}.get(args[1], b"")
            return run(*args, **options)
        self.enterContext(patch.object(self.c, "run", side_effect=git))
        return path

    def record_deployment(self, path, approval=None):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.setup.record_deployment(path, approval)
        return output.getvalue()

    def reload(self):
        self.environment = self.c.e = operator.Environment(self.descriptor)
        self.setup = operator.Setup(self.environment, self.c)

    def test_a_cluster_change_and_a_renewal_follow_an_automatic_deployment(self):
        self.ready_activation()
        self.certificate_registration_fixture("ready", CERT_VERSION)
        initial = self.environment.certificate_candidate()
        path = self.deployed()
        with self.assertRaisesRegex(operator.Stop, "does not select the reviewed immutable candidate"):
            self.setup.candidate_matches(self.c.root)
        before, data, record = self.files(), copy.deepcopy(self.data), json.loads((self.root / "activation.json").read_bytes())
        review = self.record_deployment(path)
        self.assertEqual(self.files(), before)
        for change_line in (f"Revision of the candidate: {REVISION} -> {'b' * 40}", "candidate: candidate.json -> candidate-next.json",
                            f"candidate_sha256: {data['candidate_sha256']} -> {operator.sha(path.read_bytes())}",
                            "certificate.source: first-use -> retained, without first_use_job",
                            "The completed Job first-use-example runs the earlier candidate. Delete it before the next stage."):
            self.assertIn(change_line, review)
        self.record_deployment(path, re.search("--approve ([0-9a-f]{64})", review)[1])
        after = self.files()
        descriptor = json.loads(after.pop(self.descriptor.name))
        activation = after.pop(descriptor["activation_evidence"]["path"])
        del before[self.descriptor.name]
        self.assertEqual(after, before)
        self.assertEqual(json.loads(activation), record | {"candidate_sha256": operator.sha(path.read_bytes())})
        certificate = data["certificate"] | {"source": "retained"}
        del certificate["first_use_job"]
        self.assertEqual(descriptor, data | {
            "candidate": path.name, "candidate_sha256": operator.sha(path.read_bytes()), "certificate": certificate,
            "activation_evidence": {"path": f"activation-{operator.sha(activation)}.json", "sha256": operator.sha(activation)}})
        changing = {"put-secret-value", "update-secret-version-stage", "tag-resource", "apply", "patch", "create", "delete", "annotate", "replace"}
        self.assertFalse([call for call in self.c.calls if changing.intersection(map(str, call))])

        # The next cluster stage keeps the live root and moves the activation marker to its candidate.
        self.reload()
        self.assertIn("Nothing to record", self.record_deployment(path))
        live = self.c.root
        patched = root_document()
        patched["spec"]["source"]["kustomize"]["patches"] = [{"patch": "site"}]
        applied = copy.deepcopy(live)
        applied["spec"]["source"]["kustomize"]["patches"] = [{"patch": "site"}]
        variables = self.environment.variables("aws-cluster", stage="cluster")
        self.assertNotEqual(variables["certificate_candidate"], initial)
        inputs = {name: variables[name] for name in ("certificate_generation", "certificate_candidate", "certificate_serving_ready")}

        def marked(candidate_value):
            document = plan(initial_change(), root_change(["update"], live, applied, before_manifest=root_document(), after_manifest=patched), {
                "address": "terraform_data.certificate_activation[0]", "type": "terraform_data", "change": {
                    "actions": ["update"], "after_unknown": {}, "after": {"input": {
                        "candidate": candidate_value, "generation": inputs["certificate_generation"], "ready": True}}}})
            document["variables"] = {name: {"value": value} for name, value in inputs.items()}
            return document
        with self.assertRaisesRegex(operator.Stop, "activation marker differs"):
            operator.safe_plan(marked(initial), "cluster", revision=self.environment.revision, live_root=live, certificate_inputs=inputs)
        operator.safe_plan(marked(variables["certificate_candidate"]), "cluster", revision=self.environment.revision, live_root=live,
                           certificate_inputs=inputs)

        # The renewal keeps the recorded candidate.
        version = self.c.certificate_version = "e" * 32
        self.c.certificate_history = {CERT_VERSION: ["AWSPREVIOUS"]}
        with patch.object(self.setup, "verified_leaf", return_value="d" * 64):
            self.record_renewal(re.search("--approve ([0-9a-f]{64})", self.record_renewal())[1])
        self.reload()
        self.assertEqual(self.environment.revision, "b" * 40)
        self.assertEqual(self.environment.activation_record["candidate_sha256"], operator.sha(path.read_bytes()))
        self.assertEqual(self.environment.activation_record["certificate"]["version"], version)
        self.setup.candidate_matches(self.c.root)

    def test_only_the_recording_of_a_deployment_takes_a_candidate(self):
        descriptor, path = str(self.descriptor), str(self.root / "candidate.json")
        for arguments in (["record-deployment"], ["record-deployment", "cluster", "--candidate", path],
                          ["record-renewal", "--candidate", path], ["plan", "cluster", "--candidate", path]):
            with self.subTest(arguments=arguments), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as stopped:
                operator.main([descriptor, *arguments])
            self.assertEqual(stopped.exception.code, 2)
        with patch.object(operator, "Commands", return_value=self.c), patch.object(operator.Setup, "source"), \
                patch.object(operator.Setup, "initialize"), patch.object(operator.Setup, "record_deployment") as record:
            operator.main([descriptor, "record-deployment", "--candidate", path, "--approve", "a" * 64, "--operator-session"])
        record.assert_called_once_with(Path(path), "a" * 64)

    def test_a_deployment_that_does_not_run_is_not_recorded(self):
        self.ready_activation()
        self.certificate_registration_fixture("ready", CERT_VERSION)
        path = self.deployed()
        approval = re.search("--approve ([0-9a-f]{64})", self.record_deployment(path))[1]
        before = self.files()

        def refused(reason, candidate_path=path, approval=approval):
            with self.assertRaisesRegex(operator.Stop, reason):
                self.setup.record_deployment(candidate_path, approval)
            self.assertEqual(self.files(), before)
            self.assertFalse(list(self.root.glob(".environment.json.*")))
        refused("does not match this change", approval="0" * 64)
        source, sync = self.c.root["spec"]["source"], self.c.root["status"]["sync"]
        annotations = source["kustomize"]["commonAnnotations"]
        self.assertEqual(len(annotations), 6)
        for name in annotations:
            with self.subTest(name=name), patch.dict(annotations, {name: "sha256:" + "9" * 64}):
                refused("does not select the reviewed immutable candidate")
        with patch.dict(source, targetRevision=REVISION):
            refused("does not select the reviewed immutable candidate")
        for changed in ({"revision": REVISION}, {"revision": None}, {"status": "OutOfSync"}):
            with self.subTest(changed=changed), patch.dict(sync, changed):
                refused("has not synchronized")
        with patch.dict(sync):
            del sync["revision"]
            refused("has not synchronized")
        # Another candidate of the same commit whose digests Argo CD has not compared or synchronized yet: the status is the
        # earlier candidate's.
        # Both revisions stay; each of the four digests and the validator identity differs in turn.
        state = self.c.root["status"]
        identities = [name for name in annotations if name != "troveplatform.org/revision"]
        self.assertEqual(len(identities), 5)
        for name in identities:
            earlier = copy.deepcopy(source)
            earlier["kustomize"]["commonAnnotations"][name] = "sha256:" + "9" * 64
            self.assertEqual(earlier["targetRevision"], "b" * 40)
            for stale, where in (("compared", sync["comparedTo"]), ("operated", state["operationState"]["operation"]["sync"])):
                with self.subTest(stale=stale, name=name), patch.dict(where, source=earlier):
                    refused("has not synchronized")
        for field, changed in (("operationState", {"phase": "Running"}), ("operationState", {"phase": "Failed"}),
                               ("health", {"status": "Degraded"}), ("health", {"status": "Progressing"})):
            with self.subTest(field=field, changed=changed), patch.dict(state[field], changed):
                refused("has not synchronized")
        with patch.dict(self.c.root["spec"], syncPolicy={"automated": {"enabled": False}}):
            refused("has not synchronized")
        with patch.dict(self.c.root, operation={}):
            self.setup.record_deployment(path)
        with patch.dict(self.c.root, operation={"sync": {}}):
            refused("has not synchronized")
        with patch.object(self.c, "root", None):
            refused("does not select the reviewed immutable candidate")
        document = json.loads(path.read_bytes())
        for changed in ({"tag": "sha-other"}, {"validatorIdentity": "sha256:" + "9" * 64}):
            other = self.root / "other.json"
            other.write_bytes(operator.encode(document | changed))
            before = self.files()
            with self.subTest(changed=changed):
                refused("publication run identity|validator identity differs", other)
            other.unlink()
        before = self.files()
        reset = self.environment.work / "reset-one"
        reset.mkdir()
        (reset / "procedure.json").write_text("{}")
        refused("reset-one")
        reset.rename(reset.with_name("superseded-reset-one"))
        (self.environment.work / "reset-two").mkdir()
        (self.environment.work / "reset-two" / "procedure.json").write_text('{"finished": "2026-01-01T00:00:00Z"}')
        with patch.object(self.environment, "activation_record", None):
            refused("only after the activation")
        # An interruption between both files leaves the earlier descriptor valid.
        replace = operator.replace_file
        with patch.object(operator, "replace_file", side_effect=lambda target, content: replace(target, content)
                          if target != self.descriptor.resolve() else (_ for _ in ()).throw(KeyboardInterrupt())), \
                self.assertRaises(KeyboardInterrupt):
            self.setup.record_deployment(path, approval)
        operator.Environment(self.descriptor)
        self.setup.record_deployment(path, approval)
        self.assertEqual(operator.Environment(self.descriptor).revision, "b" * 40)

    def test_outputs_require_exact_certificate_store_arn(self):
        for arn in (None, CERT_ARN.removesuffix("ABC123") + "XYZ456"):
            with self.subTest(arn=arn):
                self.c.values["certificate_secret_arn"] = arn
                with self.assertRaisesRegex(operator.Stop, "certificate store ARN differs"):
                    self.setup.prerequisites("certificate-issuance")
                self.assertFalse(any(call[0] == "kubectl" for call in self.c.calls))

    def certificate_registration_fixture(self, bootstrap="empty", version=None):
        self.seed_initialized_credentials()
        self.c.root = root_document(annotations=operator.set_aws_revision.patch(
            REVISION, self.environment.digests, self.environment.validator)["spec"]["source"]["kustomize"]["commonAnnotations"])
        generation = self.environment.certificate["generation"]
        self.c.certificate_tags.update(ServingBootstrap=bootstrap, ActiveGeneration=generation,
                                       ClusterUID=CLUSTER_UID, ServingSecretUID=SERVING_UID,
                                       BootstrapIntent=f"registered:{generation}:{CLUSTER_UID}:{SERVING_UID}:{bootstrap}")
        self.c.certificate_version = version

    def test_issuance_requires_source_specific_registration_and_history(self):
        self.certificate_registration_fixture()
        self.setup.prerequisites("certificate-issuance")
        self.setup.prerequisites("certificate-first-use")
        self.certificate_registration_fixture("empty", CERT_VERSION)
        with self.assertRaisesRegex(operator.Stop, "empty registration and empty history"):
            self.setup.prerequisites("certificate-issuance")
        self.certificate_registration_fixture("ready", CERT_VERSION)
        with self.assertRaisesRegex(operator.Stop, "empty registration and empty history"):
            self.setup.prerequisites("certificate-issuance")
        certificate = self.data["certificate"]
        certificate.pop("first_use_job")
        certificate.update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.configure()
        self.certificate_registration_fixture("ready", CERT_VERSION)
        self.setup.prerequisites("certificate-issuance")
        with self.assertRaisesRegex(operator.Stop, "Retained issuance requires"):
            self.setup.prerequisites("certificate-first-use")
        self.certificate_registration_fixture("empty", CERT_VERSION)
        with self.assertRaisesRegex(operator.Stop, "confirmed ready registration"):
            self.setup.prerequisites("certificate-issuance")
        self.certificate_registration_fixture("ready", "d" * 32)
        with self.assertRaisesRegex(operator.Stop, "exact retained version"):
            self.setup.prerequisites("certificate-issuance")

    def test_candidate_staging_uses_approved_explicit_values_even_if_candidate_file_changes(self):
        published = candidate()
        for index, image in enumerate(published["images"].values()):
            image["digest"] = "sha256:" + str(index + 4) * 64
        path = self.environment.candidate_path
        path.write_bytes(operator.encode(published))
        self.data["candidate_sha256"] = operator.sha(path.read_bytes())
        self.configure()
        self.seed_initialized_credentials()
        self.c.root = root_document()
        self.setup.plan("candidate-staging", self.record)
        run = self.c.run
        calls = []
        def stage(*args, **kwargs):
            if str(operator.TOOLS / "set_aws_revision.py") in args:
                calls.append(args[3:])
                path.write_bytes(b"changed after final approval check")
                self.c.root["spec"]["source"]["kustomize"]["commonAnnotations"] = operator.set_aws_revision.patch(
                    self.environment.revision, self.environment.digests, self.environment.validator)["spec"]["source"]["kustomize"]["commonAnnotations"]
                return b""
            return run(*args, **kwargs)
        with patch.object(self.c, "run", side_effect=stage):
            self.setup.apply("candidate-staging", self.record, self.approval())
        expected = ["--revision", REVISION]
        for image in operator.set_aws_revision.DIGESTS:
            expected.extend((f"--{image}-digest", self.environment.digests[image]))
        expected.extend(("--fhir-validator-identity", VALIDATOR))
        self.assertEqual(calls, [tuple(expected)])

    def test_a_rejected_plan_names_the_reason_of_the_verifier_only(self):
        commands = operator.Commands.__new__(operator.Commands)
        commands.environment, commands.env = self.environment, {}
        failure = operator.CommandFailed("python", 1, b"password = hunter2\nAWS infrastructure plan rejected: Unexpected change.\n")
        with patch.object(commands, "run", side_effect=failure) as run, self.assertRaises(operator.Stop) as stopped:
            commands.verified_tofu("aws-cluster", "plan", self.root / "saved.tfplan", "plan", close_public_access=True)
        self.assertIn("--close-public-access", run.call_args.args)
        self.assertIn("rejected: Unexpected change.", str(stopped.exception))
        self.assertNotIn("hunter2", str(stopped.exception))

    def test_a_failed_opentofu_run_names_its_error_without_values(self):
        diagnostic = (b"\x1b[31m\xe2\x95\xb7\x1b[0m\n\xe2\x94\x82 Error: Error acquiring the state lock\n\xe2\x94\x82 \n"
                      b"\xe2\x94\x82 Error message: operation error S3: PutObject, PreconditionFailed\n\xe2\x94\x82 Lock Info:\n"
                      b"\xe2\x94\x82   ID:        0c6b1f6a-1111-2222-3333-444444444444\n\xe2\x94\x82   Who:       someone@host.local\n"
                      b"\xe2\x95\xb5\n\xe2\x94\x82 Error: Invalid value\n\xe2\x94\x82   on site.tf line 5, in locals:\n"
                      b"\xe2\x94\x82    5:   name = var.name\n\xe2\x94\x82     \xe2\x94\x82 var.name is \"hunter2\"\n"
                      b"\xe2\x94\x82 The password: hunter2 is refused.\nunrelated hunter2\n")
        framed = diagnostic.decode()
        # With -no-color the errors have no frame.
        plain = re.sub(r"(?m)^│ ?|^[╷╵]$|\x1b\[\d*m", "", framed).replace("unrelated hunter2\n", "")
        for text in (framed, plain):
            shown = "\n".join(operator.tofu_reasons(text))
            for expected in ("Error acquiring the state lock", "ID:        0c6b1f6a-1111-2222-3333-444444444444", "[redacted]",
                             "PreconditionFailed", "Error: Invalid value", "is refused", "never removed automatically"):
                self.assertIn(expected, shown)
            for hidden in ("hunter2", "someone", "line 5"):
                self.assertNotIn(hidden, shown)
        self.assertEqual(operator.tofu_reasons("Plan: 1 to change.\n"), [])
        # The name of a credential and its value can stand in different lines.
        split = "Error: Invalid environment\n\n  - name: DB_PASSWORD\n    value: hunter2\n"
        for text in (split, "╷\n" + re.sub("(?m)^", "│ ", split.rstrip()) + "\n╵\n"):
            shown = "\n".join(operator.tofu_reasons(text))
            self.assertIn("Error: Invalid environment", shown)
            self.assertNotIn("hunter2", shown)
        # A long report keeps the hint about the lock.
        reasons = operator.tofu_reasons(plain + "detail\n" * 40)
        self.assertEqual(len(reasons), 20)
        self.assertIn("never removed automatically", reasons[-1])

    def test_the_verifier_receives_the_site_values_before_the_last_cluster_applies(self):
        def change(before, after):
            return {"resource_changes": [{"address": "terraform_data.site_values", "change": {
                "actions": ["update"], "before": before and {"input": before}, "after": {"input": after}}}]}

        operator.private_directory(self.environment.work)
        commands = operator.Commands.__new__(operator.Commands)
        commands.environment, commands.env = self.environment, {}
        with patch.object(commands, "run") as run:
            self.environment.begin_cluster_apply(change(None, {"n": 0}))
            commands.verified_tofu("aws-cluster", "plan", self.root / "saved.tfplan", "plan")
            self.assertNotIn("--earlier-site-values", run.call_args.args)
            for before, after in ((0, 1), (1, 2), (2, 2), (0, 1), *((index, index) for index in range(3, 9))):
                self.environment.begin_cluster_apply(change({"n": before}, {"n": after}))
            path = self.environment.earlier_site_values
            self.assertEqual([item["n"] for item in json.loads(path.read_bytes())], [2, 0, 3, 4, 5, 6, 7, 8])
            self.assertEqual(path.stat().st_mode & 0o077, 0)
            self.assertEqual(operator.TOOLS / "verify_aws_runtime_plan.py", operator.RUNTIME_PLAN)
            commands.verified_tofu("aws", "plan", self.root / "saved.tfplan", "plan")
            self.assertNotIn("--earlier-site-values", run.call_args.args)
            commands.verified_tofu("aws-cluster", "plan", self.root / "saved.tfplan", "plan")
            self.assertEqual(run.call_args.args[run.call_args.args.index("--earlier-site-values") + 1], str(path))

    def test_public_access_outside_dev_is_approved_at_a_terminal(self):
        self.ready_activation()
        self.environment.name = "staging"
        arguments = [str(self.descriptor), "apply", "cluster", "--record", str(self.record), "--approve", "a" * 64]
        with patch.object(operator, "Environment", return_value=self.environment), patch.object(operator.os, "execve") as execute:
            with patch("sys.stdin", io.StringIO()), self.assertRaisesRegex(operator.Stop, "public access at a terminal"):
                operator.main(arguments)
            execute.assert_not_called()
            execute.side_effect = SystemExit
            with patch("sys.stdin") as terminal, self.assertRaises(SystemExit):
                terminal.isatty.return_value = True
                operator.main(arguments)

    def test_a_stage_that_did_not_settle_is_completed_by_another_plan(self):
        self.seed_initialized_credentials()
        self.c.root = root_document()
        run, patches = self.c.run, []

        def stage(*args, **kwargs):
            if str(operator.TOOLS / "set_aws_revision.py") in args:
                patches.append(args)
                self.c.root["spec"]["source"].update(targetRevision=REVISION)
                self.c.root["spec"]["source"]["kustomize"].update(operator.set_aws_revision.patch(
                    REVISION, self.environment.digests, self.environment.validator)["spec"]["source"]["kustomize"])
                return b""
            return run(*args, **kwargs)

        with patch.object(self.c, "run", side_effect=stage):
            self.setup.plan("candidate-staging", self.record)
            self.runtime.side_effect = lambda _setup, _stage, _path, *, phase="prepare": {"mocked": "evidence"} if phase == "prepare" else \
                operator.require(False, "candidate-staging did not settle within 20 minutes.")
            with self.assertRaisesRegex(operator.Stop, "did not settle"):
                self.setup.apply("candidate-staging", self.record, self.approval())
            self.assertTrue((self.record / "apply-started").exists())
            self.assertFalse((self.record / "apply-completed").exists())
            # The same approval repeats the check, not the change.
            with self.assertRaisesRegex(operator.Stop, "did not settle"):
                self.setup.apply("candidate-staging", self.record, self.approval())
            self.assertEqual(len(patches), 1)
            settled = copy.deepcopy(self.c.root)
            self.runtime.side_effect = None
            self.record = self.environment.work / "completing"
            self.record.mkdir(mode=0o700)
            self.setup.plan("candidate-staging", self.record)
            self.setup.apply("candidate-staging", self.record, self.approval())
        self.assertTrue((self.record / "apply-completed").exists())
        self.assertEqual((len(patches), patches[0], self.c.root), (2, patches[1], settled))

    def test_root_uid_bound_to_live_state_not_provider_state(self):
        self.seed_initialized_credentials()
        self.c.root = root_document()
        provider = copy.deepcopy(self.c.root)
        provider["metadata"].pop("uid")
        self.c.current_plan = plan(root_change(["no-op"], provider, provider, before_manifest=root_document(),
                                               after_manifest=root_document()), initial_change())
        self.setup.plan("cluster-closed", self.record)
        self.c.root["metadata"]["uid"] = "different-live-root"
        with self.assertRaisesRegex(operator.Stop, "State, cluster identity"):
            self.setup.apply("cluster-closed", self.record, self.approval())

    def test_bootstrap_args_and_confirmed_intent(self):
        self.c.certificate_tags.update(ServingBootstrap="empty", ActiveGeneration=self.environment.certificate["generation"],
                                       ClusterUID=CLUSTER_UID, ServingSecretUID=SERVING_UID,
                                       BootstrapIntent=f"registered:{self.environment.certificate['generation']}:{CLUSTER_UID}:{SERVING_UID}:empty")
        kubeconfig = self.setup.kubeconfig(self.c.values)
        arguments = self.setup.bootstrap_arguments("certificate-registration", kubeconfig)
        self.assertEqual(arguments[arguments.index("--publisher-role-id") + 1], ROLE_ID)
        self.assertIn("--first-use", arguments)
        self.assertNotIn("--trust-roots", arguments)
        self.assertEqual(self.setup.certificate_registration(kubeconfig)["tags"]["ServingBootstrap"], "empty")
        self.c.certificate_tags["ServingBootstrap"] = "ready"
        with self.assertRaisesRegex(operator.Stop, "confirmed bootstrap intent"):
            self.setup.certificate_registration(kubeconfig, ready=True)
        self.assertEqual(self.setup.certificate_registration(kubeconfig, confirm_intent=False)["tags"]["ServingBootstrap"], "ready")
        self.c.certificate_tags["BootstrapIntent"] = f"registered:{self.environment.certificate['generation']}:{CLUSTER_UID}:{SERVING_UID}"
        with self.assertRaisesRegex(operator.Stop, "confirmed bootstrap intent"):
            self.setup.certificate_registration(kubeconfig, ready=True)

    def bootstrap_result(self, **extra):
        return {"plan_sha256": "a" * 64, "actions": [], "account": ACCOUNT, "environment": "dev", "region": REGION,
                "hostname": HOST, "arn": CERT_ARN, "generation": self.environment.certificate["generation"],
                "publisher_role_id": ROLE_ID, "publisher_role_arn": ROLE_ARN,
                "cluster_uid": CLUSTER_UID, "version": self.environment.certificate.get("current_version"),
                "fingerprint": self.environment.certificate.get("leaf_sha256"), **extra}

    def test_legacy_registration_direct_resume_requires_both_verified_pins(self):
        certificate = self.data["certificate"]
        certificate.pop("first_use_job")
        certificate.update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.configure()
        self.c.certificate_version = CERT_VERSION
        kubeconfig = self.setup.kubeconfig(self.c.values)
        with patch.object(self.setup, "checked_tool", return_value=self.root / "bootstrap.py"):
            with self.assertRaisesRegex(operator.Stop, "independently pinned live cluster and serving"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
        certificate["legacy_cluster_uid"] = CLUSTER_UID
        with self.assertRaisesRegex(operator.Stop, "independently pinned cluster and serving"):
            self.configure()
        certificate["legacy_serving_secret_uid"] = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        self.configure()
        self.c.certificate_version = CERT_VERSION
        kubeconfig = self.setup.kubeconfig(self.c.values)
        with patch.object(self.setup, "checked_tool", return_value=self.root / "bootstrap.py"):
            with self.assertRaisesRegex(operator.Stop, "independently pinned live cluster and serving"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
        certificate["legacy_serving_secret_uid"] = SERVING_UID
        certificate["legacy_cluster_uid"] = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        self.configure()
        self.c.certificate_version = CERT_VERSION
        kubeconfig = self.setup.kubeconfig(self.c.values)
        with patch.object(self.setup, "checked_tool", return_value=self.root / "bootstrap.py"):
            with self.assertRaisesRegex(operator.Stop, "independently pinned live cluster and serving"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
        certificate["legacy_cluster_uid"] = CLUSTER_UID
        self.configure()
        self.c.certificate_version = CERT_VERSION
        kubeconfig = self.setup.kubeconfig(self.c.values)
        # The signed helper requires the pinned legacy pair and disarmed writers;
        # the ordinary legacy verifier requires a live legacy Certificate.
        intent = f"legacy:{SERVING_UID}:" + "b" * 64
        legacy = {"apiVersion": "cert-manager.io/v1", "kind": "Certificate", "metadata": {
            "uid": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", "name": "trove-main-tls-cert", "namespace": "trove"},
            "spec": {"secretName": "trove-main-tls-secret", "dnsNames": [HOST], "issuerRef": {
                "name": "letsencrypt-prod", "kind": "ClusterIssuer", "group": "cert-manager.io"}}}
        body = self.bootstrap_result(intent=None, intent_pending=intent,
                                     **{"trove-main-tls-secret": {"uid": SERVING_UID}})
        run = self.c.run
        live_certificate = legacy
        pair_matches = True
        writer_disarmed = False
        registration_mutations = []
        self.verify_certificate_patch.stop()
        self.seed_initialized_credentials()
        self.c.current_plan = plan(root_change(), initial_change())

        def helper(*args, **kwargs):
            if "kubectl" in args and "certificate" in args:
                return operator.encode(live_certificate) if live_certificate else b""
            if str(self.root / "verify_aws_certificate.py") in args:
                self.assertIn("--legacy-migration", args)
                self.assertNotIn("--publisher-role-id", args)
                self.assertEqual(args[args.index("--cluster-uid") + 1], CLUSTER_UID)
                if live_certificate is None or not pair_matches or self.c.certificate_tags.get("BootstrapIntent"):
                    raise operator.Stop("Legacy verifier requires a live Certificate and unregistered matching pair.")
                return f"Matching stored and serving certificates, version {CERT_VERSION}, leaf SHA-256 {CERT_FINGERPRINT}".encode()
            if str(self.root / "bootstrap_aws_certificate.py") not in args:
                return run(*args, **kwargs)
            self.assertIn(args[3], ("plan", "apply"))
            self.assertEqual(args[args.index("--version") + 1], CERT_VERSION)
            self.assertEqual(args[args.index("--fingerprint") + 1], CERT_FINGERPRINT)
            self.assertEqual(args[args.index("--cluster-uid") + 1], CLUSTER_UID)
            if not writer_disarmed or live_certificate or not pair_matches:
                raise operator.Stop("Bootstrap requires the verified pair and absent legacy writer.")
            pending = self.c.certificate_tags.get("BootstrapIntent")
            if pending:
                self.assertEqual(args[args.index("--resume-intent") + 1], pending)
            if args[3] == "apply":
                self.assertEqual(args[args.index("--approve") + 1], body["plan_sha256"])
                registration_mutations.append(args)
                generation = self.environment.certificate["generation"]
                self.c.certificate_tags.update(ActiveGeneration=generation, ClusterUID=CLUSTER_UID,
                    ServingSecretUID=SERVING_UID, ServingBootstrap="ready",
                    BootstrapIntent=f"registered:{generation}:{CLUSTER_UID}:{SERVING_UID}:ready")
            return operator.encode(body)

        def runtime_check(setup, stage, path, *, phase="prepare"):
            state = setup.certificate_state()
            return {"certificate": state, "cluster_uid": CLUSTER_UID,
                    "legacy_migration": setup.legacy_migration_evidence(path, state,
                        allow_live=stage == "cluster-closed" and phase == "prepare")}

        tofu = self.c.tofu

        def disarm(root, *args):
            nonlocal live_certificate, writer_disarmed
            if args[0] == "apply":
                self.assertEqual(self.setup.legacy_receipt_path().read_bytes(), (self.record / "approval.json").read_bytes())
                live_certificate = None
                writer_disarmed = True
            return tofu(root, *args)

        with patch.object(self.setup, "checked_tool", side_effect=lambda name: self.root / name), \
                patch.object(self.c, "run", side_effect=helper), patch.object(self.c, "tofu", side_effect=disarm):
            self.runtime.side_effect = runtime_check
            proof = self.setup.verify_legacy_before_disarm(kubeconfig, self.setup.certificate_state())
            self.assertEqual(proof["certificate"]["uid"], legacy["metadata"]["uid"])
            with self.assertRaisesRegex(operator.Stop, "writer must be disarmed"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
            self.setup.plan("cluster-closed", self.record)
            self.assertFalse(self.setup.legacy_receipt_path().exists())
            self.setup.apply("cluster-closed", self.record, self.approval())
            self.assertEqual(self.setup.legacy_migration_evidence(kubeconfig, self.setup.certificate_state(), allow_live=True),
                             {"bootstrap_sha256": body["plan_sha256"], "receipt_sha256": self.approval()})
            self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
            self.c.certificate_tags["BootstrapIntent"] = intent
            self.setup.resume_intent = intent
            body["intent"] = intent
            self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
            pair_matches = False
            with self.assertRaisesRegex(operator.Stop, "verified pair"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
            pair_matches = True
            body["trove-main-tls-secret"]["uid"] = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            with self.assertRaisesRegex(operator.Stop, "legacy serving target differs"):
                self.setup.certificate_bootstrap("certificate-registration", kubeconfig)
            body["trove-main-tls-secret"]["uid"] = SERVING_UID
            self.c.root["spec"]["source"]["kustomize"]["commonAnnotations"] = operator.set_aws_revision.patch(
                REVISION, self.environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"]
            registration = self.root / "registration"
            registration.mkdir()
            approved = self.setup.plan("certificate-registration", registration)
            registration_approval = operator.sha((registration / "approval.json").read_bytes())
            self.assertEqual(approved["prerequisites"]["legacy_migration"], {"receipt_sha256": self.approval()})
            receipt = self.setup.legacy_receipt_path()
            raw = receipt.read_bytes()
            alternate = dict(operator.read_object(raw), record_id="e" * 32, record_path=str(self.root / "other"))
            alternate_raw = operator.encode(alternate)
            alternate_approval = operator.sha(alternate_raw)
            (receipt.parent / f"issued-{alternate['record_id']}").write_bytes(operator.encode({
                "approval": alternate_approval, "path": alternate["record_path"]}))
            (receipt.parent / f"used-{alternate['record_id']}").write_bytes(operator.encode({"approval": alternate_approval}))
            receipt.write_bytes(alternate_raw)
            with self.assertRaisesRegex(operator.Stop, "State, cluster identity"):
                self.setup.apply("certificate-registration", registration, registration_approval)
            self.assertFalse(registration_mutations)
            receipt.write_bytes(raw)
            self.setup.apply("certificate-registration", registration, registration_approval)
            self.assertEqual(len(registration_mutations), 1)
            self.assertTrue((registration / "apply-completed").is_file())

    def test_pending_bootstrap_resume_is_exact_and_bound_to_fresh_approval(self):
        intent = "empty:" + "b" * 64
        self.seed_initialized_credentials()
        self.c.root = root_document(annotations=operator.set_aws_revision.patch(
            REVISION, self.environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"])
        self.c.certificate_tags["BootstrapIntent"] = intent
        kubeconfig = self.setup.kubeconfig(self.c.values)
        with self.assertRaisesRegex(operator.Stop, "Pin the exact pending"):
            self.setup.bootstrap_arguments("certificate-registration", kubeconfig)
        self.setup.resume_intent = intent
        calls = []
        run = self.c.run
        def helper(*args, **kwargs):
            if str(self.root / "bootstrap.py") not in args:
                return run(*args, **kwargs)
            calls.append(args)
            if "apply" in args:
                self.certificate_registration_fixture()
                return operator.encode(self.bootstrap_result(intent=self.c.certificate_tags["BootstrapIntent"]))
            return operator.encode(self.bootstrap_result(intent=intent, intent_pending=intent))
        with patch.object(self.setup, "checked_tool", return_value=self.root / "bootstrap.py"), \
                patch.object(self.c, "run", side_effect=helper):
            self.setup.plan("certificate-registration", self.record)
            self.assertEqual(operator.read_object((self.record / "approval.json").read_bytes())["resume_intent"], intent)
            self.setup.resume_intent = "empty:" + "c" * 64
            with self.assertRaisesRegex(operator.Stop, "approved bootstrap resume intent changed"):
                self.setup.apply("certificate-registration", self.record, self.approval())
            self.assertFalse((self.record / "apply-started").exists())
            self.setup.resume_intent = intent
            self.c.certificate_tags["BootstrapIntent"] = "empty:" + "c" * 64
            with self.assertRaisesRegex(operator.Stop, "State, cluster identity"):
                self.setup.apply("certificate-registration", self.record, self.approval())
            self.c.certificate_tags["BootstrapIntent"] = intent
            self.setup.apply("certificate-registration", self.record, self.approval())
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(args[args.index("--resume-intent") + 1] == intent for args in calls))
        self.assertIn("--approve", calls[-1])
        self.assertTrue((self.record / "apply-completed").exists())
        for invalid in ("replace:" + "a" * 64, "registered:" + "a" * 64, "ready:" + "a" * 64):
            with self.assertRaisesRegex(operator.Stop, "exact pending bootstrap intent for this stage"):
                operator.validate_resume_intent("certificate-registration", invalid)
        operator.validate_resume_intent("certificate-ready", "ready:" + "a" * 64)

    def test_populated_pending_intents_use_bootstrap_plan_instead_of_stored_verifier(self):
        operator.Setup.verify_certificate.side_effect = operator.Stop("Ordinary verifier rejects pending intent tags.")
        certificate = self.data["certificate"]
        certificate.pop("first_use_job")
        seed = {"environment": "dev", "account": ACCOUNT, "region": REGION, "hostname": HOST, "arn": CERT_ARN,
                "generation": certificate["generation"], "cluster_uid": CLUSTER_UID, "version": CERT_VERSION,
                "fingerprint": CERT_FINGERPRINT, "publisher_role_id": ROLE_ID}
        approved_import = dict(seed, authorization="register-retained-unregistered-certificate")
        certificate.update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT,
                           retained_authorization=evidence_file(self.root, "retained.json", approved_import))
        self.configure()
        self.seed_initialized_credentials()
        self.c.certificate_version = CERT_VERSION
        self.c.root = root_document(annotations=operator.set_aws_revision.patch(
            REVISION, self.environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"])
        self.setup.resume_intent = "retained:" + operator.sha(json.dumps(seed, sort_keys=True).encode())
        self.c.certificate_tags["BootstrapIntent"] = self.setup.resume_intent
        run = self.c.run

        def retained_plan(*args, **kwargs):
            if str(self.root / "bootstrap_aws_certificate.py") not in args:
                return run(*args, **kwargs)
            self.assertIn("plan", args)
            self.assertEqual(args[args.index("--resume-intent") + 1], self.c.certificate_tags["BootstrapIntent"])
            self.assertEqual(args[args.index("--version") + 1], CERT_VERSION)
            self.assertEqual(args[args.index("--fingerprint") + 1], CERT_FINGERPRINT)
            self.assertEqual(args[args.index("--publisher-role-id") + 1], ROLE_ID)
            authorization, digest = self.environment.evidence("retained_authorization")
            self.assertEqual(args[args.index("--retained-authorization") + 1], str(authorization))
            self.assertEqual(args[args.index("--retained-authorization-sha256") + 1], digest)
            self.assertEqual(operator.read_object(authorization.read_bytes()), approved_import)
            return operator.encode(self.bootstrap_result(intent=self.setup.resume_intent, intent_pending=self.setup.resume_intent))

        with patch.object(self.setup, "checked_tool", side_effect=lambda name: self.root / name), \
                patch.object(self.c, "run", side_effect=retained_plan), \
                patch.object(self.setup, "serving_uid", return_value=None):
            self.setup.plan("certificate-registration", self.record)
        operator.Setup.verify_certificate.assert_not_called()

    def test_retained_issuance_binds_bootstrap_plan_before_private_issuer_exists(self):
        certificate = self.data["certificate"]
        certificate.pop("first_use_job")
        certificate.update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT)
        self.configure()
        self.certificate_registration_fixture("ready", CERT_VERSION)
        operator.Setup.verify_certificate.side_effect = operator.Stop("Serving verifier needs a live private issuer.")
        kubeconfig = self.setup.kubeconfig(self.c.values)
        run = self.c.run
        seed_matches = True
        live_issuer = None

        def helper(*args, **kwargs):
            if args[0] == "kubectl" and "certificate" in args:
                return operator.encode(live_issuer) if live_issuer else b""
            if str(self.root / "bootstrap_aws_certificate.py") not in args:
                return run(*args, **kwargs)
            self.assertIn("plan", args)
            self.assertEqual(args[args.index("--version") + 1], CERT_VERSION)
            self.assertEqual(args[args.index("--fingerprint") + 1], CERT_FINGERPRINT)
            self.assertNotIn("--resume-intent", args)
            if not seed_matches:
                raise operator.Stop("Private and serving targets must contain the approved pair.")
            return operator.encode(self.bootstrap_result(intent=self.c.certificate_tags["BootstrapIntent"]))

        with patch.object(self.setup, "checked_tool", side_effect=lambda name: self.root / name), \
                patch.object(self.c, "run", side_effect=helper):
            binding = self.setup.stage_binding("certificate-issuance", kubeconfig)
            self.assertEqual(binding["bootstrap_sha256"], "a" * 64)
            seed_matches = False
            with self.assertRaisesRegex(operator.Stop, "approved pair"):
                self.setup.stage_binding("certificate-issuance", kubeconfig)
            operator.Setup.verify_certificate.assert_not_called()
            live_issuer = {"apiVersion": "cert-manager.io/v1", "kind": "Certificate", "metadata": {
                "uid": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", "name": "trove-main-tls-cert", "namespace": "trove"},
                "spec": {"secretName": "trove-main-tls-issued", "dnsNames": [HOST]}}
            operator.Setup.verify_certificate.side_effect = None
            binding = self.setup.stage_binding("certificate-issuance", kubeconfig)
            self.assertEqual(binding["issuer"]["uid"], live_issuer["metadata"]["uid"])
            self.assertNotIn("bootstrap_sha256", binding)
            operator.Setup.verify_certificate.assert_called_once_with(self.setup, kubeconfig)

    def test_first_use_ready_pending_plan_requires_exact_publication_proof(self):
        version = operator.sha("\n".join((CERT_ARN, HOST, "first-use", "synthetic chain")).encode())
        platform = {"digest": DIGEST, "manifests": [{"platform": {"os": "linux", "architecture": "amd64"}, "digest": DIGEST}]}
        self.data["certificate"].update(current_version=version, leaf_sha256=CERT_FINGERPRINT,
            first_use_job_uid="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            server_platform_record=evidence_file(self.root, "platform.json", platform))
        self.configure()
        self.certificate_registration_fixture("empty", version)
        self.setup.resume_intent = "ready:" + "a" * 64
        self.c.certificate_tags["BootstrapIntent"] = self.setup.resume_intent
        operator.Setup.verify_certificate.side_effect = operator.Stop("Ordinary verifier rejects pending or empty registration.")
        run = self.c.run
        job_completed = False

        def helper(*args, **kwargs):
            if str(self.root / "bootstrap_aws_certificate.py") not in args:
                return run(*args, **kwargs)
            self.assertIn("plan", args)
            self.assertEqual(args[args.index("--resume-intent") + 1], self.c.certificate_tags["BootstrapIntent"])
            self.assertEqual(args[args.index("--first-use-job-uid") + 1], self.environment.certificate["first_use_job_uid"])
            self.assertEqual(args[args.index("--version") + 1], version)
            self.assertEqual(args[args.index("--fingerprint") + 1], CERT_FINGERPRINT)
            self.assertEqual(args[args.index("--server-platform") + 1], "linux/amd64")
            platform_file, platform_sha = self.environment.evidence("server_platform_record")
            self.assertEqual(args[args.index("--server-platform-record") + 1], str(platform_file))
            self.assertEqual(args[args.index("--server-platform-record-sha256") + 1], platform_sha)
            self.assertEqual(operator.read_object(platform_file.read_bytes()), platform)
            if not job_completed:
                raise operator.Stop("Authorized first-use Job did not complete successfully.")
            return operator.encode(self.bootstrap_result(intent=self.setup.resume_intent, intent_pending=self.setup.resume_intent))

        with patch.object(self.setup, "checked_tool", side_effect=lambda name: self.root / name), \
                patch.object(self.c, "run", side_effect=helper):
            with self.assertRaisesRegex(operator.Stop, "did not complete"):
                self.setup.plan("certificate-ready", self.record)
            job_completed = True
            self.setup.plan("certificate-ready", self.record)
            self.assertEqual(operator.read_object((self.record / "approval.json").read_bytes())["bootstrap_approval"], "a" * 64)
        operator.Setup.verify_certificate.assert_not_called()

    def test_fenced_runtime_blocks_all_ordinary_setup_before_any_commands(self):
        self.data["runtime_lifecycle"]["runtime_access_fenced"] = True
        self.configure()
        for stage in operator.STAGES:
            with self.subTest(stage=stage):
                with self.assertRaisesRegex(operator.Stop, "blocked by the runtime access fence"):
                    self.setup.plan(stage, self.record)
        self.assertFalse(self.c.calls)
        self.runtime.assert_not_called()
        with patch.object(operator.os, "umask"), patch.object(operator.os, "execve") as launch:
            with self.assertRaisesRegex(operator.Stop, "blocked by the runtime access fence"):
                operator.main([str(self.descriptor), "run", "--from-stage", "certificate-registration"])
        launch.assert_not_called()

    def test_stale_unfenced_descriptor_cannot_open_tunnel_to_applied_fenced_runtime(self):
        self.data["api_access"] = "production"
        self.data["api_allowed_cidrs"] = []
        self.configure()
        self.c.values["runtime_access_fenced"] = True
        with patch.object(operator.socket, "socket"):
            with self.assertRaisesRegex(operator.Stop, "Applied infrastructure is disabled or fenced"):
                self.setup.connect()
        self.assertFalse(any(call[0] in ("session-start", "kubectl") for call in self.c.calls))

    def first_use_fixture(self):
        name = self.environment.certificate["first_use_job"]
        manifest = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": name, "namespace": "trove"},
                    "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 720, "template": {"spec": {
            "serviceAccountName": "trove-certificate-publisher", "restartPolicy": "Never", "containers": [{
                "image": f"{operator.set_aws_revision.CANDIDATE['server'][1]}@{self.environment.digests['server']}",
                "name": "publish-certificate", "imagePullPolicy": "Always",
                "command": ["./TroveServer", "publish-certificate"], "args": ["--first-use"],
                "env": [{"name": key, "value": value} for key, value in {"TROVE_ENVIRONMENT": "dev",
                    "TROVE_TLS_HOSTNAME": HOST, "TROVE_TLS_SECRET_ARN": CERT_ARN, "TROVE_TLS_ACTIVE_GENERATION": "generation-example",
                    "AWS_REGION": REGION}.items()]}]}}}}
        cron = {"apiVersion": "batch/v1", "kind": "CronJob",
                "metadata": {"namespace": "trove", "name": "trove-certificate-publisher", "uid": "publisher"},
                "spec": {"suspend": True, "jobTemplate": {"spec": copy.deepcopy(manifest["spec"])}}}
        del cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["args"]
        jobs = {"apiVersion": "batch/v1", "kind": "JobList", "metadata": {}, "items": []}
        pods = {"apiVersion": "v1", "kind": "PodList", "metadata": {}, "items": []}
        return manifest, cron, jobs, pods

    def test_first_use_job_helper_receives_fresh_typed_inventories_and_site_arguments(self):
        manifest, cron, jobs, pods = self.first_use_fixture()
        fake_tool = self.root / "prepare_certificate_first_use.py"
        kubeconfig = self.setup.kubeconfig(self.c.values)
        self.certificate_registration_fixture()
        account = publisher_account()
        passed = []
        def helper(*args):
            account_path = Path(args[args.index("--service-account") + 1])
            self.assertEqual(json.loads(account_path.read_bytes()), account)
            self.assertEqual(args[args.index("--publisher-role-arn") + 1], ROLE_ARN)
            job_path = Path(args[args.index("--jobs") + 1])
            pod_path = Path(args[args.index("--pods") + 1])
            self.assertEqual(json.loads(job_path.read_bytes()), jobs)
            self.assertEqual(json.loads(pod_path.read_bytes()), pods)
            passed.append((job_path, pod_path, account_path))
            with patch.object(sys, "argv", list(args[2:])), contextlib.redirect_stdout(io.StringIO()) as stdout:
                prepare_certificate_first_use.main()
            return stdout.getvalue().encode()
        def run(*args, **kwargs):
            if "job" in args:
                return b""
            if "cronjob" in args:
                return operator.encode(cron)
            if "serviceaccount" in args:
                return operator.encode(account)
            if "secret" in args or "namespace" in args:
                return FakeCommands.run(self.c, *args, **kwargs)
            if args[-1] == "/apis/batch/v1/namespaces/trove/jobs":
                return operator.encode(jobs)
            if args[-1] == "/api/v1/namespaces/trove/pods":
                return operator.encode(pods)
            return helper(*args)
        with patch.object(self.setup, "checked_tool", return_value=fake_tool), patch.object(self.c, "run", side_effect=run) as calls:
            self.assertEqual(self.setup.first_use_manifest(kubeconfig, self.record), (manifest, operator.sha(operator.encode(account))))
            # An unrelated Job can change between review and apply without changing the manifest.
            jobs["items"].append({"metadata": {"namespace": "trove", "name": "unrelated"},
                                  "spec": {"template": {"spec": {"containers": []}}}})
            self.assertEqual(self.setup.first_use_manifest(kubeconfig, self.record), (manifest, operator.sha(operator.encode(account))))
        args = calls.call_args.args
        for flag, expected in (("--environment", "dev"), ("--hostname", HOST), ("--arn", CERT_ARN), ("--region", REGION)):
            self.assertEqual(args[args.index(flag) + 1], expected)
        self.assertIn(("kubectl", "--kubeconfig", str(kubeconfig), "get", "--raw",
                       "/apis/batch/v1/namespaces/trove/jobs"), [entry.args for entry in calls.call_args_list])
        self.assertIn(("kubectl", "--kubeconfig", str(kubeconfig), "get", "--raw",
                       "/api/v1/namespaces/trove/pods"), [entry.args for entry in calls.call_args_list])
        self.assertEqual(len(passed), 2)
        self.assertTrue(all(not path.exists() for pair in passed for path in pair))

    def test_first_use_refuses_paginated_generic_or_preexisting_publisher_inventory(self):
        _, _, jobs, pods = self.first_use_fixture()
        kubeconfig = self.setup.kubeconfig(self.c.values)
        for invalid in (dict(jobs, metadata={"continue": "next"}), dict(jobs, kind="List")):
            with patch.object(self.c, "run", return_value=operator.encode(invalid)):
                with self.assertRaisesRegex(operator.Stop, "complete typed"):
                    self.setup.publisher_inventory(kubeconfig)
        jobs["items"] = [{"metadata": {"namespace": "trove", "ownerReferences": [
            {"kind": "CronJob", "name": "trove-certificate-publisher"}]}, "spec": {"template": {"spec": {"containers": []}}}}]
        with patch.object(self.c, "run", side_effect=[operator.encode(jobs), operator.encode(pods)]):
            with self.assertRaisesRegex(operator.Stop, "existing certificate publication attempts"):
                self.setup.publisher_inventory(kubeconfig)
        jobs["items"] = []
        pods["items"] = [{"metadata": {"namespace": "trove"}, "spec": {"serviceAccountName": "trove-certificate-publisher"}}]
        with patch.object(self.c, "run", side_effect=[operator.encode(jobs), operator.encode(pods)]):
            with self.assertRaisesRegex(operator.Stop, "existing certificate publication attempts"):
                self.setup.publisher_inventory(kubeconfig)

    def test_first_use_refuses_container_restart_overrides(self):
        _, cron, _, _ = self.first_use_fixture()
        kubeconfig = self.setup.kubeconfig(self.c.values)
        container = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        for key, value in (("restartPolicy", "Always"), ("restartPolicyRules", [])):
            container[key] = value
            with patch.object(self.c, "run", side_effect=[b"", operator.encode(cron)]) as run:
                with self.assertRaisesRegex(operator.Stop, "restart policy"):
                    self.setup.first_use_manifest(kubeconfig, self.record)
            self.assertEqual(run.call_count, 2)
            del container[key]

    def test_first_use_refuses_resubmission_when_an_identity_is_already_recorded(self):
        self.data["certificate"]["first_use_job_uid"] = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        self.configure()
        kubeconfig = self.setup.kubeconfig(self.c.values)
        self.c.calls.clear()
        with self.assertRaisesRegex(operator.Stop, "identity is already recorded"):
            self.setup.first_use_manifest(kubeconfig, self.record)
        self.assertFalse(any(call[0] == "kubectl" for call in self.c.calls))

    def test_first_use_reprepares_manifest_after_approval_consumption_before_create(self):
        self.seed_initialized_credentials()
        annotations = operator.set_aws_revision.patch(REVISION, self.environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"]
        self.c.root = root_document(annotations=annotations)
        self.c.certificate_tags.update(ActiveGeneration=self.environment.certificate["generation"],
            ClusterUID=CLUSTER_UID, ServingSecretUID=SERVING_UID, ServingBootstrap="empty",
            BootstrapIntent=f"registered:{self.environment.certificate['generation']}:{CLUSTER_UID}:{SERVING_UID}:empty")
        manifest, _, _, _ = self.first_use_fixture()
        changed = copy.deepcopy(manifest)
        changed["metadata"]["name"] = "different-job"
        def prepare(_kubeconfig, record):
            return (changed if (record / "apply-started").exists() else manifest), "a" * 64
        with patch.object(self.setup, "first_use_manifest", side_effect=prepare) as regenerate:
            self.setup.plan("certificate-first-use", self.record)
            with self.assertRaisesRegex(operator.Stop, "Fresh publication inventory or Job manifest changed"):
                self.setup.apply("certificate-first-use", self.record, self.approval())
        self.assertEqual(regenerate.call_count, 2)
        self.assertTrue((self.record / "apply-started").exists())
        self.assertFalse(any(call[0] == "kubectl" and "create" in call for call in self.c.calls))

    def test_first_use_refuses_replaced_service_account_even_with_the_same_manifest(self):
        self.certificate_registration_fixture()
        manifest, _, _, _ = self.first_use_fixture()
        with patch.object(self.setup, "first_use_manifest", side_effect=[(manifest, "a"*64), (manifest, "b"*64)]):
            self.setup.plan("certificate-first-use", self.record)
            with self.assertRaisesRegex(operator.Stop, "ServiceAccount changed"):
                self.setup.apply("certificate-first-use", self.record, self.approval())
        self.assertFalse(any(call[0] == "kubectl" and "create" in call for call in self.c.calls))

    def test_first_use_submission_passes_created_job_uid_to_verifier_and_receipt(self):
        self.certificate_registration_fixture()
        manifest, _, _, _ = self.first_use_fixture()
        name = self.environment.certificate["first_use_job"]
        submitted_uid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        run = self.c.run

        def submit(*args, **kwargs):
            if args[0] == "kubectl" and "create" in args:
                return operator.encode({"metadata": {"namespace": "trove", "name": name, "uid": submitted_uid}})
            return run(*args, **kwargs)

        with patch.object(self.setup, "first_use_manifest", return_value=(manifest, "a" * 64)), \
                patch.object(self.c, "run", side_effect=submit):
            self.setup.plan("certificate-first-use", self.record)
            self.setup.apply("certificate-first-use", self.record, self.approval())
        self.assertNotIn("first_use_job_uid", self.environment.certificate)
        receipt = operator.read_object((self.record / "first-use-job-identity.json").read_bytes())
        self.assertEqual(receipt, {"name": name, "uid": submitted_uid})
        self.runtime.assert_called_with(self.setup, "certificate-first-use", self.environment.work / "kubeconfig.json",
                                       phase="verify", first_use_job_uid=submitted_uid)

    def test_runtime_first_use_verification_requires_and_forwards_exact_uid(self):
        self.gate.stop()
        self.certificate_registration_fixture()
        hook = self.root / "runtime.py"
        hook.write_text("# interface fixture")
        kubeconfig = self.setup.kubeconfig(self.c.values)
        submitted_uid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        run = self.c.run
        phases = []

        def observe(*args, **kwargs):
            if str(hook) not in args or "--phase" not in args:
                return run(*args, **kwargs)
            phase = args[args.index("--phase") + 1]
            phases.append(phase)
            if phase == "verify":
                self.assertEqual(args[args.index("--first-use-job-uid") + 1], submitted_uid)
            else:
                self.assertNotIn("--first-use-job-uid", args)
            return operator.encode({"schema_version": 2, "account": ACCOUNT, "environment": "dev", "region": REGION,
                "hostname": HOST, "stage": "certificate-first-use", "phase": phase,
                "candidate_sha256": self.data["candidate_sha256"], "evidence": {
                    "states": self.setup.state_objects(), "certificate": self.setup.certificate_state(),
                    "runtime_lifecycle": self.data["runtime_lifecycle"], "cluster_uid": CLUSTER_UID,
                    "root_uid": "root-uid", "consumer_gate": "closed", "custody_evidence_sha256": self.data["custody_evidence"]["sha256"]}})

        with patch.object(operator, "RUNTIME_CHECK", hook), patch.object(self.c, "run", side_effect=observe):
            self.setup.runtime_check("certificate-first-use", kubeconfig)
            with self.assertRaisesRegex(operator.Stop, "exact submitted Job UID"):
                self.setup.runtime_check("certificate-first-use", kubeconfig, phase="verify")
            with self.assertRaisesRegex(operator.Stop, "exact submitted Job UID"):
                self.setup.runtime_check("certificate-first-use", kubeconfig, first_use_job_uid=submitted_uid)
            self.setup.runtime_check("certificate-first-use", kubeconfig, phase="verify", first_use_job_uid=submitted_uid)
        self.assertEqual(phases, ["prepare", "verify"])

    def test_first_use_confirmation_uses_full_publication_evidence(self):
        platform = self.root / "platform.json"
        platform.write_text("synthetic platform record")
        runtime = self.root / "runtime.json"
        runtime.write_text("synthetic manifest")
        self.data["certificate"].update(current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT,
            first_use_job_uid="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            server_platform_record={"path": platform.name, "sha256": operator.sha(platform.read_bytes())},
            server_runtime_manifest={"path": runtime.name, "sha256": operator.sha(runtime.read_bytes())})
        self.configure()
        self.c.certificate_version = CERT_VERSION
        args = self.setup.bootstrap_arguments("certificate-ready", self.setup.kubeconfig(self.c.values))
        expected = {"--candidate": str(self.environment.candidate_path), "--candidate-sha256": self.data["candidate_sha256"],
                    "--server-platform": "linux/amd64", "--server-platform-record": str(platform.resolve()),
                    "--server-platform-record-sha256": operator.sha(platform.read_bytes()), "--server-runtime-manifest": str(runtime.resolve())}
        for flag, value in expected.items():
            self.assertEqual(args[args.index(flag) + 1], value)
        self.assertNotIn("--first-use", args)

    def test_candidate_hash_and_unknown_descriptor_fields(self):
        self.data["candidate_sha256"] = "0" * 64
        with self.assertRaisesRegex(operator.Stop, "reviewed hash"):
            self.configure()
        self.data["secret"] = "unexpected"
        with self.assertRaisesRegex(operator.Stop, "unexpected configuration fields"):
            self.configure()


class Killed(BaseException):
    """The process ends here. Nothing that it still wanted to do happens."""


class PausedCluster(FakeCommands):
    """The Applications, Deployments and pods that the pause of the certificate registration reads and changes."""

    def __init__(self, environment):
        super().__init__(environment)
        self.root = root_document(annotations=operator.set_aws_revision.patch(
            REVISION, environment.digests, VALIDATOR)["spec"]["source"]["kustomize"]["commonAnnotations"])
        self.root["metadata"].update(name="root-aws", namespace="argocd")
        self.root["spec"]["source"]["kustomize"]["patches"] = [{"patch": "site values"}]
        self.applied_root, self.activation, self.lock = copy.deepcopy(self.root), {"generation": None, "candidate": None, "ready": False}, False
        # A restore that was opened leaves the explicit value true in the root.
        self.apps = {name: {"metadata": {"name": name}, "spec": {"syncPolicy": {"automated": {"prune": True, "selfHeal": True}}},
                            "status": {"sync": {"status": "Synced"}, "operationState": {"phase": "Succeeded"}}}
                     for name in bootstrap_aws_certificate.PAUSED_APPLICATIONS}
        self.apps["root-aws"]["spec"]["syncPolicy"]["automated"]["enabled"] = True
        self.webhooks = {f"{namespace}/{names[1]}" for namespace, names in bootstrap_aws_certificate.LEGACY_OPERATORS.items()}
        self.replicas = {f"{namespace}/{name}": 1 for namespace, names in bootstrap_aws_certificate.LEGACY_OPERATORS.items()
                         for name in (*names[0], names[1])} | {"cert-manager/cert-manager": 2}
        self.pods = dict(self.replicas)
        self.stuck, self.changes, self.count, self.killed_at = set(), [], 0, None
        self.on_apply = lambda: None
        self.failure = lambda *_: None

    def state(self):
        return copy.deepcopy(({name: app["spec"]["syncPolicy"]["automated"] for name, app in self.apps.items()}, self.replicas, self.pods))

    @property
    def registered(self):
        return "ActiveGeneration" in self.certificate_tags

    def step(self):
        """Every command is a point at which the process can end."""
        self.count += 1
        if self.killed_at is not None and self.count >= self.killed_at:
            raise Killed

    def aws(self, *args, **kwargs):
        self.step()
        if bootstrap_aws_certificate.LOCK_KEY in args:
            return {"Versions": [{"Key": bootstrap_aws_certificate.LOCK_KEY, "IsLatest": True}]} if self.lock else {}
        return super().aws(*args, **kwargs)

    def tofu(self, *args):
        self.step()
        if args == ("aws-cluster", "state", "pull"):
            return operator.encode({"resources": [
                {"mode": "managed", "type": kind, "name": name, "instances": [{"attributes": attributes} | index]} for kind, name, attributes, index in (
                    ("terraform_data", "certificate_activation", {"input": self.activation}, {"index_key": 0}),
                    ("kubernetes_manifest", "root", {"object": self.applied_root}, {}))]})
        return super().tofu(*args)

    def deployments(self, namespace):
        return [{"metadata": {"name": key.split("/")[1], "generation": 2}, "spec": {"replicas": replicas},
                 "status": {"observedGeneration": 2, "replicas": self.pods[key], "availableReplicas": self.pods[key],
                            "conditions": [{"type": "Available", "status": "True" if self.pods[key] >= replicas else "False",
                                            "message": "Deployment does not have minimum availability."}]}}
                for key, replicas in self.replicas.items() if key.startswith(namespace + "/")]

    def list_pods(self, namespace):
        webhook, account = bootstrap_aws_certificate.LEGACY_OPERATORS[namespace][1:]
        finished = {"metadata": {"name": "startupapicheck"}, "spec": {"serviceAccountName": "check"}, "status": {"phase": "Succeeded"}}
        return [finished] + [{"metadata": {"name": f"{key.split('/')[1]}-{index}"}, "status": {"phase": "Running"},
                              "spec": {"serviceAccountName": account if key.endswith("/" + webhook) else key.split("/")[1]}}
                             for key, count in self.pods.items() if key.startswith(namespace + "/") for index in range(count)]

    def bootstrap(self, *args):
        # The helper requires stopped writers only while something is left to register.
        if "apply" in args and not self.registered:
            for policy in self.state()[0].values():
                assert policy["enabled"] is False
            assert {key for key, count in self.pods.items() if count} == {key for key, count in self.replicas.items() if count} == self.webhooks
            self.changes.append("register")
            self.on_apply()
            bootstrap = "empty" if "--first-use" in args else "ready"
            generation = self.e.certificate["generation"]
            self.certificate_tags.update(ServingBootstrap=bootstrap, ActiveGeneration=generation, ClusterUID=CLUSTER_UID, ServingSecretUID=SERVING_UID,
                                         BootstrapIntent=f"registered:{generation}:{CLUSTER_UID}:{SERVING_UID}:{bootstrap}")
        return operator.encode({
            "plan_sha256": "a" * 64, "account": ACCOUNT, "environment": "dev", "region": REGION, "hostname": HOST, "arn": CERT_ARN,
            "generation": self.e.certificate["generation"], "publisher_role_id": ROLE_ID, "publisher_role_arn": ROLE_ARN,
            "cluster_uid": CLUSTER_UID, "version": self.e.certificate.get("current_version"), "fingerprint": self.e.certificate.get("leaf_sha256"),
            "actions": [] if self.registered else ["Register verified generation and target"],
            "intent": self.certificate_tags.get("BootstrapIntent"), "intent_pending": self.certificate_tags.get("BootstrapIntent")})

    def run(self, *args, **kwargs):
        self.step()
        self.failure(*args)
        if str(operator.TOOLS / "bootstrap_aws_certificate.py") in args:
            return self.bootstrap(*args)
        if args[0] == "kubectl" and "--raw" in args:
            path = args[-1]
            if path.endswith("/applications"):
                items = list(self.apps.values())
            else:
                namespace = path.split("/")[-2]
                items = self.deployments(namespace) if path.startswith("/apis/apps/") else self.list_pods(namespace)
            return operator.encode({"items": items})
        if args[0] == "kubectl" and args[3] == "scale":
            key, replicas = f"{args[args.index('--namespace') + 1]}/{args[5]}", int(args[-1].removeprefix("--replicas="))
            self.changes.append((key, replicas))
            self.replicas[key] = replicas
            if key not in self.stuck:
                self.pods[key] = replicas
            return b""
        if args[0] == "kubectl" and args[3] == "patch":
            patched = json.loads(args[-1])
            self.changes.append((args[5], patched["spec"]["syncPolicy"]["automated"]["enabled"]))
            policy = self.apps[args[5]]["spec"]["syncPolicy"]["automated"]
            policy.update(patched["spec"]["syncPolicy"]["automated"])
            self.apps[args[5]]["spec"]["syncPolicy"]["automated"] = {key: value for key, value in policy.items() if value is not None}
            return b""
        if "secret" in args and not self.registered:
            return b""
        return super().run(*args, **kwargs)


class RegistrationPauseTests(unittest.TestCase):
    setUp = SetupTests.setUp
    seed_initialized_credentials = SetupTests.seed_initialized_credentials
    STAGE = "certificate-registration"

    def configure(self):
        """A new cluster before the registration, with the state of the operator directory kept."""
        self.descriptor.write_bytes(operator.encode(self.data))
        self.environment = operator.Environment(self.descriptor)
        self.environment.work.mkdir(mode=0o700, exist_ok=True)
        self.c = PausedCluster(self.environment)
        self.c.certificate_version = self.data["certificate"].get("current_version")
        self.now = 0
        self.operator()
        self.seed_initialized_credentials()
        self.before = self.c.state()
        self.record = Path(tempfile.mkdtemp(dir=self.root))
        self.pause = self.environment.work / f"registration-pause-{CLUSTER_UID}.json"

    def operator(self, intent=None):
        """Another call of the command."""
        def sleep(seconds):
            self.now += seconds
        clock = Mock(monotonic=lambda: self.now, sleep=sleep)
        self.setup = operator.Setup(self.environment, self.c, intent, clock)
        self.setup.checked_tool = lambda name: operator.TOOLS / name

    def retained(self):
        """The rebuild with a certificate whose earlier registration was ended."""
        certificate = self.data["certificate"]
        certificate.pop("first_use_job")
        certificate.update(source="retained", current_version=CERT_VERSION, leaf_sha256=CERT_FINGERPRINT, retained_authorization=evidence_file(
            self.root, "retained.json", {"authorization": "register-retained-unregistered-certificate", "ended_registration": {}}))
        self.configure()

    def plan(self):
        self.record = Path(tempfile.mkdtemp(dir=self.root))
        self.setup.plan(self.STAGE, self.record)

    def apply(self):
        self.setup.apply(self.STAGE, self.record, operator.sha((self.record / "approval.json").read_bytes()))

    def assert_resumed(self):
        self.assertEqual(self.c.state(), self.before)
        self.assertFalse(self.pause.exists())
        # The admission webhooks are never scaled.
        self.assertFalse([change for change in self.c.changes if change[0] in self.c.webhooks])

    def test_registration_pauses_and_resumes_the_controllers(self):
        apps = bootstrap_aws_certificate.PAUSED_APPLICATIONS
        controllers = {"cert-manager/cert-manager": 2, "cert-manager/cert-manager-cainjector": 1,
                       "external-secrets/external-secrets-operator": 1, "external-secrets/external-secrets-operator-cert-controller": 1}
        for name, prepare in (("first setup", self.configure), ("rebuild", self.retained)):
            with self.subTest(name):
                prepare()
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    self.plan()
                self.assertFalse(self.c.changes)
                review = operator.read_object((self.record / "review.txt").read_bytes())["controller_pause"]
                self.assertEqual((review["automated"], review["replicas"]), (self.before[0], controllers))
                self.assertIn("also after a failure", review["action"])
                self.assertIn("holds automated sync of root-aws, infrastructure", output.getvalue())

                def recorded():
                    self.assertEqual(operator.read_object(self.pause.read_bytes()), {"automated": self.before[0], "replicas": controllers})
                self.c.on_apply = recorded
                self.runtime.side_effect = lambda _setup, _stage, _path=None, phase="prepare": (
                    phase == "prepare" or self.assert_resumed(), {"mocked": "evidence"})[1]
                self.apply()
                self.runtime.side_effect = None
                self.assertEqual(self.c.changes, [
                    *((name, False) for name in apps), *((name, 0) for name in controllers), "register",
                    *controllers.items(), *((name, None) for name in reversed(apps[1:])), ("root-aws", True)])
                self.assert_resumed()
                self.assertTrue((self.record / "apply-completed").exists())

    def test_confirmed_registration_needs_no_pause(self):
        self.plan()
        self.apply()
        self.c.changes.clear()
        self.plan()
        self.apply()
        self.assertFalse(self.c.changes)

    def test_failed_registration_resumes_and_keeps_its_cause(self):
        for failure in (operator.CommandFailed("bootstrap failed (exit 1).", 1, b""), KeyboardInterrupt()):
            with self.subTest(type(failure).__name__):
                self.configure()
                self.plan()
                self.c.on_apply = Mock(side_effect=failure)
                with self.assertRaises(type(failure)) as raised:
                    self.apply()
                self.assertIs(raised.exception, failure)
                self.assert_resumed()
                self.assertFalse((self.record / "apply-completed").exists())
                # The same approval registers nothing. A new plan does.
                with self.assertRaisesRegex(operator.Stop, r"not confirmed. The controllers are not paused.*plan the stage again\.$"):
                    self.apply()
                self.c.on_apply = lambda: None
                self.plan()
                self.apply()
                self.assert_resumed()

    def test_pending_intent_is_named_after_an_interrupted_registration(self):
        intent = "empty:" + "b" * 64
        self.plan()

        def interrupted():
            self.c.certificate_tags["BootstrapIntent"] = intent
            raise operator.CommandFailed("bootstrap failed (exit 1).", 1, b"")
        self.c.on_apply = interrupted
        with self.assertRaises(operator.CommandFailed):
            self.apply()
        with self.assertRaisesRegex(operator.Stop, f"--resume-intent {intent}"):
            self.apply()
        self.c.on_apply = lambda: None
        self.operator(intent)
        self.plan()
        self.apply()
        self.assert_resumed()

    def test_every_interruption_ends_the_pause_with_the_next_call(self):
        self.plan()
        self.c.count = 0
        self.apply()
        total, outcomes = self.c.count, set()
        self.assertGreater(total, 40)
        for repeat in ("apply", "plan"):
            for point in range(1, total + 1):
                with self.subTest(repeat=repeat, point=point):
                    self.configure()
                    self.plan()
                    self.c.count, self.c.killed_at = 0, point
                    with self.assertRaises(Killed):
                        self.apply()
                    self.c.killed_at = None
                    paused = self.pause.exists()
                    self.assertTrue(paused or self.c.state() == self.before)
                    self.operator()
                    if repeat == "apply":
                        try:
                            self.apply()
                            outcomes.add("completed")
                        except operator.Stop as error:
                            self.assertIn("The interrupted registration was not confirmed", str(error))
                            outcomes.add("ended")
                    else:
                        self.plan()
                        outcomes.add(f"planned, paused: {paused}")
                    self.assert_resumed()
                    if not (self.record / "apply-completed").exists():
                        self.plan()
                        self.apply()
                    self.assert_resumed()
                    self.assertTrue(self.c.registered)
                    self.assertEqual(self.c.changes.count("register"), 1)
        self.assertEqual(outcomes, {"completed", "ended", "planned, paused: True", "planned, paused: False"})

    def test_interrupted_resume_is_continued(self):
        """Also a second call can end before the pause has ended."""
        for point in range(1, 30):
            with self.subTest(point=point):
                self.configure()
                self.plan()
                self.c.on_apply = Mock(side_effect=Killed)
                with self.killed_cleanup(), self.assertRaises(Killed):
                    self.apply()
                self.operator()
                self.c.count, self.c.killed_at = 0, point
                with contextlib.suppress(Killed):
                    self.setup.prerequisites(self.STAGE)
                self.c.killed_at = None
                self.setup.prerequisites(self.STAGE)
                self.assert_resumed()

    def test_other_cluster_stages_refuse_an_open_pause(self):
        self.pause.write_bytes(b"{}")
        for stage in operator.CLUSTER_STAGES:
            if stage != self.STAGE:
                with self.subTest(stage), self.assertRaisesRegex(operator.Stop, "Plan certificate-registration, which starts them again"):
                    self.setup.prerequisites(stage)
        for stage in ("infrastructure", "refresh", "credentials", "external-credentials", "github"):
            with self.subTest(stage), patch.object(self.setup.e, "external_sources", [("inference",)]), \
                    self.assertRaisesRegex(operator.Stop, "Plan certificate-registration, which starts them again"):
                self.setup.prerequisites(stage)
        # An approval that was already used takes another way.
        with patch.object(self.setup, "approval", return_value=({"record_id": "a" * 32}, Mock(exists=lambda: True))), \
                patch.object(self.setup, "resume") as resume, self.assertRaisesRegex(operator.Stop, "Plan certificate-registration"):
            self.setup.apply("certificate-issuance", self.record, "b" * 64)
        resume.assert_not_called()
        self.assertFalse(self.c.changes)
        # The pause of a cluster that was removed says nothing about its successor.
        self.pause.rename(self.pause.with_name(f"registration-pause-{SERVING_UID}.json"))
        self.setup.prerequisites("argocd")

    def test_controller_that_does_not_stop_ends_the_registration_with_its_cause(self):
        self.plan()
        self.c.stuck.add("cert-manager/cert-manager")
        with self.assertRaisesRegex(operator.Stop, "did not stop within 5 minutes.*controller cert-manager still has 2 replicas.*"
                                                   "pod cert-manager-0 still exists"):
            self.apply()
        self.assertGreaterEqual(self.now, operator.PAUSE_LIMIT)
        self.assertNotIn("register", self.c.changes)
        self.assert_resumed()

    def test_pause_waits_for_applications_and_webhooks(self):
        def compare(app):
            app["status"].update(sync={"status": "Unknown"}, conditions=[{"type": "ComparisonError", "message": "failed calling webhook"}])

        def rollout(pods):
            pods["external-secrets/external-secrets-operator-webhook"] = 0
        for name, change, reason in (
                ("not synced", lambda: compare(self.c.apps["infrastructure"]), "infrastructure is Unknown, not Synced. ComparisonError: failed calling webhook"),
                ("still syncing", lambda: self.c.apps["cert-manager"].update(operation={"sync": {}}), "running syncs did not end.*cert-manager still synchronizes"),
                ("webhook", lambda: rollout(self.c.pods), "webhook external-secrets-operator-webhook must run.*minimum availability")):
            with self.subTest(name):
                self.configure()
                self.plan()
                healthy = copy.deepcopy((self.c.apps, self.c.pods))
                change()
                scale = self.setup.resume_controllers

                def recover(*args, scale=scale, healthy=healthy, **options):
                    if not self.pause.exists():
                        return
                    for app, former in zip(self.c.apps.values(), healthy[0].values()):
                        app.update(status=former["status"])
                        app.pop("operation", None)
                    self.c.pods.update(healthy[1])
                    scale(*args, **options)
                with patch.object(self.setup, "resume_controllers", side_effect=recover), self.assertRaisesRegex(operator.Stop, reason):
                    self.apply()
                self.assertNotIn("register", self.c.changes)
                self.assert_resumed()

    def test_pause_that_cannot_end_stays_recorded(self):
        self.plan()

        def fail():
            self.c.stuck.add("external-secrets/external-secrets-operator")
            raise operator.Stop("The registration failed.")
        self.c.on_apply = fail
        with self.assertRaisesRegex(operator.Stop, r"(?s)^The registration failed\..*did not run again within 5 minutes.*external-secrets-operator has 0 "
                                                   "available replicas.*minimum availability.*still open.*registration-pause-"):
            self.apply()
        self.assertTrue(self.pause.exists())
        self.assertEqual(self.c.state()[0], self.before[0])
        self.c.stuck.clear()
        self.c.pods["external-secrets/external-secrets-operator"] = 1
        self.setup.prerequisites(self.STAGE)
        self.assert_resumed()

    def test_lost_connection_does_not_leave_the_controllers_stopped(self):
        self.plan()
        lost = []

        def connection(*args):
            if "register" in self.c.changes and args[0] == "kubectl" and len(lost) < 5:
                lost.append(args)
                raise operator.Settling("kubectl failed (exit 1).")
        self.c.failure = connection
        self.apply()
        self.assertEqual(len(lost), 5)
        self.assert_resumed()

    def killed_cleanup(self):
        """The command ends where it would end the pause. Without a pause it only looks for one."""
        def resume(*_, **options):
            if self.pause.exists():
                raise Killed
        return patch.object(self.setup, "resume_controllers", side_effect=resume)

    def interrupt(self, registered):
        """Kill the command during the pause, before or after the registration is confirmed."""
        self.plan()
        if not registered:
            self.c.on_apply = Mock(side_effect=Killed)
        with self.killed_cleanup(), self.assertRaises(Killed):
            self.apply()
        self.assertEqual(self.c.registered, registered)
        self.c.changes.clear()

    def test_pause_requires_held_sync_and_no_desired_replicas(self):
        for name, change, reason in (
                ("sync", lambda: self.c.apps["cert-manager"]["spec"]["syncPolicy"]["automated"].pop("enabled"), "sync of cert-manager is not held"),
                ("replicas", lambda: self.c.replicas.update({"cert-manager/cert-manager": 2}), "controller cert-manager is set to 2 replicas")):
            with self.subTest(name):
                self.configure()
                self.plan()

                def failure(*args, change=change):
                    if args[-1].endswith("/applications") and len(self.c.changes) == 8:
                        self.c.failure = lambda *_: None
                        change()
                self.c.failure = failure
                with self.assertRaisesRegex(operator.Stop, reason):
                    self.apply()
                self.assertNotIn("register", self.c.changes)

    def test_repeated_approval_starts_nothing_in_a_later_or_changed_site(self):
        def reached(**values):
            self.c.activation = {"generation": "generation-example", "candidate": {}, "ready": False} | values
        for name, change, reason in (
                ("issuance", reached, "already in the stage certificate-issuance"),
                ("cluster", lambda: reached(ready=True), "already in the stage cluster"),
                ("state", lambda: self.c.state_versions.update({"aws-cluster": "cluster-two"}), "changed since the approval"),
                ("root", lambda: self.c.root["spec"]["source"].update(targetRevision="4" * 40), "changed since the approval"),
                ("site values", lambda: self.c.root["spec"]["source"]["kustomize"].update(patches=[{"patch": "other"}]), "applied specification differs")):
            with self.subTest(name):
                self.configure()
                self.interrupt(registered=True)
                self.operator()
                change()
                with patch.object(self.setup, "restart_given_up_syncs") as restart, self.assertRaisesRegex(operator.Stop, reason):
                    self.apply()
                restart.assert_not_called()
                self.assertFalse(self.c.changes)
                self.assertTrue(self.pause.exists())
                self.pause.unlink()

    def test_write_that_arrives_after_its_interruption_is_undone(self):
        self.plan()
        automated = self.c.apps["root-aws"]["spec"]["syncPolicy"]["automated"]

        def late(*args):
            if "patch" in args:
                self.c.failure = arrive
                raise KeyboardInterrupt

        def arrive(*args):
            # The write lands behind the last look at the Applications before its request ends.
            if args[-1].endswith("/deployments") and self.now == operator.REQUEST_TIMEOUT:
                self.c.failure = lambda *_: None
                automated["enabled"] = False
        self.c.failure = late
        with self.assertRaises(KeyboardInterrupt):
            self.apply()
        self.assertEqual(self.c.changes, [("root-aws", True)])
        self.assertGreater(self.now, operator.REQUEST_TIMEOUT)
        self.assert_resumed()

    def test_change_right_before_the_pause_is_refused(self):
        self.plan()
        check, seen = self.setup.pausable_controllers, []

        def changed(path):
            seen.append(path)
            if len(seen) == 2:
                self.c.replicas["cert-manager/cert-manager"] = self.c.pods["cert-manager/cert-manager"] = 1
            return check(path)
        with patch.object(self.setup, "pausable_controllers", side_effect=changed), self.assertRaisesRegex(operator.Stop, "after the last check"):
            self.apply()
        self.assertFalse(self.c.changes)
        self.assertFalse(self.pause.exists())

    def test_replicas_that_something_else_changes_are_not_overwritten_repeatedly(self):
        key = "cert-manager/cert-manager"
        for value, attempts in ((1, 1), (0, 2)):
            with self.subTest(value=value):
                self.configure()
                self.interrupt(registered=False)

                def reconcile(*args, value=value):
                    if args[-1].endswith("/applications") and (key, 2) in self.c.changes:
                        self.c.replicas[key] = self.c.pods[key] = value
                self.c.failure = reconcile
                with self.assertRaisesRegex(operator.Stop, f"Something else changed {key}.*restore stopped"):
                    self.setup.prerequisites(self.STAGE)
                self.assertEqual(self.c.changes.count((key, 2)), attempts)
                self.assertTrue(self.pause.exists())
                self.pause.unlink()

    def test_confirmed_registration_with_a_remaining_lock_is_not_complete(self):
        self.interrupt(registered=True)
        self.c.lock = True
        self.operator()
        with self.assertRaisesRegex(operator.Stop, "confirmed and the controllers run again, but the registration lock remains.*Registration Lock"):
            self.apply()
        self.assert_resumed()
        self.assertFalse((self.record / "apply-completed").exists())
        self.c.lock = False
        self.apply()
        self.assertTrue((self.record / "apply-completed").exists())

    def test_launcher_waits_for_the_cleanup_of_an_interrupted_stage(self):
        process = Mock()
        process.wait.side_effect = [KeyboardInterrupt, KeyboardInterrupt, 1]
        with patch.object(operator.subprocess, "Popen", return_value=process), self.assertRaises(KeyboardInterrupt):
            operator.invoke_stage(self.environment, "apply", self.STAGE)
        self.assertEqual(process.wait.call_count, 3)
        process.kill.assert_not_called()

    def test_a_failed_kubectl_command_is_explained_without_its_text(self):
        private = "arn:aws:sts::111122223333:assumed-role/hunter2/session https://hunter2.eks.amazonaws.com"
        for text, reason in (
                (f'Error from server (Forbidden): pods is forbidden: User "{private}" cannot list', "The API server answered Forbidden."),
                (f"Error from server (NotFound): {private}", "The API server answered NotFound."),
                (f"Error from server: {private}", "The API server answered with an error."),
                (f"error: You must be logged in to the server ({private})", "The API server answered Unauthorized."),
                (f'Unable to connect to the server: Get "{private}": net/http: TLS handshake timeout', "The API server did not answer in time."),
                (f"Unable to connect to the server: dial tcp: lookup {private}: no such host", "The API server cannot be reached."),
                (f"The connection to the server {private} was refused", "The API server cannot be reached."),
                (f"The Keychain holds no {private}", "The Keychain holds no operator key."), (private, "")):
            failed = Mock(returncode=1, stdout=b"", stderr=f"{private}\n{text}\n{private}\n".encode())
            with self.subTest(text=text), patch.object(operator.subprocess, "run", return_value=failed), \
                    self.assertRaises(operator.Settling) as raised:
                operator.Commands(self.environment).run("kubectl", "patch", "pods")
            self.assertEqual(str(raised.exception).partition("(exit 1).")[2].strip(), reason)

    def test_repeated_approval_restarts_only_the_applied_spec(self):
        """The complete spec is compared, also when only the destination of an Application differs."""
        self.interrupt(registered=True)
        self.operator()
        # The fixture keeps the complete root apart from the list.
        self.c.apps["root-aws"]["metadata"].update(self.c.root["metadata"])
        self.c.apps["root-aws"]["spec"]["source"] = self.c.root["spec"]["source"]
        self.c.applied_root["spec"]["syncPolicy"] = copy.deepcopy(self.c.apps["root-aws"]["spec"]["syncPolicy"])
        self.c.apps["infrastructure"]["status"]["operationState"] = {"phase": "Failed"}
        self.c.apps["infrastructure"]["spec"]["destination"] = {"namespace": "elsewhere"}
        with patch.object(self.setup, "rendered_specs", return_value={"infrastructure": {}}) as rendered, \
                self.assertRaisesRegex(operator.Stop, r"live spec differs.*infrastructure \(.*destination.*No sync was started"):
            self.apply()
        rendered.assert_called_once()
        self.assert_resumed()
        self.assertFalse((self.record / "apply-completed").exists())

    def test_controllers_that_are_already_paused_are_refused(self):
        for name, change, reason in (
                ("hold", lambda: self.c.apps["root-aws"]["spec"]["syncPolicy"]["automated"].update(enabled=False), "Automated sync is off for root-aws"),
                ("removed", lambda: self.c.apps["infrastructure"]["spec"].update(syncPolicy={"automated": None}), "off for infrastructure"),
                ("stopped", lambda: self.c.replicas.update({"cert-manager/cert-manager": 0}), "already stopped: cert-manager/cert-manager"),
                ("unknown", lambda: (self.c.replicas.update({"cert-manager/other": 1}), self.c.pods.update({"cert-manager/other": 1})), "Expected exactly")):
            for planned in (False, True):
                with self.subTest(name, planned=planned):
                    self.configure()
                    if planned:
                        self.plan()
                    change()
                    with self.assertRaisesRegex(operator.Stop, reason):
                        self.apply() if planned else self.plan()
                    self.assertFalse(self.c.changes)
                    self.assertFalse((self.record / "apply-started").exists())

    def test_changes_of_others_during_an_open_pause_are_not_undone(self):
        self.interrupt(registered=False)
        # A restore holds infrastructure without its automated sync.
        self.c.apps["infrastructure"]["spec"]["syncPolicy"]["automated"] = None
        with self.assertRaisesRegex(operator.Stop, "(?s)Something else changed infrastructure.*still open"):
            self.setup.prerequisites(self.STAGE)
        self.assertFalse(self.c.changes)
        self.assertTrue(self.pause.exists())


class CommandTests(unittest.TestCase):
    """Real local processes. No test here starts the AWS CLI or kubectl."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ))
        for key in [key for key in os.environ if key.startswith("AWS_")]:
            del os.environ[key]

    def test_a_failed_tool_shows_only_its_own_refusal(self):
        commands = operator.Commands(None)
        tool = self.root / "tool.py"
        traceback = "import warnings\nwarnings.warn('hunter2')\nprint('Refused: hunter2', file=sys.stderr)\nraise ValueError('hunter2')"
        held = (f"sys.path.insert(0, {str(operator.TOOLS)!r})\nimport set_aws_revision as tool\ntry:\n"
                "    tool.require_not_held({'spec': {'syncPolicy': {'automated': {'enabled': False}}}})\n"
                "except RuntimeError as error:\n    sys.exit(f'Failed: {error}')")
        for source, shown in (
                ("sys.exit('Refused: The certificate differs.')", " The certificate differs."),
                ("print('hunter2', file=sys.stderr)\nsys.exit('Refused: The certificate differs.')", " The certificate differs."),
                ("sys.exit('AWS infrastructure plan rejected: Unexpected change.')", " AWS infrastructure plan rejected: Unexpected change."),
                ("sys.exit('Failed: No sync of a revision started within 300 seconds.')", " Failed: No sync of a revision started within 300 seconds."),
                ("sys.exit('Failed: kubectl patch failed: hunter2')", " Failed: kubectl patch failed"),
                (held, " Failed: Automated sync of root-aws is held off by a restore until it opens; no revision is deployed and no sync is started."),
                ("sys.exit('hunter2')", ""), (traceback, "")):
            tool.write_text("import sys\n" + source)
            with self.subTest(source=source), self.assertRaises(operator.CommandFailed) as raised:
                commands.run(sys.executable, "-B", str(tool), "argument")
            self.assertEqual(str(raised.exception), f"tool.py failed (exit 1).{shown}")
        # The marker of another program does not count.
        with self.assertRaises(operator.CommandFailed) as raised:
            commands.run("sh", "-c", "echo 'Refused: hunter2' >&2; exit 1")
        self.assertEqual(str(raised.exception), "sh -c failed (exit 1).")

    def test_the_certificate_verifier_names_its_refusal_to_the_setup(self):
        commands = operator.Commands(None)
        with self.assertRaisesRegex(operator.CommandFailed, r"^verify_aws_certificate.py failed \(exit 1\)\. Could not verify the certificate\."):
            commands.run(sys.executable, "-B", str(operator.TOOLS / "verify_aws_certificate.py"), "--environment", "dev", "--arn", "invalid",
                         "--version", "invalid", "--hostname", "invalid", "--trust-roots", str(self.root / "missing.pem"))

    def test_a_kubectl_read_without_an_answer_is_repeated(self):
        commands, answer = operator.Commands(None), Mock(returncode=0, stdout=b"{}", stderr=b"")
        hang = Mock(returncode=1, stdout=b"", stderr=b"Unable to connect to the server: context deadline exceeded "
                    b"(Client.Timeout exceeded while awaiting headers)\n")
        read = ("kubectl", "--kubeconfig", "path", "get", "pods")
        with patch.object(operator.subprocess, "run", side_effect=[hang, answer]) as run:
            self.assertEqual(commands.run(*read), b"{}")
        self.assertEqual([call.args[0][1] for call in run.call_args_list], ["--request-timeout=30s"] * 2)
        with patch.object(operator.subprocess, "run", return_value=hang) as run, \
                self.assertRaisesRegex(operator.Settling, "^kubectl get did not answer in 3 attempts.$"):
            commands.run(*read)
        self.assertEqual(run.call_count, 3)
        refusal, conflict = (Mock(returncode=1, stdout=b"", stderr=f"Error from server ({reason}): no\n".encode()) for reason in ("Forbidden", "Conflict"))
        patched = ("kubectl", "patch", "application", "name")
        for command, result, kind in ((patched, hang, operator.Settling), (patched, refusal, operator.Settling),
                                      (patched, conflict, operator.Conflict), (read, refusal, operator.Settling)):
            with self.subTest(command=command), patch.object(operator.subprocess, "run", return_value=result) as run, \
                    self.assertRaises(operator.Settling) as raised:
                commands.run(*command)
            self.assertEqual((run.call_count, type(raised.exception)), (1, kind))

    def test_a_traceback_of_a_tool_is_not_reported(self):
        for text, shown in (("Stopped: Reason.\n", "Stopped: Reason."), ("", ""),
                            ("Waiting.\nTraceback (most recent call last):\n  File\nValueError: hunter2\nhunter2", "Waiting."),
                            ("  + Exception Group Traceback (most recent call last):\n  | hunter2", "")):
            with self.subTest(text=text):
                self.assertEqual(operator.without_traceback(text), shown)


class PlanSafetyTests(unittest.TestCase):
    def setUp(self):
        for target, attribute in ((ctypes, "CDLL"), (operator.subprocess, "run"), (operator.subprocess, "call"),
                                  (operator.subprocess, "Popen"), (operator.os, "execve")):
            guard = patch.object(target, attribute, side_effect=AssertionError(f"Unexpected real {attribute}"))
            guard.start()
            self.addCleanup(guard.stop)

    def test_reject_destructive_actions_even_in_drift(self):
        for actions in (["delete"], ["delete", "create"], ["create", "delete"], ["forget"], ["create", "forget"]):
            with self.subTest(actions=actions):
                with self.assertRaisesRegex(operator.Stop, "Unsafe action"):
                    operator.safe_plan(plan(change(actions)), "infrastructure")
                with self.assertRaisesRegex(operator.Stop, "Unsafe action"):
                    operator.safe_plan(plan(drift=[change(actions)]), "refresh")

    def test_reject_state_moves_import_and_unexpected_bootstrap_changes(self):
        for item in (dict(change(["create"]), previous_address="elsewhere"),
                     {"address": "resource", "change": {"actions": ["no-op"], "importing": {"id": "test"}}}):
            with self.assertRaisesRegex(operator.Stop, "State move or import"):
                operator.safe_plan(plan(item), "infrastructure")
        with self.assertRaisesRegex(operator.Stop, "Helm release"):
            operator.safe_plan(plan(change(["create"])), "argocd")
        with self.assertRaisesRegex(operator.Stop, "Refresh must not change resources"):
            operator.safe_plan(plan(change(["update"])), "refresh")

    def test_root_bootstrap_and_existing_deployment_owned_fields(self):
        def check(change, *, live=None, stage="cluster-closed"):
            return operator.safe_plan(plan(change, initial_change()), stage, revision=REVISION, live_root=live)
        check(root_change())
        for invalid in (root_document("0" * 40), root_document(annotations={"troveplatform.org/web-digest": DIGEST})):
            with self.assertRaisesRegex(operator.Stop, "configured root"):
                check(root_change(after=invalid))
        with self.assertRaisesRegex(operator.Stop, "source is unknown"):
            check(root_change(unknown={"manifest": {"spec": {"source": {"targetRevision": True}}}}))
        live = root_document(annotations={"troveplatform.org/web-digest": DIGEST})
        provider = copy.deepcopy(live)
        provider["metadata"].pop("uid")
        provider["spec"]["source"]["helm"] = None
        provider["spec"]["sources"] = []
        planned = copy.deepcopy(provider)
        planned["spec"]["source"]["targetRevision"] = None
        planned["spec"]["source"]["kustomize"]["commonAnnotations"] = None
        unknown = {"object": {"spec": {"source": {"targetRevision": True, "kustomize": {"commonAnnotations": True}}}}}
        check(root_change(["update"], provider, planned, unknown, before_manifest=root_document(),
                          after_manifest=root_document()), live=live, stage="cluster")
        bad = copy.deepcopy(planned)
        bad["spec"]["source"]["repoURL"] = "changed"
        with self.assertRaisesRegex(operator.Stop, "deployment-owned"):
            check(root_change(["update"], provider, bad, unknown, before_manifest=root_document(),
                              after_manifest=root_document()), live=live, stage="cluster")
        with self.assertRaisesRegex(operator.Stop, "Unexpected unknown provider"):
            check(root_change(["update"], provider, planned, {"object": {"spec": {"source": {"repoURL": True}}}},
                              before_manifest=root_document(), after_manifest=root_document()), live=live, stage="cluster")
        with self.assertRaisesRegex(operator.Stop, "object is unknown"):
            check(root_change(["update"], provider, planned, {"object": True}, before_manifest=root_document(),
                              after_manifest=root_document()), live=live, stage="cluster")

    def test_initial_revision_must_be_established_in_helm_bootstrap(self):
        operator.safe_plan(plan(change(["create"], "helm_release.argocd"), initial_change(create=True)),
                           "argocd", revision=REVISION)
        with self.assertRaisesRegex(operator.Stop, "Establish the reviewed initial revision"):
            operator.safe_plan(plan(root_change(), initial_change(create=True)), "cluster-closed", revision=REVISION)
        with self.assertRaisesRegex(operator.Stop, "persisted bootstrap revision differs"):
            operator.safe_plan(plan(root_change(), initial_change(revision="9" * 40)), "cluster-closed", revision=REVISION)

    def test_no_change_plan_and_updates(self):
        self.assertEqual(operator.safe_plan(plan(), "infrastructure"), [])
        self.assertEqual(operator.safe_plan(dict(plan(initial_change()), complete=False), "argocd", revision=REVISION), [])
        self.assertEqual(operator.safe_plan(plan(change(["update"])), "infrastructure")[0]["actions"], ["update"])
        for key, value in (("errored", True), ("complete", False), ("deferred_changes", [{}])):
            with self.assertRaisesRegex(operator.Stop, "Incomplete or errored"):
                operator.safe_plan(dict(plan(), **{key: value}), "infrastructure")



class RecordTests(unittest.TestCase):
    def test_an_interrupted_write_leaves_no_record(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "approval.json"
            with patch.object(operator.os, "fsync", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                operator.exclusive_file(path, b"{}")
            self.assertEqual(list(path.parent.iterdir()), [])
            operator.exclusive_file(path, b"{}")
            with self.assertRaises(FileExistsError):
                operator.exclusive_file(path, b"other")
            self.assertEqual([(item.name, item.read_bytes()) for item in path.parent.iterdir()], [("approval.json", b"{}")])

    def test_an_interrupted_write_keeps_the_earlier_kubeconfig(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "kubeconfig.json").write_bytes(b"earlier")
            environment = Mock(private_api=False, work=work, cluster="trove-dev", role="deployer", region=REGION)
            setup = operator.Setup(environment, Mock())
            setup.cluster_endpoint = lambda values: {"endpoint": "https://api.example.test", "certificateAuthority": {"data": "ca"}}
            with patch.object(operator.os, "fsync", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                setup.kubeconfig({}, check=False)
            self.assertEqual([(item.name, item.read_bytes()) for item in work.iterdir()], [("kubeconfig.json", b"earlier")])
            self.assertIn(b"https://api.example.test", setup.kubeconfig({}, check=False).read_bytes())

    def test_names_the_changed_fields_of_the_configured_root(self):
        earlier = root_document()
        earlier["spec"]["syncPolicy"] = {"automated": {"prune": True}, "syncOptions": ["ServerSideApply=true"]}

        def changes(change, live=None):
            later, observed = copy.deepcopy(earlier), copy.deepcopy(earlier)
            change(later["spec"])
            (live or (lambda spec: None))(observed["spec"])
            item = root_change(["update"], before=observed, after=later, before_manifest=earlier)
            return operator.root_changes({"resource_changes": [item]})

        self.assertEqual(changes(lambda spec: spec["source"]["kustomize"].update(patches=[{"patch": "site"}])), [])
        self.assertEqual(changes(lambda spec: spec["syncPolicy"]["syncOptions"].append("Force=true")), ["spec.syncPolicy.syncOptions"])
        self.assertEqual(changes(lambda spec: spec.update(ignoreDifferences=[{"kind": "Secret"}])), ["spec.ignoreDifferences"])
        self.assertEqual(changes(lambda spec: spec["syncPolicy"].pop("automated")), ["spec.syncPolicy.automated.prune"])

        # The plan restores what someone changed on the live root. A pause and the candidate are no such change.
        def paused(spec):
            spec["syncPolicy"].pop("automated")
            spec["source"].update(targetRevision="c" * 40)
            spec["source"]["kustomize"].update(commonAnnotations={"troveplatform.org/revision": "c" * 40}, patches=[{"patch": "earlier"}])

        unchanged = lambda spec: None  # noqa: E731
        self.assertEqual(changes(unchanged, paused), [])
        # Only a pause may change the automated sync. The provider returns a removed policy with null members.
        for automated in (None, {"prune": None, "selfHeal": None}, {"prune": True, "enabled": False}, {"prune": True, "enabled": True}):
            self.assertEqual(changes(unchanged, lambda spec, value=automated: spec["syncPolicy"].update(automated=value)), [])
        for automated in ({"prune": False}, {"prune": False, "enabled": False}, {}):
            self.assertEqual(changes(unchanged, lambda spec, value=automated: spec["syncPolicy"].update(automated=value)),
                             ["spec.syncPolicy.automated.prune"])
        self.assertEqual(changes(unchanged, lambda spec: spec["syncPolicy"]["syncOptions"].extend(["Force=true", "Replace=true"])), ["spec.syncPolicy.syncOptions"])
        self.assertEqual(changes(unchanged, lambda spec: spec["source"].update(path="other")), ["spec.source.path"])
        self.assertEqual(changes(unchanged, lambda spec: spec.update(destination={"namespace": "other"})), ["spec.destination.namespace"])

    @unittest.skipUnless(shutil.which("kubectl"), "kubectl renders the overlay")
    def test_the_root_renders_the_specs_of_its_children(self):
        def run(*args):
            return subprocess.run(args, cwd=operator.REPO, capture_output=True, check=True).stdout

        root = archive_snapshot("12345678-1234-4234-8234-123456789abc")["kubernetes_manifest.root"]["values"]["manifest"]
        source = root["spec"]["source"]
        digests = {name: "sha256:" + digit * 64 for name, digit in zip(operator.set_aws_revision.DIGESTS, "1234")}
        source["kustomize"].update(operator.set_aws_revision.patch(
            "b" * 40, digests, "sha256:" + "7" * 64)["spec"]["source"]["kustomize"])
        source["targetRevision"] = "HEAD"
        found = operator.Setup(Mock(), Mock(run=run)).rendered_specs(root)
        self.assertLessEqual({"infrastructure", "apps", "traefik"}, found.keys())
        self.assertEqual(found["apps"]["destination"], {"namespace": "trove", "server": "https://kubernetes.default.svc"})
        self.assertEqual(found["apps"]["syncPolicy"]["automated"], {"prune": True, "selfHeal": True})
        self.assertIn("syncOptions", found["apps"]["syncPolicy"])
        apps = found["apps"]["source"]
        self.assertEqual((apps["path"], apps["targetRevision"]), ("TroveInfrastructure/apps/closed", "b" * 40))
        self.assertEqual(apps["kustomize"]["images"], [f"{operator.set_aws_revision.CANDIDATE[name][1]}@{digest}" for name, digest in digests.items()])
        self.assertEqual(apps["kustomize"]["commonAnnotations"], {"troveplatform.org/fhir-validator-identity": "sha256:" + "7" * 64})
        self.assertEqual(found["traefik"]["sources"][1]["targetRevision"], "b" * 40)


if __name__ == "__main__":
    unittest.main()
