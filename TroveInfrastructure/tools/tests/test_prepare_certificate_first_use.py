# This source file is part of the Trove open-source project
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
# SPDX-License-Identifier: MIT

import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "prepare_certificate_first_use.py"
DIGEST = "sha256:" + "a" * 64
GENERATION = "generation-1"
ENVIRONMENT = "test"
HOSTNAME = "test.trove.example.net"
REGION = "eu-central-1"
ARN = f"arn:aws:secretsmanager:{REGION}:111122223333:secret:tls-certificate-AbCdEf"
PUBLISHER_ROLE_ARN = "arn:aws:iam::111122223333:role/trove-test-certpub-c21429afce25c451bf09e5f697c5398e"


def service_account():
    return {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {
        "name": "trove-certificate-publisher", "namespace": "trove",
        "annotations": {"eks.amazonaws.com/role-arn": PUBLISHER_ROLE_ARN},
    }}


def publication():
    return {"schemaVersion": 1, "sourceRevision": "1" * 40, "validatorIdentity": "sha256:" + "b" * 64,
            "images": {name: {"repository": f"ghcr.io/schmiedmayerlab/{repository}", "digest": DIGEST}
                       for name, repository in (("server", "trove-server"), ("web", "trove-web"),
                                                ("validator", "trove-fhir-validator"), ("authoring", "trove-authoring-worker"))}}


def publisher():
    return {"apiVersion": "batch/v1", "kind": "CronJob", "metadata": {
        "name": "trove-certificate-publisher", "namespace": "trove", "resourceVersion": "123"},
        "spec": {"suspend": True, "schedule": "*/2 * * * *", "jobTemplate": {"spec": {
            "backoffLimit": 0, "activeDeadlineSeconds": 720, "template": {"metadata": {"labels": {"app": "trove-certificate-publisher"}}, "spec": {
                "serviceAccountName": "trove-certificate-publisher", "restartPolicy": "Never", "containers": [{
                    "name": "publish-certificate", "image": f"ghcr.io/schmiedmayerlab/trove-server@{DIGEST}",
                    "command": ["./TroveServer", "publish-certificate"], "imagePullPolicy": "Always",
                    "env": [{"name": name, "value": value} for name, value in {
                        "TROVE_TLS_ACTIVE_GENERATION": GENERATION, "TROVE_ENVIRONMENT": ENVIRONMENT,
                        "TROVE_TLS_HOSTNAME": HOSTNAME, "TROVE_TLS_SECRET_ARN": ARN, "AWS_REGION": REGION}.items()],
                    "volumeMounts": [{"name": "issued-tls", "mountPath": "/var/run/trove/tls-issued/", "readOnly": True}],
                }], "volumes": [{"name": "issued-tls", "secret": {"secretName": "trove-main-tls-issued", "optional": True}}],
            }}}}}}


class PrepareCertificateFirstUseTests(unittest.TestCase):
    def prepare(self, cronjob, evidence=None, generation=GENERATION, *, jobs=None, pods=None,
                service=None, role_arn=PUBLISHER_ROLE_ARN):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cronjob_path = root / "cronjob.json"
            candidate_path = root / "candidate.json"
            jobs_path = root / "jobs.json"
            pods_path = root / "pods.json"
            service_path = root / "service-account.json"
            service_path.write_text(json.dumps(service_account() if service is None else service))
            cronjob_path.write_text(json.dumps(cronjob))
            candidate_path.write_text(json.dumps(publication() if evidence is None else evidence))
            jobs_path.write_text(json.dumps({"apiVersion": "batch/v1", "kind": "JobList", "items": []} if jobs is None else jobs))
            pods_path.write_text(json.dumps({"apiVersion": "v1", "kind": "PodList", "items": []} if pods is None else pods))
            result = subprocess.run([sys.executable, str(SCRIPT), "--cronjob", str(cronjob_path),
                                     "--jobs", str(jobs_path), "--pods", str(pods_path),
                                     "--service-account", str(service_path), "--publisher-role-arn", role_arn,
                                     "--candidate", str(candidate_path), "--generation", generation,
                                     "--environment", ENVIRONMENT, "--hostname", HOSTNAME, "--arn", ARN, "--region", REGION,
                                     "--name", "trove-certificate-first-use"], capture_output=True, text=True, check=False)
            self.assertEqual(json.loads(cronjob_path.read_text()), cronjob)
            return result

    def test_one_off_job_adds_only_the_first_use_argument(self):
        cronjob = publisher()
        result = self.prepare(cronjob)
        self.assertEqual(result.returncode, 0, result.stderr)
        job = json.loads(result.stdout)
        expected_spec = copy.deepcopy(cronjob["spec"]["jobTemplate"]["spec"])
        expected_spec["template"]["spec"]["containers"][0]["args"] = ["--first-use"]
        self.assertEqual(job, {"apiVersion": "batch/v1", "kind": "Job", "metadata": {
            "name": "trove-certificate-first-use", "namespace": "trove"}, "spec": expected_spec})
        self.assertNotIn("args", cronjob["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0])
        self.assertEqual(self.prepare(cronjob).stdout, result.stdout)

    def test_refuses_service_account_bound_to_another_publisher(self):
        stale = service_account()
        stale["metadata"]["annotations"]["eks.amazonaws.com/role-arn"] = "arn:aws:iam::111122223333:role/trove-test-certificate-publisher"
        for arguments in ({"service": stale}, {"service": {}}, {"role_arn": stale["metadata"]["annotations"]["eks.amazonaws.com/role-arn"]}):
            result = self.prepare(publisher(), **arguments)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")

    def test_refuses_unsuspended_or_changed_template(self):
        for case in ("unsuspended", "wrong-generation", "wrong-digest", "already-first-use", "extra-argument"):
            with self.subTest(case=case):
                cronjob = publisher()
                container = cronjob["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
                if case == "unsuspended":
                    cronjob["spec"]["suspend"] = False
                elif case == "wrong-generation":
                    container["env"][0]["value"] = "generation-2"
                elif case == "wrong-digest":
                    container["image"] = "ghcr.io/schmiedmayerlab/trove-server@sha256:" + "c" * 64
                elif case == "already-first-use":
                    container["args"] = ["--first-use"]
                elif case == "extra-argument":
                    container["args"] = ["--other"]
                result = self.prepare(cronjob)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")

    def test_refuses_placeholder_candidate(self):
        evidence = publication()
        evidence["images"]["server"]["digest"] = "sha256:" + "0" * 64
        result = self.prepare(publisher(), evidence)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_refuses_jobs_with_additional_attempts(self):
        for field, invalid in (("parallelism", 2), ("completions", 2), ("backoffLimit", 1),
                               ("backoffLimit", None), ("completionMode", "Indexed"),
                               ("podFailurePolicy", {"rules": []}), ("successPolicy", {"rules": []})):
            with self.subTest(field=field, value=invalid):
                cronjob = publisher()
                cronjob["spec"]["jobTemplate"]["spec"][field] = invalid
                result = self.prepare(cronjob)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
        cronjob = publisher()
        cronjob["status"] = {"active": [{"name": "already-active"}]}
        result = self.prepare(cronjob)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_the_job_keeps_the_deadline_of_the_publisher(self):
        self.assertEqual(json.loads(self.prepare(publisher()).stdout)["spec"]["activeDeadlineSeconds"], 720)
        for deadline in (None, 300, 721):
            with self.subTest(deadline=deadline):
                cronjob = publisher()
                cronjob["spec"]["jobTemplate"]["spec"]["activeDeadlineSeconds"] = deadline
                result = self.prepare(cronjob)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
        # A Pod deadline ends the publisher before the Job's.
        for deadline in (300, 720):
            with self.subTest(pod_deadline=deadline):
                cronjob = publisher()
                cronjob["spec"]["jobTemplate"]["spec"]["template"]["spec"]["activeDeadlineSeconds"] = deadline
                result = self.prepare(cronjob)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")

    def test_refuses_previous_publication_attempts_and_incomplete_inventory(self):
        template = publisher()["spec"]["jobTemplate"]["spec"]["template"]
        job = {"metadata": {"name": "independent-first-use"}, "spec": {"template": template}}
        pod = {"metadata": {"name": "independent-publisher"}, "spec": template["spec"]}
        for arguments in (
            {"jobs": {"apiVersion": "batch/v1", "kind": "JobList", "items": [job]}},
            {"pods": {"apiVersion": "v1", "kind": "PodList", "items": [pod]}},
            {"jobs": {"apiVersion": "batch/v1", "kind": "JobList", "metadata": {"continue": "next"}, "items": []}},
        ):
            result = self.prepare(publisher(), **arguments)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")

    def test_refuses_unverified_pod_execution_and_environment(self):
        for case in ("init-container", "env-from", "restart-policy", "container-restart", "restart-rules", "pull-policy", "extra-env", "missing-env",
                     "duplicate-env", "value-from", "wrong-environment", "wrong-hostname", "wrong-arn", "wrong-region"):
            with self.subTest(case=case):
                cronjob = publisher()
                pod = cronjob["spec"]["jobTemplate"]["spec"]["template"]["spec"]
                container = pod["containers"][0]
                env = container["env"]
                if case == "init-container":
                    pod["initContainers"] = [{"name": "unexpected", "image": "example.invalid/init"}]
                elif case == "env-from":
                    container["envFrom"] = [{"configMapRef": {"name": "unexpected"}}]
                elif case == "restart-policy":
                    pod["restartPolicy"] = "OnFailure"
                elif case == "container-restart":
                    container["restartPolicy"] = "Always"
                elif case == "restart-rules":
                    container["restartPolicyRules"] = [{"action": "Restart"}]
                elif case == "pull-policy":
                    container["imagePullPolicy"] = "IfNotPresent"
                elif case == "extra-env":
                    env.append({"name": "AWS_DEFAULT_REGION", "value": REGION})
                elif case == "missing-env":
                    env.pop()
                elif case == "duplicate-env":
                    env[-1] = copy.deepcopy(env[0])
                elif case == "value-from":
                    env[0]["valueFrom"] = {"configMapKeyRef": {"name": "unexpected", "key": "generation"}}
                else:
                    entry = {"wrong-environment": "TROVE_ENVIRONMENT", "wrong-hostname": "TROVE_TLS_HOSTNAME",
                             "wrong-arn": "TROVE_TLS_SECRET_ARN", "wrong-region": "AWS_REGION"}[case]
                    next(value for value in env if value["name"] == entry)["value"] = "unexpected"
                result = self.prepare(cronjob)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
