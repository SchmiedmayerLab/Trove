# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

"""Synthetic certificates and simulated operator commands only."""

import base64
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_aws_certificate import ARN, HOST, V1, issue
import bootstrap_aws_certificate as tool
import certificate_publisher_identity as identity


ACCOUNT, REGION = "111122223333", "us-west-2"
CLUSTER, ROLE = "trove-dev", "trove-dev-deployer"
PUBLISHER_ID, OLD_PUBLISHER_ID = "AROA" + "1" * 17, "AROA" + "2" * 17
OIDC = f"oidc.eks.{REGION}.amazonaws.com/id/EXAMPLE"
PUBLISHER_ROLE = identity.publisher_role_name("dev", "dev-1", OIDC)
PUBLISHER_ARN = f"arn:aws:iam::{ACCOUNT}:role/{PUBLISHER_ROLE}"
SYSTEM, NAMESPACE, ISSUANCE, TARGET, OTHER = [f"{n:08d}-1234-1234-1234-123456789012" for n in range(1, 6)]
JOB_NAME = "first-use-dev-1"
JOB_UID = "00000006-1234-1234-1234-123456789012"
POD_UID = "00000007-1234-1234-1234-123456789012"
IMAGE = "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "a" * 64
CONFIG_DIGEST = "sha256:" + "c" * 64
PLATFORM_DIGEST = "sha256:" + "d" * 64
RUNTIME_MANIFEST = json.dumps({"schemaVersion": 2, "config": {"digest": CONFIG_DIGEST}}).encode()
RUNTIME_DIGEST = "sha256:" + hashlib.sha256(RUNTIME_MANIFEST).hexdigest()
NODE = "ip-10-0-0-1.example.org"
BASE = ["--environment", "dev", "--hostname", HOST, "--account", ACCOUNT, "--region", REGION]
ARGS = BASE + ["--arn", ARN, "--generation", "dev-1", "--cluster-uid", SYSTEM, "--kubeconfig", "config", "--publisher-role-id", PUBLISHER_ID]
EMPTY = ARGS + ["--first-use"]
CREATE = BASE + ["--create-store", "--first-use"]
ENV = dict(AWS_REGION=REGION, AWS_DEFAULT_REGION=REGION, TROVE_ENVIRONMENT="dev", AWS_SESSION_TOKEN="test",
           AWS_CONFIG_FILE=os.devnull, AWS_SHARED_CREDENTIALS_FILE=os.devnull)


def resource(kind, name, uid):
    return {"kind": kind, "apiVersion": "v1", "metadata": {"name": name, "uid": uid, "resourceVersion": "1"}}


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        ca = issue("Bootstrap CA", -20, 40)
        self.pem = ca[1].public_bytes(serialization.Encoding.PEM)
        self.pair = issue(HOST, -1, 20, ca)
        self.encoded = {k: base64.b64encode(v.encode()).decode() for k, v in self.pair.items()}
        leaf = x509.load_pem_x509_certificate(self.pair["tls.crt"].encode())
        fingerprint = leaf.fingerprint(hashes.SHA256()).hex()
        self.pin_base = ARGS + ["--version", V1, "--fingerprint", fingerprint, "--trust-roots", "roots"]
        authorization = dict(environment="dev", account=ACCOUNT, region=REGION, hostname=HOST, arn=ARN, generation="dev-1",
                             cluster_uid=SYSTEM, version=V1, fingerprint=fingerprint, publisher_role_id=PUBLISHER_ID,
                             authorization="register-retained-unregistered-certificate")
        self.records = {"authorization": json.dumps(authorization).encode(),
                        "candidate": json.dumps({"schemaVersion": 1, "sourceRevision": "1" * 40, "run": "1", "attempt": "1",
                            "tag": "sha-" + "1" * 40 + "-1-1", "images": {"server": {
                            "repository": tool.SERVER_REPOSITORY, "digest": IMAGE.split("@")[1],
                            "platforms": {"amd64": PLATFORM_DIGEST}}}}).encode(),
                        "platform": json.dumps({"digest": PLATFORM_DIGEST, "manifests": [
                            {"platform": {"os": "linux", "architecture": "amd64"}, "digest": RUNTIME_DIGEST}]}).encode(),
                        "runtime": RUNTIME_MANIFEST}
        self.auth = ["--retained-authorization", "authorization", "--retained-authorization-sha256",
                     hashlib.sha256(self.records["authorization"]).hexdigest()]
        self.pin = ARGS + self.auth + self.pin_base[len(ARGS):]
        self.caller = {"Account": ACCOUNT, "Arn": f"arn:aws:sts::{ACCOUNT}:assumed-role/{ROLE}/test"}
        self.eks = {"arn": f"arn:aws:eks:{REGION}:{ACCOUNT}:cluster/{CLUSTER}", "name": CLUSTER,
                    "status": "ACTIVE", "endpoint": "https://eks.example.org", "certificateAuthority": {"data": "public"},
                    "identity": {"oidc": {"issuer": "https://" + OIDC}},
                    "resourcesVpcConfig": {"endpointPublicAccess": True, "endpointPrivateAccess": True}}
        auth = {"apiVersion": "client.authentication.k8s.io/v1beta1", "command": "aws",
                "args": ["eks", "get-token", "--region", REGION, "--cluster-name", CLUSTER, "--output", "json"]}
        self.config = {"apiVersion": "v1", "kind": "Config", "current-context": CLUSTER,
                       "clusters": [{"name": CLUSTER, "cluster": {"server": self.eks["endpoint"], "certificate-authority-data": "public"}}],
                       "contexts": [{"name": CLUSTER, "context": {"cluster": CLUSTER, "user": ROLE}}],
                       "users": [{"name": ROLE, "user": {"exec": auth}}]}
        self.info = {"Name": tool.NAME, "ARN": ARN}
        self.tags = {"Environment": "dev", "Hostname": HOST, "managed-by": "external-secrets"}
        self.versions = {V1: ["AWSCURRENT"]}
        self.dates = {V1: "2026-12-01T10:00:00+00:00"}
        self.resources = {"kube-system": resource("Namespace", "kube-system", SYSTEM)}
        self.node = {"metadata": {"name": NODE, "uid": OTHER, "labels": {
            "kubernetes.io/os": "linux", "kubernetes.io/arch": "amd64"}},
            "status": {"nodeInfo": {"operatingSystem": "linux", "architecture": "amd64"}}}
        self.custom = {}
        self.jobs, self.pods, self.deployments = [], [], []
        self.legacy_pods, self.apps = [], {}
        self.cron = None
        self.lock = None
        self.lock_events = []
        self.reader_action = "secretsmanager:GetSecretValue"
        self.publisher_role = {
            "RoleName": PUBLISHER_ROLE, "Arn": PUBLISHER_ARN, "RoleId": PUBLISHER_ID, "Path": "/",
            "AssumeRolePolicyDocument": identity.publisher_trust(ACCOUNT, OIDC),
            "PermissionsBoundary": {"PermissionsBoundaryArn": f"arn:aws:iam::{ACCOUNT}:policy/trove-dev-boundary"},
        }
        self.publisher_policy = identity.publisher_policy(ARN, "dev", HOST, "dev-1")
        self.store_policy = identity.retained_policy(ARN, "dev", PUBLISHER_ID)
        self.events, self.changes, self.intent_changes = [], [], []
        self.interrupt = lambda event: None
        self.enterContext(patch.dict(os.environ, ENV, clear=True))
        self.enterContext(patch.object(Path, "read_bytes", lambda path: self.pem if str(path) == "roots"
                                      else self.records.get(str(path), json.dumps(self.config).encode())))
        self.enterContext(patch.object(tool.subprocess, "run", self.simulate))

    def simulate(self, command, *, input, pass_fds, **options):
        self.assertTrue(options["capture_output"])
        self.assertFalse(options["check"])
        self.safe(str(command))
        if command[0] == "aws":
            self.assertIsNone(input)
            self.assertEqual(command[1:5], ["--region", REGION, "--output", "json"])
            result = self.aws(*command[5:])
        else:
            self.assertEqual(command[:4], ["kubectl", "--kubeconfig", f"/dev/fd/{pass_fds[0]}", "--request-timeout=20s"])
            self.assertEqual(json.loads(os.read(pass_fds[0], 4096)), self.config)
            result = self.kube(command[4:-2], json.loads(input) if input else None)
        return SimpleNamespace(returncode=0, stdout=json.dumps(result).encode() if result is not None else b"")

    def aws(self, service, operation, *args):
        self.events.append(operation)
        self.interrupt(operation)
        if service == "s3api":
            return self.s3(operation, *args)
        if "--secret-id" in args:
            self.assertEqual(args[args.index("--secret-id") + 1], ARN)
        if operation == "list-secrets":
            return {"SecretList": [{"Name": tool.NAME}] if self.tags else []}
        if operation in ("create-secret", "tag-resource"):
            values = {tag["Key"]: tag["Value"] for tag in json.loads(args[-1])}
            self.tags.update(values)
            if tool.INTENT in values:
                self.intent_changes.append(values[tool.INTENT])
                self.interrupt("intent-tagged")
            else:
                self.changes.append(operation)
                self.interrupt("tagged")
            return self.info if operation == "create-secret" else None
        if operation == "get-secret-value":
            version = args[-3]
            self.assertEqual(args[-4:], ("--version-id", version, "--version-stage", "AWSCURRENT"))
            return dict(self.info, VersionId=version, VersionStages=self.versions[version], SecretString=json.dumps(self.pair))
        if "--role-name" in args and args[args.index("--role-name") + 1] == PUBLISHER_ROLE:
            return {
                "get-role": {"Role": self.publisher_role},
                "list-role-policies": {"PolicyNames": ["certificate-publisher"], "IsTruncated": False},
                "list-attached-role-policies": {"AttachedPolicies": [], "IsTruncated": False},
                "get-role-policy": {"RoleName": PUBLISHER_ROLE, "PolicyName": "certificate-publisher",
                                    "PolicyDocument": self.publisher_policy},
            }[operation]
        return {
            "get-caller-identity": self.caller, "describe-cluster": {"cluster": self.eks},
            "describe-secret": dict(self.info, Tags=json.loads(tool.tags(self.tags)), VersionIdsToStages=self.versions),
            "list-secret-version-ids": dict(self.info, Versions=[
                {"VersionId": k, "VersionStages": v, "CreatedDate": self.dates[k]} for k, v in self.versions.items()]),
            "list-attached-role-policies": {"AttachedPolicies": []}, "list-role-policies": {"PolicyNames": ["secret-reader"]},
            "get-role-policy": {"RoleName": "trove-dev-secret-reader", "PolicyName": "secret-reader",
                                "PolicyDocument": {"Statement": [{"Action": self.reader_action, "Effect": "Allow"}]}},
            "get-resource-policy": dict(self.info, ResourcePolicy=json.dumps(self.store_policy)),
        }[operation]

    def s3(self, operation, *args):
        self.assertEqual(args[:4], ("--bucket", f"{CLUSTER}-tofu-state-{ACCOUNT}", "--expected-bucket-owner", ACCOUNT))
        if operation == "get-bucket-versioning":
            return {"Status": "Enabled"}
        if operation == "get-bucket-location":
            return {"LocationConstraint": REGION}
        self.assertEqual(args[4:6], ("--key", tool.LOCK_KEY))
        self.lock_events.append(operation)
        if operation == "put-object":
            self.assertEqual(args[6:8], ("--if-none-match", "*"))
            if self.lock is not None:
                raise tool.Refused("Lock held")
            with open(args[9], "rb") as body:
                token = body.read().decode()
            self.assertEqual(json.loads(args[11]), {"owner": token})
            self.lock = {"ETag": '"' + hashlib.md5(token.encode()).hexdigest() + '"', "VersionId": token,
                         "Metadata": {"owner": token}}
            return self.lock.copy()
        if operation == "head-object":
            return copy.deepcopy(self.lock)
        self.assertEqual(operation, "delete-object")
        self.assertEqual(args[6:], ("--if-match", self.lock["ETag"]))
        self.lock = None
        return {"DeleteMarker": True, "VersionId": "marker"}

    def kube(self, args, body):
        if args[0] == "get":
            self.assertIsNone(body)
            if args[1] == "crd":
                return {} if args[2] in self.custom else None
            if args[1] == "cronjobs":
                return {"items": [self.cron] if self.cron else []}
            if args[1] == "jobs":
                return {"items": self.jobs}
            if args[1] == "pods":
                return {"items": self.pods if args[3] == "trove" else self.legacy_pods}
            if args[1] == "deployments":
                return {"items": self.deployments}
            if args[1] == "application":
                return self.apps.get(args[2])
            if args[1] == "node":
                return self.node
            if args[1] in self.custom:
                return {"items": self.custom[args[1]]}
            self.interrupt("read " + args[2])
            return self.resources.get(args[2])
        self.assertIn(args[0], ("create", "patch"))
        if args[0] == "create":
            self.assertEqual(args[-2:], ["-f", "-"])
            name = body["metadata"]["name"]
            self.assertNotIn(name, self.resources)
            uid = {"trove": NAMESPACE, tool.ISSUED: ISSUANCE, tool.SERVING: TARGET}[name]
            body["metadata"].update(uid=uid, resourceVersion="1")
            self.resources[name] = body
        else:
            name = tool.SERVING
            self.assertEqual(args[-1], "--patch-file=/dev/stdin")
            self.assertEqual(list(body), ["metadata"])
            meta = self.resources[name]["metadata"]
            for key in ("resourceVersion", "uid"):
                self.assertEqual(meta[key], body["metadata"][key])
            meta.update(annotations={k: v for k, v in body["metadata"]["annotations"].items() if v}, resourceVersion="2")
        self.changes.append(name)
        receipt = copy.deepcopy(self.resources[name])
        self.interrupt("wrote " + name)
        return receipt

    def safe(self, text):
        if any(v in text for v in (*self.encoded.values(), *self.pair.values(), "PRIVATE KEY", "BEGIN CERTIFICATE")):
            self.fail("Certificate or private material disclosed")

    def call(self, args, approval=None, *, refused=False):
        command = ["plan", *args] if approval is None else ["apply", *args, "--approve", approval]
        with patch.object(sys, "stdout", io.StringIO()) as out, patch.object(sys, "stderr", io.StringIO()) as err:
            try:
                tool.main(command)
            except SystemExit as failure:
                self.safe(str(failure) + err.getvalue() + out.getvalue())
                if refused:
                    self.assertFalse(out.getvalue())
                    return
                self.fail(str(failure))
            self.safe(err.getvalue() + out.getvalue())
            self.assertFalse(refused)
            return json.loads(out.getvalue())

    def apply(self, args):
        before = self.changes.copy()
        plan = self.call(args)
        self.assertEqual(before, self.changes)
        return self.call(args, plan["plan_sha256"])

    def resume(self, args):
        return args + ["--resume-intent", self.tags[tool.INTENT]]

    def test_recovery_and_exact_retry(self):
        record = self.apply(self.pin)
        self.assertEqual(self.changes, ["trove", tool.ISSUED, tool.SERVING, "tag-resource"])
        self.assertIsNone(self.lock)
        self.assertEqual(self.lock_events[0], "put-object")
        self.assertEqual(self.lock_events[-1], "delete-object")
        self.assertEqual(record["registration"], dict(ActiveGeneration="dev-1", ClusterUID=SYSTEM,
                                                     ServingSecretUID=TARGET, ServingBootstrap="ready"))
        self.assertEqual(record[tool.ISSUED]["uid"], ISSUANCE)
        self.assertEqual(len(record["actions"]), 6)
        self.assertEqual(len(self.intent_changes), 2)
        self.assertEqual(self.resources[tool.SERVING]["metadata"]["annotations"], {tool.GENERATION: "dev-1", tool.VERSION: V1})
        self.assertTrue(self.resources[tool.ISSUED]["data"] == self.resources[tool.SERVING]["data"] == self.encoded)
        self.assertEqual(self.apply(self.pin)["actions"], [])
        self.assertEqual(len(self.changes), 4)

    def test_first_use_then_confirm_published_pair(self):
        self.versions = {}
        self.tags = {}
        self.assertEqual(self.apply(CREATE)["arn"], ARN)
        self.call(CREATE, refused=True)
        self.assertEqual(self.apply(EMPTY)["registration"]["ServingBootstrap"], "empty")
        self.assertEqual(self.tags[tool.INTENT], f"registered:dev-1:{SYSTEM}:{TARGET}:empty")
        self.assertNotIn("get-secret-value", self.events)
        self.assertEqual(self.resources[tool.SERVING]["metadata"]["annotations"], {tool.GENERATION: "dev-1"})
        self.assertEqual(self.resources[tool.SERVING]["data"], {"tls.crt": "", "tls.key": ""})
        self.apply(EMPTY)
        version, pin = self.published()
        self.call(EMPTY, refused=True)
        self.resources[tool.ISSUED]["data"] = self.encoded
        self.call(pin, refused=True)
        self.resources[tool.SERVING]["data"] = self.encoded
        self.call(pin, refused=True)
        self.resources[tool.SERVING]["metadata"]["annotations"][tool.VERSION] = version
        self.assertEqual(self.apply(pin)["registration"]["ServingBootstrap"], "ready")
        self.assertEqual(self.tags[tool.INTENT], f"registered:dev-1:{SYSTEM}:{TARGET}:ready")
        self.assertEqual(self.changes.count("tag-resource"), 2)
        self.apply(pin)

    def published(self, version=None):
        version = version or hashlib.sha256("\n".join((ARN, HOST, "first-use", self.pair["tls.crt"])).encode()).hexdigest()
        self.versions = {version: ["AWSCURRENT"]}
        self.dates[version] = "2026-12-01T10:00:00+00:00"
        env = [{"name": name, "value": value} for name, value in {"TROVE_ENVIRONMENT": "dev", "TROVE_TLS_HOSTNAME": HOST,
               "TROVE_TLS_SECRET_ARN": ARN, "TROVE_TLS_ACTIVE_GENERATION": "dev-1", "AWS_REGION": REGION}.items()]
        template = {"serviceAccountName": tool.PUBLISHER, "restartPolicy": "Never",
                    "containers": [{"name": "publish-certificate", "image": IMAGE, "command": tool.COMMAND,
                                    "imagePullPolicy": "Always", "env": env}]}
        self.cron = {"metadata": {"name": tool.PUBLISHER, "uid": OTHER, "resourceVersion": "1"}, "spec": {
            "suspend": True, "jobTemplate": {"spec": {"template": {"spec": copy.deepcopy(template)}}}}}
        template["containers"][0]["command"] = tool.COMMAND + ["--first-use"]
        self.jobs = [{"metadata": {"name": JOB_NAME, "uid": JOB_UID, "resourceVersion": "1"},
                      "spec": {"template": {"spec": copy.deepcopy(template)}},
                      "status": {"succeeded": 1, "conditions": [{"type": "Complete", "status": "True"}]}}]
        env.extend([{"name": "AWS_ROLE_ARN", "value": PUBLISHER_ARN},
                    {"name": "AWS_WEB_IDENTITY_TOKEN_FILE", "value": "/var/run/secrets/eks.amazonaws.com/serviceaccount/token"}])
        template["nodeName"] = NODE
        self.pods = [{"metadata": {"uid": POD_UID, "resourceVersion": "1", "ownerReferences": [
            {"uid": JOB_UID, "kind": "Job", "name": JOB_NAME, "controller": True}]}, "spec": template,
            "status": {"phase": "Succeeded", "containerStatuses": [
                {"name": "publish-certificate", "imageID": tool.SERVER_REPOSITORY + "@" + RUNTIME_DIGEST, "restartCount": 0,
                 "state": {"terminated": {"exitCode": 0}}}]}}]
        pin = [version if item == V1 else item for item in self.pin_base]
        return version, pin + ["--first-use-job", JOB_NAME, "--first-use-job-uid", JOB_UID, "--server-image", IMAGE,
                               "--candidate", "candidate", "--candidate-sha256", hashlib.sha256(self.records["candidate"]).hexdigest(),
                               "--server-platform", "linux/amd64", "--server-platform-record", "platform",
                               "--server-platform-record-sha256", hashlib.sha256(self.records["platform"]).hexdigest()]

    def first_use_publication(self, version=None):
        self.versions = {}
        self.apply(EMPTY)
        version, pin = self.published(version)
        self.resources[tool.ISSUED]["data"] = self.encoded
        self.resources[tool.SERVING]["data"] = self.encoded
        self.resources[tool.SERVING]["metadata"]["annotations"][tool.VERSION] = version
        return pin

    def test_first_use_requires_deterministic_version_even_with_valid_pair_and_job(self):
        pin = self.first_use_publication(V1)
        self.call(pin, refused=True)
        self.assertEqual(self.tags["ServingBootstrap"], "empty")

    def test_first_use_requires_exact_completed_job_and_no_pending_attempt(self):
        pin = self.first_use_publication()
        self.call(pin[:len(self.pin_base)], refused=True)
        job, pod = self.jobs[0], self.pods[0]
        container = job["spec"]["template"]["spec"]["containers"][0]
        for target, wrong in (
            (job["metadata"], {"uid": OTHER}),
            (job["metadata"], {"ownerReferences": [{"kind": "CronJob", "name": tool.PUBLISHER}]}),
            (job["status"], {"active": 1}),
            (job["status"], {"failed": 1}),
            (job["status"], {"uncountedTerminatedPods": {"failed": [OTHER]}}),
            (job["status"], {"conditions": job["status"]["conditions"] + [{"type": "Failed", "status": "True"}]}),
            (job["status"], {"conditions": [{"type": "Failed", "status": "True"}]}),
            (container, {"command": tool.COMMAND}),
            (container, {"image": IMAGE[:-1] + "b"}),
            (self.cron["spec"], {"suspend": False}),
            (pod["status"], {"phase": "Running"}),
            (pod["status"]["containerStatuses"][0], {"restartCount": 1}),
            (pod["spec"]["containers"][0], {"command": tool.COMMAND}),
            (pod["metadata"], {"ownerReferences": []}),
        ):
            with self.subTest(wrong=wrong), patch.dict(target, wrong):
                self.call(pin, refused=True)
        active = copy.deepcopy(job)
        active["metadata"].update(name="other", uid=OTHER)
        active["status"] = {"active": 1}
        self.jobs.append(active)
        self.call(pin, refused=True)
        self.jobs.pop()
        other_pod = copy.deepcopy(pod)
        other_pod["status"]["phase"] = "Pending"
        self.pods.append(other_pod)
        self.call(pin, refused=True)
        self.pods.pop()
        self.assertEqual(self.tags["ServingBootstrap"], "empty")
        self.apply(pin)

    def test_first_use_rejects_other_terminal_publisher_attempts(self):
        pin = self.first_use_publication()
        for outcome, phase in (("Complete", "Succeeded"), ("Failed", "Failed")):
            job = copy.deepcopy(self.jobs[0])
            job["metadata"].update(name="other", uid=OTHER)
            job["status"] = {"conditions": [{"type": outcome, "status": "True"}]}
            pod = copy.deepcopy(self.pods[0])
            pod["metadata"].update(uid=OTHER, ownerReferences=[])
            pod["status"]["phase"] = phase
            for collection, extra in ((self.jobs, job), (self.pods, pod)):
                with self.subTest(phase=phase, kind=extra["metadata"].get("name", "pod")):
                    collection.append(extra)
                    self.call(pin, refused=True)
                    collection.pop()
        job["spec"]["template"]["spec"] = {"containers": []}
        job["metadata"]["ownerReferences"] = [{"kind": "CronJob", "name": tool.PUBLISHER}]
        self.jobs.append(job)
        self.call(pin, refused=True)
        self.jobs.pop()
        self.assertEqual(self.tags["ServingBootstrap"], "empty")
        self.assertEqual(self.apply(pin)["registration"]["ServingBootstrap"], "ready")
        self.assertEqual(self.apply(pin)["actions"], [])

    def test_runtime_digest_must_match_the_verified_selected_platform(self):
        pin = self.first_use_publication()
        status = self.pods[0]["status"]["containerStatuses"][0]
        for image_id in (IMAGE, tool.SERVER_REPOSITORY + "@sha256:" + "f" * 64,
                         tool.SERVER_REPOSITORY + "@" + CONFIG_DIGEST,
                         "another.example.org/server@" + RUNTIME_DIGEST):
            with self.subTest(image_id=image_id), patch.dict(status, {"imageID": image_id}):
                self.call(pin, refused=True)
        with patch.dict(self.node["status"]["nodeInfo"], {"architecture": "arm64"}):
            self.call(pin, refused=True)
        with patch.dict(self.node["metadata"]["labels"], {"kubernetes.io/arch": "arm64"}):
            self.call(pin, refused=True)
        with patch.dict(self.records, {"platform": self.records["platform"] + b" "}):
            self.call(pin, refused=True)
        with patch.dict(self.records, {"runtime": RUNTIME_MANIFEST + b" "}):
            self.call(pin + ["--server-runtime-manifest", "runtime"], refused=True)
        status["imageID"] = "containerd://" + CONFIG_DIGEST
        ready = self.apply(pin + ["--server-runtime-manifest", "runtime"])
        self.assertEqual(ready["publication"]["pod_image_digest"], CONFIG_DIGEST)
        self.assertEqual(ready["publication"]["node_platform"], "linux/amd64")

    def test_missing_registration_cannot_reuse_generation_annotated_targets(self):
        self.apply(self.pin)
        before = list(self.changes)
        for key in tool.REGISTRATION | {tool.INTENT}:
            self.tags.pop(key, None)
        self.call(self.pin, refused=True)
        self.call(self.pin_base, refused=True)
        self.assertEqual(self.changes, before)

    def test_missing_intent_cannot_verify_or_recreate_registration(self):
        self.apply(self.pin)
        self.tags.pop(tool.INTENT)
        self.events.clear()
        self.call(self.pin, refused=True)
        self.call(self.pin_base, refused=True)
        self.assertNotIn("get-secret-value", self.events)
        self.assertNotIn("tag-resource", self.events)

    def test_lost_first_use_registration_refuses_even_matching_published_pair(self):
        pin = self.first_use_publication()
        before = list(self.changes)
        for key in tool.REGISTRATION | {tool.INTENT}:
            self.tags.pop(key, None)
        self.call(pin[:len(self.pin_base)], refused=True)
        self.call(pin, refused=True)
        self.assertEqual(self.changes, before)

    def test_populated_unregistered_without_target_needs_exact_retained_authorization(self):
        self.call(self.pin_base, refused=True)
        self.assertFalse(self.changes)
        self.assertFalse(self.intent_changes)
        self.apply(self.pin)

    def test_competing_registrar_cannot_enter_or_unlock(self):
        plan = self.call(self.pin)["plan_sha256"]
        self.lock = {"ETag": '"competitor"', "VersionId": "other-version", "Metadata": {"owner": "other"}}
        self.call(self.pin, plan, refused=True)
        self.assertEqual(self.lock["Metadata"], {"owner": "other"})
        self.assertNotIn("delete-object", self.lock_events)
        self.assertFalse(self.changes)

    def test_state_change_after_lock_acquisition_requires_reconciliation(self):
        plan = self.call(self.pin)["plan_sha256"]
        def changed(event):
            if event == "put-object":
                self.resources["kube-system"]["metadata"]["uid"] = OTHER
        self.interrupt = changed
        self.call(self.pin, plan, refused=True)
        self.assertIsNotNone(self.lock)
        self.assertNotIn("delete-object", self.lock_events)
        self.assertFalse(self.changes)

    def test_unversioned_or_wrong_region_state_bucket_refused(self):
        old = self.s3
        for operation, result in (("get-bucket-versioning", {"Status": "Suspended"}),
                                  ("get-bucket-location", {"LocationConstraint": "us-east-1"})):
            with patch.object(self, "s3", side_effect=lambda op, *args: result if op == operation else old(op, *args)):
                self.call(self.pin, refused=True)
        self.assertFalse(self.lock_events)
        self.assertFalse(self.changes)

    def test_first_use_job_change_after_approval_refused(self):
        pin = self.first_use_publication()
        plan = self.call(pin)["plan_sha256"]
        self.pods[0]["metadata"]["resourceVersion"] = "2"
        self.call(pin, plan, refused=True)
        self.assertEqual(self.tags["ServingBootstrap"], "empty")
        self.assertIsNone(self.lock)

    def test_interrupted_first_use_readiness_requires_the_original_proof(self):
        pin = self.first_use_publication()
        original = f"registered:dev-1:{SYSTEM}:{TARGET}:empty"
        self.assertEqual(self.tags[tool.INTENT], original)
        self.custom["certificates.cert-manager.io"] = [{"metadata": {"name": "trove-main-tls-cert"},
            "spec": {"secretName": tool.ISSUED, "dnsNames": [HOST], "issuerRef": {
                "name": "letsencrypt-prod", "kind": "ClusterIssuer", "group": "cert-manager.io"}}}]
        with patch.dict(self.tags, {"ServingBootstrap": "ready"}):
            self.call(pin, refused=True)
            self.call(pin[:len(self.pin_base)], refused=True)
        plan = self.call(pin)
        pending = plan["intent_pending"]
        self.assertRegex(pending, r"^ready:[0-9a-f]{64}$")
        def stop(event):
            if event == "intent-tagged":
                raise ValueError("Lost readiness intent acknowledgment")
        self.interrupt = stop
        self.call(pin, plan["plan_sha256"], refused=True)
        self.assertEqual(self.tags["ServingBootstrap"], "empty")
        self.assertEqual(self.tags[tool.INTENT], pending)
        self.assertIsNotNone(self.lock)
        self.lock = None  # Independently reconciled.
        self.interrupt = lambda event: None
        self.call(pin, refused=True)
        retry = self.resume(pin)
        plan = self.call(retry)
        # Registration succeeds but the succeeding publication check fails.
        self.interrupt = lambda event: self.pods[0]["metadata"].update(uid=OTHER) if event == "tagged" else None
        self.call(retry, plan["plan_sha256"], refused=True)
        self.assertEqual(self.tags["ServingBootstrap"], "ready")
        self.assertEqual(self.tags[tool.INTENT], pending)
        self.assertIsNotNone(self.lock)
        self.lock = None  # Independently reconciled.
        self.interrupt = lambda event: None
        self.call(pin, refused=True)
        self.call(self.resume(pin[:len(self.pin_base)]), refused=True)
        self.call(retry, refused=True)  # Different successful Pod UID, same pair.
        self.pods[0]["metadata"]["uid"] = POD_UID
        with patch.dict(self.jobs[0]["metadata"], {"resourceVersion": "2"}):
            self.call(retry, refused=True)
        with patch.dict(self.resources[tool.ISSUED]["metadata"], {"uid": OTHER}):
            self.call(retry, refused=True)
        reformatted = self.records["candidate"] + b" "
        alternate = retry.copy()
        alternate[alternate.index("--candidate-sha256") + 1] = hashlib.sha256(reformatted).hexdigest()
        with patch.dict(self.records, {"candidate": reformatted}):
            self.call(alternate, refused=True)
        self.assertEqual(self.tags[tool.INTENT], pending)
        ready = self.apply(retry)
        self.assertEqual(ready["intent"], f"registered:dev-1:{SYSTEM}:{TARGET}:ready")
        self.assertEqual(self.call(pin[:len(self.pin_base)])["actions"], [])

    def test_changed_lock_before_registration_refuses_and_preserves_other_owner(self):
        def compete(event):
            if event == "read " + tool.SERVING and tool.SERVING in self.resources and self.lock:
                self.lock.update(ETag='"other-etag"', VersionId="other-version", Metadata={"owner": "other"})
        self.interrupt = compete
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.assertNotIn("tag-resource", self.changes)
        self.assertNotIn("delete-object", self.lock_events)
        self.assertEqual(self.lock["Metadata"], {"owner": "other"})

    def test_ambiguous_tag_write_never_releases_lock(self):
        def stop(event):
            if event == "tagged":
                raise ValueError("Unknown tag acknowledgment")
        self.interrupt = stop
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.assertIsNotNone(self.lock)
        self.assertEqual(self.tags["ServingBootstrap"], "ready")
        self.assertNotIn("delete-object", self.lock_events)
        self.interrupt = lambda event: None
        retry = self.resume(self.pin)
        self.call(retry, self.call(retry)["plan_sha256"], refused=True)
        self.assertEqual(self.changes.count("tag-resource"), 1)

    def test_missing_hostname_refused_without_adding_metadata(self):
        self.tags.pop("Hostname")
        self.call(self.pin, refused=True)
        self.assertFalse(self.changes)
        self.assertNotIn("get-secret-value", self.events)

    def test_private_api_requires_matching_tunnel_and_server_name(self):
        self.eks["resourcesVpcConfig"]["endpointPublicAccess"] = False
        address = self.config["clusters"][0]["cluster"]
        self.call(self.pin, refused=True)
        address.update(server="https://127.0.0.1:8443", **{"tls-server-name": "wrong.example.org"})
        self.call(self.pin, refused=True)
        address["tls-server-name"] = "eks.example.org"
        self.apply(self.pin)

    def test_stale_previous_version_and_fingerprint(self):
        previous = "3" * 32
        self.versions[previous] = ["AWSPREVIOUS"]
        self.dates[previous] = "2026-12-02T10:00:00+00:00"
        self.call(self.pin, refused=True)
        self.dates[previous] = "2026-11-02T10:00:00+00:00"
        self.call(self.pin[:-3] + ["0" * 64] + self.pin[-2:], refused=True)
        self.call(self.pin)
        self.assertFalse(self.changes)

    def test_refuse_untrusted_identity_before_reading_secret(self):
        for caller in ({}, {"Account": ACCOUNT}, dict(self.caller, Account="0" * 12),
                       dict(self.caller, Arn=self.caller["Arn"].replace("deployer", "publisher"))):
            with patch.dict(self.caller, caller, clear=True):
                self.call(self.pin, refused=True)
        for target, wrong in ((self.eks, {"arn": "other"}), (self.config, {"current-context": "other"}),
                              (self.info, {"ARN": ARN[:-6] + "newARN"}), (self.info, {"DeletedDate": "today"}),
                              (self.tags, {"Hostname": "other.example.org"}), (self.tags, {"Environment": "prod"}),
                              (self.tags, {"managed-by": "other"}), (self.tags, {"ActiveGeneration": "dev-1"}),
                              (self.resources["kube-system"]["metadata"], {"uid": OTHER})):
            with patch.dict(target, wrong):
                self.call(self.pin, refused=True)
        self.assertNotIn("get-secret-value", self.events)
        self.assertFalse(self.changes)

    def test_no_default_operator_or_implicit_first_use(self):
        with patch.dict(os.environ, {}, clear=True):
            self.call(self.pin, refused=True)
        self.call(ARGS + ["--version", V1], refused=True)
        self.call(EMPTY + ["--create-store"], refused=True)
        self.call(ARGS + ["--first-use", "--version", V1], refused=True)
        self.call([v if v != "dev" else "tlsrehearsal" for v in CREATE], refused=True)
        self.call(self.pin, "", refused=True)
        self.assertEqual(self.events, [])

    def test_nonzero_exit_does_not_expose_command_output(self):
        failure = SimpleNamespace(returncode=1, stdout=self.pair["tls.crt"].encode(), stderr=self.pair["tls.key"].encode())
        with patch.object(tool.subprocess, "run", return_value=failure):
            self.call(self.pin, refused=True)

    def test_resource_change_after_approval_requires_new_plan(self):
        self.apply(self.pin)
        self.changes.clear()
        plan = self.call(self.pin)["plan_sha256"]
        self.resources[tool.ISSUED]["metadata"]["resourceVersion"] = "2"
        self.call(self.pin, plan, refused=True)
        self.assertEqual(self.apply(self.pin)["actions"], [])
        self.assertFalse(self.changes)

    def test_refuse_lost_history_untrusted_pair_and_changed_approval(self):
        self.call(EMPTY, refused=True)
        self.call(self.pin, "0" * 64, refused=True)
        plan = self.call(self.pin)["plan_sha256"]
        self.call([v if v != "dev-1" else "dev-2" for v in self.pin], plan, refused=True)
        for history in ({}, {V1: []}, {V1: ["AWSPREVIOUS"]}, {V1: ["AWSCURRENT", "pending"]}):
            with patch.dict(self.versions, history, clear=True):
                self.call(self.pin, plan, refused=True)
                if history:
                    self.call(EMPTY, refused=True)
        with patch.dict(self.pair, {"tls.key": issue(HOST, -1, 20, issue("Other CA", -20, 40))["tls.key"]}):
            self.call(self.pin, plan, refused=True)
        self.assertFalse(self.changes)

    def test_disarm_writers_before_metadata_only_migration(self):
        self.resources["trove"] = resource("Namespace", "trove", NAMESPACE)
        old = resource("Secret", tool.SERVING, TARGET)
        old["metadata"].update(namespace="trove", annotations=tool.ISSUER)
        self.resources[tool.SERVING] = dict(old, type="kubernetes.io/tls", data=self.encoded)
        for kind, name in (("pushsecrets.external-secrets.io", "trove-main-tls-save"),
                           ("externalsecrets.external-secrets.io", "trove-main-tls-restore"),
                           ("certificates.cert-manager.io", "other")):
            self.custom = {kind: [{"metadata": {"name": name}, "spec": {"secretName": tool.SERVING}}]}
            self.call(self.pin, refused=True)
        self.custom = {}
        self.deployments = [{"spec": {"replicas": 1}}]
        self.call(self.pin, refused=True)
        self.deployments = []
        self.legacy_pods = [{"status": {"phase": "Running"}}]
        self.call(self.pin, refused=True)
        self.legacy_pods = []
        self.apps["root-aws"] = {"metadata": {"uid": OTHER}, "spec": {"syncPolicy": {"automated": {}}}}
        self.call(self.pin, refused=True)
        self.apps = {}
        with patch.object(self, "reader_action", "secretsmanager:PutSecretValue"):
            self.call(self.pin, refused=True)
        self.assertFalse(self.changes)
        self.assertEqual(self.apply(self.pin)[tool.SERVING]["uid"], TARGET)
        self.assertIs(self.resources[tool.SERVING]["data"], self.encoded)

    def test_interrupted_legacy_annotation_migration_keeps_independent_disarm(self):
        self.resources["trove"] = resource("Namespace", "trove", NAMESPACE)
        old = resource("Secret", tool.SERVING, TARGET)
        old["metadata"].update(namespace="trove", annotations=tool.ISSUER.copy())
        self.resources[tool.SERVING] = dict(old, type="kubernetes.io/tls", data=self.encoded)
        def stop(event):
            if event == "wrote " + tool.SERVING:
                raise ValueError("Lost annotation migration acknowledgment")
        self.interrupt = stop
        self.call(self.pin_base, self.call(self.pin_base)["plan_sha256"], refused=True)
        self.assertEqual(self.resources[tool.SERVING]["metadata"]["annotations"][tool.GENERATION], "dev-1")
        self.assertTrue(self.tags[tool.INTENT].startswith("legacy:" + TARGET))
        self.assertNotIn("ServingBootstrap", self.tags)
        self.assertIsNotNone(self.lock)
        # Simulate independent reconciliation of the failed apply and its lock.
        self.lock = None
        self.interrupt = lambda event: None
        self.deployments = [{"spec": {"replicas": 1}}]
        self.call(self.resume(self.pin_base), refused=True)
        self.assertNotIn("ServingBootstrap", self.tags)
        self.deployments = []
        record = self.apply(self.resume(self.pin_base))
        self.assertTrue(record["intent"].startswith("registered:"))
        self.assertEqual(record["registration"]["ServingSecretUID"], TARGET)

    def test_interrupted_registration_readback_keeps_disarm_until_confirmed(self):
        def stop(event):
            if event == "tagged":
                raise ValueError("Lost registration acknowledgment")
        self.interrupt = stop
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.assertEqual(self.tags["ServingBootstrap"], "ready")
        self.assertTrue(self.tags[tool.INTENT].startswith("retained:"))
        self.lock = None
        self.interrupt = lambda event: None
        self.legacy_pods = [{"status": {"phase": "Running"}}]
        self.call(self.resume(self.pin), refused=True)
        self.legacy_pods = []
        self.call(self.pin, refused=True)
        self.call(self.resume(self.pin_base), refused=True)
        self.call(self.pin + ["--resume-intent", "retained:" + "0" * 64], refused=True)
        self.assertTrue(self.apply(self.resume(self.pin))["intent"].startswith("registered:"))

    def test_retained_resume_cannot_adopt_a_legacy_target(self):
        def stop(event):
            if event == "wrote " + tool.ISSUED:
                raise ValueError("Interrupted before serving target creation")
        self.interrupt = stop
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.assertTrue(self.tags[tool.INTENT].startswith("retained:"))
        self.lock = None
        self.interrupt = lambda event: None
        legacy = resource("Secret", tool.SERVING, TARGET)
        legacy["metadata"].update(namespace="trove", annotations=tool.ISSUER.copy())
        self.resources[tool.SERVING] = dict(legacy, type="kubernetes.io/tls", data=self.encoded)
        self.call(self.resume(self.pin), refused=True)
        self.assertNotIn("ServingSecretUID", self.tags)
        self.assertEqual(self.changes, ["trove", tool.ISSUED])

    def test_refuse_replacement_or_conflicting_target(self):
        self.apply(self.pin)
        self.changes.clear()
        secret = self.resources[tool.SERVING]
        for target, wrong in ((self.tags, {"ActiveGeneration": "dev-0"}), (self.tags, {"ClusterUID": OTHER}),
                              (secret["metadata"], {"uid": OTHER}), (secret["metadata"]["annotations"], {tool.VERSION: "2" * 32}),
                              (secret, {"data": {}})):
            with patch.dict(target, wrong):
                self.call(self.pin, refused=True)
        del self.resources[tool.SERVING]
        self.call(self.pin, refused=True)
        self.assertFalse(self.changes)

    def replacement(self):
        old = dict(ActiveGeneration="dev-0", ClusterUID=OTHER, ServingSecretUID=JOB_UID, ServingBootstrap="ready")
        self.tags.update(old)
        self.tags[tool.INTENT] = tool.confirmed_registration_intent(old)
        request = dict(json.loads(self.records["authorization"]), old_registration=old,
                       authorization="replace-retained-certificate-registration", old_publisher_role_id=OLD_PUBLISHER_ID)
        self.records["replace"] = json.dumps(request).encode()
        args = self.pin_base + ["--replace-registration", "replace", "--replace-registration-sha256",
                                hashlib.sha256(self.records["replace"]).hexdigest()]
        evidence = dict(request_sha256=tool.digest(request), fence_id="a" * 64, old_publisher_fenced=True,
                        publisher_role_id=PUBLISHER_ID, old_publisher_role_id=OLD_PUBLISHER_ID, history_sha256=tool.digest(self.versions),
                        promotions_drained=True, consumers_closed=True, issuance_closed=True)
        return args, request, evidence

    def test_role_names_bind_both_generation_and_cluster_and_policy_pins_role_id(self):
        self.assertNotEqual(PUBLISHER_ROLE, identity.publisher_role_name("dev", "dev-0", OIDC))
        self.assertNotEqual(PUBLISHER_ROLE, identity.publisher_role_name("dev", "dev-1", OIDC + "OLD"))
        condition = self.store_policy["Statement"][0]["Condition"]
        self.assertEqual(condition["StringNotLike"], {"aws:userid": PUBLISHER_ID + ":*"})
        self.assertNotIn(OLD_PUBLISHER_ID, json.dumps(self.store_policy))
        closed = identity.retained_policy(ARN, "dev")
        self.assertNotIn("StringNotLike", closed["Statement"][0]["Condition"])
        with self.assertRaises(ValueError):
            identity.retained_policy(ARN, "tlsrehearsal", PUBLISHER_ID)

    def test_generation_identity_and_retained_policy_are_required_before_material(self):
        for wrong in (None, identity.retained_policy(ARN, "dev"),
                      identity.retained_policy(ARN, "dev", OLD_PUBLISHER_ID),
                      identity.retained_policy(ARN, "dev", PUBLISHER_ID) | {"Statement": []}):
            with self.subTest(policy=wrong), patch.object(self, "store_policy", wrong):
                self.call(self.pin, refused=True)
        for wrong in ({"RoleId": OLD_PUBLISHER_ID},
                      {"Arn": f"arn:aws:iam::{ACCOUNT}:role/{CLUSTER}-certificate-publisher"},
                      {"AssumeRolePolicyDocument": identity.publisher_trust(ACCOUNT, OIDC + "OLD")}):
            with self.subTest(role=wrong), patch.dict(self.publisher_role, wrong):
                self.call(self.pin, refused=True)
        with patch.object(self, "publisher_policy", identity.publisher_policy(ARN, "dev", HOST, "dev-0")):
            self.call(self.pin, refused=True)
        self.assertNotIn("get-secret-value", self.events)
        self.assertFalse(self.lock_events or self.changes or self.intent_changes)
        self.assertEqual(self.call(self.pin)["publisher_role_id"], PUBLISHER_ID)

    def test_replacement_refuses_unreconciled_history_even_with_current_version(self):
        args, _, evidence = self.replacement()
        # A late, unlabeled write is not reconciled simply because AWSCURRENT
        # and the list of staging labels are unchanged.
        self.versions["b" * 32] = []
        self.dates["b" * 32] = self.dates[V1]
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            self.call(args, refused=True)
        self.assertNotIn("get-secret-value", self.events)
        self.assertFalse(self.lock_events or self.changes or self.intent_changes)

    def test_replacement_requires_an_independent_fence_before_reading_material(self):
        args, request, evidence = self.replacement()
        self.call(args, refused=True)
        with patch.object(tool, "verify_replacement_fence", return_value=evidence) as verify:
            for field in evidence:
                with self.subTest(field=field), patch.dict(evidence, {field: False}):
                    self.call(args, refused=True)
            verify.assert_called_with(request)
        self.assertNotIn("get-secret-value", self.events)
        self.assertFalse(self.lock_events or self.changes or self.intent_changes)

    def test_replace_retained_registration_and_retry_without_issuance(self):
        args, request, evidence = self.replacement()
        self.call(self.pin, refused=True)
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            plan = self.call(args)
            self.assertEqual(plan["registration"], request["old_registration"])
            self.assertEqual(plan["fence_id"], evidence["fence_id"])
            self.assertFalse(self.lock_events or self.changes or self.intent_changes)
            result = self.call(args, plan["plan_sha256"])
            self.assertEqual(result["registration"], dict(ActiveGeneration="dev-1", ClusterUID=SYSTEM,
                                                          ServingSecretUID=TARGET, ServingBootstrap="ready"))
            self.assertEqual(result["intent"], tool.confirmed_registration_intent(result["registration"]))
            self.assertEqual(self.apply(args)["actions"], [])
        self.assertEqual(self.call(self.pin_base)["actions"], [])
        self.assertEqual(self.versions, {V1: ["AWSCURRENT"]})
        self.assertEqual(self.changes, ["trove", tool.ISSUED, tool.SERVING, "tag-resource"])
        pending = "replace:" + tool.digest([hashlib.sha256(self.records["replace"]).hexdigest(), evidence["fence_id"], evidence["history_sha256"]])
        self.assertEqual(self.intent_changes, [pending, f"{pending}:{ISSUANCE}", f"{pending}:{ISSUANCE}:{TARGET}",
                                               f"registered:dev-1:{SYSTEM}:{TARGET}:ready"])
        self.assertEqual(self.events.count("tag-resource"), 5)
        self.assertIsNone(self.lock)
        for name in (tool.ISSUED, tool.SERVING):
            self.assertTrue(self.resources[name]["data"] == self.encoded)
            self.assertEqual(result[name]["uid"], self.resources[name]["metadata"]["uid"])

    def test_replacement_pins_old_binding_new_cluster_version_and_closed_issuance(self):
        args, request, evidence = self.replacement()
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            for field, wrong in (("ActiveGeneration", "dev-3"), ("ClusterUID", JOB_UID), ("ServingSecretUID", OTHER),
                                 ("ServingBootstrap", "empty")):
                changed = dict(request["old_registration"], **{field: wrong})
                with self.subTest(field=field), patch.dict(self.tags, changed | {tool.INTENT: tool.confirmed_registration_intent(changed)}):
                    self.call(args, refused=True)
            with patch.dict(self.tags, {tool.INTENT: ""}):
                self.call(args, refused=True)
            for index, wrong in (("--generation", "dev-2"), ("--cluster-uid", JOB_UID), ("--version", "3" * 32),
                                 ("--fingerprint", "3" * 64), ("--arn", ARN[:-6] + "AbCdE1"),
                                 ("--replace-registration-sha256", "0" * 64)):
                changed = args.copy()
                changed[changed.index(index) + 1] = wrong
                self.call(changed, refused=True)
            self.call(args + self.auth, refused=True)
            with patch.dict(self.versions, {"2" * 32: ["TROVECANDIDATE"]}):
                self.call(args, refused=True)
            self.custom["certificates.cert-manager.io"] = [{"metadata": {"name": "trove-main-tls-cert"},
                "spec": {"secretName": tool.ISSUED, "dnsNames": [HOST], "issuerRef": {
                    "name": "letsencrypt-prod", "kind": "ClusterIssuer", "group": "cert-manager.io"}}}]
            self.call(args, refused=True)
        self.assertFalse(self.lock_events or self.changes or self.intent_changes)

    def test_replacement_resumes_each_interruption_only_with_the_same_fence_and_pending_intent(self):
        args, _, evidence = self.replacement()
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            retry = args
            for point in ("intent-tagged", "intent-tagged", "intent-tagged", "tagged", "intent-tagged"):
                def stop(event):
                    if event == point:
                        raise ValueError("Lost acknowledgment")
                self.interrupt = stop
                self.call(retry, self.call(retry)["plan_sha256"], refused=True)
                self.assertIsNotNone(self.lock)
                self.assertNotIn("delete-object", self.lock_events)
                self.lock = None  # Simulate independent lock reconciliation.
                self.interrupt = lambda event: None
                if self.tags[tool.INTENT].startswith("registered:"):
                    break
                self.call(args, refused=True)
                retry = self.resume(args)
                self.call(self.resume(self.pin), refused=True)
                with patch.dict(evidence, {"fence_id": "c" * 64}):
                    self.call(retry, refused=True)
                if tool.ISSUED in self.resources:
                    with patch.dict(self.resources[tool.ISSUED]["metadata"]["annotations"], {tool.REPLACEMENT: "wrong"}):
                        self.call(retry, refused=True)
                    with patch.dict(self.resources[tool.ISSUED]["metadata"], {"uid": POD_UID}):
                        self.call(retry, refused=True)
                    with patch.dict(self.resources):
                        self.resources.pop(tool.ISSUED)
                        self.call(retry, refused=True)
                if tool.SERVING in self.resources:
                    with patch.dict(self.resources[tool.SERVING]["metadata"], {"uid": POD_UID}):
                        self.call(retry, refused=True)
                    with patch.dict(self.resources):
                        self.resources.pop(tool.SERVING)
                        self.call(retry, refused=True)
            self.assertEqual(self.apply(args)["actions"], [])
        self.assertEqual(len(self.intent_changes), 4)
        self.assertEqual(self.changes, ["trove", tool.ISSUED, tool.SERVING, "tag-resource"])
        self.assertEqual(self.tags["ServingSecretUID"], TARGET)

    def test_replacement_refuses_unrecorded_target_after_lost_create_receipt(self):
        args, request, evidence = self.replacement()
        def stop(event):
            if event == "wrote " + tool.ISSUED:
                raise ValueError("Lost creation receipt")
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            self.interrupt = stop
            self.call(args, self.call(args)["plan_sha256"], refused=True)
            self.assertIsNotNone(self.lock)
            self.assertEqual(len(self.intent_changes), 1)
            self.assertEqual(self.tags["ServingSecretUID"], request["old_registration"]["ServingSecretUID"])
            self.lock = None
            self.interrupt = lambda event: None
            retry = self.resume(args)
            self.call(retry, refused=True)
            with patch.dict(self.resources[tool.ISSUED]["metadata"], {"uid": POD_UID}):
                self.call(retry, refused=True)
            self.assertEqual(self.changes, ["trove", tool.ISSUED])
            self.assertEqual(len(self.intent_changes), 1)

    def test_replacement_refuses_unrecorded_serving_target_after_lost_create_receipt(self):
        args, request, evidence = self.replacement()
        def stop(event):
            if event == "wrote " + tool.SERVING:
                raise ValueError("Lost serving creation receipt")
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            self.interrupt = stop
            self.call(args, self.call(args)["plan_sha256"], refused=True)
            self.assertIsNotNone(self.lock)
            self.assertEqual(len(self.intent_changes), 2)
            self.assertTrue(self.tags[tool.INTENT].endswith(":" + ISSUANCE))
            self.assertEqual(self.tags["ServingSecretUID"], request["old_registration"]["ServingSecretUID"])
            self.lock = None
            self.interrupt = lambda event: None
            self.call(self.resume(args), refused=True)
            with patch.dict(self.resources[tool.SERVING]["metadata"], {"uid": POD_UID}):
                self.call(self.resume(args), refused=True)
            self.assertEqual(self.changes, ["trove", tool.ISSUED, tool.SERVING])
            self.assertEqual(len(self.intent_changes), 2)

    def test_replacement_rechecks_fence_and_pins_under_lock(self):
        args, request, evidence = self.replacement()
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            plan = self.call(args)["plan_sha256"]
            for target, change in ((evidence, {"promotions_drained": False}), (evidence, {"consumers_closed": False}),
                                   (self.tags, {"ServingSecretUID": POD_UID}), (self.versions, {V1: ["AWSPREVIOUS"]})):
                with self.subTest(change=change), patch.dict(target, {}):
                    self.interrupt = lambda event: target.update(change) if event == "put-object" else None
                    self.call(args, plan, refused=True)
                    self.assertIsNotNone(self.lock)
                    self.lock = None
                    self.assertFalse(self.changes or self.intent_changes)
            def late_promotion(event):
                if event == "wrote " + tool.SERVING:
                    self.versions[V1] = ["AWSPREVIOUS"]
            self.interrupt = late_promotion
            self.call(args, plan, refused=True)
            self.assertIsNotNone(self.lock)
            self.assertEqual(self.tags["ServingSecretUID"], request["old_registration"]["ServingSecretUID"])
            self.assertEqual(len(self.intent_changes), 2)

    def test_replacement_rejects_changed_target_readback_before_registration(self):
        args, request, evidence = self.replacement()
        def change_target(event):
            if event == "wrote " + tool.SERVING:
                self.resources[tool.SERVING]["metadata"]["uid"] = POD_UID
        with patch.object(tool, "verify_replacement_fence", return_value=evidence):
            self.interrupt = change_target
            self.call(args, self.call(args)["plan_sha256"], refused=True)
            self.assertIsNotNone(self.lock)
            self.assertEqual(self.tags["ClusterUID"], request["old_registration"]["ClusterUID"])
            self.assertEqual(len(self.intent_changes), 3)
            self.lock = None
            self.interrupt = lambda event: None
            self.call(self.resume(args), refused=True)
            with patch.dict(self.resources[tool.SERVING], {"data": {}}):
                self.call(self.resume(args), refused=True)

    def test_changed_readback_never_registers(self):
        def changed(event):
            if event == "wrote " + tool.SERVING:
                self.resources[tool.SERVING]["metadata"]["uid"] = OTHER
        self.interrupt = changed
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.assertNotIn("tag-resource", self.changes)
        self.assertIsNotNone(self.lock)
        self.assertNotIn("delete-object", self.lock_events)

    def test_cluster_or_store_change_while_reading_targets(self):
        self.apply(self.pin)
        self.changes.clear()
        for target, change in ((self.resources["kube-system"]["metadata"], {"uid": OTHER}),
                               (self.versions, {V1: ["AWSPREVIOUS"]}), (self.tags, {"ActiveGeneration": "other"})):
            plan = self.call(self.pin)["plan_sha256"]
            with patch.dict(target, {}):
                self.interrupt = lambda event: target.update(change) if event == "read " + tool.SERVING else None
                self.call(self.pin, plan, refused=True)
                self.interrupt = lambda event: None
        self.assertFalse(self.changes)

    def test_uncertain_tag_write_requires_reconciliation(self):
        def change(event):
            if event == "tagged":
                self.tags["ServingSecretUID"] = OTHER
        self.interrupt = change
        self.call(self.pin, self.call(self.pin)["plan_sha256"], refused=True)
        self.call(self.resume(self.pin), refused=True)
        self.assertEqual(self.changes.count("tag-resource"), 1)

    def test_lost_acknowledgment_and_late_promotion(self):
        def stop(event):
            if event == "wrote " + tool.ISSUED:
                raise ValueError(self.pair["tls.key"])
            if event == "wrote " + tool.SERVING:
                self.versions[V1] = ["AWSPREVIOUS"]
        self.interrupt = stop
        for attempt in range(2):
            args = self.resume(self.pin) if attempt else self.pin
            self.call(args, self.call(args)["plan_sha256"], refused=True)
            self.assertIsNotNone(self.lock)
            # Simulate independent manual reconciliation of the previous lock.
            self.lock = None
        self.assertNotIn("tag-resource", self.changes)
        self.versions[V1] = ["AWSCURRENT"]
        self.apply(self.resume(self.pin))
        self.assertEqual(self.changes, ["trove", tool.ISSUED, tool.SERVING, "tag-resource"])
